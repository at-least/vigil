@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.util.concurrent.CountDownLatch
import kotlin.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import vigil.sdk.Vigil.Severity
import vigil.sdk.api.AppRecord
import vigil.sdk.api.Dropped
import vigil.sdk.api.DroppedKind

/** What the SDK throws away is counted in a record, by what it was, and vigil is told. */
class DroppedTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    private val device = Device(folder)

    private fun started(pid: Long = 1, queueLimit: Long = QUEUE_LIMIT_BYTES) =
        device.launch(pid = pid, queueLimit = queueLimit).apply { start() }

    private fun dropped() = device.sent.flatMap { it.dropped }.map { it.what.rawValue to it.count }

    private fun batches() = dir.batchNames()

    /**
     * A batch of more than 7 days ago by the device's clock is deleted unsent and counted, as vigil
     * takes nothing older; the ones after it are sent.
     */
    @Test
    fun aBatchOfEightDaysAgoIsDeletedUnsentAndCounted() {
        device.answer = Sent.Later("offline")
        started().settle()
        device.sent.clear()
        device.nowMs += 8 * 24 * 60 * 60 * 1000L
        device.answer = Sent.Stored
        lateinit var r: Recorder
        val said = saidOnSystemErr { r = started(pid = 2).apply { settle() } }
        assertEquals("the second launch's start alone", 1, device.sent.size)
        assertTrue(said, "unsent: it is of more than 7 days ago" in said)
        r.tickNow()
        assertEquals(listOf("batches" to 1L), dropped())
        assertEquals(emptyList<String>(), batches())
    }

    /** Batches trimmed as the queue was full are counted, together at the next send. */
    @Test
    fun batchesTrimmedFromAFullQueueAreCounted() {
        device.answer = Sent.Later("offline")
        val r = started(queueLimit = 3_000)
        repeat(20) {
            r.begin("operation $it").end()
            r.tickNow()
        }
        device.sent.clear()
        device.answer = Sent.Stored
        device.nowMs += 60_000
        repeat(2) { r.tickNow() }
        val names = device.sent.flatMap { it.operations }.map { it.name }
        assertEquals(setOf("batches"), dropped().map { it.first }.toSet())
        assertEquals("the newest stay", (20 - names.size until 20).map { "operation $it" }, names)
        // a batch that goes gives on the counts that are in it: what came and what went are all,
        // the first launch's start among them
        assertEquals(21L, dropped().sumOf { it.second } + names.size)
    }

    /**
     * A file that does not read, an earlier SDK's or one cut, is deleted and counted, and the
     * batches after it are sent.
     */
    @Test
    fun aBatchFileThatDoesNotReadIsDeletedAndCounted() {
        File(dir, "1765400000000-1-0-0-$INSTALL.batch").writeText("""{"batchID":"$INSTALL"}""")
        val nested = "[".repeat(65) + "]".repeat(65)
        File(dir, "0000000000001.batch").writeText("""{"x":$nested}""")
        lateinit var r: Recorder
        val said = saidOnSystemErr { r = started().apply { settle() } }
        assertEquals("each is said once: $said", 2, said.lines().count { it.isNotEmpty() })
        r.tickNow()
        assertEquals(
            mapOf("batches" to 2L),
            dropped().groupingBy { it.first }.fold(0L) { n, one -> n + one.second },
        )
        assertEquals(1, device.sent.count { it.launchStart })
        assertEquals(emptyList<String>(), batches())
    }

    /**
     * Files that a kill cut are read up to the cut, the rest counted by what it was, and the launch
     * records on: the ring's line a line, a record and an operation begun a record each.
     */
    @Test
    fun whatAKillCutIsCountedByWhatItWas() {
        started().apply {
            log(Severity.INFO, "opened the cart", null, null)
            begin("checkout")
            begin("sync").end()
            settle()
        }
        folder.endTheLaunch()
        for (cut in listOf("ring.lines", "current.records", "operations.running")) {
            File(dir, cut).appendBytes("""{"at""".toByteArray())
        }
        started(pid = 2).tickNow()
        assertEquals(listOf("lines" to 1L, "records" to 2L), dropped())
        assertEquals(
            listOf("sync", "checkout"),
            device.sent.flatMap { it.operations }.map { it.name },
        )
    }

    /**
     * An app that logs faster than the disk writes holds no more of its calls in memory than a
     * bound: those past it are dropped and counted, an operation's begin and an error as a record,
     * any other line as a line. Each line here takes 1,024 bytes and what a call holds beside its
     * texts, 256.
     */
    @Test
    fun theCallsThatWaitForTheDiskAreBoundedAndTheRestCounted() {
        val r = started()
        r.settle()
        val busy = CountDownLatch(1)
        device.threads.writing.execute { busy.await() }
        val line = "x".repeat(1_024)
        repeat(100_000) { r.log(Severity.INFO, line, null, null) }
        // empty ones, until there is no room for a call of any kind
        repeat(100) { r.log(Severity.INFO, "", null, null) }
        val operation = r.begin("checkout")
        r.log(Severity.ERROR, "card declined", null, siteAt(12))
        busy.countDown()
        operation.end()
        r.tickNow()
        r.tickNow()
        val long = (4 shl 20) / (1_024 + 256)
        val empty = (4 shl 20) % (1_024 + 256) / 256
        assertEquals(
            listOf("lines" to 100_100L - long - empty, "records" to 2L),
            dropped(),
        )
        assertEquals("no begin, no end", 0, device.sent.sumOf { it.operations.size })
        r.log(Severity.INFO, "the room is given back", null, null)
        r.settle()
        assertEquals(
            "the room is given back",
            Ring(File(dir, "ring.lines")).last().last().message,
        )
    }

    /** Has the recorder's thread wait, and gives it lines and errors until no more may wait. */
    private fun Recorder.fillWhatMayWait(): CountDownLatch {
        settle()
        val busy = CountDownLatch(1)
        device.threads.writing.execute { busy.await() }
        val line = "x".repeat(64 * 1024)
        repeat(100) { log(Severity.INFO, line, null, null) }
        repeat(100) { log(Severity.ERROR, line, null, siteAt(12)) }
        return busy
    }

    /**
     * The counts of what was thrown away are records of their batch, which holds no more for it.
     */
    @Test
    fun countsAreAmongTheMostRecordsOfABatch() {
        val r = started()
        repeat(BatchQueue.MAX_RECORDS_PER_BATCH - 1) { r.begin("operation $it").end() }
        val busy = r.fillWhatMayWait()
        // a send with no tick before it, which would seal the operations
        r.sendLines()
        busy.countDown()
        r.tickNow()
        r.tickNow()
        assertEquals(setOf("lines", "records"), dropped().map { it.first }.toSet())
        assertEquals(
            BatchQueue.MAX_RECORDS_PER_BATCH,
            device.sent.maxOf { it.records.size },
        )
    }

    /** The calls dropped before a crash are counted by its drain: no tick comes after it. */
    @Test
    fun theCallsDroppedBeforeACrashAreCountedByTheNextLaunch() {
        val crashing = started()
        val busy = crashing.fillWhatMayWait()
        busy.countDown()
        crashing.drain(10_000)
        folder.endTheLaunch()
        started(pid = 2).tickNow()
        assertEquals(listOf("lines", "records"), dropped().map { it.first })
    }

    /** An interrupt ends the drain's wait and stays for the thread's own code to see. */
    @Test
    fun anInterruptOfTheDrainStaysSet() {
        val r = started()
        r.settle()
        val busy = CountDownLatch(1)
        device.threads.writing.execute { busy.await() }
        Thread.currentThread().interrupt()
        val said = saidOnSystemErr { r.drain(10_000) }
        val isInterrupted = Thread.interrupted()
        busy.countDown()
        assertTrue(said, "InterruptedException" in said)
        assertTrue(
            "wanted the thread still interrupted once the drain returned, found it was not; " +
                "the drain said: $said",
            isInterrupted,
        )
    }

    /**
     * Launches with no network at the queue's limit each push out what their own start takes the
     * place of and no batch for their counts, whether they are killed or crash, whose drain is
     * their last word. All that came is told once vigil answers.
     */
    @Test
    fun launchesWithNoNetworkSealNoCountsAlone() {
        for (crashes in listOf(false, true)) {
            folder.endTheLaunch()
            dir.listFiles().orEmpty().forEach(::deleteOrThrow)
            device.answer = Sent.Later("offline")
            val first = started(queueLimit = 3_000)
            repeat(20) {
                first.begin("operation $it").end()
                first.tickNow()
            }
            repeat(8) { n ->
                started(pid = 2L + n, queueLimit = 3_000).apply {
                    settle()
                    if (crashes) drain(10_000)
                }
                folder.endTheLaunch()
                val queue = BatchQueue(dir, Long.MAX_VALUE)
                val waiting = queue.batches().mapNotNull { queue.read(it, device.nowMs) }
                assertEquals(
                    "launch $n, crashes: $crashes",
                    0,
                    waiting.count { batch ->
                        batch.records.isNotEmpty() && batch.records.all { it is AppRecord.dropped }
                    },
                )
            }
            device.sent.clear()
            device.answer = Sent.Stored
            val last = started(pid = 20, queueLimit = 3_000)
            repeat(2) { last.tickNow() }
            // the operations, and the starts of the first launch, the eight and the last
            val arrived =
                device.sent.sumOf { it.operations.size } + device.sent.count { it.launchStart }
            assertEquals(30L, arrived + dropped().sumOf { it.second })
        }
    }

    /** What the queue's folder holds, each file by its name. */
    private fun files() = dir.listFiles().orEmpty().associate { it.name to it.readText() }

    /**
     * An app that does nothing, its queue at its limit and vigil out of reach, writes nothing and
     * loses no batch: the count of what was trimmed waits for a batch of something else, or for
     * vigil.
     */
    @Test
    fun anIdleAppWithNoNetworkLosesNoBatchAndWritesNothing() {
        device.answer = Sent.Later("offline")
        val r = started(queueLimit = 3_000)
        repeat(20) {
            r.begin("operation $it").end()
            r.tickNow()
        }
        val before = files()
        repeat(1_000) {
            device.nowMs += 30_000
            r.tickNow()
        }
        assertEquals(before, files())
        val kept = BatchQueue(dir, Long.MAX_VALUE).batches().size
        device.answer = Sent.Stored
        device.sent.clear()
        device.nowMs += 30 * 60_000
        repeat(2) { r.tickNow() }
        val names = device.sent.flatMap { it.operations }.map { it.name }
        assertEquals((20 - kept until 20).map { "operation $it" }, names)
        assertEquals(21L - kept, dropped().sumOf { it.second })
    }

    /**
     * Counts that waited for vigil longer than it takes a batch take no record with them that comes
     * after: they are sent as of then.
     */
    @Test
    fun countsThatWaitedForDaysLeaveANewRecordItsBatch() {
        device.answer = Sent.Later("offline")
        val r = started(queueLimit = 3_000)
        repeat(20) {
            r.begin("operation $it").end()
            r.tickNow()
        }
        device.nowMs += 8 * 24 * 60 * 60 * 1000L
        r.begin("after").end()
        device.answer = Sent.Stored
        device.sent.clear()
        saidOnSystemErr { repeat(3) { r.tickNow() } }
        assertEquals(
            listOf("after"),
            device.sent.flatMap { it.operations }.map { it.name },
        )
        assertEquals("all the others and the start", 21L, dropped().sumOf { it.second })
    }

    /**
     * Counts that no record joins are of the time that they are sealed at: the batch of ones that
     * waited as the process stood still for days is not deleted as too old, and vigil, which takes
     * no record of more than 7 days ago, takes them.
     */
    @Test
    fun countsSealedAloneAreOfWhenTheyAreSealed() {
        val sevenDays = 7 * 24 * 60 * 60 * 1000L
        for (stoodStillMs in listOf(sevenDays - 1_000, sevenDays + 24 * 60 * 60 * 1000L)) {
            folder.endTheLaunch()
            dir.listFiles().orEmpty().forEach(::deleteOrThrow)
            val r = started()
            r.fillWhatMayWait().countDown()
            // a send records what was thrown away, which waits for the tick
            r.reportExits { emptyList() }
            r.settle()
            device.sent.clear()
            device.nowMs += stoodStillMs
            val said = saidOnSystemErr { r.tickNow() }
            val sent = device.sent.flatMap { it.dropped }
            assertEquals(
                "after $stoodStillMs ms",
                listOf("lines" to device.nowMs, "records" to device.nowMs),
                sent.map { it.what.rawValue to it.at.toEpochMilliseconds() },
            )
            assertEquals("", said)
        }
    }

    /**
     * A process may stand still for days, its device asleep, with an operation that no tick has
     * sealed yet: that one is too old for vigil, and takes neither a crash nor a count that comes
     * after it.
     */
    @Test
    fun whatStoodStillForDaysTakesNothingNewWithIt() {
        val r = started()
        r.settle()
        r.begin("before").end()
        r.settle()
        device.nowMs += 8 * 24 * 60 * 60 * 1000L
        val busy = r.fillWhatMayWait()
        r.log(Severity.FATAL, "vigil.crash", IllegalStateException("cart was null"), siteAt(13))
        busy.countDown()
        r.drain(10_000)
        folder.endTheLaunch()
        saidOnSystemErr { repeat(2) { started(pid = 2).tickNow() } }
        assertEquals("before", 0, device.sent.sumOf { it.operations.size })
        val messages = device.sent.flatMap { it.errors }.map { it.message.lines().first() }
        assertTrue("$messages", "vigil.crash" in messages)
        assertEquals(setOf("lines", "records", "batches"), dropped().map { it.first }.toSet())
    }

    /** A batch that held counts alone is none that was lost: its counts go on as they were. */
    @Test
    fun aBatchOfCountsAloneIsNoBatchLost() {
        val queue = BatchQueue(dir, Long.MAX_VALUE).apply { open(launchOf("219"), 10, 1) }
        val at = Instant.fromEpochMilliseconds(5)
        val count = Dropped(at, DroppedKind.lines, 3)
        queue.append(AppRecord.dropped(count), atMs = 5, nowMs = 5)
        queue.seal()
        val (start, counts) = queue.batches()
        assertEquals(listOf(count), queue.throwAway(counts))
        assertEquals(
            listOf("batches" to 1L),
            queue.throwAway(start).map { it.what.rawValue to it.count },
        )
    }

    /** Counts of several batches trimmed together are at the most what a Long holds. */
    @Test
    fun countsOfBatchesTrimmedTogetherAreTheMostALongHolds() {
        val queue = BatchQueue(dir, Long.MAX_VALUE).apply { open(launchOf("219"), 10, 1) }
        repeat(2) {
            val count = Dropped(Instant.fromEpochMilliseconds(5), DroppedKind.lines, Long.MAX_VALUE)
            queue.append(AppRecord.dropped(count), atMs = 5, nowMs = 5)
            queue.seal()
        }
        started(pid = 2, queueLimit = 0).settle()
        started(pid = 3).tickNow()
        assertEquals(
            "with the starts of the two launches before",
            mapOf("batches" to 2L, "lines" to Long.MAX_VALUE),
            dropped().toMap(),
        )
    }
}
