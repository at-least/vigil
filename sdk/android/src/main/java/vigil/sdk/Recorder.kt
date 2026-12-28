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
import vigil.sdk.api.AppError
import vigil.sdk.api.AppLaunch
import vigil.sdk.api.AppRecord
import vigil.sdk.api.Attribute
import vigil.sdk.api.Dropped
import vigil.sdk.api.DroppedKind
import vigil.sdk.api.ErrorSeverity
import vigil.sdk.api.JVMFrame
import vigil.sdk.api.JVMSite
import vigil.sdk.api.KeptLines
import vigil.sdk.api.LineBefore
import vigil.sdk.api.LogSite
import vigil.sdk.api.Outcome

/**
 * One launch's lines, kept on the device, and its records, sent in batches. [log] returns at once;
 * the one thread of [executor] writes and seals, in the order it was asked, and alone reads and
 * changes what the recorder holds, so nothing here is locked. A send never holds that thread: the
 * one thread of [sending] waits for vigil's answer, one call at a time, and gives each answer to
 * the first, so what the app logs, begins or ends and what Android recorded of a process are on the
 * disk while a send is under way.
 *
 * A disk failure (a full disk is reported from the field) stops the recorder for the rest of the
 * launch and is written to System.err, which Android sends to logcat: the app it runs in must not
 * fail over its logging. So does whatever else is thrown on that thread, an Error too: without
 * [run] the executor would keep it in a Future nobody reads and, for the tick, stop calling it,
 * both silently.
 *
 * [elapsedMs] is a monotonic clock an operation's duration and the wait after a failed send are
 * read by, as the wall clock [now] can step back meanwhile. Both are read by the thread that sends
 * too. The sealed batches together take [queueLimit] bytes at the most.
 */
