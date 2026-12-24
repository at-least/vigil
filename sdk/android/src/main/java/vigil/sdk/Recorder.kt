@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.io.IOException
import java.util.concurrent.Callable
import java.util.concurrent.ExecutorService
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import kotlin.time.Instant
import vigil.sdk.Vigil.Severity
import vigil.sdk.api.AndroidExit
import vigil.sdk.api.Attribute
import vigil.sdk.api.BatchRecord
import vigil.sdk.api.GetSettings
import vigil.sdk.api.JVMFrame
import vigil.sdk.api.JVMSite
import vigil.sdk.api.Launch
import vigil.sdk.api.LogLine
import vigil.sdk.api.LogSeverity
import vigil.sdk.api.LogSite
import vigil.sdk.api.LoggedError
import vigil.sdk.api.SendRecords
import vigil.sdk.api.Settings

/**
 * One launch's lines, kept on the device and sent in batches. [log] returns at once; the one thread
 * of [executor] writes and seals, in the order it was asked, and alone reads and changes what the
 * recorder holds, so nothing here is locked. A send never holds that thread: the one thread of
 * [sending] waits for vigil's answer, one call at a time, and gives each answer to the first, so
 * what the app logs, begins or ends and what Android recorded of a process are on the disk while a
 * send is under way.
 *
 * A disk failure (a full disk is reported from the field) stops the recorder for the rest of the
 * launch and is written to System.err, which Android sends to logcat: the app it runs in must not
 * fail over its logging. Without [run] the executor would keep a disk failure in a Future nobody
 * reads and, for the tick, stop calling it, both silently.
 *
 * [kept] is the settings the launch was sampled by, read once by [Vigil.open]: null where none were
 * kept or none could be read, and the launch asks for them. [budgets] is each operation's time
 * budget by name from those settings, null where the launch samples by none ([Sampling.budgets]).
 * [elapsedMs] is a monotonic clock an operation's duration and the wait after a failed send are
 * read by, as the wall clock [now] can step back meanwhile.
 */
