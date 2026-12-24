@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.PrintStream
import kotlinx.serialization.serializer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.rules.Timeout
import vigil.sdk.Vigil.Severity
import vigil.sdk.api.LogLine
import vigil.sdk.api.SendRecords
import vigil.sdk.api.oneRPCRead

/**
 * What the recorder does while a call to vigil is under way, whose answer comes when the test says.
 */
class SendUnderWayTest {
    /** The test's own folder, deleted with all it holds at its end, passed or failed. */
    @get:Rule val folder: TemporaryFolder = TemporaryFolder.builder().assureDeletion().build()

    /** A call that no test answers would otherwise be waited for without end. */
    @get:Rule val timeout: Timeout = Timeout.seconds(120)

    private val dir: File
        get() = folder.root

    private val threads = mutableListOf<LaunchThreads>()
    private val held = HeldSender()

    @Volatile private var nowMs = 1_000_000L

    /**
     * A sampled launch of the app over the one directory: a second call is the next launch. It
     * keeps no settings, so it asks for them first.
     */
    private fun launch(
        pid: Long = 1,
        sender: Sender = held,
        limits: LogQueue.Limits = LogQueue.Limits.APP,
    ): Recorder {
        val own = LaunchThreads()
        threads += own
        return Recorder(
            dir,
            launchOf("219"),
            sender,
            { nowMs },
            { nowMs },
            own.writing,
            own.sending,
            pid,
            null,
            null,
            limits,
        )
    }

    private val systemErr = System.err
    private val err = ByteArrayOutputStream()

    init {
        System.setErr(PrintStream(err, true))
    }

    @After
    fun restoreSystemErrAndEndTheLaunches() {
        System.setErr(systemErr)
        threads.forEach { it.end() }
    }

    private fun errLines() = err.toString().lines().filter { it.isNotEmpty() }

    /** The batches in the folder, as a send would read them. */
    private fun queued(): List<SendRecords.Input> {
        val queue = LogQueue(dir, noLimits)
        return queue.batches().map { checkNotNull(queue.read(it)) }
    }

    /**
     * Ends the launch as its process dies, the call under way unanswered, and returns what the next
     * launch sends.
     */
    private fun sentByTheNextLaunch(): List<SendRecords.Input> {
        threads.last().end()
        val sent = mutableListOf<SendRecords.Input>()
        val next =
            launch(
                pid = 2,
                sender =
                    senderOf { batch ->
                        sent += batch
                        storedAtOne
                    },
            )
        next.start()
        next.tickNow()
        return sent
    }

    /**
     * A crash's line is on the disk as its drain returns, whatever is being sent, and before
     * Android 11 its logged error with it, the one report such a crash leaves. The wait here is
     * longer than the crash handler's, so a slow machine fails nothing.
     */
    @Test
    fun aCrashWhileASendIsUnderWayIsSentByTheNextLaunch() {
        val crashing = launch()
        crashing.start()
        held.next()
        val e = IllegalStateException("cart was null")
        val site = Vigil.crashSiteOf(e, exitRecords = false)
        crashing.log(Severity.FATAL, "vigil.crash thread=main", e, site)
        crashing.drain(10_000)
        val sent = sentByTheNextLaunch()
        assertEquals(
            listOf("vigil.crash thread=main"),
            sent.flatMap { it.logs }.map { it.message.lines().first() },
        )
        assertEquals(
            listOf("vigil.crash thread=main"),
            sent.flatMap { it.loggedErrors }.map { it.message },
        )
    }

    /**
     * An operation begun while a send is under way is a failure at the next start, one ended none.
     */
    @Test
    fun anOperationBegunWhileASendIsUnderWayIsOnTheDisk() {
        val killed = launch()
        killed.start()
        held.next()
        killed.begin("checkout", emptyMap())
        killed.begin("sync", emptyMap()).end()
        killed.drain(10_000)
        assertEquals(
            listOf("sync" to null, "checkout" to "not ended"),
            sentByTheNextLaunch().flatMap { it.operations }.map { it.name to it.reason },
        )
    }

