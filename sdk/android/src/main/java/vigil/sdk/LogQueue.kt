@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.io.FileOutputStream
import java.util.Locale
import java.util.UUID
import kotlinx.serialization.KSerializer
import kotlinx.serialization.serializer
import vigil.sdk.api.AndroidExit
import vigil.sdk.api.BatchRecord
import vigil.sdk.api.Launch
import vigil.sdk.api.LogLine
import vigil.sdk.api.OneRPCJson
import vigil.sdk.api.OneRPCMisfit
import vigil.sdk.api.OneRPCUnreadableJson
import vigil.sdk.api.Operation as OperationRecord
import vigil.sdk.api.SendRecords
import vigil.sdk.api.oneRPCRead

/**
 * The most bytes a batch holds, sent and inflated: vigil's ingest refuses a longer body, and the
 * SDK keeps none.
 */
internal const val BATCH_LIMIT_BYTES = 5L shl 20

/**
 * The most bytes of batches a device keeps: a guess, measured on no app. Several of a batch's
 * limit, so that what a launch reports together (two exit records with their traces) fits and is
 * sent.
 */
internal const val QUEUE_LIMIT_BYTES = 4 * BATCH_LIMIT_BYTES

/**
 * The SDK's lines on disk until vigil has them, so a crash or an OS kill loses none: the running
 * launch's lines are appended to `current.lines`, one JSON line each (each write reaches the OS
 * before [append] returns, which outlives the process), and [seal] turns them into a `.batch` file,
 * the API's [SendRecords.Input] as [OneRPCJson] writes it, which never changes again. A batch's
 * `batchID` is fixed when it is sealed, so every retry of it is the same batch to vigil. The id of
 * the batch the lines are sealed in is kept before the first of them, in `current.batch`, and a new
 * one is written there once they are sealed and the current files emptied: what a killed launch
 * left had been sealed where a batch of that id is in the folder.
 *
 * Only a sampled launch's lines are sealed as a batch of their own. Every launch's lines also go,
 * as they leave `current.lines`, to `ring.lines`, the last [CONTEXT_LINES] the device kept, this
 * launch's and the one's before: a launch outside the sample sends them with each of its problems
 * alone, as the problem's context, which counts nothing.
 *
 * A sampled launch's operations, once ended, are appended to `current.operations` and sealed with
 * its lines. An operation begun is kept in `operations.running` until it ends: one a killed process
 * left there is recorded by the next launch as `failed("not ended")`.
 *
 * The launch is kept in `current.launch` and its process's id in `current.pid`, so lines a killed
 * process left are sealed by the next under the launch that wrote them, and the exit record of that
 * process is sent with them as its context.
 *
 * It seals and refuses a batch by a batch's limit ([Limits.batch]), and [trim], the recorder's at
 * every tick, holds it to the queue's ([Limits.queue]): what is sealed between two ticks may pass
 * that until the second. A test gives `list`, which answers the files of a folder in no order, to
 * count the listings.
 *
 * Not thread-safe: [Recorder] calls it from its writing thread alone.
 */
