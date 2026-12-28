@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.util.Locale
import java.util.UUID
import kotlin.time.Instant
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.serializer
import vigil.sdk.api.AndroidExit
import vigil.sdk.api.AppExit
import vigil.sdk.api.AppLaunch
import vigil.sdk.api.AppRecord
import vigil.sdk.api.Dropped
import vigil.sdk.api.DroppedKind
import vigil.sdk.api.JVMFrame
import vigil.sdk.api.KeptLines
import vigil.sdk.api.LineBefore
import vigil.sdk.api.LogSite
import vigil.sdk.api.OneRPCJson
import vigil.sdk.api.OneRPCMisfit
import vigil.sdk.api.OneRPCTimeSerializer
import vigil.sdk.api.OneRPCUnreadableJson
import vigil.sdk.api.SendBatch
import vigil.sdk.api.oneRPCRead

/**
 * The most bytes a batch holds, sent and inflated: vigil's ingest refuses a longer body, and the
 * SDK's own bounds keep each batch under it.
 */
internal const val BATCH_LIMIT_BYTES = 5L shl 20

/**
 * The most bytes of batches a device keeps: a guess, measured on no app. Several of a batch's
 * limit, so that what a launch reports together (two exit records with their traces) fits and is
 * sent.
 */
internal const val QUEUE_LIMIT_BYTES = 4 * BATCH_LIMIT_BYTES

/** The first line of a batch's file, its records being the others, each one JSON. */
@Serializable
internal data class BatchHead(
    val batchID: String,
    val launch: AppLaunch,
    val launchStart: Boolean,
    /** When the first of its records was, by the device's clock. */
    @Serializable(with = TimeMsSerializer::class) val beganAtMs: Long,
)

/**
 * A time on the disk, in milliseconds since the epoch: one outside the years that the API takes
 * does not read. So two that were read, or one and the device's clock, are taken from each other
 * with no overflow, by which a time near the ends of a Long would pass for a new one.
 */
internal object TimeMsSerializer : KSerializer<Long> {
    override val descriptor = OneRPCTimeSerializer.descriptor

    override fun serialize(encoder: Encoder, value: Long) =
        OneRPCTimeSerializer.serialize(encoder, Instant.fromEpochMilliseconds(value))

    override fun deserialize(decoder: Decoder): Long =
        OneRPCTimeSerializer.deserialize(decoder).toEpochMilliseconds()
}

/** A batch as its file holds it, which says nothing of when it is sent. */
internal class SealedBatch(val head: BatchHead, val records: List<AppRecord>) {
    /** What is sent of it at [sentAtMs]. */
    fun sentAt(sentAtMs: Long): SendBatch.Input =
        SendBatch.Input(
            batchID = head.batchID,
            sentAt = Instant.fromEpochMilliseconds(sentAtMs),
            launch = head.launch,
            launchStart = head.launchStart,
            records = records,
        )
}

/**
 * Two counts of what was thrown away, neither under 0, as one, at the most what a Long holds: they
 * are read from the disk, where one may be as large as that, and a sum that wrapped around would be
 * under 0.
 */
internal fun together(one: Long, other: Long): Long =
    if (one > Long.MAX_VALUE - other) Long.MAX_VALUE else one + other

/**
 * The records on the disk until vigil has them, so a crash or an OS kill loses none.
 *
 * What has ended (an operation, a logged error, a count of what was thrown away) is appended to
 * `current.records`, whose first line is its batch's head ([BatchHead]): [seal] renames the file
 * into the queue, so that a kill leaves a record in one of the two and never in both, and every try
 * to send it is of one `batchID`. An operation begun is kept in `operations.running` until it ends:
 * one that a killed process left there is recorded by the next launch as `failed`, `not_ended`. An
 * exit record and the lines for support are a batch of their own at once.
 *
 * The launch is kept in `current.launch` and its process's id in `current.pid`, by which the next
 * launch sends what this one left, and Android's record of its end, as this launch's.
 *
 * [trim], the recorder's at every tick, holds the sealed batches to [limit] bytes together: what is
 * sealed between two ticks may pass that until the second. A test gives `list`, which answers the
 * files of a folder in no order, to count the listings.
 *
 * Not thread-safe: [Recorder] calls it from its writing thread alone.
 */
