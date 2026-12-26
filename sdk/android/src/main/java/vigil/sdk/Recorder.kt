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
import vigil.sdk.api.Operation as OperationRecord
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
 * fail over its logging. So does whatever else is thrown on that thread, an Error too: without
 * [run] the executor would keep it in a Future nobody reads and, for the tick, stop calling it,
 * both silently.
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
    limits: LogQueue.Limits,
) {
    private val queue = LogQueue(dir, limits)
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

    /** The calls of the app's that [executor] has not come to. */
    private val waiting = Waiting()

    /**
     * Gives [executor] the [work] of a call of the app's whose texts take [bytes], and returns
     * whether it did: past what may wait the call is dropped, which the next tick says, unless it
     * is a [crash]'s, the last the process makes.
     */
    private fun give(bytes: Int, crash: Boolean = false, work: () -> Unit): Boolean {
        val size = bytes + CALL_BYTES
        if (!waiting.take(size, always = crash)) return false
        executor.execute {
            run(work)
            waiting.giveBack(size)
        }
        return true
    }

    private fun run(work: () -> Unit) {
        if (stopped) return
        // whatever is thrown is caught: the disk's exceptions, Android's across IPC, and an Error
        // too, as an app near its heap's limit meets one here. Left in the executor's Future, it
        // would stop the tick for good, saying nothing
        runCatching(work).onFailure(::halt)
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
                sayFull(queue.dropTooLarge())
                // a launch that dies before its first tick (an app crashing at start) still sends
                // its start and what earlier launches left, and trims what they grew past the
                // queue's limit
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
     * thread, not the caller's: Android answers it over IPC, and the caller is the app's main
     * thread at launch. An exception leaving this thread would end the app, so what Android throws
     * is one line and no records. A record's trace is read as the queue comes to it, and that of
     * one queued before never.
     */
    fun reportExits(read: () -> List<ExitRecord>) {
        executor.execute {
            run {
                val records =
                    try {
                        read()
                    } catch (e: RuntimeException) {
                        System.err.println("vigil could not read Android's exit records: $e")
                        return@run
                    }
                queue.appendExits(records, ::withItsStack)
                forgetKeptStacks(records.map { it.exit })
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
            val stack = text.substringAfter("\n")
            // one past the bound is an older SDK's, kept uncut. One within it was cut as it was
            // kept: a second cut may take the line on the causes left out for a frame, and take
            // frames for it. boundedStack itself does not return such a text early, as the frames
            // it keeps would then turn on the messages' length
            val isWithin = stack.toByteArray().size <= MAX_STACK_BYTES
            exit.copy(
                javaStackTrace = if (isWithin) stack else boundedStack(stack, MAX_STACK_BYTES),
            )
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
        for (kept in filesIn(dir).filter { it.name.startsWith("crash-") }) {
            // a stack being written is a file beside its own, crash-<pid>.tmp
            val pid = kept.name.removePrefix("crash-").toLongOrNull() ?: continue
            val crashedAt = kept.readText().substringBefore("\n").toLongOrNull()
            val taken =
                crashedAt != null &&
                    exits.any { it.pid == pid && atMsOf(it) >= crashedAt - CLOCK_SLACK_MS }
            if (taken || crashedAt == null || now() - crashedAt > KEPT_STACK_MAX_AGE_MS) {
                deleteOrThrow(kept)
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
        given: String?,
        throwable: Throwable?,
        site: JVMSite?,
        attributes: Map<String, String?>? = emptyMap(),
    ) {
        val at = now()
        // cut here: what waits for the recorder's thread is held to a bound too
        val message = bounded(given.toString(), MAX_MESSAGE_BYTES)
        // read now: the app may change its map once this returns
        val kept = attributesOf(attributes)
        give(bytesOf(message) + bytesOf(kept), crash = throwable != null) {
            append(severity, message, throwable, at, kept, running.values.lastOrNull())
            if (site == null) return@give
            val held = heldSites[site.frames]
            if (held != null) {
                held.count++
            } else if (reportedSites.add(site.frames)) {
                val logged =
                    LoggedError(
                        at = Instant.fromEpochMilliseconds(at),
                        severity = severity.wire,
                        message = message,
                        // the times the site comes until the tick are counted into it there
                        count = 1,
                        site = LogSite.jvm(site),
                    )
                // one past a batch's limit is said at the next send, as a batch of lines is
                queue.hold(BatchRecord.loggedError(logged))?.let {
                    heldSites[site.frames] = Held(it, count = 1)
                }
            }
        }
    }

    /**
     * Waits up to [timeoutMs] for the lines logged so far to reach the disk, and the held logged
     * errors and operations to be batches with their counts: a crashing process ends after it. A
     * timeout or an interrupt ends the wait, said in one line on System.err.
     */
    fun drain(timeoutMs: Long) {
        runCatching {
            executor.submit { run(::releaseHeld) }.get(timeoutMs, TimeUnit.MILLISECONDS)
        }
            .onFailure {
                System.err.println(
                    "vigil waited up to $timeoutMs ms for the lines logged to reach the disk, " +
                        "and the last may be lost: $it",
                )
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
    fun begin(name: String?, attributes: Map<String, String?>?): Vigil.Operation {
        val startMs = now()
        val startElapsedMs = elapsedMs()
        val ids = SpanIds.random()
        val begun =
            Begun(
                name = cutBytes(name.toString(), MAX_NAME_BYTES),
                traceID = ids.traceID,
                spanID = ids.spanID,
                startMs = startMs,
                attributes = attributesOf(attributes),
            )
        val isGiven =
            give(bytesOf(begun.name) + bytesOf(begun.attributes)) {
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
        return Vigil.Operation(
            traceparent = ids.traceparent(sampled = launch.sampled),
            tracestate = budgets?.let { tracestate(launch.rate) },
        ) { outcome ->
            // the end of one that waits or runs is dropped by no bound: it would stay running, and
            // there are no more of them than of those, as each ends once
            if (isGiven) {
                val record = begun.record(outcome, elapsedMs() - startElapsedMs, count = 1)
                executor.execute { run { ended(begun, record) } }
            }
        }
    }

    /**
     * Records [begun]'s end, [record]: a sampled launch's every operation goes with its lines; one
     * outside the sample sends its problems alone, the first of each name a launch, held until the
     * tick with the times its name was a problem meanwhile, as a logged error is.
     */
    private fun ended(begun: Begun, record: OperationRecord) {
        // one refused never ran
        if (running.remove(begun.spanID) == null) return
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
     * A throwable's stack rides in the line's message ([withStack]): a line is its message and
     * nothing else, of at most [MAX_MESSAGE_BYTES].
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
            if (throwable == null) {
                bounded(message, MAX_MESSAGE_BYTES)
            } else {
                withStack(message, stackOf(throwable), MAX_MESSAGE_BYTES)
            }
        queue.append(
            LogLine(
                at = Instant.fromEpochMilliseconds(at),
                severity = severity.wire,
                message = text,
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

    /**
     * One line for the batches never sealed as past a batch's limit, if any were since the last.
     */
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
     * Says what a trim deleted and what calls were dropped as too much waited, if any. The words
     * are the Swift SDK's, so one query reads both platforms' trims: Android's payloads are its
     * exit records, as iOS's are its MetricKit payloads.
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
     * Deletes the oldest batches past the queue's limit, whether vigil answers, fails or has not
     * answered yet, as an app that logs faster than its batches go and launches that each end
     * before their first answer fail no send; then sends what is queued. While a call is under way
     * the sending is left to it: its answer brings the next, of what was sealed meanwhile too.
     */
    private fun send() {
        sayTooLarge()
        val trimmed = queue.trim(beingSent = (underWay as? Call.Send)?.file)
        sayFull(trimmed + LogQueue.Dropped(lines = waiting.takeDropped()))
        if (underWay == null) makeNextCall()
    }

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
                    // after a failure the next call is the next [send]'s, which lists the queue
                    // anew: read again here, the clock of a device that slept may be past the
                    // wait, and the batch that failed is no longer among those listed
                    val isFailed = answer.getOrNull() is Sent.Later
                    if (!stopped && !isFailed) makeNextCall()
                }
            }
        }
    }

    /**
     * The call to make now: for the settings where the launch is due to ask for them, then of the
     * oldest batch queued, one sealed while a call was under way among them. Null while a failure's
     * backoff waits, and once nothing is left, which ends the streak of failures.
     */
    private fun nextCall(): Call? {
        if (nextSendAtMs?.let { elapsedMs() < it } == true) return null
        if (settingsDue) return Call.Ask(callFor(launch))
        while (true) {
            val file = queue.takeOldest() ?: break
            // a file that holds no batch this SDK reads is deleted as vigil would refuse it, said
            // each time: it is no batch of this launch, so its line is never refused in turn
            queue.read(file)?.let {
                return Call.Send(it, file)
            }
            deleteOrThrow(file)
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
                deleteOrThrow(call.file)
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
                deleteOrThrow(call.file)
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

/**
 * What the app's calls gave the recorder's thread and it has not written yet, in bytes, and how
 * many calls were dropped as past [MAX_WAITING_BYTES]: an app that logs faster than the disk writes
 * would else hold its lines in memory until Android ends it.
 */
private class Waiting {
    // the app's threads count here as the recorder's does: a call of the app's returns at once, so
    // it cannot ask the recorder's thread whether there is room, and an executor's queue bounds
    // how many wait and not their bytes
    private val lock = Any()
    private var bytes = 0L
    private var dropped = 0

    /** Whether there is room for [size] more, which is then taken; [always] takes it past all. */
    fun take(size: Int, always: Boolean): Boolean =
        synchronized(lock) {
            val hasRoom = always || bytes + size <= MAX_WAITING_BYTES
            if (hasRoom) bytes += size else dropped++
            hasRoom
        }

    fun giveBack(size: Int) = synchronized(lock) { bytes -= size }

    /** How many calls were dropped since the last call, which counts from zero again. */
    fun takeDropped(): Int = synchronized(lock) { dropped.also { dropped = 0 } }
}

/** The most bytes of the app's calls that wait for the disk: a guess, measured on no app. */
private const val MAX_WAITING_BYTES = 4L shl 20

/** What a call that waits holds beside its texts, so that empty ones are bounded too: a guess. */
private const val CALL_BYTES = 256

private fun bytesOf(text: String): Int = text.toByteArray().size

private fun bytesOf(attributes: List<Attribute>): Int = attributes.sumOf {
    bytesOf(it.key) + bytesOf(it.value)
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
            "$atMs\n${boundedStack(stackOf(throwable), MAX_STACK_BYTES)}".toByteArray(),
        )
    } catch (e: IOException) {
        System.err.println("vigil could not keep the crash's stack: $e")
    }
}