internal class Recorder(
    private val dir: File,
    private val launch: Launch,
    private val sender: Sender,
    private val now: () -> Long,
    private val elapsedMs: () -> Long,
    private val executor: ScheduledExecutorService,
    private val sending: ExecutorService,
    private val pid: Long,
    private val kept: KeptSettings?,
    private val budgets: Map<String, Long>?,
) {
    private val queue = LogQueue(dir, BATCH_LIMIT_BYTES)
    private var failures = 0

    /**
     * When a failure's backoff ends, by [elapsedMs]: waited out by [now], a device's date set back
     * a day would hold every send up for that day. Null before the launch's first failure.
     */
    private var nextSendAtMs: Long? = null
    private var stopped = false

    /** The call of the API whose answer has not come: there is one at most. */
    private var underWay: Call? = null

    /** Whether the queue opened: from then on `operations.running` holds this launch's alone. */
    private var opened = false

    /** Whether this launch asks vigil for its settings, which [start] reads from [kept]. */
    private var settingsDue = false

    /** A line at or above it is also a logged error: the launch's, as vigil refuses one under. */
    val threshold: LogSeverity
        get() = launch.threshold

    /** The sites the launch reported a logged error of, by their frames. */
    private val reportedSites = HashSet<List<JVMFrame>>()

    /**
     * The logged errors written but held, by their site's frames, with the times the site came
     * since: [releaseHeld] makes them batches at the next tick, or as the process crashes.
     */
    private val heldSites = LinkedHashMap<List<JVMFrame>, Held>()

    private class Held(val file: File, var count: Long)

    /**
     * The operations begun and not yet ended, by span id, oldest first: a line takes the last one's
     * trace and span.
     */
    private val running = LinkedHashMap<String, Begun>()

    /** The names a launch outside the sample sent an operation's problem of. */
    private val reportedOperations = HashSet<String>()

    /** The operations' problems written but held, by name, as [heldSites] holds logged errors. */
    private val heldOperations = LinkedHashMap<String, Held>()

    /**
     * The reasons vigil refused a batch for, said once a launch each: a launch whose every batch
     * vigil refuses (one naming no release) would send its refusal's line, refused in turn, at
     * every tick.
     */
    private val refusalsSaid = HashSet<String>()

    val installId: String
        get() = launch.installID

    private fun run(work: () -> Unit) {
        if (stopped) return
        try {
            work()
        } catch (e: IOException) {
            halt(e)
        } catch (e: RuntimeException) {
            // Android throws one across IPC: left in the executor's Future, it would stop the tick
            // for good, saying nothing
            halt(e)
        }
    }

    private fun halt(cause: Throwable) {
        stopped = true
        System.err.println("vigil stopped recording: $cause")
        // the operations this launch began will end unrecorded: left on disk, the next launch
        // would send those the app ended as not ended; a disk that refuses this too leaves them.
        // Before its queue opened, the file is the launch before's, which the next one records
        if (opened) runCatching { queue.forgetRunning() }
    }

    fun start() {
        executor.execute {
            run {
                val left = queue.open(launch, nowMs = now(), pid = pid)
                opened = true
                settingsDue =
                    kept?.due(version = launch.version, build = launch.build, nowMs = now()) ?: true
                if (left.unreadableLines > 0) {
                    append(
                        Severity.WARN,
                        "vigil.queue status=unreadable dropped_lines=${left.unreadableLines}",
                        null,
                        now(),
                    )
                }
                sayFull(queue.dropPastCap())
                // a launch that dies before its first tick (an app crashing at start) still sends
                // its start and what earlier launches left, and trims what they grew past the cap
                send()
            }
        }
        executor.scheduleWithFixedDelay(
            { run(::tick) },
            TICK_SECONDS,
            TICK_SECONDS,
            TimeUnit.SECONDS,
        )
    }

    /** [diskFailure] was met before [start] and in its place: the same line, the same stop. */
    fun stop(diskFailure: IOException) {
        executor.execute { run { throw diskFailure } }
    }

    /**
     * Queues what Android recorded of the processes before this one. [read] runs on the recorder's
     * thread, not the caller's: Android answers it over IPC with traces of megabytes, and the
     * caller is the app's main thread at launch. An exception leaving this thread would end the
     * app, so what Android throws is one line and no records. [read] is given the records already
     * queued, whose traces it need not read.
     */
    fun reportExits(read: (Set<ExitKey>) -> List<AndroidExit>) {
        executor.execute {
            run {
                val exits =
                    try {
                        read(queue.queuedExits())
                    } catch (e: RuntimeException) {
                        System.err.println("vigil could not read Android's exit records: $e")
                        return@run
                    }
                queue.appendExits(exits.map(::withItsStack))
                forgetKeptStacks(exits)
                // a crash is sent at once, not at the first tick, which a launch crashing again
                // never reaches
                send()
            }
        }
    }

    /**
     * Keeps an uncaught exception's stack for the record Android writes of this process, which
     * holds none. Called on the crashing thread and written before it returns: the process ends
     * next. The file's first line is the time, which with the pid finds the record at the next
     * launch. It is written whole (beside, then renamed): this launch's recorder thread may be
     * reading the kept stacks at that moment, and one it read half written was taken for one that
     * cannot be read and deleted.
     */
    fun keepCrash(pid: Long, throwable: Throwable) = keepCrash(dir, pid, now(), throwable)

    /**
     * [exit] with the stack its process kept, if it kept one. The record of the process that kept a
     * stack is the one of its pid that died after the crash; an older record of a pid Android gave
     * out twice is another process's. Whatever its reason: a crashed process that waits on
     * Android's crash dialog can be killed for something else first, and its record then names that
     * (on the API 34 emulator, REASON_EXCESSIVE_RESOURCE_USAGE, "excessive binder traffic during
     * cached", 15 s after the exception).
     */
    private fun withItsStack(exit: AndroidExit): AndroidExit {
        val kept = crashFile(exit.pid)
        if (!kept.exists()) return exit
        val text = kept.readText()
        val crashedAt = text.substringBefore("\n").toLongOrNull() ?: return exit
        return if (atMsOf(exit) >= crashedAt - CLOCK_SLACK_MS) {
            // cut again: a stack an older SDK kept was cut at no bound
            exit.copy(javaStackTrace = cutBytes(text.substringAfter("\n"), MAX_STACK_BYTES))
        } else {
            exit
        }
    }

    /**
     * A kept stack whose record is not among [exits] stays: Android writes a record a moment after
     * its process dies, and a launch right after a crash reads the history before the crash is in
     * it (seen on the API 34 emulator, where deleting every kept stack here lost the crash's). One
     * no record took in a day is of a process Android kept no record of.
     */
    private fun forgetKeptStacks(exits: List<AndroidExit>) {
        for (kept in dir.listFiles { f -> f.name.startsWith("crash-") }.orEmpty()) {
            // a stack being written is a file beside its own, crash-<pid>.tmp
            val pid = kept.name.removePrefix("crash-").toLongOrNull() ?: continue
            val crashedAt = kept.readText().substringBefore("\n").toLongOrNull()
            val taken =
                crashedAt != null &&
                    exits.any { it.pid == pid && atMsOf(it) >= crashedAt - CLOCK_SLACK_MS }
            if (taken || crashedAt == null || now() - crashedAt > KEPT_STACK_MAX_AGE_MS) {
                kept.delete()
            }
        }
    }

    private fun crashFile(pid: Long) = crashFile(dir, pid)

    /**
     * Appends the line. With a [site] (a line at or above the launch's [threshold]), the launch's
     * first line at that site is also written as a logged error of its own, held until the next
     * tick, which sends it with the times the site came meanwhile: a loop that logs one error a
     * hundred times sends one report with its count. The site sends no more in the launch.
     */
    fun log(
        severity: Severity,
        message: String,
        throwable: Throwable?,
        site: JVMSite?,
        attributes: Map<String, String> = emptyMap(),
    ) {
        val at = now()
        // read now: the app may change its map once this returns
        val kept = attributesOf(attributes)
        executor.execute {
            run {
                append(severity, message, throwable, at, kept, running.values.lastOrNull())
                if (site == null) return@run
                val held = heldSites[site.frames]
                if (held != null) {
                    held.count++
                } else if (reportedSites.add(site.frames)) {
                    val logged =
                        LoggedError(
                            at = Instant.fromEpochMilliseconds(at),
                            severity = severity.wire,
                            message = cutBytes(message, MAX_MESSAGE_BYTES),
                            // the times the site comes until the tick are counted into it there
                            count = 1,
                            site = LogSite.jvm(site),
                        )
                    // one past the cap is said at the next send, as a batch of lines is
                    queue.hold(BatchRecord.loggedError(logged))?.let {
                        heldSites[site.frames] = Held(it, count = 1)
                    }
                }
            }
        }
    }

    /**
     * Waits up to [timeoutMs] for the lines logged so far to reach the disk, and the held logged
     * errors and operations to be batches with their counts: a crashing process ends after it. A
     * timeout or an interrupt ends the wait and is not said: the process is ending.
     */
    fun drain(timeoutMs: Long) {
        runCatching {
            executor.submit { run(::releaseHeld) }.get(timeoutMs, TimeUnit.MILLISECONDS)
        }
    }

    /**
     * Makes each held logged error and operation a batch with the times its site or name came in
     * the launch so far.
     */
    private fun releaseHeld() {
        for (held in heldSites.values + heldOperations.values) queue.release(held.file, held.count)
        heldSites.clear()
        heldOperations.clear()
    }

    /**
     * Begins the operation [name] ([Vigil.operation]): its ids now, its record on the recorder's
     * thread, which keeps it in `operations.running` until it ends. One named "" is not recorded,
     * said in a line, as vigil refuses it.
     */
    fun begin(name: String, attributes: Map<String, String>): Vigil.Operation {
        val startMs = now()
        val startElapsedMs = elapsedMs()
        val ids = SpanIds.random()
        val begun =
            Begun(
                name = cutBytes(name, MAX_NAME_BYTES),
                traceID = ids.traceID,
                spanID = ids.spanID,
                startMs = startMs,
                attributes = attributesOf(attributes),
            )
        executor.execute {
            run {
                if (begun.name.isEmpty()) {
                    append(
                        Severity.WARN,
                        "vigil.operation status=refused reason=empty_name",
                        null,
                        startMs,
                    )
                } else if (running.size >= MAX_RUNNING_OPERATIONS) {
                    // an app that never ends one would grow the file each end rewrites, and the
                    // next launch's batches of them, past any bound
                    append(
                        Severity.WARN,
                        "vigil.operation status=refused reason=too_many_running " +
                            "running=${running.size}",
                        null,
                        startMs,
                    )
                } else {
                    running[begun.spanID] = begun
                    queue.begin(begun)
                }
            }
        }
        return Vigil.Operation(
            traceparent = ids.traceparent(sampled = launch.sampled),
            tracestate = budgets?.let { tracestate(launch.rate) },
        ) { outcome ->
            val durationMs = elapsedMs() - startElapsedMs
            executor.execute { run { ended(begun, outcome, durationMs) } }
        }
    }

    /**
     * Records [begun]'s end: a sampled launch's every operation goes with its lines; one outside
     * the sample sends its problems alone, the first of each name a launch, held until the tick
     * with the times its name was a problem meanwhile, as a logged error is.
     */
    private fun ended(begun: Begun, outcome: Vigil.Outcome, durationMs: Long) {
        // one refused never ran, and a second end finds none
        if (running.remove(begun.spanID) == null) return
        val record = begun.record(outcome, durationMs, count = 1)
        if (launch.sampled) {
            // the record first: a kill between the two leaves it ended and still running, and
            // vigil keeps the first of one span it is sent, the ended one sealed before
            queue.appendOperation(record)
            queue.ended(running.values)
            sealIfFull()
            return
        }
        queue.ended(running.values)
        if (!isProblem(record, budgets)) return
        val held = heldOperations[record.name]
        if (held != null) {
            held.count++
        } else if (reportedOperations.add(record.name)) {
            queue.hold(BatchRecord.operation(record))?.let {
                heldOperations[record.name] = Held(it, count = 1)
            }
        }
    }

    /**
     * A throwable's stack rides in the line's message: a line is its message and nothing else, cut
     * to [MAX_MESSAGE_BYTES].
     */
    private fun append(
        severity: Severity,
        message: String,
        throwable: Throwable?,
        at: Long,
        attributes: List<Attribute> = emptyList(),
        inside: Begun? = null,
    ) {
        val text =
            if (throwable == null) message else message + "\n" + throwable.stackTraceToString()
        queue.append(
            LogLine(
                at = Instant.fromEpochMilliseconds(at),
                severity = severity.wire,
                message = cutBytes(text, MAX_MESSAGE_BYTES),
                attributes = attributes,
                traceID = inside?.traceID,
                spanID = inside?.spanID,
            ),
        )
        sealIfFull()
    }

    private fun sealIfFull() {
        if (queue.pendingRecords >= MAX_LINES_PER_BATCH || queue.pendingBytes >= SEAL_BYTES) {
            queue.seal()
        }
    }

    /**
     * Waits until the recorder's thread has done what it was given before, and no call is under
     * way, for tests: each answer is given to that thread before the thread that sent is free, and
     * may bring the next call.
     */
    fun settle() {
        while (executor.submit(Callable { underWay != null }).get()) sending.submit {}.get()
    }

    /** Runs a tick and waits for its writes alone, for tests that hold a send. */
    fun tickWrites() {
        executor.submit { run(::tick) }.get()
    }

    /** Runs a tick and waits until what it sends is answered, for tests. */
    fun tickNow() {
        tickWrites()
        settle()
    }

    /** One line for the batches never sealed as past the cap, if any were since the last. */
    private fun sayTooLarge() {
        val dropped = queue.takeTooLarge()
        if (dropped > 0) {
            append(
                Severity.WARN,
                "vigil.queue status=too_large dropped_batches=$dropped",
                null,
                now(),
            )
        }
    }

    /**
     * Deletes the oldest batches past the cap while vigil cannot take them, and says how many lines
     * went: while it can, every batch is sent, a launch's two large exit records too.
     */
    private fun trimWhileUnsent() {
        sayFull(queue.trim())
    }

    /**
     * The words are the Swift SDK's, so one query reads both platforms' trims: Android's payloads
     * are its exit records, as iOS's are its MetricKit payloads.
     */
    private fun sayFull(dropped: LogQueue.Dropped) {
        if (!dropped.isEmpty()) {
            append(
                Severity.WARN,
                "vigil.queue status=full dropped_lines=${dropped.lines} " +
                    "dropped_payloads=${dropped.payloads} dropped_starts=${dropped.starts}",
                null,
                now(),
            )
        }
    }

    /** Seals the launch's lines and sends what is queued: lines wait for it, as a batch each. */
    private fun tick() {
        releaseHeld()
        if (queue.pendingRecords > 0) queue.seal()
        send()
    }

    /**
     * Sends what is queued, unless a failure's backoff waits: the oldest past the cap are deleted
     * then. While a call is under way the sending is left to it: its answer brings the next, of
     * what was sealed meanwhile too.
     */
    private fun send() {
        sayTooLarge()
        if (underWay != null) return
        if (backsOff()) trimWhileUnsent() else makeNextCall()
    }

    /** Whether a failure's backoff waits: nothing is sent until it ends. */
    private fun backsOff() = nextSendAtMs?.let { elapsedMs() < it } ?: false

    /** Has the sending thread make the next call, where there is one, and take its answer back. */
    private fun makeNextCall() {
        val call = nextCall() ?: return
        underWay = call
        sending.execute {
            // whatever is thrown is caught: an exception that leaves the thread ends the app
            val answer = runCatching { call.answerOf(sender) }
            executor.execute {
                underWay = null
                run {
                    answer.onSuccess { take(it, call) }.onFailure(::halt)
                    if (!stopped) makeNextCall()
                }
            }
        }
    }

    /**
     * The call to make now: for the settings where the launch is due to ask for them, then of the
     * oldest batch queued, read from the disk at each call, so that one sealed while a call was
     * under way goes after it. Null while a failure's backoff waits, and once nothing is left,
     * which ends the streak of failures.
     */
    private fun nextCall(): Call? {
        if (backsOff()) return null
        if (settingsDue) return Call.Ask(callFor(launch))
        for (file in queue.batches()) {
            // a file that holds no batch this SDK reads is deleted as vigil would refuse it, said
            // each time: it is no batch of this launch, so its line is never refused in turn
            queue.read(file)?.let {
                return Call.Send(it, file)
            }
            file.delete()
            append(
                Severity.WARN,
                "vigil.send status=refused reason=the file holds no batch this SDK reads",
                null,
                now(),
            )
        }
        failures = 0
        return null
    }

    /** Takes vigil's [answer] to [call]. */
    private fun take(answer: Sent, call: Call) {
        when (answer) {
            is Sent.Stored -> stored(answer.settings, call)
            is Sent.Refused -> refused(answer.reason, call)
            is Sent.Later -> later(answer.reason)
        }
    }

    /**
     * An answer's settings are kept for the next launch when the batch answered is of the running
     * launch's release: kept under an older release (a batch a launch before left), they would have
     * the next launch ask again.
     */
    private fun stored(settings: Settings, call: Call) {
        when (call) {
            is Call.Ask -> {
                keep(settings)
                settingsDue = false
                // said once they are on the disk: vigil's own line comes before this launch has
                // them, and a launch ended in between leaves the next one none
                System.err.println(
                    "vigil kept the settings it asked for: rate=${settings.rate} " +
                        "threshold=${settings.threshold.rawValue}",
                )
            }

            is Call.Send -> {
                call.file.delete()
                val of = call.batch.launch
                if (of.version == launch.version && of.build == launch.build) keep(settings)
            }
        }
    }

    private fun refused(reason: String, call: Call) {
        when (call) {
            is Call.Ask -> {
                // asked again at the next launch: this one's batches still go
                settingsDue = false
                append(Severity.WARN, "vigil.settings status=refused reason=$reason", null, now())
            }

            is Call.Send -> {
                call.file.delete()
                if (refusalsSaid.add(reason)) {
                    append(Severity.WARN, "vigil.send status=refused reason=$reason", null, now())
                }
            }
        }
    }

    /** vigil could not be reached: said once a streak, and sent again after a backoff. */
    private fun later(reason: String) {
        if (failures == 0) {
            System.err.println("vigil could not send, will retry: $reason")
        }
        failures++
        nextSendAtMs =
            elapsedMs() +
                minOf(MAX_BACKOFF_MS, TICK_SECONDS * 1000L shl minOf(failures - 1, BACKOFF_STEPS))
        trimWhileUnsent()
    }

    /** Keeps [settings] for the next launch, answered now to the running launch's release. */
    private fun keep(settings: Settings) {
        KeptSettings.write(
            dir,
            KeptSettings(
                settings = settings,
                answeredAtMs = now(),
                version = launch.version,
                build = launch.build,
            ),
        )
    }

    private companion object {
        const val TICK_SECONDS = 30L
        const val MAX_LINES_PER_BATCH = 500

        /**
         * The most operations running at once: a guess, measured on no app. It bounds
         * `operations.running`, which each end writes again; the next launch sends each one never
         * ended in a batch of its own, which [MAX_ATTRIBUTES] attributes of [MAX_NAME_BYTES] and
         * [MAX_VALUE_BYTES] keep under [BATCH_LIMIT_BYTES] however JSON escapes them.
         */
        const val MAX_RUNNING_OPERATIONS = 100
        /**
         * A launch's lines are sealed once they pass this, so a batch of them, its last line at
         * most [MAX_MESSAGE_BYTES] each byte six escaped, stays under [BATCH_LIMIT_BYTES].
         */
        const val SEAL_BYTES = 1L shl 20
        const val MAX_MESSAGE_BYTES = 64 * 1024

        const val MAX_BACKOFF_MS = 30 * 60 * 1000L
        const val BACKOFF_STEPS = 6

        /** Android stamps a record with the same clock a moment after the exception. */
        const val CLOCK_SLACK_MS = 1_000L
        const val KEPT_STACK_MAX_AGE_MS = 24 * 60 * 60 * 1000L
    }
}

