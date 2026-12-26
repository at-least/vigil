@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import vigil.sdk.Vigil.Severity

/** The lines that stay on the device, and go with a problem or as the app asks for it. */
class LinesTest {
    @get:Rule val folder = LaunchFolder()

    private val device = Device(folder)

    private fun started(pid: Long = 1, version: String = "219") =
        device.launch(version, pid).apply { start() }

    private fun Recorder.info(vararg messages: String) {
        for (message in messages) log(Severity.INFO, message, null, null)
    }

    /** A line under `ERROR` is sent by nothing but a problem after it and `sendLines`. */
    @Test
    fun aLineStaysOnTheDevice() {
        val r = started()
        r.info("opened the cart")
        r.log(Severity.WARN, "slow", null, null)
        r.begin("checkout").end()
        r.begin("coupon").end(Vigil.Outcome.Refused(Declined.CARD))
        r.tickNow()
        val operations = device.sent.flatMap { it.operations }
        assertEquals(listOf(0, 0), operations.map { it.before.size })
        assertEquals("the two alone", 2, device.sent.sumOf { it.records.size })
    }

    /**
     * An error and a failed operation go with the 50 lines before them, those of the launch before
     * among them where this one logged fewer, and without the error's own.
     */
    @Test
    fun anErrorAndAFailedOperationGoWithTheFiftyLinesBeforeThem() {
        started().apply {
            for (n in 1..60) info("before $n")
            settle()
        }
        val r = started(pid = 2)
        r.info("opened the cart")
        r.log(Severity.ERROR, "card declined", null, siteAt(12))
        r.info("shown")
        r.begin("checkout").end(Vigil.Outcome.Failed(Declined.CARD))
        r.info("after both")
        r.tickNow()
        val (batch) = device.withRecords()
        val error = batch.errors.single().before.map { it.message }
        assertEquals((12..60).map { "before $it" } + "opened the cart", error)
        val failed = batch.operations.single().before.map { it.message }
        assertEquals(
            (14..60).map { "before $it" } + listOf("opened the cart", "card declined", "shown"),
            failed,
        )
    }

    /**
     * An exit record goes with the last 50 lines of the launch that ended, under it, though the
     * launch that reads the record has logged meanwhile; one of an older process, whose lines are
     * not known, goes with none.
     */
    @Test
    fun anExitGoesWithTheLinesOfTheLaunchThatEnded() {
        started(version = "218").apply {
            info("of an older launch")
            settle()
        }
        val ended = started(pid = 2)
        for (n in 1..60) ended.info("ended $n")
        ended.settle()
        val r = started(pid = 3, version = "220")
        r.info("of the launch that reads it")
        r.reportExits {
            historyOf(
                exitOf(2, device.nowMs, reason = 4),
                exitOf(1, device.nowMs - 9, reason = 4),
            )
        }
        r.settle()
        val (older, last) = device.sent.filter { it.exits.isNotEmpty() }
        assertEquals(1L to 0, older.exits.single().let { it.exit.pid to it.before.size })
        assertEquals("220", older.launch.version)
        assertEquals(2L, last.exits.single().exit.pid)
        assertEquals("219", last.launch.version)
        val before = last.exits.single().before.map { it.message }
        assertEquals((11..60).map { "ended $it" }, before)
    }

    /** A launch that logged nothing has no line before its end, and none of the one before it. */
    @Test
    fun anExitOfALaunchThatLoggedNothingHasNoLines() {
        started().apply {
            info("of the launch before")
            settle()
        }
        started(pid = 2).settle()
        val r = started(pid = 3)
        r.reportExits { historyOf(exitOf(2, device.nowMs, reason = 4)) }
        r.settle()
        val exit = device.sent.flatMap { it.exits }.single()
        assertEquals(emptyList<String>(), exit.before.map { it.message })
    }