    /**
     * An exit record reported while a send is under way is on the disk before the answer, and goes
     * after it with no tick in between.
     */
    @Test
    fun anExitReportedWhileASendIsUnderWayIsOnTheDiskAndGoesAfterIt() {
        val recorder = launch()
        recorder.start()
        val ask = held.next()
        recorder.reportExits { historyOf(exitOf(7, nowMs, reason = 4)) }
        recorder.drain(10_000)
        assertEquals(listOf(emptyList(), listOf(7L)), queued().map { b -> b.exits.map { it.pid } })
        ask.answer(storedAtOne)
        val start = held.next()
        assertEquals(true, start.batch?.launchStart)
        start.answer(storedAtOne)
        val exit = held.next()
        assertEquals(listOf(7L), exit.batch?.exits?.map { it.pid })
        exit.answer(storedAtOne)
        recorder.settle()
        assertEquals(emptyList<SendRecords.Input>(), queued())
    }

    /**
     * One call at a time: a tick while one is under way makes its batch and leaves the sending to
     * the call, whose answer alone deletes the file it sent; no batch is sent twice.
     */
    @Test
    fun aTickWhileASendIsUnderWaySealsAndLeavesTheSendingToIt() {
        val recorder = launch()
        recorder.start()
        held.next().answer(storedAtOne)
        val start = held.next()
        for (message in listOf("nav login", "nav home")) {
            recorder.log(Severity.INFO, message, null, null)
            recorder.tickWrites()
        }
        assertEquals(
            listOf(emptyList(), listOf("nav login"), listOf("nav home")),
            queued().map { b -> b.logs.map { it.message } },
        )
        start.answer(storedAtOne)
        for (message in listOf("nav login", "nav home")) {
            val sent = held.next()
            assertEquals(listOf(message), sent.batch?.logs?.map { it.message })
            sent.answer(storedAtOne)
        }
        recorder.settle()
        assertEquals("the settings, the start and the two lines, once each", 4, held.count)
        assertEquals(emptyList<SendRecords.Input>(), queued())
    }

    /**
     * A batch that vigil refused and that cannot be deleted is a disk failure: left in place, it
     * would be sent again and again.
     */
    @Test
    fun aBatchThatCannotBeDeletedIsSentOnce() {
        var sent = 0
        val sender = senderOf {
            dir.setWritable(false)
            sent++
            // a second send would go on without end
            if (sent == 1) Sent.Refused("no such release") else Sent.Later("sent again")
        }
        val recorder = launch(sender = sender)
        try {
            recorder.start()
            recorder.settle()
        } finally {
            dir.setWritable(true)
        }
        assertEquals(1, sent)
        assertEquals(
            listOf("vigil stopped recording: java.io.IOException: delete ${queuedFile()}"),
            errLines().filter { it.startsWith("vigil stopped") },
        )
    }

    private fun queuedFile() = File(dir, dir.names().single { it.endsWith(".batch") })