/** A call of the API, which the recorder makes one at a time. */
private sealed interface Call {
    /** Vigil's answer, waited for as long as the network takes. */
    fun answerOf(sender: Sender): Sent

    class Ask(private val input: GetSettings.Input) : Call {
        override fun answerOf(sender: Sender) = sender.ask(input)
    }

    /** The batch [file] holds: its answer alone deletes the file. */
    class Send(val batch: SendRecords.Input, val file: File) : Call {
        override fun answerOf(sender: Sender) = sender.send(batch)
    }
}

private fun crashFile(dir: File, pid: Long) = File(dir, "crash-$pid")

/** The settings call of [launch]'s install and release. */
private fun callFor(launch: Launch) =
    GetSettings.Input(
        installID = launch.installID,
        version = launch.version,
        build = launch.build,
        environment = launch.environment,
        platform = launch.platform,
    )

/** [Recorder.keepCrash]'s file, which another process of the app writes too. */
internal fun keepCrash(dir: File, pid: Long, atMs: Long, throwable: Throwable) {
    try {
        writeAtomically(
            crashFile(dir, pid),
            "$atMs\n${cutBytes(throwable.stackTraceToString(), MAX_STACK_BYTES)}".toByteArray(),
        )
    } catch (e: IOException) {
        System.err.println("vigil could not keep the crash's stack: $e")
    }
}

/**
 * The most bytes of a kept stack: escaped, it fits beside [MAX_TRACE_BYTES] of trace in base64 in
 * one exit record's batch.
 */
internal const val MAX_STACK_BYTES = 128 * 1024