    /**
     * `sendLines` sends every line on the device, those of the launches before among them, at once
     * and alone in its batch: what was recorded beside it waits for its tick.
     */
    @Test
    fun theLinesGoAloneInTheirBatchAndAtOnce() {
        started().apply {
            info("yesterday")
            settle()
        }
        val r = started(pid = 2, version = "220")
        r.info("today")
        r.begin("checkout").end()
        r.sendLines()
        r.settle()
        val batch = device.withRecords().single()
        assertEquals(1, batch.records.size)
        val lines = batch.lines.single()
        assertEquals(listOf("yesterday", "today"), lines.lines.map { it.message })
        assertEquals(0L, lines.leftOut)
        assertEquals(device.nowMs, lines.at.toEpochMilliseconds())
        assertEquals("220", batch.launch.version)
        r.tickNow()
        assertEquals(listOf("checkout"), device.sent.last().operations.map { it.name })
    }

    /** Each of the lines on the device goes, however many: a full ring is one batch. */
    @Test
    fun aFullRingGoesWhole() {
        val r = started()
        repeat(4_000) { r.info("line $it ${"x".repeat(300)}") }
        r.sendLines()
        r.settle()
        val sent = device.withRecords().single().lines.single().lines
        assertEquals(Ring(File(folder.root, "ring.lines")).all().lines, sent)
        assertTrue("${sent.size} lines", sent.size > 1_000)
        assertEquals("line 3999", sent.last().message.substringBefore(" x"))
    }

    /**
     * Offline the lines wait as any batch does. Asked for twice, the later batch, which holds the
     * lines of the earlier too, takes its place, and nothing is counted as thrown away.
     */
    @Test
    fun linesThatWaitGiveTheirPlaceToNewerOnes() {
        device.answer = Sent.Later("offline")
        val r = started()
        r.info("first")
        r.sendLines()
        r.begin("checkout").end()
        r.tickNow()
        r.info("second")
        r.sendLines()
        r.settle()
        assertEquals("nothing but the start was tried", 0, device.withRecords().size)
        device.sent.clear()
        device.answer = Sent.Stored
        device.nowMs += 30_000
        r.tickNow()
        r.tickNow()
        assertEquals(
            listOf(listOf("first", "second")),
            device.sent.flatMap { it.lines }.map { sent -> sent.lines.map { it.message } },
        )
        assertEquals(listOf("checkout"), device.sent.flatMap { it.operations }.map { it.name })
        assertEquals(0, device.sent.sumOf { it.dropped.size })
    }

    /** Lines whose send is under way stay as it ends, and the newer go after them. */
    @Test
    fun linesBeingSentAreLeftToTheirAnswer() {
        val held = HeldSender()
        val r = device.launch(sender = held).apply { start() }
        held.next().answer(Sent.Stored)
        r.info("first")
        r.sendLines()
        val first = held.next()
        r.sendLines()
        r.drain(10_000)
        assertEquals(2, folder.root.batchNames().size)
        first.answer(Sent.Stored)
        held.next().answer(Sent.Stored)
        r.settle()
        assertEquals(0, folder.root.batchNames().size)
    }

    /** With no line on the device nothing is sent. */
    @Test
    fun noLinesSendNothing() {
        val r = started()
        r.sendLines()
        r.tickNow()
        assertEquals("the start alone", listOf(true), device.sent.map { it.launchStart })
    }

    /** Lines whose send failed give their place to newer ones that were asked for meanwhile. */
    @Test
    fun linesWhoseSendFailedGiveTheirPlaceToNewerOnes() {
        val held = HeldSender()
        val r = device.launch(sender = held).apply { start() }
        held.next().answer(Sent.Stored)
        r.info("first")
        r.sendLines()
        val first = held.next()
        r.info("second")
        r.sendLines()
        r.drain(10_000)
        first.answer(Sent.Later("offline"))
        r.settle()
        val queue = BatchQueue(folder.root, Long.MAX_VALUE)
        val waiting = queue.batches().map { checkNotNull(queue.read(it, device.nowMs)).sentAt(0) }
        assertEquals(
            listOf(listOf("first", "second")),
            waiting.flatMap { it.lines }.map { sent -> sent.lines.map { it.message } },
        )
    }
}