internal class Recorder(
    private val dir: File,
    private val launch: AppLaunch,
    private val sender: Sender,
    private val now: () -> Long,
    private val elapsedMs: () -> Long,
    private val executor: ScheduledExecutorService,
    private val sending: ExecutorService,
    private val pid: Long,
    queueLimit: Long,
) {
    private val ring = Ring(File(dir, "ring.lines"))
    private val queue = BatchQueue(dir, queueLimit)
    private var failures = 0

    /**
     * When the wait after a failure ends, by [elapsedMs]: waited out by [now], a device's date set
     * back a day would hold every send up for that day. Null where the last call did not fail.
     */
    private var nextSendAtMs: Long? = null
    private var stopped = false

    /** The file of the batch whose answer has not come: there is one at most. */
    private var underWay: File? = null

    /** Whether the queue opened: from then on `operations.running` holds this launch's alone. */
    private var opened = false

    /** The sites the launch reported a logged error of, by their frames. */
    private val reportedSites = HashSet<List<JVMFrame>>()

    /**
     * The operations begun and not yet ended, by span id, oldest first: an error takes the last
     * one's trace and span.
     */
    private val running = LinkedHashMap<String, Begun>()

    /** How much the SDK threw away and has not written yet, by what it was. */
    private val thrownAway = LinkedHashMap<DroppedKind, Long>()

    /** The reasons vigil refused a batch for, said once a launch each. */
    private val refusalsSaid = HashSet<String>()

    val installId: String
        get() = launch.installID

    /** The calls of the app's that [executor] has not come to. */
    private val waiting = Waiting()

    /**
     * Gives [executor] the [work] of a call of the app's whose texts take [bytes], and returns
     * whether it did: past what may wait the call is dropped, which the next tick counts as [what]
     * it was, unless it is one to take [always].
     */
    private fun give(
        bytes: Int,
        what: DroppedKind,
        always: Boolean = false,
        work: () -> Unit,
    ): Boolean {
        val size = bytes + CALL_BYTES
        if (!waiting.take(size, what, always)) return false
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
                makeFolder(dir)
                if (ring.open()) threwAway(DroppedKind.lines, 1)
                val unread = queue.open(launch, now(), pid, ring.lastOfTheLastLaunch())
                threwAway(DroppedKind.records, unread.toLong())
                opened = true
                ring.beginLaunch()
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
        val crashedAt = crashTimeIn(text) ?: return exit
        return if (atMsOf(exit) >= crashedAt - CLOCK_SLACK_MS) {
            // as it was kept, where it was cut: a second cut may take the line on the causes left
            // out for a frame, and take frames for it
            exit.copy(javaStackTrace = text.substringAfter("\n"))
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
            val crashedAt = crashTimeIn(kept.readText())
            val taken =
                crashedAt != null &&
                    exits.any { it.pid == pid && atMsOf(it) >= crashedAt - CLOCK_SLACK_MS }
            if (taken || crashedAt == null || now() - crashedAt > KEPT_STACK_MAX_AGE_MS) {
                deleteOrThrow(kept)
            }
        }
    }

    /** The time on the first line of a kept stack's [text], or null where none reads there. */
    private fun crashTimeIn(text: String): Long? =
        readOrNull(text.substringBefore("\n"), TimeMsSerializer, "a crash's time", isSaid = false)

    private fun crashFile(pid: Long) = crashFile(dir, pid)

    /**
     * Appends the line to the ring. With a [site], as every line at `ERROR` or above has, the
     * launch's first line at that site is also an error, sent at the next tick with the times that
     * the site came until it was sealed: a loop that logs one error a hundred times sends one
     * record with its count. The site sends no more in the launch.
     *
     * A throwable's stack rides in the message ([withStack]), the line's and the error's: before
     * Android 11 a crash's error is all there is of it.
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
        val what = if (site == null) DroppedKind.lines else DroppedKind.records
        // a crash's line is the last the process logs
        give(bytesIn(message) + bytesOf(kept), what, always = throwable != null) {
            val text =
                throwable?.let { withStack(message, stackOf(it), MAX_MESSAGE_BYTES) } ?: message
            // the error first, so that the lines before it are without its own
            if (site != null) error(severity, text, kept, site, at)
            append(severity, text, at, kept)
        }
    }

    private fun error(
        severity: Severity,
        message: String,
        attributes: List<Attribute>,
        site: JVMSite,
        at: Long,
    ) {
        if (queue.countAgain(site.frames) || !reportedSites.add(site.frames)) return
        val inside = running.values.lastOrNull()
        queue.append(
            AppRecord.loggedError(
                AppError(
                    at = Instant.fromEpochMilliseconds(at),
                    severity = ErrorSeverity(severity.wire.rawValue),
                    message = message,
                    attributes = attributes,
                    // the times the site comes until it is sealed are counted into it there
                    count = 1,
                    site = LogSite.jvm(site),
                    traceID = inside?.traceID,
                    spanID = inside?.spanID,
                    before = ring.last(),
                ),
            ),
            atMs = at,
            nowMs = now(),
        )
        queue.sealIfFull()
    }

    private fun append(
        severity: Severity,
        message: String,
        at: Long = now(),
        attributes: List<Attribute> = emptyList(),
    ) =
        ring.append(
            LineBefore(Instant.fromEpochMilliseconds(at), severity.wire, message, attributes),
        )

    /**
     * Seals the whole ring as a batch of its own and sends what is queued ([Vigil.sendLines]). An
     * empty ring sends nothing.
     */
    fun sendLines() {
        // a person asked for it once, so it is dropped by no bound
        give(0, DroppedKind.lines, always = true) {
            val kept = ring.all()
            if (kept.lines.isEmpty()) return@give
            queue.sealLines(
                KeptLines(
                    at = Instant.fromEpochMilliseconds(now()),
                    lines = kept.lines,
                    // the whole ring has room in a batch: these are the lines that do not read
                    leftOut = kept.unreadable.toLong(),
                ),
                beingSent = underWay,
            )
            send()
        }
    }

    /**
     * Waits up to [timeoutMs] for what was logged so far to reach the disk, and the errors to be in
     * a batch with their counts, those of the calls that were dropped among them: a crashing
     * process ends after it. Counts alone wait as at a tick, on the disk for the next launch. A
     * timeout or an interrupt ends the wait, said in one line on System.err, and the thread stays
     * interrupted.
     */
    fun drain(timeoutMs: Long) {
        runCatching {
            executor.submit { run(::sealTheLast) }.get(timeoutMs, TimeUnit.MILLISECONDS)
        }
            .onFailure {
                // the wait that threw has cleared it, and the thread is the app's
                if (it is InterruptedException) Thread.currentThread().interrupt()
                System.err.println(
                    "vigil waited up to $timeoutMs ms for the lines logged to reach the disk, " +
                        "and the last may be lost: $it",
                )
            }
    }

    private fun sealTheLast() {
        waiting.takeDropped().forEach(::threwAway)
        recordThrownAway()
        sealUnlessCountsWait()
    }

    /**
     * Begins the operation [name] ([Vigil.operation]): its ids now, its record on the recorder's
     * thread, which keeps it in `operations.running` until it ends. One named "" is not recorded,
     * said in a line, as vigil refuses it.
     */
    fun begin(name: String?): Vigil.Operation {
        val startMs = now()
        val startElapsedMs = elapsedMs()
        val ids = SpanIds.random()
        val begun =
            Begun(cutBytes(name.toString(), MAX_NAME_BYTES), ids.traceID, ids.spanID, startMs)
        val isGiven =
            give(bytesIn(begun.name), DroppedKind.records) {
                if (begun.name.isEmpty()) {
                    append(
                        Severity.WARN,
                        "vigil.operation status=refused reason=empty_name",
                        startMs,
                    )
                } else if (running.size >= MAX_RUNNING_OPERATIONS) {
                    // an app that never ends one would grow the file each end rewrites, and the
                    // next launch's records of them, past any bound
                    append(
                        Severity.WARN,
                        "vigil.operation status=refused reason=too_many_running " +
                            "running=${running.size}",
                        startMs,
                    )
                    threwAway(DroppedKind.records, 1)
                } else {
                    running[begun.spanID] = begun
                    queue.begin(begun)
                }
            }
        return Vigil.Operation(ids.traceparent()) { outcome ->
            // the end of one that waits or runs is dropped by no bound: it would stay running, and
            // there are no more of them than of those, as each ends once
            if (isGiven) {
                val durationMs = elapsedMs() - startElapsedMs
                val end = End.of(outcome)
                executor.execute { run { ended(begun, end, durationMs) } }
            }
        }
    }

    /**
     * Records that [begun] ended, a failed one with the lines before its end. One whose word is ""
     * is not recorded, said in a line, as one named "" is.
     */
    private fun ended(begun: Begun, end: End, durationMs: Long) {
        // one refused never ran
        if (running.remove(begun.spanID) == null) return
        if (end.word == "") {
            append(Severity.WARN, "vigil.operation status=refused reason=empty_word")
        } else {
            val before = if (end.outcome == Outcome.failed) ring.last() else emptyList()
            // the record first: a kill between the two leaves it ended and still running, and the
            // next launch records none that is recorded
            queue.append(
                AppRecord.operation(begun.ended(end, durationMs, before)),
                atMs = begun.startMs + durationMs,
                nowMs = now(),
            )
        }
        queue.ended(running.values)
        queue.sealIfFull()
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

    /** Counts [count] more of [what] as thrown away, which the next [send] records. */
    private fun threwAway(what: DroppedKind, count: Long) {
        if (count > 0) thrownAway[what] = together(thrownAway[what] ?: 0, count)
    }

    private fun threwAway(counts: List<Dropped>) = counts.forEach { threwAway(it.what, it.count) }

    /** Records what was thrown away since the last, which [tick] seals. */
    private fun recordThrownAway() {
        val at = now()
        for ((what, count) in thrownAway) {
            val dropped = Dropped(Instant.fromEpochMilliseconds(at), what, count)
            queue.append(AppRecord.dropped(dropped), atMs = at, nowMs = at)
            queue.sealIfFull()
        }
        thrownAway.clear()
    }

    /** Seals the launch's records and sends what is queued. */
    private fun tick() {
        sealUnlessCountsWait()
        send()
    }

    /**
     * Seals the launch's records, counts alone as of now ([BatchQueue.sealAsOf]). Counts of what
     * was thrown away are no reason alone to seal a batch while the last call failed or the queue
     * has no room for it: each would push out a batch, which is counted in turn, and an app that
     * does nothing offline would lose them all.
     */
    private fun sealUnlessCountsWait() {
        val waits = queue.holdsCountsAlone() && (failures > 0 || !queue.hasRoomForPending())
        if (!waits) queue.sealAsOf(now())
    }

    /**
     * Deletes the oldest batches past the queue's limit, whether vigil answers, fails or has not
     * answered yet, as launches that each end before their first answer fail no send; then sends
     * what is queued. While a call is under way the sending is left to it: its answer brings the
     * next, of what was sealed meanwhile too.
     */
    private fun send() {
        threwAway(queue.trim(beingSent = underWay))
        waiting.takeDropped().forEach(::threwAway)
        // before the answer that may be awaited: a kill until then would lose the count of what is
        // deleted already
        recordThrownAway()
        sendNext()
    }

    /**
     * Whether the recorder stopped, for the thread that sends: asked of the one that writes, once
     * that has done what it was given before, so that a batch picked before a stop is not sent
     * after it.
     */
    private fun hasStopped(): Boolean = executor.submit(Callable { stopped }).get()

    /** Has the sending thread send the next batch, where one may go now, and take its answer. */
    private fun sendNext() {
        if (underWay != null) return
        val next = nextBatch()
        recordThrownAway()
        val (file, batch) = next ?: return
        underWay = file
        sending.execute {
            // whatever is thrown is caught: an exception that leaves the thread ends the app. The
            // clock is read as the call is made, as vigil sets each time in the batch right by it
            val answer = runCatching {
                if (hasStopped()) null else sender.send(batch.sentAt(now()))
            }
            executor.execute {
                underWay = null
                run {
                    answer.onSuccess { if (it != null) take(it, file) }.onFailure(::halt)
                    // after a failure the next call is the next [send]'s, which lists the queue
                    // anew: read again here, the clock of a device that slept may be past the
                    // wait, and the batch that failed is no longer among those listed
                    val isFailed = answer.getOrNull() is Sent.Later
                    if (!stopped && !isFailed) sendNext()
                }
            }
        }
    }

    /**
     * The oldest batch queued, one sealed while a call was under way among them. Null while a
     * failure's wait lasts, and once nothing is left. A file that is not to be sent
     * ([BatchQueue.read]) is thrown away.
     */
    private fun nextBatch(): Pair<File, SealedBatch>? {
        if (nextSendAtMs?.let { elapsedMs() < it } == true) return null
        while (true) {
            val file = queue.takeOldest() ?: return null
            queue.read(file, now())?.let {
                return file to it
            }
            threwAway(queue.throwAway(file))
        }
    }

    /** Takes vigil's [answer] to the batch of [file]. */
    private fun take(answer: Sent, file: File) {
        if (answer is Sent.Later) {
            queue.giveWayToNewerLines(file)
            later(answer)
            return
        }
        // vigil had its say of the batch, and the next failure is the first of its streak
        deleteOrThrow(file)
        failures = 0
        nextSendAtMs = null
        if (answer is Sent.Refused && refusalsSaid.add(answer.reason)) {
            append(Severity.WARN, "vigil.send status=refused reason=${answer.reason}")
        }
    }

    /**
     * vigil could not be reached: said once a streak, and sent again after the time that it named,
     * at most the longest backoff, or after a backoff where it named none.
     */
    private fun later(answer: Sent.Later) {
        if (failures == 0) {
            System.err.println("vigil could not send, will retry: ${answer.reason}")
        }
        failures++
        val backoffMs = TICK_SECONDS * 1000L shl minOf(failures - 1, BACKOFF_STEPS)
        val waitMs = minOf(MAX_BACKOFF_MS, answer.afterMs ?: backoffMs)
        nextSendAtMs = elapsedMs() + waitMs
        // a time that is named may be a second, which is not left to the tick; the whole of a send,
        // as it lists the queue anew, where the batch that comes back is the first again
        executor.schedule({ run(::send) }, waitMs, TimeUnit.MILLISECONDS)
    }

    private companion object {
        const val TICK_SECONDS = 30L

        /**
         * The most operations running at once: a guess, measured on no app. It bounds
         * `operations.running`, which each end writes again.
         */
        const val MAX_RUNNING_OPERATIONS = 100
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
    private val dropped = LinkedHashMap<DroppedKind, Long>()

    /** Whether there is room for [size] more, which is then taken; [always] takes it past all. */
    fun take(size: Int, what: DroppedKind, always: Boolean): Boolean =
        synchronized(lock) {
            val hasRoom = always || bytes + size <= MAX_WAITING_BYTES
            if (hasRoom) bytes += size else dropped[what] = (dropped[what] ?: 0) + 1
            hasRoom
        }

    fun giveBack(size: Int) = synchronized(lock) { bytes -= size }

    /** How many calls were dropped since the last call, by what they were. */
    fun takeDropped(): Map<DroppedKind, Long> =
        synchronized(lock) { dropped.toMap().also { dropped.clear() } }
}

/** The most bytes of the app's calls that wait for the disk: a guess, measured on no app. */
private const val MAX_WAITING_BYTES = 4L shl 20

/** What a call that waits holds beside its texts, so that empty ones are bounded too: a guess. */
private const val CALL_BYTES = 256

private fun bytesOf(attributes: List<Attribute>): Int = attributes.sumOf {
    bytesIn(it.key) + bytesIn(it.value)
}

private fun crashFile(dir: File, pid: Long) = File(dir, "crash-$pid")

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