internal class LogQueue(
    private val dir: File,
    private val limits: Limits,
    private val list: (File) -> List<File> = ::filesIn,
) {
    /**
     * [batch] is the most bytes one batch takes: one past it is never written. [queue] is the most
     * that the sealed batches take together, past which [trim] deletes.
     */
    data class Limits(val batch: Long, val queue: Long) {
        companion object {
            /** What an app's queue is held to. */
            val APP = Limits(batch = BATCH_LIMIT_BYTES, queue = QUEUE_LIMIT_BYTES)
        }
    }

    private val current = File(dir, "current.lines")
    private val currentLaunch = File(dir, "current.launch")
    private val exitsQueued = File(dir, "exits_queued")
    private val ring = File(dir, "ring.lines")
    private val currentPid = File(dir, "current.pid")
    private val currentBatch = File(dir, CURRENT_BATCH)
    private val currentOperations = File(dir, "current.operations")
    private val running = File(dir, "operations.running")

    /**
     * The process before this launch's, its launch, and the lines the device kept before it died.
     */
    private var previousPid: Long? = null
    private var previousLaunch: Launch? = null
    private var previousContext: List<LogLine> = emptyList()
    private var out: FileOutputStream? = null
    private var launch: Launch? = null

    /** The id that the next [seal]'s batch has, as `current.batch` keeps it. */
    private var nextBatchID = UUID.randomUUID().toString()

    /** The lines and operations [seal] would take. */
    var pendingRecords = 0
        private set

    /**
     * The bytes of `current.lines` and `current.operations`: [Recorder] seals them before a batch
     * nears the limit.
     */
    var pendingBytes = 0L
        private set

    /**
     * The number of the next batch, which its name begins with: past every one in the folder at
     * [open], and one more at each.
     */
    private var nextNumber = 0L

    /** The batches of the last listing that [takeOldest] has not returned yet, oldest first. */
    private var listed = ArrayDeque<File>()

    /** The batches past a batch's limit, never sealed, since [takeTooLarge] last answered. */
    private var tooLarge = 0

    /**
     * How many batches were too large to seal since the last call, which counts from zero again.
     */
    fun takeTooLarge(): Int = tooLarge.also { tooLarge = 0 }

    /**
     * Opens the queue for this launch of the process [pid], whose batches say [launch], and, where
     * it is sampled, seals its first batch, the launch's start, at [nowMs]: a launch outside the
     * sample counts no session. The lines a previous launch left in `current.lines` are sealed
     * under that launch's, and the result is that seal's, with the operations running then that
     * could not be read counted among its unreadable lines.
     */
    fun open(launch: Launch, nowMs: Long, pid: Long): SealResult {
        makeFolder(dir)
        deleteCutWrites(nowMs)
        nextNumber = 1 + (list(dir).mapNotNull(::numberOf).maxOrNull() ?: 0)
        // a killed launch's held problems go as they were written, with the count they had then
        for (held in list(dir).filter { it.name.endsWith(HELD) }) {
            release(held, count = 1)
        }
        val left =
            if (currentLaunch.exists()) {
                this.launch =
                    readOrNull(
                        currentLaunch.readText(),
                        serializer<Launch>(),
                        "${currentLaunch.name}, the launch before",
                    )
                val keptID = keptBatchID()
                if (keptID != null) nextBatchID = keptID
                seal(isSealed = keptID != null && holdsBatch(keptID))
            } else {
                openCurrent()
                SealResult(sealed = false, unreadableLines = 0)
            }
        previousLaunch = this.launch
        previousPid = if (currentPid.exists()) currentPid.readText().toLongOrNull() else null
        previousContext = readLines(ring, serializer<LogLine>()).values
        this.launch = launch
        // before this launch is kept as current: a kill between the batch and the running file's
        // deletion records them again under the same launch before, and vigil keeps the first of
        // one span it is sent
        val unreadableOperations = recordNotEnded()
        writeAtomically(
            currentLaunch,
            OneRPCJson.encodeToString(serializer<Launch>(), launch).toByteArray(),
        )
        writeAtomically(currentPid, pid.toString().toByteArray())
        if (launch.sampled) writeBatch(launchStart = true)
        return left.copy(unreadableLines = left.unreadableLines + unreadableOperations)
    }

    /**
     * The id in `current.batch`, or null where there is none, as an older SDK left the folder, and
     * where the file holds no UUID, which is said on System.err: vigil refuses a batch of such an
     * id.
     */
    private fun keptBatchID(): String? {
        if (!currentBatch.exists()) return null
        val kept = currentBatch.readText()
        if (Vigil.isLowercaseUUID(kept)) return kept
        System.err.println(
            "vigil read no batch id in ${currentBatch.name}: what the launch before left is " +
                "sealed under a new one",
        )
        return null
    }

    /** Whether the folder has the batch of [id], which its name ends with. */
    private fun holdsBatch(id: String): Boolean = batches().any { it.name.endsWith("-$id$BATCH") }

    /**
     * A write a kill cut short leaves its `.tmp` beside the file it would have replaced, up to a
     * batch's size, and nothing reads it: one older than [CUT_WRITE_AGE_MS] is no write under way,
     * as a write (another process's crash stack too) takes milliseconds.
     */
    private fun deleteCutWrites(nowMs: Long) {
        for (file in list(dir).filter { it.name.endsWith(".tmp") }) {
            if (nowMs - file.lastModified() > CUT_WRITE_AGE_MS) deleteOrThrow(file)
        }
    }

    /**
     * Records each operation the launch before began and never ended as `failed("not ended")`,
     * under [underTheLaunchBefore], its duration running to the last line the device kept if that
     * came after its start, else 0: under a sampled launch as a batch each, else as problems, one a
     * name with how many, each with the lines before it. Returns how many could not be read, which
     * are recorded as nothing.
     */
    private fun recordNotEnded(): Int {
        val left = readLines(running, serializer<Begun>())
        val notEnded = left.values
        if (notEnded.isNotEmpty()) {
            val under = underTheLaunchBefore()
            val lastAt = previousContext.lastOrNull()?.at?.toEpochMilliseconds()
            val records = notEnded.map { begun ->
                val durationMs = lastAt?.let { it - begun.startMs }?.takeIf { it >= 0 } ?: 0
                begun.record(Vigil.Outcome.Failed(NOT_ENDED), durationMs, count = 1)
            }
            if (under.sampled) {
                // a batch each, as a problem's is: together they could pass a batch's limit, and
                // a trim counts them with the reports
                for (record in records) {
                    writeBatch(reports = listOf(BatchRecord.operation(record)), under = under)
                }
            } else {
                for (same in records.groupBy { it.name }.values) {
                    val first = same.first().copy(count = same.size.toLong())
                    writeProblem(BatchRecord.operation(first), previousContext, under)
                }
            }
        }
        // left behind, they would be sent as not ended at every launch after
        deleteOrThrow(running)
        return left.unreadable
    }

    /**
     * Forgets the operations running: the recorder stopped, and they will end unrecorded, which the
     * next launch would send as not ended.
     */
    fun forgetRunning() {
        deleteOrThrow(running)
    }

    /** Keeps [begun] in `operations.running` until [ended] writes the file again without it. */
    fun begin(begun: Begun) {
        running.appendBytes(encoded(begun))
    }

    /**
     * An operation ended: `operations.running` is written again with the ones [stillRunning] alone,
     * so it holds no more than the operations running at once, however long the process lives.
     */
    fun ended(stillRunning: Collection<Begun>) {
        if (stillRunning.isEmpty()) {
            deleteOrThrow(running)
        } else {
            writeAtomically(
                running,
                stillRunning.fold(ByteArray(0)) { all, begun -> all + encoded(begun) },
            )
        }
    }

    private fun encoded(begun: Begun): ByteArray =
        (OneRPCJson.encodeToString(serializer<Begun>(), begun) + "\n").toByteArray()

    /** A sampled launch's ended operation, sealed with its lines. */
    fun appendOperation(operation: OperationRecord) {
        val bytes =
            (OneRPCJson.encodeToString(serializer<OperationRecord>(), operation) + "\n")
                .toByteArray()
        currentOperations.appendBytes(bytes)
        pendingRecords++
        pendingBytes += bytes.size
    }

    /**
     * A newline follows [log] in `current.lines`: a line's JSON holds none (newlines are escaped).
     */
    fun append(log: LogLine) {
        val o = checkNotNull(out) { "LogQueue.append before open" }
        val bytes = (OneRPCJson.encodeToString(serializer<LogLine>(), log) + "\n").toByteArray()
        o.write(bytes)
        o.flush()
        pendingRecords++
        pendingBytes += bytes.size
    }

    /**
     * What [seal] did: [sealed], whether it wrote a batch; [unreadableLines], the lines it could
     * not read and left out: a partial last line (the process died while writing it), or lines no
     * launch can be read for.
     */
    data class SealResult(val sealed: Boolean, val unreadableLines: Int)

    /**
     * Takes the lines out of `current.lines`: a sampled launch's into a batch, with the operations
     * of `current.operations`, every launch's into the ring.
     */
    fun seal(): SealResult = seal(isSealed = false)

    /**
     * Seals as the other does, but where [isSealed] empties the current files alone: the launch
     * before was killed between its batch and that. Sealed again, the records would have another
     * batchID, and vigil would store both.
     */
    private fun seal(isSealed: Boolean): SealResult {
        out?.close()
        out = null
        val lines = readLines(current, serializer<LogLine>())
        val operationLines = readLines(currentOperations, serializer<OperationRecord>())
        val logs = lines.values
        val operations = operationLines.values
        val sealing = launch
        // the ring first: a kill past it repeats the lines in the ring alone, which count nothing,
        // where one between the batch and the ring would leave them out of it
        if (sealing != null && !isSealed) roll(logs)
        val sealed =
            sealing != null &&
                !isSealed &&
                sealing.sampled &&
                (logs.isNotEmpty() || operations.isNotEmpty()) &&
                writeBatch(
                    logs = logs,
                    operations = operations,
                    under = sealing,
                    id = nextBatchID,
                ) != null
        val unreadable =
            (if (sealing == null) logs.size + operations.size else 0) +
                lines.unreadable +
                operationLines.unreadable
        openCurrent()
        return SealResult(sealed = sealed, unreadableLines = unreadable)
    }

    /** Keeps the last [CONTEXT_LINES] of the ring and [lines], written whole. */
    private fun roll(lines: List<LogLine>) {
        if (lines.isEmpty()) return
        val kept = (readLines(ring, serializer<LogLine>()).values + lines).takeLast(CONTEXT_LINES)
        writeAtomically(
            ring,
            kept
                .joinToString("") { OneRPCJson.encodeToString(serializer<LogLine>(), it) + "\n" }
                .toByteArray(),
        )
    }

    /**
     * The lines a problem of this launch is sent with, outside the sample: the last [CONTEXT_LINES]
     * the device kept, the ring's and then this launch's not yet in it. A sampled launch sends
     * every line of itself, and a problem with none.
     */
    private fun context(): List<LogLine> {
        if (launch?.sampled != false) return emptyList()
        val kept = listOf(ring, current).flatMap { readLines(it, serializer<LogLine>()).values }
        return kept.takeLast(CONTEXT_LINES)
    }

    /**
     * What a file of JSON lines holds, and how many of its lines could not be read: a last line
     * without its newline is one that a kill cut, and is one of them.
     */
    private class Lines<T>(val values: List<T>, val unreadable: Int)

    /**
     * The lines of [file], each one JSON; none where it is absent. Whole lines that do not read are
     * said on System.err at each read of the file, with why the first does not.
     */
    private fun <T> readLines(file: File, serializer: KSerializer<T>): Lines<T> {
        if (!file.exists()) return Lines(emptyList(), 0)
        val written = file.readText().split("\n")
        val whole = written.dropLast(1)
        val values = mutableListOf<T>()
        var first: OneRPCMisfit? = null
        for (line in whole) {
            try {
                values += oneRPCRead(line, serializer, "a line of ${file.name}")
            } catch (e: OneRPCUnreadableJson) {
                first = first ?: e.why
            }
        }
        if (first != null) {
            System.err.println(
                "vigil could not read ${whole.size - values.size} of the ${whole.size} lines of " +
                    "${file.name}, the first: ${first.inWords()}",
            )
        }
        // what follows the last newline: "" after a whole line
        val cut = if (written.last().isEmpty()) 0 else 1
        return Lines(values, whole.size - values.size + cut)
    }

    /**
     * Writes a problem of the running launch ([report], a logged error or an operation) in a batch
     * of its own, as an exit record is, but held: a `.batch.held` file no send reads, which
     * [release] makes a batch with the times its site or name came meanwhile. Its context is the
     * lines before it, read now. Returns the file, or null for one past a batch's limit, never
     * written and counted for [takeTooLarge].
     */
    fun hold(report: BatchRecord): File? = writeProblem(report, context(), held = true)

    /**
     * Makes [held] a batch to send, its problem's `count` set to [count]: written beside, then the
     * held file deleted. A kill between the two leaves both, and the batch written, with its count,
     * is the one kept.
     */
    fun release(held: File, count: Long) {
        val sealed = File(held.path.removeSuffix(HELD))
        if (sealed.exists()) {
            deleteOrThrow(held)
            return
        }
        val batch = if (count == 1L) null else read(held)
        if (batch == null) {
            // as it was written; one that cannot be read is refused at its send, as any such file
            renameOrThrow(held, sealed)
            return
        }
        val counted =
            batch.copy(
                records =
                    batch.records.map {
                        when (it) {
                            is BatchRecord.loggedError ->
                                BatchRecord.loggedError(it.value.copy(count = count))
                            is BatchRecord.operation ->
                                BatchRecord.operation(it.value.copy(count = count))
                            else -> it
                        }
                    },
            )
        writeAtomically(
            sealed,
            OneRPCJson.encodeToString(serializer<SendRecords.Input>(), counted).toByteArray(),
        )
        deleteOrThrow(held)
    }

    /**
     * Writes [report] in a batch of its own, with [context] where the launch is outside the sample;
     * a context that would carry the batch past its limit is left out, as the problem is worth
     * more.
     */
    private fun writeProblem(
        report: BatchRecord,
        context: List<LogLine>,
        under: Launch? = launch,
        held: Boolean = false,
    ): File? {
        if (context.isNotEmpty()) {
            // the report's place in the batch is after its context's lines
            val lines = context.map { it.copy(contextOf = context.size.toLong()) }
            val written =
                writeBatch(
                    logs = lines,
                    reports = listOf(report),
                    under = under,
                    countTooLarge = false,
                    held = held,
                )
            if (written != null) return written
        }
        return writeBatch(reports = listOf(report), under = under, held = held)
    }

    /**
     * Writes a batch of [logs], a sampled launch's [operations], [reports] (records of a report's
     * kind, a problem operation among them) and the launch's start under this launch, named for its
     * number, which only grows, so [batches] is oldest first, whatever the device's clock was set
     * to meanwhile, the lines (its operations counted with them), reports and starts it holds,
     * which [trim] orders and counts by, and its id; a batch past its limit is never written, as
     * vigil would never take it, and is counted for [takeTooLarge] where [countTooLarge] says so. A
     * [held] batch is named so no send reads it until [release]. [id] is a new one but for a
     * [seal]'s. Returns the file written, or null.
     *
     * What vigil refuses of a launch's sampling is refused here first, as a 400 deletes the batch
     * and a problem with it: a sampled launch sends no line as context, and one outside the sample
     * sends no start and no line but a problem's context.
     */
    private fun writeBatch(
        logs: List<LogLine> = emptyList(),
        operations: List<OperationRecord> = emptyList(),
        reports: List<BatchRecord> = emptyList(),
        launchStart: Boolean = false,
        under: Launch? = launch,
        countTooLarge: Boolean = true,
        held: Boolean = false,
        id: String = UUID.randomUUID().toString(),
    ): File? {
        val sealing = checkNotNull(under) { "LogQueue sealed a batch before open" }
        check(sealing.sampled || !launchStart) { "a launch outside the sample sent its start" }
        check(logs.all { (it.contextOf != null) != sealing.sampled }) {
            if (sealing.sampled) {
                "a sampled launch sent a line as context"
            } else {
                "a launch outside the sample sent a line of itself"
            }
        }
        val batch =
            SendRecords.Input(
                batchID = id,
                launch = sealing,
                launchStart = launchStart,
                records =
                    logs.map { BatchRecord.line(it) } +
                        operations.map { BatchRecord.operation(it) } +
                        reports,
            )
        val body = OneRPCJson.encodeToString(serializer<SendRecords.Input>(), batch).toByteArray()
        // a held report's count, written 1, may grow to a Long's widest at its release, which
        // rewrites the batch: room is left for it here, so the release never carries it past the
        // limit
        val countRoom = if (held) Long.MAX_VALUE.toString().length - 1 else 0
        if (body.size + countRoom > limits.batch) {
            if (countTooLarge) tooLarge++
            return null
        }
        // an operation is counted with the lines: what a trim drops of it is said as lines
        val kinds =
            Dropped(
                lines = logs.size + operations.size,
                payloads = reports.size,
                starts = if (launchStart) 1 else 0,
            )
        val file =
            File(
                dir,
                "%0${NUMBER_DIGITS}d-%d-%d-%d-%s$BATCH"
                    .format(
                        Locale.ROOT,
                        nextNumber++,
                        kinds.lines,
                        kinds.payloads,
                        kinds.starts,
                        id,
                    ) + if (held) HELD else "",
            )
        writeAtomically(file, body)
        return file
    }

    /**
     * Queues the exit records not queued before, oldest first, and returns how many were sent.
     * Android returns its whole bounded history at every launch, so `exits_queued` keeps the
     * records of that history, by pid and time: a high-water time would hide every record after one
     * a wrong clock stamped in the future. Each record is a batch of its own: an ANR's trace is
     * every thread's stack, and [trim] drops whole batches. [complete] gives a record what else the
     * SDK kept of its process, once its trace was read; it is written and let go before the next
     * one's trace is read, as together they would fill a heap.
     *
     * The records are written after the batches: a process that dies between the two queues them
     * again at its next launch, and vigil stores a record once. A file that cannot be read (an
     * empty one, as was met for `install_id`) queues the whole history again for the same reason.
     */
    fun appendExits(
        records: List<ExitRecord>,
        complete: (AndroidExit) -> AndroidExit = { it },
    ): Int {
        val queued = queuedExits()
        val fresh = records.filter { ExitKey.of(it.exit) !in queued }.sortedBy { atMsOf(it.exit) }
        var sent = 0
        for (record in fresh) {
            val exit = complete(record.exit.copy(traceBase64 = record.trace()))
            val under =
                if (exit.pid == previousPid) {
                    underTheLaunchBefore()
                } else {
                    checkNotNull(launch) { "LogQueue queued an exit record before open" }
                }
            // outside the sample a record that is no problem is not sent, as no line of it is
            if (!under.sampled && !isProblem(exit)) continue
            // the lines before a death are the last its own launch kept, which the ring held at
            // open; a sampled launch sent them of itself
            val context =
                if (!under.sampled && exit.pid == previousPid) previousContext else emptyList()
            writeProblem(BatchRecord.androidExit(exit), context, under)
            sent++
        }
        if (fresh.isNotEmpty()) {
            writeAtomically(
                exitsQueued,
                records
                    .map { ExitKey.of(it.exit) }
                    .joinToString("\n") { "${it.pid} ${it.atMs}" }
                    .toByteArray(),
            )
        }
        return sent
    }

    /**
     * The launch a record of the process before (its exit record, an operation it never ended) is
     * sent under: that process's own, so a crash weighs as the launch it ended, which counted its
     * session or not, and goes with that launch's lines; but a sampled one only at the rate this
     * launch samples by, which vigil still holds, as a rate it replaced two days before is refused
     * with the record. Else, and with no launch before, under this launch.
     */
    private fun underTheLaunchBefore(): Launch {
        val running = checkNotNull(launch) { "LogQueue sent a record of the launch before open" }
        val before = previousLaunch ?: return running
        val held = !before.sampled || (running.sampled && before.rate == running.rate)
        return if (held) before else running
    }

    /** The records of Android's history already queued: none when the file cannot be read. */
    fun queuedExits(): Set<ExitKey> {
        if (!exitsQueued.exists()) return emptySet()
        return exitsQueued
            .readText()
            .lines()
            .mapNotNull { line ->
                val (pid, at) = line.split(" ").takeIf { it.size == 2 } ?: return@mapNotNull null
                ExitKey(pid.toLongOrNull() ?: return@mapNotNull null, at.toLongOrNull() ?: 0L)
            }
            .toSet()
    }

    /** Oldest first, by the number that a name begins with. */
    fun batches(): List<File> = list(dir).filter(::isBatch).sortedBy { it.name }

    /** Whether [file] is a batch: `current.batch` is none, but the id of the next. */
    private fun isBatch(file: File): Boolean =
        file.name.endsWith(BATCH) && file.name != CURRENT_BATCH

    /**
     * The oldest batch that the last listing has and this has not returned yet, for its caller to
     * send: null once the folder has none. A folder is listed by each [trim], so once a tick, and
     * here again as that listing is empty, where what was sealed since is found: listed for each
     * batch, a queue of thousands would be read and ordered thousands of times.
     */
    fun takeOldest(): File? {
        if (listed.isEmpty()) listed = ArrayDeque(batches())
        return listed.removeFirstOrNull()
    }

    /** The batch [batch] holds, or null for a file that holds none this SDK reads. */
    fun read(batch: File): SendRecords.Input? =
        readOrNull(batch.readText(), serializer<SendRecords.Input>(), "the batch ${batch.name}")

    /** What batches held that were deleted unsent, by kind. */
    data class Dropped(val lines: Int = 0, val payloads: Int = 0, val starts: Int = 0) {
        operator fun plus(other: Dropped) =
            Dropped(lines + other.lines, payloads + other.payloads, starts + other.starts)

        fun isEmpty() = this == Dropped()
    }

    /**
     * Deletes each batch past a batch's limit, which vigil never takes, and returns what went: an
     * older SDK's, as this one writes none, so it is asked for at the start alone.
     */
    fun dropTooLarge(): Dropped {
        var dropped = Dropped()
        for (batch in batches().filter { it.length() > limits.batch }) {
            dropped += heldBy(batch)
            deleteOrThrow(batch)
        }
        return dropped
    }

    /**
     * Deletes batches until the rest fit the queue's limit: the batches of lines oldest first, so a
     * phone that cannot reach vigil for weeks keeps its latest lines, and only then the others
     * oldest first, as a launch's start or a crash is worth more than a line. [beingSent], the file
     * of a send under way, stays, and its bytes count: vigil may have the batch already, and its
     * answer alone deletes it. What stays is what [takeOldest] returns next. Returns what went.
     */
    fun trim(beingSent: File?): Dropped {
        val files = batches()
        listed = ArrayDeque(files.filter { it != beingSent })
        var total = files.sumOf { it.length() }
        // as at nearly every tick: what each holds is read only where one has to go
        if (total <= limits.queue) return Dropped()
        var dropped = Dropped()
        val (lines, others) =
            listed.partition { heldBy(it).let { held -> held.payloads + held.starts == 0 } }
        val gone = mutableSetOf<File>()
        for (batch in lines + others) {
            if (total <= limits.queue) break
            total -= batch.length()
            dropped += heldBy(batch)
            deleteOrThrow(batch)
            gone += batch
        }
        listed.removeAll(gone)
        return dropped
    }

    /** What a batch's name says it holds; a name another SDK wrote says nothing this counts. */
    private fun heldBy(batch: File): Dropped {
        val parts = batch.name.removeSuffix(BATCH).split("-")
        if (parts.size != NAME_PARTS) return Dropped()
        return Dropped(
            lines = parts[1].toIntOrNull() ?: 0,
            payloads = parts[2].toIntOrNull() ?: 0,
            starts = parts[3].toIntOrNull() ?: 0,
        )
    }

    /**
     * The number that the name of [file], a batch or a held one, begins with, or null for a name
     * with none of [NUMBER_DIGITS].
     */
    private fun numberOf(file: File): Long? {
        if (!file.name.removeSuffix(HELD).endsWith(BATCH)) return null
        return file.name.substringBefore("-").takeIf { it.length == NUMBER_DIGITS }?.toLongOrNull()
    }

    private companion object {
        /** The number, the three kinds' counts and the UUID's five parts. */
        const val NAME_PARTS = 9

        /** The digits of a batch's number in its name. */
        const val NUMBER_DIGITS = 13
        const val CUT_WRITE_AGE_MS = 60_000L

        /** The lines a problem outside the sample is sent with: a guess, measured on no app. */
        const val CONTEXT_LINES = 50

        /** The reason of an operation a killed launch never ended. */
        const val NOT_ENDED = "not ended"

        /** What a batch's name ends with. */
        const val BATCH = ".batch"

        const val CURRENT_BATCH = "current.batch"

        /** What a held batch's name ends with beside [BATCH]: no send reads it. */
        const val HELD = ".held"
    }

    /**
     * Empties the current files and then keeps the next batch's id, in this order: a kill before
     * the id is written leaves the sealed batch's beside what is left of its records, and nothing
     * is appended until it is.
     */
    private fun openCurrent() {
        out?.close()
        deleteOrThrow(currentOperations)
        out = FileOutputStream(current)
        nextBatchID = UUID.randomUUID().toString()
        writeAtomically(currentBatch, nextBatchID.toByteArray())
        pendingRecords = 0
        pendingBytes = 0
    }
}

/**
 * [text], which is [nameOfTheWhole] as this SDK or an older one wrote it, or null after saying on
 * System.err why it does not read: it was cut, or lacks a field.
 */
internal fun <T> readOrNull(text: String, serializer: KSerializer<T>, nameOfTheWhole: String): T? =
    try {
        oneRPCRead(text, serializer, nameOfTheWhole)
    } catch (e: OneRPCUnreadableJson) {
        System.err.println("vigil could not read $nameOfTheWhole: ${e.why.inWords()}")
        null
    }

/**
 * Where it is known, the field, and then what is wrong there; the whole is for its caller to name.
 */
private fun OneRPCMisfit.inWords() = listOfNotNull(place, problem).joinToString(": ")

/** An exit record of Android's history: a pid Android gives out again dies at another time. */
internal data class ExitKey(val pid: Long, val atMs: Long) {
    companion object {
        fun of(exit: AndroidExit) = ExitKey(exit.pid, atMsOf(exit))
    }
}

/** The record's time, in milliseconds since the epoch. */
internal fun atMsOf(exit: AndroidExit): Long = exit.at.toEpochMilliseconds()