    /**
     * An answer that comes after a disk failure stopped the recorder does nothing: the batch stays
     * for the next launch, no settings are kept and nothing more is sent.
     */
    @Test
    fun anAnswerAfterTheRecorderStoppedDoesNothing() {
        val recorder = launch()
        recorder.start()
        held.next().answer(storedAtOne)
        val start = held.next()
        recorder.reportExits { historyOf(exitOf(7, nowMs, reason = 4)) }
        recorder.stop(IOException("No space left on device"))
        recorder.drain(10_000)
        start.answer(Sent.Stored(settingsOf(0.5)))
        recorder.settle()
        assertEquals(listOf(true, false), queued().map { it.launchStart })
        assertEquals(
            "the settings call's answer, before the stop",
            1.0,
            KeptSettings.read(dir)?.settings?.rate,
        )
        assertEquals(2, held.count)
        assertEquals(
            listOf(
                "vigil kept the settings it asked for: rate=1.0 threshold=error",
                "vigil stopped recording: java.io.IOException: No space left on device",
            ),
            errLines(),
        )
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
            val recorder = launch()
            recorder.start()
            held.next().fail(thrown)
            recorder.settle()
            recorder.tickNow()
            assertEquals(listOf("vigil stopped recording: $thrown"), errLines())
        }
        assertEquals("nothing is sent after the stop", 2, held.count)
    }

    /**
     * A failure's backoff holds for the settings call and the batches alike, one sealed while the
     * failing call was under way too.
     */
    @Test
    fun aSettingsCallThatFailsHoldsBackItselfAndTheBatches() {
        val recorder = launch()
        recorder.start()
        val ask = held.next()
        recorder.reportExits { historyOf(exitOf(7, nowMs, reason = 4)) }
        recorder.drain(10_000)
        ask.answer(Sent.Later("offline"))
        recorder.settle()
        nowMs += 29_999
        recorder.tickNow()
        assertEquals("nothing is sent inside the backoff", 1, held.count)
        nowMs += 1
        recorder.tickWrites()
        val again = held.next()
        assertEquals("the settings call again", null, again.batch)
        again.answer(storedAtOne)
        for (pids in listOf(emptyList(), listOf(7L))) {
            val sent = held.next()
            assertEquals(pids, sent.batch?.exits?.map { it.pid })
            sent.answer(storedAtOne)
        }
        recorder.settle()
        assertEquals(4, held.count)
    }

    /** Logs line [n], which makes a batch of about 2 KB, and has a tick seal it. */
    private fun Recorder.logABatch(n: Int) {
        log(Severity.INFO, "line $n $filler", null, null)
        tickWrites()
    }

    /** The lines of each batch in the folder, without what fills them. */
    private fun queuedLines() = queued().map { it.lines() }

    private fun SendRecords.Input.lines() = logs.map { it.message.removeSuffix(" $filler") }

    /** A launch whose queue takes four batches of [logABatch] and no fifth, its start sent. */
    private fun launchOfFourBatches(): Recorder {
        val recorder = launch(limits = fourBatches)
        recorder.start()
        repeat(2) { held.next().answer(storedAtOne) }
        recorder.settle()
        return recorder
    }

    /**
     * While a send is under way each tick still holds the queue to its limit: the oldest batches go
     * but the one being sent, which its answer alone deletes and whose bytes count, and a line says
     * what went.
     */
    @Test
    fun aQueuePastItsLimitIsTrimmedAroundTheBatchBeingSent() {
        val recorder = launchOfFourBatches()
        recorder.logABatch(1)
        val first = held.next()
        for (n in 2..5) recorder.logABatch(n)
        assertEquals(
            listOf(listOf("line 1"), listOf("line 3"), listOf("line 4"), listOf("line 5")),
            queuedLines(),
        )
        recorder.logABatch(6)
        val full = "vigil.queue status=full dropped_lines=1 dropped_payloads=0 dropped_starts=0"
        assertEquals(
            listOf(listOf("line 1"), listOf("line 4"), listOf("line 5"), listOf(full, "line 6")),
            queuedLines(),
        )
        first.answer(storedAtOne)
        for (lines in listOf(listOf("line 4"), listOf("line 5"), listOf(full, "line 6"))) {
            val sent = held.next()
            assertEquals(lines, sent.batch?.lines())
            assertEquals("the one before was deleted by its answer", lines, queuedLines().first())
            sent.answer(storedAtOne)
        }
        recorder.settle()
    }

    /**
     * A batch whose send failed is protected no longer: inside the backoff it goes as the oldest.
     */
    @Test
    fun aBatchWhoseSendFailedGoesWithTheOldest() {
        val recorder = launchOfFourBatches()
        recorder.logABatch(1)
        held.next().answer(Sent.Later("offline"))
        recorder.settle()
        for (n in 2..5) recorder.logABatch(n)
        assertEquals((2..5).map { listOf("line $it") }, queuedLines())
        assertEquals("nothing is sent inside the backoff", 3, held.count)
    }

    /**
     * A queue that launches ended before their first answer left past its limit is held to it by
     * the start's own tick, before vigil answers anything.
     */
    @Test
    fun aQueueLeftPastItsLimitIsTrimmedAtTheStart() {
        val before = LogQueue(dir, noLimits)
        before.open(launchOf("218").copy(sampled = true), nowMs = nowMs, pid = 1)
        before.batches().single().delete()
        for (n in 1..6) {
            before.append(lineOf("line $n $filler"))
            before.seal()
        }
        val recorder = launch(pid = 2, limits = fourBatches)
        recorder.start()
        assertEquals("the settings call, which nothing has answered", null, held.next().batch)
        // apart, as a batch's name has the millisecond it was sealed in, which may be one for both
        val (starts, lines) = queued().partition { it.launchStart }
        assertEquals("the launch's own start", 1, starts.size)
        assertEquals((3..6).map { listOf("line $it") }, lines.map { it.lines() })
        assertEquals(
            listOf("vigil.queue status=full dropped_lines=2 dropped_payloads=0 dropped_starts=0"),
            File(dir, "current.lines").readLines().map { line ->
                oneRPCRead(line, serializer<LogLine>(), "a line").message
            },
        )
    }

    private companion object {
        /** What carries a line to about 2 KB as a batch. */
        val filler = "x".repeat(1_500)
        val fourBatches = LogQueue.Limits(batch = 4_096, queue = 9_000)
    }
}
