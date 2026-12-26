@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.io.IOException
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Rule
import org.junit.Test
import vigil.sdk.api.BatchRecord
import vigil.sdk.api.JVMFrame
import vigil.sdk.api.JVMSite
import vigil.sdk.api.LogSite
import vigil.sdk.api.LoggedError

class LogQueueTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    private fun launch(version: String) = launchOf(version)

    private fun line(body: String) = lineOf(body)

    private fun LogQueue.readBack(batch: File) = checkNotNull(read(batch))

    /**
     * A problem outside the sample goes with its context while the batch fits its limit, and
     * without it past the limit: the problem is worth more than the lines before it, and a batch
     * past its limit is never sent.
     */
    @Test
    fun aContextThatWouldPassTheLimitIsLeftOutAndTheProblemSent() {
        val logged = loggedAt(5)
        for ((lineChars, contextLines) in listOf(10 to 3, 2_000 to 0)) {
            val q = LogQueue(folder.newFolder(), noLimits.copy(batch = 4_000))
            q.open(launch("219").copy(sampled = false), nowMs = 10, pid = 1)
            repeat(3) { q.append(line("x".repeat(lineChars))) }
            q.release(
                checkNotNull(q.hold(BatchRecord.loggedError(logged))) { "the problem was held" },
                count = 1,
            )
            assertEquals(1, q.batches().size)
            val batch = q.readBack(q.batches().single())
            assertEquals("lines of $lineChars characters", contextLines, batch.logs.size)
            assertEquals(listOf("card declined"), batch.loggedErrors.map { it.message })
            assertEquals("a problem sent is not too large", 0, q.takeTooLarge())
        }
    }

    /**
     * A held problem's count, written 1, is rewritten at its release: the batch was written with
     * room for the count's widest, so no count carries it past a batch's limit, where it would be
     * dropped unsent. Each width of context is tried, so one lands within a count's digits of the
     * limit.
     */
    @Test
    fun aCountedBatchStaysWithinItsLimit() {
        val limit = 4_000L
        val past =
            (900..1_400).filter { lineChars ->
                val own = folder.newFolder()
                val q = LogQueue(own, noLimits.copy(batch = limit))
                q.open(launch("219").copy(sampled = false), nowMs = 10, pid = 1)
                repeat(3) { q.append(line("x".repeat(lineChars))) }
                val held = checkNotNull(q.hold(BatchRecord.loggedError(loggedAt(5))))
                q.release(held, count = Long.MAX_VALUE)
                val sizes = q.batches().map { it.length() }
                own.deleteRecursively()
                sizes.any { it > limit }
            }
        assertEquals(
            "the widths of context whose counted batch passed its limit",
            emptyList<Int>(),
            past,
        )
    }

    /**
     * A logged error held, counted and written as a batch, then killed before its held file went:
     * the next launch keeps the batch with its count.
     */
    @Test
    fun aCountedBatchOutlivesItsHeldFile() {
        val q = LogQueue(dir, noLimits)
        q.open(launch("219").copy(sampled = false), nowMs = 10, pid = 1)
        val held =
            checkNotNull(q.hold(BatchRecord.loggedError(loggedAt(5)))) { "the problem was held" }
        val body = held.readBytes()
        q.release(held, count = 3)
        held.writeBytes(body)
        val next = LogQueue(dir, noLimits)
        next.open(launch("219").copy(sampled = false), nowMs = 20, pid = 2)
        assertEquals(
            listOf(3L),
            next.batches().flatMap { next.readBack(it).loggedErrors }.map { it.count },
        )
        assertEquals(emptyList<String>(), dir.list().orEmpty().filter { it.endsWith(".held") })
    }

    /**
     * A process killed mid-write leaves a partial line: the next launch seals the lines before it
     * under the launch that wrote them, says how many it could not read, and starts its own.
     */
    @Test
    fun aKilledLaunchsLinesAreSealedUnderItsOwnReleaseByTheNext() {
        val first = LogQueue(dir, noLimits)
        first.open(launch("219"), nowMs = 10, pid = 1)
        first.append(line("a"))
        first.append(line("b"))
        File(dir, "current.lines").appendBytes("{\"at".toByteArray())

        val second = LogQueue(dir, noLimits)
        val left = second.open(launch("220"), nowMs = 20, pid = 1)
        assertEquals(LogQueue.SealResult(sealed = true, unreadableLines = 1), left)
        second.append(line("c"))
        second.seal()

        val batches = second.batches().map { second.readBack(it) }
        assertEquals(
            listOf(
                Triple("219", true, emptyList()),
                Triple("219", false, listOf(line("a"), line("b"))),
                Triple("220", true, emptyList()),
                Triple("220", false, listOf(line("c"))),
            ),
            batches.map { Triple(it.launch.version, it.launchStart, it.logs) },
        )
        val ids = batches.map { it.batchID }
        assertEquals("each batch has its own id: $ids", 4, ids.toSet().size)
    }

    /**
     * A launch killed after it wrote a batch and before it emptied the current files leaves the
     * same lines in both: the next launch seals them no second time, as vigil would store both
     * batches. So it is where the kill came between two of the files: `current.batch`, which is
     * written last, names the batch in the folder until then.
     */
    @Test
    fun linesThatAKilledLaunchHadSealedAreSealedNoSecondTime() {
        for (left in
            listOf(
                listOf("current.batch", "current.lines", "current.operations"),
                listOf("current.batch", "current.lines"),
                listOf("current.batch"),
            )) {
            val folder = File(dir, "${left.size}")
            val first = LogQueue(folder, noLimits)
            first.open(launch("219"), nowMs = 10, pid = 1)
            first.append(line("a"))
            first.append(line("b"))
            first.appendOperation(
                Begun("sync", "1".repeat(32), "2".repeat(16), 5, emptyList())
                    .record(Vigil.Outcome.Ok, durationMs = 1, count = 1),
            )
            val before = left.associateWith { File(folder, it).readBytes() }
            first.seal()
            for ((name, bytes) in before) File(folder, name).writeBytes(bytes)

            val second = LogQueue(folder, noLimits)
            second.open(launch("220"), nowMs = 20, pid = 1)
            // of the launch that runs, and the same text again
            second.append(line("b"))
            second.seal()
            assertEquals(
                "the kill left $left",
                listOf(emptyList(), listOf(line("a"), line("b")), emptyList(), listOf(line("b"))),
                second.batches().map { second.readBack(it).logs },
            )
        }
    }

    /**
     * A line equal in every field to one just sealed is another line: what a killed launch left had
     * been sealed where the batch that `current.batch` names is in the folder, whatever the lines
     * say.
     */
    @Test
    fun aLineEqualToOneJustSealedIsSealedByTheNextLaunch() {
        val killed = LogQueue(dir, noLimits)
        killed.open(launch("219"), nowMs = 10, pid = 1)
        killed.append(line("a"))
        killed.seal()
        killed.append(line("a"))

        val next = LogQueue(dir, noLimits)
        next.open(launch("219"), nowMs = 20, pid = 2)
        val batches = next.batches().map { next.readBack(it) }.filter { it.logs.isNotEmpty() }
        assertEquals(listOf(listOf(line("a")), listOf(line("a"))), batches.map { it.logs })
        val ids = batches.map { it.batchID }
        assertEquals("each batch has its own id: $ids", 2, ids.toSet().size)
    }

    /**
     * A seal keeps the next batch's id last: until it is written the lines are gone and the id is
     * the sealed batch's, so a kill at any point leaves nothing that is sealed again.
     */
    @Test
    fun aSealKeepsTheNextIdOnceTheLinesAreEmptied() {
        val q = LogQueue(dir, noLimits)
        q.open(launch("219"), nowMs = 10, pid = 1)
        q.append(line("a"))
        val file = File(dir, "current.batch")
        val sealedAs = file.readText()
        // what the id is written to before it is renamed: a directory there refuses the write
        makeFolder(File(dir, "current.batch.tmp"))
        assertThrows(IOException::class.java) { q.seal() }
        assertEquals("the lines left", "", File(dir, "current.lines").readText())
        assertEquals(sealedAs, file.readText())
        assertEquals(
            listOf(sealedAs),
            q.batches().map { q.readBack(it) }.filter { it.logs.isNotEmpty() }.map { it.batchID },
        )
    }

    /** A batch of lines has the id that `current.batch` held while they were appended. */
    @Test
    fun aSealNamesItsBatchByTheIdKeptBeforeItsFirstLine() {
        val q = LogQueue(dir, noLimits)
        q.open(launch("219"), nowMs = 10, pid = 1)
        val kept =
            listOf("a", "b").map { body ->
                val id = File(dir, "current.batch").readText()
                q.append(line(body))
                q.seal()
                id
            }
        val sealed = q.batches().map { q.readBack(it) }.filter { it.logs.isNotEmpty() }
        assertEquals(kept, sealed.map { it.batchID })
    }

    /**
     * What an older SDK left, which kept no id, is sealed. So is what is beside a `current.batch`
     * that holds none, which is said: vigil refuses a batch whose id is no UUID.
     */
    @Test
    fun linesLeftWithNoBatchIdAreSealed() {
        for ((kept, expected) in
            listOf(
                null to "",
                "" to
                    "vigil read no batch id in current.batch: what the launch before left is " +
                        "sealed under a new one\n",
            )) {
            val folder = folder.newFolder()
            val before = LogQueue(folder, noLimits)
            before.open(launch("219"), nowMs = 10, pid = 1)
            before.append(line("a"))
            val file = File(folder, "current.batch")
            if (kept == null) deleteOrThrow(file) else file.writeText(kept)

            val next = LogQueue(folder, noLimits)
            val said = saidOnSystemErr { next.open(launch("220"), nowMs = 20, pid = 2) }
            assertEquals(expected, said)
            val batch = next.batches().map { next.readBack(it) }.single { it.logs.isNotEmpty() }
            assertEquals(listOf(line("a")), batch.logs)
            assertEquals(batch.batchID, UUID.fromString(batch.batchID).toString())
        }
    }

    /**
     * Lines whose launch cannot be read (an older SDK's file) are dropped and counted, and the
     * launch records as any other.
     */
    @Test
    fun linesOfALaunchThatCannotBeReadAreDroppedAndCounted() {
        File(dir, "current.launch").writeText("""{"install_id":"install-1","release":"1.2+34"}""")
        File(dir, "current.lines").writeText("""{"at":1,"severity":"info","message":"x"}""" + "\n")
        val q = LogQueue(dir, noLimits)
        assertEquals(
            LogQueue.SealResult(sealed = false, unreadableLines = 1),
            q.open(launch("220"), nowMs = 20, pid = 1),
        )
        assertEquals(
            listOf("220" to true),
            q.batches().map { q.readBack(it).let { b -> b.launch.version to b.launchStart } },
        )
    }

    /** A batch vigil would refuse for its size is never sealed. */
    @Test
    fun aBatchPastItsLimitIsNeverSealed() {
        val q = LogQueue(dir, noLimits.copy(batch = 1024))
        q.open(launch("219"), nowMs = 10, pid = 1)
        q.append(line("a".repeat(1024)))
        assertEquals(LogQueue.SealResult(sealed = false, unreadableLines = 0), q.seal())
        assertEquals("the start's batch alone", 1, q.batches().size)
        assertEquals(
            "the batch too large to seal is counted, once",
            listOf(1, 0),
            List(2) { q.takeTooLarge() },
        )
    }

    /**
     * A batch exactly at its limit is sealed, as vigil takes one at its limit; a byte past it is
     * not.
     */
    @Test
    fun aBatchAtItsLimitIsSealedAndOneAByteShortOfRoomIsNot() {
        val measure = LogQueue(folder.newFolder(), noLimits)
        measure.open(launch("219"), nowMs = 10, pid = 1)
        measure.append(line("x".repeat(500)))
        measure.seal()
        val size = measure.batches().maxOf { it.length() }
        for ((limit, sealed) in listOf(size to true, size - 1 to false)) {
            val q = LogQueue(folder.newFolder(), noLimits.copy(batch = limit))
            q.open(launch("219"), nowMs = 10, pid = 1)
            q.append(line("x".repeat(500)))
            assertEquals("a limit of $limit bytes", sealed, q.seal().sealed)
        }
    }

    /** Batches come back in the order they were sealed, however fast. */
    @Test
    fun batchesComeBackInTheOrderTheyWereSealed() {
        val q = LogQueue(dir, noLimits)
        q.open(launch("219"), nowMs = 10, pid = 1)
        val sealed = (1..300).map { "line $it" }
        for (body in sealed) {
            q.append(line(body))
            q.seal()
        }
        assertEquals(
            sealed,
            q.batches().drop(1).map { q.readBack(it).logs.single().message },
        )
    }

    /**
     * A phone back after weeks has thousands of batches: the folder is listed once as the tick
     * trims and once more as those are gone, which finds what was sealed meanwhile, and not for
     * each batch.
     */
    @Test
    fun aThousandBatchesAreTakenByTwoListings() {
        var listings = 0
        val q =
            LogQueue(dir, noLimits) {
                listings++
                filesIn(it)
            }
        q.open(launch("219"), nowMs = 10, pid = 1)
        val sealed = (1..1_000).map { "line $it" } + "sealed after the tick"
        for (body in sealed) {
            if (body == sealed.last()) {
                listings = 0
                q.trim(beingSent = null)
            }
            q.append(line(body))
            q.seal()
        }
        val taken = mutableListOf<String>()
        while (taken.size < sealed.size) {
            val file = q.takeOldest() ?: break
            taken += q.readBack(file).logs.map { it.message }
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
        val q = LogQueue(dir, noLimits)
        q.open(launch("219"), nowMs = 10, pid = 1)
        deleteOrThrow(q.batches().single())
        for (body in 1..4) {
            q.append(line("$body"))
            q.seal()
        }
        val files = q.batches()
        assertEquals("the batches sealed", 4, files.size)
        val keepingThree = LogQueue(dir, noLimits.copy(queue = 3 * files.first().length()))
        val dropped = keepingThree.trim(beingSent = files.first())
        assertEquals(LogQueue.Dropped(lines = 1), dropped)
        assertEquals(files[2], keepingThree.takeOldest())
    }

    /**
     * The device's clock was years ahead as a batch was named by it, and is set right: what is
     * sealed after it still goes after it, and a trim keeps the newer.
     */
    @Test
    fun whatIsSealedLaterIsLaterWhateverAClockSaid() {
        val outside = launch("219").copy(sampled = false)
        val ahead = LogQueue(dir, noLimits)
        ahead.open(launch("219"), nowMs = 10, pid = 1)
        val named = ahead.batches().single()
        renameOrThrow(named, File(dir, "9000000000000" + named.name.drop(13)))
        val next = LogQueue(dir, noLimits)
        next.open(outside, nowMs = 20, pid = 1)
        next.release(checkNotNull(next.hold(BatchRecord.loggedError(loggedAt(5)))), count = 1)
        assertEquals(listOf(true, false), next.batches().map { next.readBack(it).launchStart })
        val newest = next.batches().last()
        val keepingOne = LogQueue(dir, noLimits.copy(queue = newest.length()))
        assertEquals(LogQueue.Dropped(starts = 1), keepingOne.trim(beingSent = null))
        assertEquals(listOf(newest.name), keepingOne.batches().map { it.name })
    }

    @Test
    fun trimDeletesTheOldestBatchesPastTheQueuesLimit() {
        val q = LogQueue(dir, noLimits)
        q.open(launch("219"), nowMs = 10, pid = 1)
        q.batches().single().delete()
        q.append(line("old"))
        q.seal()
        q.append(line("new"))
        q.seal()
        val newest = checkNotNull(q.batches().lastOrNull()) { "nothing was sealed" }
        val keepingOne = LogQueue(dir, noLimits.copy(queue = newest.length()))
        assertEquals(LogQueue.Dropped(lines = 1), keepingOne.trim(beingSent = null))
        assertEquals(
            listOf("new"),
            keepingOne.batches().map { keepingOne.readBack(it).logs.single().message },
        )
    }

    /**
     * A record is queued once whatever the device's clock said: one stamped years ahead by a clock
     * later corrected hides no record after it, and Android's history given again queues nothing.
     */
    @Test
    fun aRecordStampedInTheFutureHidesNoLaterRecord() {
        val q = LogQueue(dir, noLimits)
        q.open(launch("219"), nowMs = 10, pid = 1)
        val now = 1_765_400_000_000L
        val future = exitOf(pid = 1, atMs = now + 3L * 365 * 24 * 3600 * 1000, reason = 4)
        assertEquals(1, q.appendExits(historyOf(future)))
        val later = exitOf(pid = 2, atMs = now + 60_000, reason = 4)
        assertEquals(1, q.appendExits(historyOf(future, later)))
        assertEquals(0, q.appendExits(historyOf(future, later)))
        assertEquals(setOf(ExitKey.of(future), ExitKey.of(later)), q.queuedExits())
    }

    /**
     * A trim deletes the batches of lines first, oldest first, and only then a start's or an exit
     * record's, oldest first, counting each kind: a launch or a crash is worth more than a line.
     */
    @Test
    fun trimDeletesLinesBeforeStartsAndCrashesAndCountsEachKind() {
        val q = LogQueue(dir, noLimits)
        q.open(launch("219"), nowMs = 10, pid = 1)
        q.appendExits(
            historyOf(exitOf(pid = 1, atMs = 20, reason = 4, traceBase64 = "A".repeat(4000))),
        )
        q.append(line("x".repeat(4000)))
        q.seal()
        val exitBatch = q.batches().single { q.readBack(it).exits.isNotEmpty() }
        val startBatch = q.batches().single { q.readBack(it).launchStart }
        // room for the exit record's batch and the start's, not the line's
        val keepingTwo =
            LogQueue(dir, noLimits.copy(queue = exitBatch.length() + startBatch.length()))
        assertEquals(LogQueue.Dropped(lines = 1), keepingTwo.trim(beingSent = null))
        // room for the exit record's alone: the older batch, the start's, goes
        val keepingOne = LogQueue(dir, noLimits.copy(queue = exitBatch.length()))
        assertEquals(LogQueue.Dropped(starts = 1), keepingOne.trim(beingSent = null))
        assertEquals(listOf(exitBatch.name), keepingOne.batches().map { it.name })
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
        val cut = File(dir, "0000000000001-1-0-0-x.batch.tmp")
        cut.writeText("{")
        cut.setLastModified(now - 120_000)
        val underWay = File(dir, "crash-7.tmp")
        underWay.writeText("1")
        LogQueue(dir, noLimits).open(launch("219"), nowMs = now, pid = 1)
        assertEquals(
            listOf("crash-7.tmp"),
            dir.names().filter { it.endsWith(".tmp") },
        )
    }

    /**
     * A file that cannot be deleted is no file gone: a trim counts nothing that is still there, and
     * operations sealed are not sealed again under another batchID. A folder that cannot be listed
     * is no empty queue, after which nothing would ever be sent.
     */
    @Test
    fun aFileThatCannotBeDeletedAndAFolderThatCannotBeListedAreFailures() {
        val q = LogQueue(dir, noLimits.copy(queue = 1))
        q.open(launch("219"), nowMs = 10, pid = 1)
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

    /**
     * An operation that a killed launch began and whose line cannot be read is left out, and
     * counted with the lines that cannot be.
     */
    @Test
    fun aRunningOperationThatCannotBeReadIsCounted() {
        val killed = LogQueue(dir, noLimits)
        killed.open(launch("219"), nowMs = 10, pid = 1)
        killed.begin(Begun("sync", "1".repeat(32), "2".repeat(16), 5, emptyList()))
        File(dir, "operations.running").appendBytes("""{"name":"sy""".toByteArray())
        File(dir, "current.lines").appendBytes("{\"at".toByteArray())
        val next = LogQueue(dir, noLimits)
        assertEquals(2, next.open(launch("220"), nowMs = 20, pid = 1).unreadableLines)
        assertEquals(
            listOf("sync"),
            next.batches().flatMap { b -> next.readBack(b).operations.map { it.name } },
        )
    }

    @Test
    fun aWriteThatCannotReplaceTheFileIsAnIOException() {
        val taken = File(dir, "install_id")
        File(taken, "in-the-way").mkdirs()
        assertThrows(IOException::class.java) { writeAtomically(taken, "new".toByteArray()) }
    }

    private fun loggedAt(ms: Long) =
        LoggedError(
            at = kotlin.time.Instant.fromEpochMilliseconds(ms),
            severity = vigil.sdk.api.LogSeverity.error,
            message = "card declined",
            count = 1,
            site = LogSite.jvm(JVMSite(listOf(JVMFrame("shop.Pay", "pay", "Pay.kt", 3)))),
        )
}
