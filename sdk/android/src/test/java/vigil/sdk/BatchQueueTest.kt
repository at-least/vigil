@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.io.IOException
import kotlin.time.Instant
import kotlinx.serialization.serializer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import vigil.sdk.api.AppRecord
import vigil.sdk.api.Dropped
import vigil.sdk.api.DroppedKind
import vigil.sdk.api.KeptLines
import vigil.sdk.api.OneRPCJson
import vigil.sdk.api.Outcome
import vigil.sdk.api.SendBatch

/** The records on the disk until vigil has them. */
class BatchQueueTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    private fun queue(limit: Long = Long.MAX_VALUE) = BatchQueue(dir, limit)

    private fun opened(version: String = "219", nowMs: Long = 10, pid: Long = 1) =
        queue().apply { open(launchOf(version), nowMs, pid) }

    private fun BatchQueue.readBack(batch: File) = checkNotNull(read(batch, nowMs = 10))

    private fun BatchQueue.append(message: String) =
        append(errorOf(message, atMs = 5), atMs = 5, nowMs = 5)

    /** What a batch holds of errors, by their messages. */
    private fun SealedBatch.messages() = records.map { (it as AppRecord.loggedError).value.message }

    private fun BatchQueue.sealed() = batches().map { readBack(it) }

    private fun begun(name: String, span: Char, startMs: Long = 5) =
        Begun(name, "1".repeat(32), "$span".repeat(16), startMs)

    /**
     * A process killed mid-write leaves a partial record: the next launch seals the whole ones
     * before it under the launch that wrote them, answers how many did not read, and starts its
     * own.
     */
    @Test
    fun aKilledLaunchsRecordsAreSealedUnderItsOwnReleaseByTheNext() {
        val first = opened("219")
        first.append("a")
        first.append("b")
        File(dir, "current.records").appendBytes("{\"kind".toByteArray())

        val second = queue()
        assertEquals(1, second.open(launchOf("220"), nowMs = 20, pid = 1))
        second.append("c")
        second.seal()
        val batches = second.sealed()
        assertEquals(
            listOf(
                Triple("219", true, emptyList()),
                Triple("219", false, listOf("a", "b")),
                Triple("220", true, emptyList()),
                Triple("220", false, listOf("c")),
            ),
            batches.map { Triple(it.head.launch.version, it.head.launchStart, it.messages()) },
        )
        val ids = batches.map { it.head.batchID }
        assertEquals("each batch has its own id: $ids", 4, ids.toSet().size)
    }

    /**
     * A record equal in every field to one just sealed is another record: what a killed launch left
     * has the id of its own batch in its first line, and is no part of the batch in the folder,
     * whatever the records say.
     */
    @Test
    fun aRecordEqualToOneJustSealedIsSealedByTheNextLaunch() {
        val killed = opened()
        killed.append("a")
        killed.seal()
        killed.append("a")
        val next = opened("220", nowMs = 20)
        val batches = next.sealed().filter { it.records.isNotEmpty() }
        assertEquals(listOf(listOf("a"), listOf("a")), batches.map { it.messages() })
        val ids = batches.map { it.head.batchID }
        assertEquals("each batch has its own id: $ids", 2, ids.toSet().size)
    }

    /**
     * A batch is the file its records were appended to, under the id written before the first of
     * them and renamed: a kill at any point leaves a record in one of the two, so the next launch
     * seals no record a second time, under another id, by which vigil would store both.
     */
    @Test
    fun recordsThatAKilledLaunchHadSealedAreSealedNoSecondTime() {
        val killed = opened()
        killed.append("a")
        val current = File(dir, "current.records")
        val text = current.readText()
        killed.seal()
        assertEquals("the file of what is not sealed is gone", false, current.exists())
        val sealed = killed.batches().last()
        assertEquals("the batch, with the id it had before", text, sealed.readText())
        val next = opened("220", nowMs = 20)
        assertEquals(listOf("a"), next.sealed().flatMap { it.messages() })
    }

    /**
     * What is pending is renamed and not read where each site came once, so a file that does not
     * read is said once, as it is to be sent.
     */
    @Test
    fun aBatchWhoseSitesCameOnceIsRenamedAndNotRead() {
        val q = opened()
        q.append("a")
        File(dir, "current.records").appendBytes("{\n".toByteArray())
        assertEquals("", saidOnSystemErr { q.seal() })
        val file = q.batches().last()
        val said = saidOnSystemErr {
            assertNull(q.read(file, nowMs = 10))
            q.throwAway(file)
        }
        assertEquals(
            "vigil could not read a record of ${file.name}: not JSON: it ends too early\n",
            said,
        )
    }

    /** A kill as the file of records was begun leaves no record, and no batch of none. */
    @Test
    fun aHeadWithNoRecordIsNoBatch() {
        val first = opened()
        first.append("a")
        val records = File(dir, "current.records")
        records.writeText(records.readLines().first() + "\n{\"kind")
        assertEquals(1, queue().open(launchOf("220"), nowMs = 20, pid = 1))
        assertEquals(listOf(true, true), queue().sealed().map { it.head.launchStart })
    }

    /** A batch is what its file holds, the same id at each try, but for the time it is sent. */
    @Test
    fun aBatchsFileSaysNothingOfWhenItIsSent() {
        val q = opened()
        q.append("a")
        q.seal()
        val file = q.batches().last()
        assertTrue(file.readText(), "sentAt" !in file.readText())
        val batch = q.readBack(file)
        val tries = listOf(1_000L, 2_000L).map { batch.sentAt(it) }
        assertEquals(listOf(1_000L, 2_000L), tries.map { it.sentAt.toEpochMilliseconds() })
        assertEquals(tries[0], tries[1].copy(sentAt = tries[0].sentAt))
    }

    /** Batches come back in the order they were sealed, however fast. */
    @Test
    fun batchesComeBackInTheOrderTheyWereSealed() {
        val q = opened()
        val sealed = (1..300).map { "error $it" }
        for (message in sealed) {
            q.append(message)
            q.seal()
        }
        assertEquals(sealed, q.sealed().drop(1).map { it.messages().single() })
    }

    /**
     * A phone back after days has thousands of batches: the folder is listed once as the tick trims
     * and once more as those are gone, which finds what was sealed meanwhile, and not for each
     * batch.
     */
    @Test
    fun aThousandBatchesAreTakenByTwoListings() {
        var listings = 0
        val q =
            BatchQueue(dir, Long.MAX_VALUE) {
                listings++
                filesIn(it)
            }
        q.open(launchOf("219"), nowMs = 10, pid = 1)
        val sealed = (1..1_000).map { "error $it" } + "sealed after the tick"
        for (message in sealed) {
            if (message == sealed.last()) {
                listings = 0
                q.trim(beingSent = null)
            }
            q.append(message)
            q.seal()
        }
        val taken = mutableListOf<String>()
        while (taken.size < sealed.size) {
            val file = q.takeOldest() ?: break
            taken += q.readBack(file).messages()
            deleteOrThrow(file)
        }
        assertEquals(sealed, taken)
        assertEquals(2, listings)
    }

    /**
     * What a tick lists for the sends after it has neither the batch that is being sent, whose
     * answer deletes it, nor one that the trim deleted.
     */
    @Test
    fun whatATickListsIsNeitherBeingSentNorGone() {
        val q = opened()
        deleteOrThrow(q.batches().single())
        for (n in 1..4) {
            q.append("$n")
            q.seal()
        }
        val files = q.batches()
        val keepingThree = queue(limit = 3 * files.first().length())
        assertEquals(1, keepingThree.trim(beingSent = files.first()).size)
        assertEquals(files[2], keepingThree.takeOldest())
    }

    /**
     * What is sealed later is later in the queue, over launches too, whatever the device's clock
     * says: a trim keeps the newer.
     */
    @Test
    fun whatIsSealedLaterIsLaterWhateverAClockSaid() {
        opened(nowMs = 9_000_000_000_000)
        val next = opened("220", nowMs = 20)
        val versions = next.batches().map { next.readBack(it).head.launch.version }
        assertEquals(listOf("219", "220"), versions)
        val newest = next.batches().last()
        val keepingOne = queue(limit = newest.length())
        assertEquals(1, keepingOne.trim(beingSent = null).size)
        assertEquals(listOf(newest.name), keepingOne.batches().map { it.name })
    }

    /**
     * A record is queued once whatever the device's clock said: one stamped years ahead by a clock
     * later corrected hides no record after it, and Android's history given again queues nothing.
     */
    @Test
    fun aRecordStampedInTheFutureHidesNoLaterRecord() {
        val q = opened()
        val now = 1_765_400_000_000L
        val future = exitOf(pid = 1, atMs = now + 3L * 365 * 24 * 3600 * 1000, reason = 4)
        val later = exitOf(pid = 2, atMs = now + 60_000, reason = 4)
        for ((history, queued) in
            listOf(listOf(future) to 1, listOf(future, later) to 2, listOf(future, later) to 2)) {
            q.appendExits(historyOf(*history.toTypedArray()))
            assertEquals("the start and these", 1 + queued, q.batches().size)
        }
        assertEquals(setOf(ExitKey.of(future), ExitKey.of(later)), q.queuedExits())
    }

    /**
     * A file is replaced whole by a rename and never written into, so a process killed mid-write
     * leaves the old file: writing into this read-only file would fail.
     */
    @Test
    fun aWriteReplacesTheFileByRenameAndNeverWritesIntoIt() {
        val file = File(dir, "install_id")
        file.writeText("old")
        file.setWritable(false)
        writeAtomically(file, "new".toByteArray())
        assertEquals("new", file.readText())
        assertEquals("no temporary file is left", listOf("install_id"), dir.names())
    }

    /**
     * A process killed mid-write leaves the `.tmp` it was writing, which nothing reads: the next
     * launch deletes it, and leaves one a process may be writing now.
     */
    @Test
    fun aLaunchDeletesTheTemporaryFilesAKillLeftAndNoFreshOne() {
        val now = System.currentTimeMillis()
        val cut = File(dir, "0000000000001.batch.tmp")
        cut.writeText("{")
        cut.setLastModified(now - 120_000)
        val underWay = File(dir, "crash-7.tmp")
        underWay.writeText("1")
        opened(nowMs = now)
        assertEquals(listOf("crash-7.tmp"), dir.names().filter { it.endsWith(".tmp") })
    }

    /**
     * A file that cannot be deleted is no file gone: a trim counts nothing that is still there. A
     * folder that cannot be listed is no empty queue, after which nothing would ever be sent.
     */
    @Test
    fun aFileThatCannotBeDeletedAndAFolderThatCannotBeListedAreFailures() {
        opened()
        val q = queue(limit = 1)
        try {
            dir.setWritable(false)
            assertThrows(IOException::class.java) { q.trim(beingSent = null) }
            assertEquals("the start stayed", 1, q.batches().size)
            dir.setReadable(false)
            assertThrows(IOException::class.java) { q.batches() }
        } finally {
            dir.setReadable(true)
            dir.setWritable(true)
        }
    }

    @Test
    fun aWriteThatCannotReplaceTheFileIsAnIOException() {
        val taken = File(dir, "install_id")
        File(taken, "in-the-way").mkdirs()
        assertThrows(IOException::class.java) { writeAtomically(taken, "new".toByteArray()) }
    }

    /**
     * An operation whose record is written and that a kill left in `operations.running` ended once:
     * the next launch records it no second time, as vigil would count both.
     */
    @Test
    fun anOperationThatIsRecordedIsNotRecordedAsNotEndedToo() {
        val killed = opened()
        val (ended, other) = listOf(begun("pay", '2'), begun("sync", '3'))
        killed.begin(ended)
        killed.begin(other)
        val record = ended.ended(End(Outcome.ok, null), 1, emptyList())
        killed.append(AppRecord.operation(record), atMs = 5, nowMs = 5)
        // killed before ended() wrote operations.running anew
        val next = opened("220", nowMs = 20)
        assertEquals(
            listOf("pay" to null, "sync" to "not_ended"),
            next.sealed().flatMap { it.sentAt(0).operations }.map { it.name to it.word },
        )
    }

    /** An operation begun whose line a kill cut is counted, as nothing of it can be recorded. */
    @Test
    fun aRunningOperationThatCannotBeReadIsCounted() {
        val killed = opened()
        killed.begin(begun("sync", '2'))
        File(dir, "operations.running").appendBytes("""{"name":"sy""".toByteArray())
        val next = queue()
        assertEquals(1, next.open(launchOf("220"), nowMs = 20, pid = 1))
        val names = next.sealed().flatMap { it.sentAt(0).operations }.map { it.name }
        assertEquals(listOf("sync"), names)
    }

    /**
     * A batch that began more than 7 days ago is not read past its head: vigil takes no record of
     * it. One of 7 days is sent.
     */
    @Test
    fun aBatchOfMoreThanSevenDaysAgoIsNotRead() {
        val q = opened(nowMs = 1_000)
        val file = q.batches().single()
        val sevenDays = 7 * 24 * 60 * 60 * 1000L
        assertEquals(true, q.read(file, nowMs = 1_000 + sevenDays)?.head?.launchStart)
        val said = saidOnSystemErr { assertNull(q.read(file, nowMs = 1_001 + sevenDays)) }
        assertEquals(
            "vigil deletes the batch 0000000000001.batch unsent: it is of more than 7 days ago\n",
            said,
        )
    }

    /**
     * The largest records that the SDK writes are each a batch under vigil's limit: an exit with
     * every field at its bound, an error or an operation that ends a batch about to be sealed, and
     * the lines for support, the ring being full.
     */
    @Test
    fun theLargestRecordsAreABatchUnderTheLimit() {
        val launch = launchOf("v".repeat(256)).copy(deviceModel = "m".repeat(256))
        // the widest that JSON writes a byte: six
        val attributes =
            (1..MAX_ATTRIBUTES).associate {
                "\u0001".repeat(126) + it.toString().padStart(2, '0') to "\u0001".repeat(1_024)
            }
        val ring = Ring(File(dir, "ring.lines")).apply { open() }
        repeat(100) { ring.append(lineOf("\u0001".repeat(1_000))) }
        val before = ring.last()
        assertEquals(LINES_BEFORE, before.size)
        val exit =
            exitOf(pid = 4800, atMs = 2_000, reason = 6)
                .copy(
                    description = "\u0001".repeat(1024),
                    processName = "\u0001".repeat(1024),
                    javaStackTrace = "\u0001".repeat(MAX_STACK_BYTES),
                    traceBase64 = "A".repeat((MAX_TRACE_BYTES + 2) / 3 * 4),
                )
        val error =
            (errorOf("\u0001".repeat(64 * 1024), atMs = 1, before = before)
                    as AppRecord.loggedError)
                .value
                .copy(attributes = attributesOf(attributes))
        val pending = BatchQueue.SEAL_BYTES
        for ((what, record, beside) in
            listOf(
                Triple("an exit", AppRecord.androidExit(vigil.sdk.api.AppExit(exit, before)), 0L),
                Triple("an error", AppRecord.loggedError(error), pending),
                Triple(
                    "the lines",
                    AppRecord.lines(KeptLines(lineOf("").at, ring.all().lines, 0)),
                    0L,
                ),
            )) {
            val body =
                OneRPCJson.encodeToString(
                    serializer<SendBatch.Input>(),
                    batchOf(launch, listOf(record)),
                )
            val bytes = body.toByteArray().size + beside
            assertTrue("$what: $bytes bytes", bytes <= BATCH_LIMIT_BYTES)
        }
    }

    /**
     * An operation of a process that lived for days is one vigil takes no more: it is counted, and
     * takes none of the others of its batch with it.
     */
    @Test
    fun anOperationTooOldForVigilIsCountedAndLeavesTheOthersTheirBatch() {
        val eightDays = 8 * 24 * 60 * 60 * 1000L
        val killed = opened()
        killed.begin(begun("old", '2', startMs = 0))
        killed.begin(begun("new", '3', startMs = eightDays))
        val next = queue()
        assertEquals(1, next.open(launchOf("220"), nowMs = eightDays + 60_000, pid = 1))
        val names = next.sealed().flatMap { it.sentAt(0).operations }.map { it.name }
        assertEquals(listOf("new"), names)
    }

    /** What a killed launch left counts toward the most records of a batch. */
    @Test
    fun aKilledLaunchsBatchHoldsNoMoreThanABatchsRecords() {
        val killed = opened()
        for (n in 1 until BatchQueue.MAX_RECORDS_PER_BATCH) killed.append("$n")
        killed.begin(begun("sync", '2'))
        killed.begin(begun("checkout", '3'))
        assertEquals(listOf(0, 100, 1, 0), opened("220").sealed().map { it.records.size })
    }

    /**
     * What the next launch does until it could not write [cutWrite], as a kill there leaves it.
     * Answers what its open threw, or null where it threw nothing.
     */
    private fun killedAtItsWriteOf(cutWrite: String): Throwable? {
        val inTheWay = File(dir, "$cutWrite.tmp")
        File(inTheWay, "file").mkdirs()
        val came = runCatching { opened("220", nowMs = 20) }.exceptionOrNull()
        deleteOrThrow(inTheWay)
        return came
    }

    /** The records of a killed launch, the last of a full batch one whose operation still runs. */
    private fun killedAtTheRecordThatFillsItsBatch() {
        val killed = opened()
        for (n in 1 until BatchQueue.MAX_RECORDS_PER_BATCH) killed.append("$n")
        val ended = begun("pay", '2')
        killed.begin(ended)
        killed.begin(begun("sync", '3'))
        val record = ended.ended(End(Outcome.ok, null), 1, emptyList())
        killed.append(AppRecord.operation(record), atMs = 5, nowMs = 5)
    }

    /** A kill between the record that fills a batch and its seal adds no other to the batch. */
    @Test
    fun aKillBeforeAFullBatchIsSealedAddsNoRecordToIt() {
        killedAtTheRecordThatFillsItsBatch()
        assertEquals(listOf(0, 100, 1, 0), opened("220").sealed().map { it.records.size })
    }

    /**
     * An operation that is recorded leaves `operations.running` before its record is sealed: a kill
     * between the two has the launch after it record none a second time.
     */
    @Test
    fun aKillAsAFullBatchIsSealedRecordsNoOperationTwice() {
        killedAtTheRecordThatFillsItsBatch()
        val came = killedAtItsWriteOf("operations.running")
        assertTrue("operations.running: wanted its write to fail, came $came", came is IOException)
        val operations = opened("221", nowMs = 30).sealed().flatMap { it.sentAt(0).operations }
        assertEquals(
            listOf("pay" to null, "sync" to "not_ended"),
            operations.map { it.name to it.word },
        )
    }

    private fun BatchQueue.count(what: DroppedKind, count: Long, atMs: Long = 5) =
        append(
            AppRecord.dropped(Dropped(Instant.fromEpochMilliseconds(atMs), what, count)),
            atMs = atMs,
            nowMs = atMs,
        )

    private fun counts(batch: SealedBatch) =
        batch.sentAt(0).dropped.map { it.what.rawValue to it.count }

    /**
     * Counts that launch after launch leaves alone make no batch: they join each other, and go with
     * the first record of a later launch, under that launch and as of then.
     */
    @Test
    fun countsLeftAloneWaitOverLaunchesForARecord() {
        opened().count(DroppedKind.lines, 3)
        for (n in 1..5) opened("22$n", nowMs = 20).count(DroppedKind.batches, 1)
        val last = opened("226", nowMs = 20)
        assertEquals("the starts alone", 7, last.batches().size)
        assertEquals("with no record", 0, last.sealed().sumOf { it.records.size })
        last.append(errorOf("a", atMs = 30), atMs = 30, nowMs = 30)
        last.seal()
        val batch = last.sealed().last()
        assertEquals("226" to 30L, batch.head.launch.version to batch.head.beganAtMs)
        assertEquals(listOf("lines" to 3L, "batches" to 5L), counts(batch))
        assertEquals(3, batch.records.size)
    }

    /** A kill before or after the counts become the next launch's leaves each of them once. */
    @Test
    fun aKillAsCountsAreTakenOverLeavesEachOnce() {
        for (cutWrite in listOf("current.records", "current.launch")) {
            dir.listFiles().orEmpty().forEach(::deleteOrThrow)
            opened().count(DroppedKind.lines, 3)
            val came = killedAtItsWriteOf(cutWrite)
            assertTrue("$cutWrite: wanted its write to fail, came $came", came is IOException)
            val next = opened("221", nowMs = 30)
            next.seal()
            assertEquals(cutWrite, listOf("lines" to 3L), next.sealed().flatMap(::counts))
        }
    }

    /** Counts alone are one of each kind, however many came, so that they never fill a batch. */
    @Test
    fun countsAloneAreOneOfEachKind() {
        val q = opened()
        repeat(BatchQueue.MAX_RECORDS_PER_BATCH) {
            q.count(DroppedKind.lines, 2)
            q.count(DroppedKind.records, 1)
            q.sealIfFull()
        }
        assertEquals("the start alone", 1, q.batches().size)
        q.seal()
        assertEquals(listOf("lines" to 200L, "records" to 100L), counts(q.sealed().last()))
    }

    /** Counts whose sum no Long holds are the most that one holds, and so none under 0. */
    @Test
    fun countsPastWhatALongHoldsAreTheMostItHolds() {
        opened().count(DroppedKind.lines, Long.MAX_VALUE)
        val next = opened("220", nowMs = 20)
        next.count(DroppedKind.lines, 5)
        next.seal()
        assertEquals(listOf("lines" to Long.MAX_VALUE), counts(next.sealed().last()))
    }

    /**
     * Counts that a killed launch left days ago take no operation of its with them that began
     * since: they are as of then.
     */
    @Test
    fun oldCountsLeaveAnOperationNotEndedItsBatch() {
        val eightDays = 8 * 24 * 60 * 60 * 1000L
        val killed = opened()
        val at = Instant.fromEpochMilliseconds(5)
        killed.append(AppRecord.dropped(Dropped(at, DroppedKind.lines, 3)), atMs = 5, nowMs = 5)
        killed.begin(begun("sync", '2', startMs = eightDays))
        killed.begin(begun("checkout", '3', startMs = eightDays))
        val next = queue().apply { open(launchOf("220"), nowMs = eightDays + 60_000, pid = 1) }
        val left = checkNotNull(next.read(next.batches()[1], nowMs = eightDays + 60_000))
        assertEquals(eightDays, left.head.beganAtMs)
        assertEquals(3L, left.sentAt(0).dropped.single().count)
        assertEquals(listOf("sync", "checkout"), left.sentAt(0).operations.map { it.name })
    }

    /** A line of the exits queued whose time does not read names no exit, and none of time 0. */
    @Test
    fun aQueuedExitWhoseTimeDoesNotReadIsPassedOver() {
        val lines = listOf("7 17654x", "8 1765400000000", "", "9")
        File(dir, "exits_queued").writeText(lines.joinToString("\n"))
        assertEquals(setOf(ExitKey(8, 1_765_400_000_000)), queue().queuedExits())
    }

    private val eightDays = 8 * 24 * 60 * 60 * 1000L

    /**
     * The batches in the folder at [nowMs], and how many of them are not sent, with what they
     * count.
     */
    private fun BatchQueue.sentAndNot(nowMs: Long): Pair<List<SealedBatch>, List<Dropped>> {
        val (sent, not) = batches().map { it to read(it, nowMs) }.partition { it.second != null }
        return sent.map { checkNotNull(it.second) } to not.flatMap { throwAway(it.first) }
    }

    /** `current.records` as a launch left it, with [change] made to its lines. */
    private fun leftWith(change: (List<String>) -> List<String>) {
        val file = File(dir, "current.records")
        file.writeText(change(file.readLines()).joinToString("") { it + "\n" })
    }

    /**
     * What the launch before left and vigil is not sent, as it does not read or began too long ago,
     * goes by itself: the operations that never ended are a batch of their own, and it is counted.
     */
    @Test
    fun whatIsNotSentOfTheLaunchBeforeTakesNoOperationNotEndedWithIt() {
        val now = eightDays + 60_000
        val ways =
            mapOf<String, (List<String>) -> List<String>>(
                "a head that does not read" to { listOf("{}") + it.drop(1) },
                "a record that does not read" to { it + "{}" },
                "of eight days ago" to { it },
            )
        for ((way, change) in ways) {
            dir.listFiles().orEmpty().forEach(::deleteOrThrow)
            val killed = opened(nowMs = now)
            killed.append("a")
            leftWith(change)
            killed.begin(begun("sync", '2', startMs = eightDays))
            killed.begin(begun("checkout", '3', startMs = eightDays))
            val next = queue()
            assertEquals(way, 0, next.open(launchOf("220"), nowMs = now, pid = 1))
            val (sent, dropped) = next.sentAndNot(now)
            val operations = sent.flatMap { it.sentAt(0).operations }
            assertEquals(way, listOf("sync", "checkout"), operations.map { it.name })
            assertEquals(
                way,
                listOf(DroppedKind.batches to 1L),
                dropped.map { it.what to it.count },
            )
        }
    }

    /** One whose record stands in what is not sent ended as that said: it is no failure. */
    @Test
    fun anOperationRecordedInWhatIsNotSentIsNotRecordedAsNotEnded() {
        for (startMs in listOf(eightDays, 5L)) {
            dir.listFiles().orEmpty().forEach(::deleteOrThrow)
            val now = eightDays + 60_000
            val killed = opened(nowMs = now)
            val pay = begun("pay", '2', startMs)
            killed.begin(pay)
            killed.append(
                AppRecord.operation(pay.ended(End(Outcome.ok, null), 1, emptyList())),
                atMs = startMs,
                nowMs = startMs,
            )
            if (startMs == eightDays) leftWith { it + "{}" }
            killed.begin(begun("sync", '3', startMs = eightDays))
            val next = queue()
            val lost = next.open(launchOf("220"), nowMs = now, pid = 1)
            assertEquals("pay, begun at $startMs, is recorded and not lost", 0, lost)
            val names = next.sentAndNot(now).first.flatMap { it.sentAt(0).operations }
            assertEquals(listOf("sync"), names.map { it.name })
        }
    }

    /** Counts that wait in a file that no longer reads take no record with them. */
    @Test
    fun countsThatDoNotReadLeaveANewRecordItsBatch() {
        val q = opened()
        q.count(DroppedKind.lines, 3)
        leftWith { it + "{}" }
        saidOnSystemErr { q.append("a") }
        q.seal()
        assertEquals(listOf("a"), q.sentAndNot(10).first.flatMap { it.messages() })
    }

    /** A count that meets counts which no longer read begins a record of its own, and is kept. */
    @Test
    fun countsThatDoNotReadLeaveANewCountItsBatch() {
        val q = opened()
        q.count(DroppedKind.lines, 3)
        leftWith { it + "{}" }
        saidOnSystemErr { q.count(DroppedKind.records, 1) }
        q.seal()
        assertEquals(listOf("records" to 1L), q.sentAndNot(10).first.flatMap(::counts))
    }

    /**
     * A time on the disk that is none, near the ends of what a Long holds, is not taken for a new
     * one: what it stands in does not read, which is said and counted.
     */
    @Test
    fun aTimeThatCannotBeOneDoesNotRead() {
        for (time in listOf(Long.MIN_VALUE, Long.MIN_VALUE + 11, Long.MAX_VALUE)) {
            dir.listFiles().orEmpty().forEach(::deleteOrThrow)
            val killed = opened()
            killed.append("a")
            killed.begin(begun("sync", '2'))
            for (name in listOf("current.records", "operations.running")) {
                val file = File(dir, name)
                file.writeText(
                    file.readText().replace(Regex("(beganAtMs|startMs)\":5"), "$1\":$time"),
                )
            }
            val next = queue()
            var lost = 0
            val said = saidOnSystemErr {
                lost = next.open(launchOf("220"), nowMs = 20, pid = 1)
                val (sent, dropped) = next.sentAndNot(nowMs = 20)
                assertEquals(0, sent.sumOf { it.records.size })
                assertEquals(listOf(DroppedKind.batches to 1L), dropped.map { it.what to it.count })
            }
            assertEquals("the operation", 1, lost)
            val why =
                "expected a time as the milliseconds since 1970, in the years -9999 to 9999, " +
                    "found another number"
            assertEquals(
                listOf(
                    "vigil could not read a line of operations.running: startMs: $why",
                    "vigil could not read the head of 0000000000002.batch: beganAtMs: $why",
                ),
                said.lines().filter { it.isNotEmpty() },
            )
        }
    }

    /** A count under 0 is none: it does not read, as it would take from the others. */
    @Test
    fun aCountUnderNoneDoesNotRead() {
        for (count in listOf(-1L, Long.MIN_VALUE)) {
            dir.listFiles().orEmpty().forEach(::deleteOrThrow)
            opened().count(DroppedKind.lines, count)
            val next = queue()
            val said = saidOnSystemErr {
                assertEquals(0, next.open(launchOf("220"), nowMs = 20, pid = 1))
                val (sent, dropped) = next.sentAndNot(nowMs = 20)
                assertEquals("$count", 0, sent.sumOf { it.records.size })
                assertEquals(listOf(DroppedKind.batches to 1L), dropped.map { it.what to it.count })
            }
            assertEquals(
                "vigil could not read a record of 0000000000002.batch: dropped.count: " +
                    "expected a number of 0 or more, found one under 0",
                said.trimEnd(),
            )
        }
    }
}
