@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.PrintStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.Timeout
import vigil.sdk.Vigil.Severity
import vigil.sdk.api.SendBatch

/**
 * What the recorder does while a call to vigil is under way, whose answer comes when the test says.
 */
class SendUnderWayTest {
    @get:Rule val folder = LaunchFolder()

    /** A call that no test answers would otherwise be waited for without end. */
    @get:Rule val timeout: Timeout = Timeout.seconds(120)

    private val dir: File
        get() = folder.root

    private val held = HeldSender()
    private val device = Device(folder)

    private fun started(sender: Sender = held, queueLimit: Long = QUEUE_LIMIT_BYTES) =
        device.launch(sender = sender, queueLimit = queueLimit).apply { start() }

    private val systemErr = System.err
    private val err = ByteArrayOutputStream()

    init {
        System.setErr(PrintStream(err, true))
    }

    @After
    fun restoreSystemErr() {
        System.setErr(systemErr)
    }

    private fun errLines() = err.toString().lines().filter { it.isNotEmpty() }

    /** The batches in the folder, as a send would read them. */
    private fun queued(): List<SendBatch.Input> {
        val queue = BatchQueue(dir, Long.MAX_VALUE)
        return queue.batches().map { checkNotNull(queue.read(it, device.nowMs)).sentAt(0) }
    }

    /**
     * Ends the launch as its process dies, the call under way unanswered, and returns what the next
     * launch sends.
     */
    private fun sentByTheNextLaunch(): List<SendBatch.Input> {
        device.launch("220", pid = 2).apply { start() }.tickNow()
        return device.sent
    }

    /**
     * A crash's line and, before Android 11, its error are on the disk as its drain returns,
     * whatever is being sent. The wait here is longer than the crash handler's, so a slow machine
     * fails nothing.
     */
    @Test
    fun aCrashWhileASendIsUnderWayIsSentByTheNextLaunch() {
        val crashing = started()
        held.next()
        crashing.log(Severity.INFO, "opened the cart", null, null)
        val e = IllegalStateException("cart was null")
        val site = Vigil.crashSiteOf(e, exitRecords = false)
        crashing.log(Severity.FATAL, "vigil.crash thread=main", e, site)
        crashing.drain(10_000)
        val crash = sentByTheNextLaunch().flatMap { it.errors }.single()
        assertEquals("vigil.crash thread=main", crash.message.lines().first())
        assertEquals("java.lang.IllegalStateException: cart was null", crash.message.lines()[1])
        assertEquals(listOf("opened the cart"), crash.before.map { it.message })
    }

    /**
     * An operation begun while a send is under way is a failure at the next start, one ended none.
     */
    @Test
    fun anOperationBegunWhileASendIsUnderWayIsOnTheDisk() {
        val killed = started()
        held.next()
        killed.begin("checkout")
        killed.begin("sync").end()
        killed.drain(10_000)
        assertEquals(
            listOf("sync" to null, "checkout" to "not_ended"),
            sentByTheNextLaunch().flatMap { it.operations }.map { it.name to it.word },
        )
    }

    /**
     * An exit record reported while a send is under way is on the disk before the answer, and goes
     * after it with no tick in between.
     */
    @Test
    fun anExitReportedWhileASendIsUnderWayIsOnTheDiskAndGoesAfterIt() {
        val recorder = started()
        val start = held.next()
        recorder.reportExits { historyOf(exitOf(7, device.nowMs, reason = 4)) }
        recorder.drain(10_000)
        assertEquals(listOf(emptyList(), listOf(7L)), queued().map { it.pids() })
        assertEquals(true, start.batch.launchStart)
        start.answer(Sent.Stored)
        val exit = held.next()
        assertEquals(listOf(7L), exit.batch.pids())
        exit.answer(Sent.Stored)
        recorder.settle()
        assertEquals(emptyList<SendBatch.Input>(), queued())
    }

    private fun SendBatch.Input.pids() = exits.map { it.exit.pid }