internal class BatchQueue(
    private val dir: File,
    private val limit: Long,
    private val list: (File) -> List<File> = ::filesIn,
) {
    private val current = File(dir, "current.records")
    private val currentLaunch = File(dir, "current.launch")
    private val currentPid = File(dir, "current.pid")
    private val running = File(dir, "operations.running")
    private val exitsQueued = File(dir, "exits_queued")

    private var launch: AppLaunch? = null

    /** The process before this launch's, its launch, and the last lines that it logged. */
    private var previousPid: Long? = null
    private var previousLaunch: AppLaunch? = null
    private var previousLines: List<LineBefore> = emptyList()

    /** The records of `current.records` and its bytes, which [sealIfFull] goes by. */
    private var pendingRecords = 0
    private var pendingBytes = 0L

    /** When what is pending began, or null where it does not read. */
    private var pendingBeganAtMs: Long? = null

    /** How many of them count what was thrown away ([holdsCountsAlone]). */
    private var pendingCounts = 0

    /**
     * How often the site of each logged error in `current.records` came until now, by its frames:
     * [seal] writes them, as each stands there with the count 1.
     */
    private val times = HashMap<List<JVMFrame>, Long>()

    /**
     * The number of the next batch, which is its file's name: past every one in the folder at
     * [open], and one more at each.
     */
    private var nextNumber = 0L

    /** The batches of the last listing that [takeOldest] has not returned yet, oldest first. */
    private var listed = ArrayDeque<File>()

    /**
     * Opens the queue for this launch of the process [pid], whose batches say [launch], and seals
     * its first batch, the launch's start, at [nowMs]. What the launch before left is sealed first,
     * under that launch, the operations that it never ended among it with [previousLines], the last
     * that it logged; but counts that it left alone become this launch's and wait as its own do
     * ([holdsCountsAlone]), as sealed they would push out a batch at each launch of a full queue.
     * What of it does not read or is too old for vigil is sealed by itself, and counted as it is
     * read to be sent. Returns how many records are lost: those that could not be read, and the
     * operations never ended that are too old for vigil.
     */
    fun open(
        launch: AppLaunch,
        nowMs: Long,
        pid: Long,
        previousLines: List<LineBefore> = emptyList(),
    ): Int {
        makeFolder(dir)
        deleteCutWrites(nowMs)
        nextNumber = 1 + (list(dir).mapNotNull(::numberOf).maxOrNull() ?: 0)
        this.launch = launch
        this.previousLines = previousLines
        previousLaunch =
            if (currentLaunch.exists()) {
                readOrNull(
                    currentLaunch.readText(),
                    serializer<AppLaunch>(),
                    "${currentLaunch.name}, the launch before",
                )
            } else {
                null
            }
        previousPid = if (currentPid.exists()) currentPid.readText().toLongOrNull() else null
        val cutRecords = if (cutAtLastNewline(current)) 1 else 0
        // a kill as the file was begun leaves its head at the most
        val linesLeft = if (current.exists()) current.useLines { it.count() } else 0
        if (linesLeft < 2) deleteOrThrow(current)
        pendingRecords = maxOf(0, linesLeft - 1)
        pendingBytes = current.length()
        val left = if (pendingBytes == 0L) null else readWhole(current, isSaid = false)
        pendingBeganAtMs = left?.head?.beganAtMs
        pendingCounts = countsIn(left).size
        val unrecorded = recordNotEnded(nowMs)
        if (!holdsCountsAlone() || !writeCounts(emptyList(), nowMs, under = launch)) seal()
        // before the launch is kept as current: a kill between the two leaves its start counted
        writeBatch(headOf(launch, nowMs, launchStart = true), emptyList())
        writeAtomically(
            currentLaunch,
            OneRPCJson.encodeToString(serializer<AppLaunch>(), launch).toByteArray(),
        )
        writeAtomically(currentPid, pid.toString().toByteArray())
        return cutRecords + unrecorded
    }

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
     * Records each operation the launch before began and never ended as `failed`, [NOT_ENDED], its
     * duration running to the last line that launch logged if that came after its start, else 0.
     * Each leaves `operations.running` as its record is written, and one whose record is there
     * already, as a kill came between the two, is recorded no second time: it leaves the file
     * before anything is sealed, as a record is looked for in `current.records` alone, in each line
     * that reads. What is pending is sealed before a record that it has no room for or that it
     * would take with it ([append]). Returns how many are recorded as nothing: those that could not
     * be read, and those begun more than [OLDEST_TAKEN_MS] before [nowMs], which vigil does not
     * take and whose batch would be deleted for them with the others in it.
     */
    private fun recordNotEnded(nowMs: Long): Int {
        if (!running.exists()) return 0
        val texts = running.readText().split("\n").filter { it.isNotEmpty() }
        val left = texts.mapNotNull {
            readOrNull(it, serializer<Begun>(), "a line of ${running.name}")
        }
        val recorded =
            if (current.exists()) {
                current.useLines { lines ->
                    lines
                        .drop(1)
                        .mapNotNull {
                            // said where the batch is read to be sent
                            readOrNull(it, serializer<AppRecord>(), "a record", isSaid = false)
                        }
                        .filterIsInstance<AppRecord.operation>()
                        .map { it.value.spanID }
                        .toSet()
                }
            } else {
                emptySet()
            }
        val unrecorded = left.filter { it.spanID !in recorded }
        val notEnded = ArrayDeque(unrecorded.filter { !isTooOld(atMs = it.startMs, nowMs = nowMs) })
        val tooOld = unrecorded.size - notEnded.size
        val lastAt = previousLines.lastOrNull()?.at?.toEpochMilliseconds()
        ended(notEnded)
        while (notEnded.isNotEmpty()) {
            sealIfFull()
            val begun = notEnded.removeFirst()
            val durationMs = lastAt?.let { it - begun.startMs } ?: 0
            append(
                AppRecord.operation(begun.failed(NOT_ENDED, durationMs, previousLines)),
                atMs = begun.startMs,
                nowMs = nowMs,
                under = launchBefore(),
            )
            ended(notEnded)
        }
        return texts.size - left.size + tooOld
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
        running.appendBytes(lineOf(begun).toByteArray())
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
                stillRunning.joinToString("", transform = ::lineOf).toByteArray(),
            )
        }
    }

    /**
     * Appends [record], which was at [atMs], to what is sealed next. What is pending is sealed by
     * itself before it where it does not read or began more than [OLDEST_TAKEN_MS] before [nowMs]:
     * such a batch is deleted unsent, and the record would be with it. What the launch that runs
     * records is under it; what is recorded [under] the one before is so at [open] alone, which
     * seals it. Counts that waited alone are of the time of the first record that joins them: vigil
     * takes a batch by when it began, and one that they began days ago would take the record along.
     * A count that joins them is added to the one of its kind, so that they are never as many as
     * [sealIfFull] seals.
     */
    fun append(record: AppRecord, atMs: Long, nowMs: Long, under: AppLaunch = opened()) {
        val count = (record as? AppRecord.dropped)?.value
        if (holdsCountsAlone()) {
            val isWritten = writeCounts(listOfNotNull(count), atMs, under)
            if (count != null && isWritten) return
            if (!isWritten) seal()
        } else {
            val began = pendingBeganAtMs
            // where nothing is pending, there is nothing to seal
            if (began == null || isTooOld(atMs = began, nowMs = nowMs)) seal()
        }
        val head = if (pendingBytes == 0L) lineOf(headOf(under, atMs)) else ""
        if (pendingBytes == 0L) pendingBeganAtMs = atMs
        val bytes = (head + lineOf(record)).toByteArray()
        current.appendBytes(bytes)
        pendingRecords++
        if (count != null) pendingCounts++
        pendingBytes += bytes.size
        siteOf(record)?.let { times[it] = 1 }
    }

    /** Whether nothing is pending but counts of what was thrown away. */
    fun holdsCountsAlone(): Boolean = pendingCounts > 0 && pendingCounts == pendingRecords

    /** Whether what is pending has room beside the batches: sealed without, it pushes one out. */
    fun hasRoomForPending(): Boolean = batches().sumOf { it.length() } + pendingBytes <= limit

    /**
     * Writes what is pending, which is counts alone, anew: one for each kind, with [more] added, as
     * of [atMs] and [under] that launch. The file is replaced whole by one rename, so a kill leaves
     * each count in it once, the ones before or the ones after. Returns whether it did, and not
     * where the file does not read, which is said.
     */
    private fun writeCounts(more: List<Dropped>, atMs: Long, under: AppLaunch): Boolean {
        val waited = readWhole(current) ?: return false
        val at = Instant.fromEpochMilliseconds(atMs)
        val counts =
            (countsIn(waited) + more)
                .groupBy { it.what }
                .map { (what, of) ->
                    AppRecord.dropped(Dropped(at, what, of.map { it.count }.reduce(::together)))
                }
        val head = waited.head.copy(launch = under, beganAtMs = atMs)
        writeAtomically(current, textOf(head, counts))
        pendingRecords = counts.size
        pendingCounts = counts.size
        pendingBeganAtMs = atMs
        pendingBytes = current.length()
        return true
    }

    private fun countsIn(batch: SealedBatch?): List<Dropped> =
        batch?.records.orEmpty().filterIsInstance<AppRecord.dropped>().map { it.value }

    /**
     * Counts one more time that the site of [frames] came, where its error is not sealed yet, and
     * returns whether it was so.
     */
    fun countAgain(frames: List<JVMFrame>): Boolean {
        val before = times[frames] ?: return false
        times[frames] = before + 1
        return true
    }

    /** Seals what is pending before a batch of it nears its limit. */
    fun sealIfFull() {
        if (pendingRecords >= MAX_RECORDS_PER_BATCH || pendingBytes >= SEAL_BYTES) seal()
    }

    /**
     * Makes what is pending a batch, as [seal] does, and counts alone as of [nowMs]: ones that
     * waited for days, as the process stood still, would be deleted as too old, or left out by
     * vigil where they came a moment before that. Ones that do not read are sealed as they are, and
     * counted as the batch is read to be sent.
     */
    fun sealAsOf(nowMs: Long) {
        if (holdsCountsAlone()) writeCounts(emptyList(), nowMs, under = opened())
        seal()
    }

    /** Makes what is pending a batch, each logged error with the times its site came. */
    fun seal() {
        if (pendingBytes == 0L) return
        if (times.values.any { it > 1 }) {
            readWhole(current)?.let {
                writeAtomically(current, textOf(it.head, it.records.map(::counted)))
            }
        }
        renameOrThrow(current, nextFile())
        times.clear()
        pendingRecords = 0
        pendingCounts = 0
        pendingBeganAtMs = null
        pendingBytes = 0
    }

    private fun counted(record: AppRecord): AppRecord {
        val count = siteOf(record)?.let { times[it] } ?: return record
        return AppRecord.loggedError((record as AppRecord.loggedError).value.copy(count = count))
    }

    private fun siteOf(record: AppRecord): List<JVMFrame>? =
        ((record as? AppRecord.loggedError)?.value?.site as? LogSite.jvm)?.value?.frames

    /**
     * Seals [lines], what the device kept of the app's, alone in a batch, which takes the place of
     * an earlier one that waits unsent: vigil takes one from an install in some minutes, and the
     * newest says the most. [beingSent], the file of a send under way, stays.
     */
    fun sealLines(lines: KeptLines, beingSent: File?) {
        val earlier = batches().filter { it.name.endsWith(LINES) && it != beingSent }
        val atMs = lines.at.toEpochMilliseconds()
        writeBatch(headOf(opened(), atMs), listOf(AppRecord.lines(lines)), LINES)
        earlier.forEach(::deleteOrThrow)
        listed.removeAll(earlier)
    }

    /**
     * Deletes [file], whose send failed, where it holds lines for support and newer ones wait:
     * these say the most, and vigil would take the ones that come first.
     */
    fun giveWayToNewerLines(file: File) {
        if (!file.name.endsWith(LINES)) return
        if (batches().any { it.name.endsWith(LINES) && it.name > file.name }) deleteOrThrow(file)
    }

    private fun headOf(launch: AppLaunch, atMs: Long, launchStart: Boolean = false) =
        BatchHead(UUID.randomUUID().toString(), launch, launchStart, atMs)

    private fun writeBatch(head: BatchHead, records: List<AppRecord>, end: String = BATCH) =
        writeAtomically(nextFile(end), textOf(head, records))

    private fun nextFile(end: String = BATCH) =
        File(dir, "%0${NUMBER_DIGITS}d%s".format(Locale.ROOT, nextNumber++, end))

    private fun textOf(head: BatchHead, records: List<AppRecord>): ByteArray =
        (lineOf(head) + records.joinToString("", transform = ::lineOf)).toByteArray()

    /** A line of a file: JSON holds no newline of its own, as one in a text is escaped. */
    private inline fun <reified T> lineOf(value: T): String =
        OneRPCJson.encodeToString(serializer<T>(), value) + "\n"

    /**
     * Queues the exit records not queued before, oldest first. Android returns its whole bounded
     * history at every launch, so `exits_queued` keeps the records of that history, by pid and
     * time: a high-water time would hide every record after one a wrong clock stamped in the
     * future. Each record is a batch of its own, as an ANR's trace is every thread's stack.
     * [complete] gives a record what else the SDK kept of its process, once its trace was read; it
     * is written and let go before the next one's trace is read, as together they would fill a
     * heap. The record of the process before this one goes under its launch, with the last lines
     * that it logged; any other, whose launch and lines are not known, under this one with none.
     *
     * The records are written after the batches: a process that dies between the two queues them
     * again at its next launch, and vigil stores a record once. So may a file with no line that
     * reads (an empty one, as was met for `install_id`): the whole history is queued again.
     */
    fun appendExits(
        records: List<ExitRecord>,
        complete: (AndroidExit) -> AndroidExit = { it },
    ) {
        val queued = queuedExits()
        val fresh = records.filter { ExitKey.of(it.exit) !in queued }.sortedBy { atMsOf(it.exit) }
        for (record in fresh) {
            val exit = complete(record.exit.copy(traceBase64 = record.trace()))
            val isOfTheLaunchBefore = exit.pid == previousPid
            writeBatch(
                headOf(if (isOfTheLaunchBefore) launchBefore() else opened(), atMsOf(exit)),
                listOf(
                    AppRecord.androidExit(
                        AppExit(exit, if (isOfTheLaunchBefore) previousLines else emptyList()),
                    ),
                ),
            )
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
    }

    private fun opened(): AppLaunch =
        checkNotNull(launch) { "BatchQueue was asked for a batch before open" }

    /** The launch before, or this one where the file that names it does not read. */
    private fun launchBefore(): AppLaunch = previousLaunch ?: opened()

    /**
     * The records of Android's history already queued. A line that names none is passed over, and
     * its record is queued again. A file that the disk does not give fails as any other read does,
     * which stops the recorder.
     */
    fun queuedExits(): Set<ExitKey> {
        if (!exitsQueued.exists()) return emptySet()
        return exitsQueued
            .readText()
            .lines()
            .mapNotNull { line ->
                val (pid, at) = line.split(" ").takeIf { it.size == 2 } ?: return@mapNotNull null
                ExitKey(
                    pid.toLongOrNull() ?: return@mapNotNull null,
                    at.toLongOrNull() ?: return@mapNotNull null,
                )
            }
            .toSet()
    }

    /** Oldest first, by the number that is a name. */
    fun batches(): List<File> = list(dir).filter { it.name.endsWith(BATCH) }.sortedBy { it.name }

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

    /**
     * The batch [file] holds, or null, said on System.err, for one that is not to be sent: a file
     * that does not read, and a batch that began more than [OLDEST_TAKEN_MS] before [nowMs].
     */
    fun read(file: File, nowMs: Long): SealedBatch? {
        val began = file.useLines { it.firstOrNull() }.let { headIn(it, file)?.beganAtMs }
        if (began != null && isTooOld(atMs = began, nowMs = nowMs)) {
            System.err.println(
                "vigil deletes the batch ${file.name} unsent: it is of more than 7 days ago",
            )
            return null
        }
        return if (began == null) null else readWhole(file)
    }

    /** Whether vigil takes nothing of [atMs] any more at [nowMs]. */
    private fun isTooOld(atMs: Long, nowMs: Long) = nowMs - atMs > OLDEST_TAKEN_MS

    private fun headIn(line: String?, file: File, isSaid: Boolean = true): BatchHead? =
        readOrNull(line.orEmpty(), serializer<BatchHead>(), "the head of ${file.name}", isSaid)

    /**
     * What [file] holds, or null where any line of it does not read, a count under 0 among them,
     * which [isSaid] on System.err.
     */
    private fun readWhole(file: File, isSaid: Boolean = true): SealedBatch? {
        val lines = file.readText().removeSuffix("\n").split("\n")
        val head = headIn(lines.first(), file, isSaid) ?: return null
        val nameOfARecord = "a record of ${file.name}"
        val records =
            lines.drop(1).map {
                readOrNull(it, serializer<AppRecord>(), nameOfARecord, isSaid) ?: return null
            }
        val batch = SealedBatch(head, records)
        if (countsIn(batch).any { it.count < 0 }) {
            if (isSaid) {
                System.err.println(
                    "vigil could not read $nameOfARecord: dropped.count: " +
                        "expected a number of 0 or more, found one under 0",
                )
            }
            return null
        }
        return batch
    }

    /**
     * Throws the oldest batches away until the rest fit the queue's limit, and returns what went.
     * [beingSent], the file of a send under way, stays, and its bytes count: vigil may have the
     * batch already, and its answer alone deletes it. What stays is what [takeOldest] returns next.
     */
    fun trim(beingSent: File?): List<Dropped> {
        val files = batches()
        listed = ArrayDeque(files.filter { it != beingSent })
        var total = files.sumOf { it.length() }
        val gone = mutableListOf<Dropped>()
        while (total > limit) {
            val oldest = listed.removeFirstOrNull() ?: break
            total -= oldest.length()
            gone += throwAway(oldest)
        }
        return gone
    }

    /**
     * Deletes the batch [file] unsent, and returns what went with it: itself, and what the counts
     * in it say went before, which vigil would else never be told. One that held counts alone is no
     * batch lost, as they go on. What of it does not read is not said here: [read] said it of one
     * that was to be sent.
     */
    fun throwAway(file: File): List<Dropped> {
        val batch = readWhole(file, isSaid = false)
        val counts = countsIn(batch)
        val at = Instant.fromEpochMilliseconds(file.lastModified())
        deleteOrThrow(file)
        if (counts.isNotEmpty() && counts.size == batch?.records?.size) return counts
        return counts + Dropped(at, DroppedKind.batches, 1)
    }

    /** The number that the name of [file] is, or null for one of no batch. */
    private fun numberOf(file: File): Long? {
        if (!file.name.endsWith(BATCH)) return null
        return file.name.substringBefore(".").takeIf { it.length == NUMBER_DIGITS }?.toLongOrNull()
    }

    companion object {
        /**
         * The most records of a batch, what vigil keeps of errors in one: the rest it would leave
         * out.
         */
        const val MAX_RECORDS_PER_BATCH = 100

        /**
         * What is pending is sealed once it passes this, so that a batch with its last record, an
         * error or an operation with a whole ring before it, stays under [BATCH_LIMIT_BYTES].
         */
        const val SEAL_BYTES = 1L shl 20

        /** vigil's `oldestRecordTaken`, 7 days: it takes nothing older. */
        const val OLDEST_TAKEN_MS = 7 * 24 * 60 * 60 * 1000L

        /** The word of an operation a killed launch never ended. */
        const val NOT_ENDED = "not_ended"

        /** The digits of a batch's number. */
        private const val NUMBER_DIGITS = 13
        private const val CUT_WRITE_AGE_MS = 60_000L

        /** What a batch's name ends with, and that of one that holds the lines for support. */
        private const val BATCH = ".batch"
        private const val LINES = ".lines.batch"
    }
}

/**
 * [text], which is [nameOfTheWhole] as this SDK or another version of it wrote it, or null after
 * saying on System.err, where it [isSaid], why it does not read: it was cut, or lacks a field.
 */
internal fun <T> readOrNull(
    text: String,
    serializer: KSerializer<T>,
    nameOfTheWhole: String,
    isSaid: Boolean = true,
): T? =
    try {
        oneRPCRead(text, serializer, nameOfTheWhole)
    } catch (e: OneRPCUnreadableJson) {
        if (isSaid) System.err.println("vigil could not read $nameOfTheWhole: ${e.why.inWords()}")
        null
    }

/**
 * Where it is known, the field, and then what is wrong there; the whole is for its caller to name.
 */
internal fun OneRPCMisfit.inWords() = listOfNotNull(place, problem).joinToString(": ")

/** An exit record of Android's history: a pid Android gives out again dies at another time. */
internal data class ExitKey(val pid: Long, val atMs: Long) {
    companion object {
        fun of(exit: AndroidExit) = ExitKey(exit.pid, atMsOf(exit))
    }
}

/** The record's time, in milliseconds since the epoch. */
internal fun atMsOf(exit: AndroidExit): Long = exit.at.toEpochMilliseconds()