    /**
     * One call at a time: a tick while one is under way makes its batch and leaves the sending to
     * the call, whose answer alone deletes the file it sent; no batch is sent twice.
     */
    @Test
    fun aTickWhileASendIsUnderWaySealsAndLeavesTheSendingToIt() {
        val recorder = started()
        val start = held.next()
        for (name in listOf("login", "home")) {
            recorder.begin(name).end()
            recorder.tickWrites()
        }
        assertEquals(
            listOf(emptyList(), listOf("login"), listOf("home")),
            queued().map { it.names() },
        )
        start.answer(Sent.Stored)
        for (name in listOf("login", "home")) {
            val sent = held.next()
            assertEquals(listOf(name), sent.batch.names())
            sent.answer(Sent.Stored)
        }
        recorder.settle()
        assertEquals("the start and the two, once each", 3, held.count)
        assertEquals(emptyList<SendBatch.Input>(), queued())
    }

    private fun SendBatch.Input.names() = operations.map { it.name }

    /**
     * A batch that vigil refused and that cannot be deleted is a disk failure: left in place, it
     * would be sent again and again.
     */
    @Test
    fun aBatchThatCannotBeDeletedIsSentOnce() {
        val sent = AtomicInteger()
        try {
            val recorder =
                started(
                    sender = {
                        dir.setWritable(false)
                        // a second send would go on without end
                        if (sent.incrementAndGet() == 1) {
                            Sent.Refused("no such release")
                        } else {
                            Sent.Later("sent again")
                        }
                    },
                )
            recorder.settle()
        } finally {
            dir.setWritable(true)
        }
        assertEquals(1, sent.get())
        val file = File(dir, dir.batchNames().single())
        assertEquals(
            listOf("vigil stopped recording: java.io.IOException: delete $file"),
            errLines(),
        )
    }

    /**
     * An answer that comes after a disk failure stopped the recorder does nothing: the batch stays
     * for the next launch, and nothing more is sent.
     */
    @Test
    fun anAnswerAfterTheRecorderStoppedDoesNothing() {
        val recorder = started()
        val start = held.next()
        recorder.reportExits { historyOf(exitOf(7, device.nowMs, reason = 4)) }
        recorder.stop(IOException("No space left on device"))
        recorder.drain(10_000)
        start.answer(Sent.Stored)
        recorder.settle()
        assertEquals(listOf(true, false), queued().map { it.launchStart })
        assertEquals(1, held.count)
        assertEquals(
            listOf("vigil stopped recording: java.io.IOException: No space left on device"),
            errLines(),
        )
    }

    /**
     * A batch that was picked and not sent yet as a disk failure stopped the recorder is not sent:
     * it stays for the next launch.
     */
    @Test
    fun aBatchPickedBeforeTheRecorderStoppedIsNotSentAfterIt() {
        val recorder = device.launch()
        val busy = CountDownLatch(1)
        device.threads.sending.execute { busy.await() }
        recorder.start()
        recorder.stop(IOException("No space left on device"))
        recorder.drain(10_000)
        busy.countDown()
        recorder.settle()
        assertEquals("the start is not sent", 0, device.sent.size)
        assertEquals(listOf(true), queued().map { it.launchStart })
    }

    /**
     * What the platform throws on the thread that sends (Android's, across IPC) stops the recorder
     * for the launch with one line, as a disk failure does, and leaves the thread to end no app: an
     * error that is no exception too, as a batch of megabytes can meet.
     */
    @Test
    fun whatIsThrownOnTheSendingThreadStopsTheRecorderWithOneLine() {
        for (thrown in listOf(SecurityException("no INTERNET"), OutOfMemoryError("a batch"))) {
            err.reset()
            val recorder = started()
            held.next().fail(thrown)
            recorder.settle()
            recorder.tickNow()
            assertEquals(listOf("vigil stopped recording: $thrown"), errLines())
        }
        assertEquals("nothing is sent after the stop", 2, held.count)
    }

    /** A failure's backoff holds for a batch sealed while the failing call was under way too. */
    @Test
    fun aFailureHoldsBackWhatWasSealedMeanwhile() {
        val recorder = started()
        val start = held.next()
        recorder.reportExits { historyOf(exitOf(7, device.nowMs, reason = 4)) }
        recorder.drain(10_000)
        start.answer(Sent.Later("offline"))
        recorder.settle()
        device.nowMs += 29_999
        recorder.tickNow()
        assertEquals("nothing is sent inside the backoff", 1, held.count)
        device.nowMs += 1
        recorder.tickWrites()
        for (pids in listOf(emptyList(), listOf(7L))) {
            val sent = held.next()
            assertEquals(pids, sent.batch.pids())
            sent.answer(Sent.Stored)
        }
        recorder.settle()
        assertEquals(3, held.count)
    }

    /** Records operation [n] and has a tick seal it: each such batch is of one size. */
    private fun Recorder.recordABatch(n: Int) {
        begin("operation $n").end()
        tickWrites()
    }

    private fun queuedNames() = queued().map { it.names() }

    /** A launch whose queue takes four batches of [recordABatch] and no fifth, its start sent. */
    private fun launchOfFourBatches(): Recorder {
        val measured = device.launch().apply { start() }
        measured.settle()
        device.answer = Sent.Later("offline")
        measured.recordABatch(0)
        measured.settle()
        val size = File(dir, dir.batchNames().single()).length()
        dir.listFiles().orEmpty().forEach(::deleteOrThrow)
        val recorder = started(queueLimit = 4 * size + size / 2)
        held.next().answer(Sent.Stored)
        recorder.settle()
        return recorder
    }

    /**
     * While a send is under way each tick still holds the queue to its limit: the oldest batches go
     * but the one being sent, which its answer alone deletes and whose bytes count, and what went
     * is recorded.
     */
    @Test
    fun aQueuePastItsLimitIsTrimmedAroundTheBatchBeingSent() {
        val recorder = launchOfFourBatches()
        recorder.recordABatch(1)
        val first = held.next()
        for (n in 2..5) recorder.recordABatch(n)
        assertEquals(
            listOf(1, 3, 4, 5).map { listOf("operation $it") },
            queuedNames(),
        )
        first.answer(Sent.Stored)
        for (n in 3..5) {
            val sent = held.next()
            assertEquals(listOf("operation $n"), sent.batch.names())
            assertEquals("the one before was deleted by its answer", n, 6 - queuedNames().size)
            sent.answer(Sent.Stored)
        }
        recorder.settle()
        recorder.tickWrites()
        val dropped = held.next()
        assertEquals(
            listOf("batches" to 1L),
            dropped.batch.dropped.map { it.what.rawValue to it.count },
        )
        dropped.answer(Sent.Stored)
        recorder.settle()
    }

    /**
     * A batch whose send failed is protected no longer: inside the backoff it goes as the oldest.
     */
    @Test
    fun aBatchWhoseSendFailedGoesWithTheOldest() {
        val recorder = launchOfFourBatches()
        recorder.recordABatch(1)
        held.next().answer(Sent.Later("offline"))
        recorder.settle()
        for (n in 2..5) recorder.recordABatch(n)
        assertEquals((2..5).map { listOf("operation $it") }, queuedNames())
        assertEquals("nothing is sent inside the backoff", 2, held.count)
    }

    /**
     * What is trimmed while a call is under way is written down at once: a kill before the answer
     * loses no count of batches that are deleted already.
     */
    @Test
    fun whatIsTrimmedDuringASendIsCountedThoughTheLaunchIsKilled() {
        val recorder = launchOfFourBatches()
        recorder.recordABatch(1)
        held.next()
        for (n in 2..5) recorder.recordABatch(n)
        device.answer = Sent.Stored
        val dropped = sentByTheNextLaunch().flatMap { it.dropped }
        assertEquals(listOf("batches" to 1L), dropped.map { it.what.rawValue to it.count })
    }

    /**
     * Nor does the count of what went push out another batch while the answer is awaited: it waits
     * until there is room for it.
     */
    @Test
    fun theCountOfWhatWentTakesNoBatchsPlace() {
        val recorder = launchOfFourBatches()
        recorder.recordABatch(1)
        held.next()
        for (n in 2..5) recorder.recordABatch(n)
        val names = queuedNames()
        repeat(10) { recorder.tickWrites() }
        assertEquals(names, queuedNames())
    }
}
