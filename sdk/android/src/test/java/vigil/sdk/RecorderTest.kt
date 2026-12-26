@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.PrintStream
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import vigil.sdk.Vigil.Severity
import vigil.sdk.api.AndroidExit
import vigil.sdk.api.ErrorSeverity
import vigil.sdk.api.LogSite

/** What a launch sends and when, and what it does as the disk or vigil fails it. */
class RecorderTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    private val device = Device(folder)

    private lateinit var recorder: Recorder

    /** After the rule has made the folder, which no property has at its own start. */
    @Before
    fun launchTheApp() {
        recorder = device.launch()
    }

    private fun info(message: String) = recorder.log(Severity.INFO, message, null, null)

    /** An operation that has ended: a record of the next batch. */
    private fun operation(name: String) = recorder.begin(name).end()

    private fun names() = device.sent.flatMap { it.operations }.map { it.name }

    /** What the lines on the device say. */
    private fun kept() = Ring(File(dir, "ring.lines")).all().lines.map { it.message }

    private val systemErr = System.err
    private val err = ByteArrayOutputStream()

    init {
        System.setErr(PrintStream(err, true))
    }

    @After
    fun restoreSystemErrAndTheFolder() {
        System.setErr(systemErr)
        dir.setWritable(true)
    }

    private fun errLines() = err.toString().lines().filter { it.isNotEmpty() }

    /** A tick's records are one batch under the launch, and a stored batch is deleted. */
    @Test
    fun aTicksRecordsAreOneBatchWithTheLaunchAndAStoredBatchIsDeleted() {
        recorder.start()
        operation("checkout")
        operation("sync")
        recorder.tickNow()
        val batch = device.withRecords().single()
        assertEquals(launchOf("219"), batch.launch)
        assertEquals(listOf("checkout", "sync"), batch.operations.map { it.name })
        assertEquals(emptyList<String>(), dir.batchNames())
        recorder.tickNow()
        assertEquals("a stored batch is deleted", 2, device.sent.size)
    }

    /**
     * A launch's first batch is its start, which goes at once and says so, whatever else the launch
     * does; no later one says it.
     */
    @Test
    fun aLaunchsFirstBatchIsItsStartAndGoesAtOnce() {
        recorder.start()
        recorder.settle()
        assertEquals("with no tick", listOf(true), device.sent.map { it.launchStart })
        operation("checkout")
        recorder.tickNow()
        val next = device.launch("220")
        next.start()
        next.settle()
        assertEquals(
            listOf(Triple("219", true, 0), Triple("219", false, 1), Triple("220", true, 0)),
            device.sent.map { Triple(it.launch.version, it.launchStart, it.records.size) },
        )
    }

    /**
     * An error is sent once a launch for each site, at the tick after it with the times the site
     * came until then; the site sends no more in the launch, and again in the next.
     */
    @Test
    fun aSiteLoggedManyTimesInOneLaunchIsOneErrorWithItsCount() {
        recorder.start()
        repeat(3) { recorder.log(Severity.ERROR, "order $it failed", null, siteAt(12)) }
        recorder.log(Severity.FATAL, "no profile", null, siteAt(30), mapOf("user" to "new"))
        recorder.log(Severity.WARN, "slow", null, null)
        recorder.settle()
        assertEquals("held until the tick", 0, device.withRecords().size)
        recorder.tickNow()
        val errors = device.withRecords().single().errors
        assertEquals(listOf("order 0 failed", "no profile"), errors.map { it.message })
        assertEquals(listOf(ErrorSeverity.error, ErrorSeverity.fatal), errors.map { it.severity })
        assertEquals(listOf(12L, 30L).map { LogSite.jvm(siteAt(it)) }, errors.map { it.site })
        assertEquals(listOf(3L, 1L), errors.map { it.count })
        assertEquals(listOf("user" to "new"), errors[1].attributes.map { it.key to it.value })

        recorder.log(Severity.ERROR, "order 3 failed", null, siteAt(12))
        recorder.tickNow()
        assertEquals("sent once a launch", 1, device.withRecords().size)
        val next = device.launch("220")
        next.start()
        next.log(Severity.ERROR, "order 4 failed", null, siteAt(12))
        next.tickNow()
        assertEquals(listOf("order 4 failed"), device.sent.last().errors.map { it.message })
    }

    /**
     * An error has the trace and the span of the operation begun last and not yet ended, whatever
     * thread logs it.
     */
    @Test
    fun anErrorIsInTheTraceOfTheOperationThatRuns() {
        recorder.start()
        fun error(line: Long) = recorder.log(Severity.ERROR, "$line", null, siteAt(line))
        error(1)
        val outer = recorder.begin("checkout")
        error(2)
        val inner = recorder.begin("pay")
        Thread { error(3) }.apply { start() }.join()
        inner.end()
        error(4)
        outer.end()
        error(5)
        recorder.tickNow()
        val ran = device.sent.flatMap { it.operations }.associateBy { it.spanID }
        val inside = device.sent.flatMap { it.errors }.map { ran[it.spanID] }
        assertEquals(listOf(null, "checkout", "pay", "checkout", null), inside.map { it?.name })
        assertEquals(
            inside.map { it?.traceID },
            device.sent.flatMap { it.errors }.map { it.traceID },
        )
    }

    /**
     * A crashing process's drain seals its errors with their counts, and a launch killed before its
     * tick leaves them on the disk: the next launch sends them as they were written.
     */
    @Test
    fun anErrorIsSentWhenTheProcessCrashesOrIsKilled() {
        device.answer = Sent.Later("offline")
        recorder.start()
        recorder.log(Severity.ERROR, "order 0 failed", null, siteAt(12))
        recorder.log(Severity.ERROR, "order 1 failed", null, siteAt(12))
        recorder.drain(5_000)
        val killed = device.launch("219")
        killed.start()
        killed.log(Severity.ERROR, "no profile", null, siteAt(30))
        // no tick, no drain: the process is killed once its thread wrote what it was given
        killed.settle()
        folder.endTheLaunch()
        device.answer = Sent.Stored
        device.sent.clear()
        device.launch("219").apply { start() }.tickNow()
        val errors = device.sent.flatMap { it.errors }.map { it.message to it.count }
        assertEquals(listOf("order 0 failed" to 2L, "no profile" to 1L), errors)
    }

    /**
     * The wait doubles from the tick's 30 s to its longest, 30 min, and every retry is the batch as
     * sealed, but for the time it is sent.
     */
    @Test
    fun aBatchVigilCannotTakeNowIsSentAgainWholeAfterEachBackoff() {
        // before start, which sends the start's batch
        device.answer = Sent.Later("unavailable")
        recorder.start()
        operation("checkout")
        recorder.tickNow()
        assertEquals(1, device.sent.size)
        val tries = mutableListOf(device.nowMs)
        for (seconds in listOf(30, 60, 120, 240, 480, 960, 1800, 1800)) {
            val before = device.sent.size
            device.nowMs += seconds * 1000L - 1
            recorder.tickNow()
            assertEquals(
                "no send 1 ms before the ${seconds}s backoff ends (failure $before)",
                before,
                device.sent.size,
            )
            device.nowMs += 1
            tries += device.nowMs
            recorder.tickNow()
            assertEquals(
                "a send when the ${seconds}s backoff ends (failure $before)",
                before + 1,
                device.sent.size,
            )
        }
        assertEquals("the time of each try", tries, sentAts())
        val first = device.sent[0]
        assertEquals(
            "every retry is the same batch, batchID included",
            setOf(first),
            device.sent.map { it.copy(sentAt = first.sentAt) }.toSet(),
        )
        assertEquals(true to 0, first.launchStart to first.records.size)
    }

    private fun sentAts() = device.sent.map { it.sentAt.toEpochMilliseconds() }

    /**
     * `sentAt` is the device's clock as each call is made, not as the batch was sealed or tried
     * before: vigil sets every time in the batch right by it, so a clock set right between two
     * tries is told as it is at the second.
     */
    @Test
    fun eachTryTellsTheClockAsTheCallIsMade() {
        device.uptimeMs = 0
        device.answer = Sent.Later("offline")
        recorder.start()
        recorder.settle()
        val first = device.nowMs
        // set back two hours, half a minute on
        device.nowMs -= 2 * 60 * 60 * 1000L
        device.uptimeMs = 30_000
        device.answer = Sent.Stored
        recorder.tickNow()
        assertEquals(listOf(first, first - 7_200_000), sentAts())
        assertEquals(1, device.sent.map { it.batchID }.toSet().size)
    }

    /**
     * The wait after a failed send is measured by the monotonic clock: the device's date set right,
     * a day back or a day on, neither holds a send up nor sends sooner.
     */
    @Test
    fun theWaitAfterAFailedSendIsNotMeasuredByTheDevicesDate() {
        val day = 24 * 60 * 60 * 1000L
        device.answer = Sent.Later("unavailable")
        for (step in listOf(-day, day)) {
            device.sent.clear()
            device.uptimeMs = 0
            val failing = device.launch()
            failing.start()
            failing.settle()
            device.nowMs += step
            device.uptimeMs = 29_999
            failing.tickNow()
            assertEquals("30 s have not passed, the date $step ms off", 1, device.sent.size)
            device.uptimeMs = 30_000
            failing.tickNow()
            assertEquals("30 s have passed, the date $step ms off", 2, device.sent.size)
        }
    }

    /**
     * A device that sleeps through the whole wait as a send fails sends no later batch before the
     * one that failed: the next call is the next tick's, and is the first batch's.
     */
    @Test
    fun aSendThatFailedIsFollowedByNoCallUntilTheNextTick() {
        device.answer = Sent.Later("offline")
        recorder.start()
        operation("checkout")
        recorder.tickNow()
        val answers = ArrayDeque(listOf<Sent>(Sent.Later("offline")))
        var uptimeMs = 0L
        val asleep =
            device.launch(
                "220",
                // 30 s pass between two readings, the whole of the first wait
                elapsedMs = {
                    uptimeMs += 30_000
                    uptimeMs
                },
                sender = { batch ->
                    device.sent += batch
                    answers.removeFirstOrNull() ?: Sent.Stored
                },
            )
        device.sent.clear()
        val calls = { device.sent.map { it.launch.version to it.records.size } }
        asleep.start()
        asleep.settle()
        assertEquals("the calls before the next tick", listOf("219" to 0), calls())
        asleep.tickNow()
        assertEquals(
            "from the first, with the start's batch, the last",
            listOf("219" to 0, "219" to 0, "219" to 1, "220" to 0),
            calls(),
        )
    }

    /**
     * A time to wait that vigil names is the wait, shorter or longer than the backoff, and never
     * longer than the longest backoff.
     */
    @Test
    fun theWaitThatVigilNamesIsTheWait() {
        for ((named, waited) in
            listOf(40_000L to 40_000L, 7L * 24 * 60 * 60 * 1000 to 30L * 60 * 1000)) {
            device.sent.clear()
            device.uptimeMs = 0
            device.answer = Sent.Later("http 429", named)
            val r = device.launch()
            r.start()
            r.settle()
            device.uptimeMs = waited - 1
            r.tickNow()
            assertEquals("not before the $waited ms", 1, device.sent.size)
            device.uptimeMs = waited
            r.tickNow()
            assertEquals("after the $waited ms", 2, device.sent.size)
        }
    }

    /**
     * Thirty small batches queued while the device was offline, and a vigil that takes twenty and
     * has the 21st wait a second: all arrive, in order, soon after that second and with no tick, as
     * the wait of a second is no backoff of half a minute.
     */
    @Test(timeout = 25_000)
    fun aQueueThatIsToldToWaitASecondArrivesSoonAfterItInOrder() {
        device.answer = Sent.Later("offline")
        recorder.start()
        recorder.settle()
        for (n in 1..29) {
            operation("operation $n")
            recorder.tickNow()
        }
        assertEquals(30, dir.batchNames().size)
        val all = CountDownLatch(30)
        val taken = mutableListOf<Boolean>()
        // the real clock, as the wait is a real one: one that a thread of the test's sets may lag
        // behind the executor's, whose wait would then end before the recorder's
        val began = System.nanoTime()
        val elapsedMs = { (System.nanoTime() - began) / 1_000_000 }
        val r =
            device.launch(
                elapsedMs = elapsedMs,
                sender = { batch ->
                    // the 21st call alone is told to wait
                    if (taken.size == 20) {
                        taken += false
                        Sent.Later("http 429: too many", 1_000)
                    } else {
                        taken += true
                        device.sent += batch
                        all.countDown()
                        Sent.Stored
                    }
                },
            )
        device.sent.clear()
        r.start()
        all.await()
        val tookMs = elapsedMs()
        assertTrue("$tookMs ms", tookMs in 1_000..15_000)
        assertEquals((1..29).map { "operation $it" }, names())
        assertEquals("one call was told to wait", 1, taken.count { !it })
    }

    /** A stored batch ends a streak of failures: the next failure's wait is the first again. */
    @Test
    fun theBackoffBeginsAnewAfterAStoredBatch() {
        device.answer = Sent.Later("offline")
        recorder.start()
        recorder.settle()
        for (seconds in listOf(30, 60)) {
            device.nowMs += seconds * 1000L
            recorder.tickNow()
        }
        assertEquals("three failures", 3, device.sent.size)
        device.answer = Sent.Stored
        device.nowMs += 120_000
        recorder.tickNow()
        device.answer = Sent.Later("offline")
        operation("checkout")
        recorder.tickNow()
        assertEquals(5, device.sent.size)
        device.nowMs += 30_000
        recorder.tickNow()
        assertEquals("30 s after the first failure of the streak", 6, device.sent.size)
    }

    /**
     * A refused batch is deleted, said in a line on the device once a launch for each reason, and
     * the ones after it are sent.
     */
    @Test
    fun aRefusedBatchIsDeletedAndSaysSo() {
        device.answer = Sent.Refused("release is required")
        recorder.start()
        recorder.settle()
        operation("checkout")
        recorder.tickNow()
        device.answer = Sent.Refused("the body is not a batch")
        operation("sync")
        recorder.tickNow()
        assertEquals("each sent once", 3, device.sent.size)
        assertEquals(emptyList<String>(), dir.batchNames())
        assertEquals(
            listOf("release is required", "the body is not a batch").map {
                "vigil.send status=refused reason=$it"
            },
            kept(),
        )
        repeat(4) { recorder.tickNow() }
        assertEquals("nothing is sent of a refusal", 3, device.sent.size)
    }

    /**
     * A disk that stops taking writes stops the recorder for the launch with one line: what is
     * logged after it is dropped, also once the disk takes writes again, and the app's calls
     * return.
     */
    @Test
    fun aDiskFailureStopsTheRecorderForTheLaunchWithOneLine() {
        recorder.start()
        operation("checkout")
        recorder.settle()
        assertEquals("the start, sent at once", 1, device.sent.size)
        dir.setWritable(false)
        recorder.tickNow()
        recorder.tickNow()
        operation("sync")
        recorder.sendLines()
        dir.setWritable(true)
        recorder.tickNow()
        assertEquals("nothing is sent after the stop", 1, device.sent.size)
        assertEquals("one line for the stop: ${errLines()}", 1, errLines().size)
        assertTrue(
            errLines().single(),
            errLines().single().startsWith("vigil stopped recording: java.io."),
        )
    }

    /** A streak of failures is said once, at its first. */
    @Test
    fun aBatchThatCannotBeSentSaysSoOncePerRunOfFailures() {
        device.answer = Sent.Later("unavailable: ingest is behind")
        recorder.start()
        recorder.tickNow()
        device.nowMs += 31_000
        recorder.tickNow()
        assertEquals(2, device.sent.size)
        val first = "vigil could not send, will retry: unavailable: ingest is behind"
        assertEquals(listOf(first), errLines())
        device.answer = Sent.Stored
        device.nowMs += 61_000
        recorder.tickNow()
        operation("checkout")
        device.answer = Sent.Later("deadline_exceeded: ")
        recorder.tickNow()
        assertEquals(
            listOf(first, "vigil could not send, will retry: deadline_exceeded: "),
            errLines(),
        )
    }

    /**
     * The install id that cannot be kept does not fail the app: it lasts for the launch, the
     * recorder says once that it stopped, and the app's calls still return.
     */
    @Test
    fun anInstallIdThatCannotBeKeptStopsTheRecorderWithOneLine() {
        val file = folder.newFile("not-a-directory")
        val own = folder.nextLaunch()
        val broken =
            Vigil.open(
                file,
                { id -> launchOf("219", installID = id) },
                { error("sent") },
                { device.nowMs },
                { device.nowMs },
                own.writing,
                own.sending,
                1,
            )
        UUID.fromString(broken.installId)
        broken.log(Severity.INFO, "op=nav to=login", null, null)
        broken.tickNow()
        assertEquals(1, errLines().size)
        assertTrue(
            errLines().single(),
            errLines().single().startsWith("vigil stopped recording: java.io."),
        )
    }

    /** A batch holds 100 records, what vigil keeps of one: the 100th seals it with no tick. */
    @Test
    fun theHundredthRecordSealsABatchWithoutWaitingForTheTick() {
        recorder.start()
        repeat(202) { operation("operation $it") }
        recorder.tickNow()
        assertEquals(listOf(100, 100, 2), device.withRecords().map { it.records.size })
        assertEquals((0 until 202).map { "operation $it" }, names())
    }

    /** A batch stays far under the limit however long the app's messages are. */
    @Test
    fun aLongMessageIsCutAndAMegabyteOfRecordsSealsABatch() {
        recorder.start()
        repeat(20) { recorder.log(Severity.ERROR, "a".repeat(100_000), null, siteAt(it.toLong())) }
        recorder.tickNow()
        val batches = device.withRecords()
        // each error has the whole ring before it, half a megabyte at the most
        assertTrue("${batches.map { it.records.size }}", batches.all { it.records.size <= 16 })
        assertEquals(20, batches.sumOf { it.errors.size })
        assertEquals(
            setOf("a".repeat(65_523) + "+34477_bytes"),
            batches.flatMap { it.errors }.map { it.message }.toSet(),
        )
    }

    /**
     * vigil takes a message's bytes, not its characters: one of three bytes each is cut to a third.
     * The line and its error both say how much went.
     */
    @Test
    fun aLongMessageIsCutByItsBytes() {
        recorder.start()
        recorder.log(Severity.ERROR, "購".repeat(30_000), null, siteAt(12))
        recorder.tickNow()
        val cut = "購".repeat(21_841) + "+24477_bytes"
        assertEquals(listOf(cut), kept())
        assertEquals(listOf(cut), device.sent.flatMap { it.errors }.map { it.message })
    }

    @Test
    fun startSchedulesTheTickEvery30Seconds() {
        class Scheduled(
            val command: Runnable,
            val initialDelay: Long,
            val delay: Long,
            val unit: TimeUnit,
        )
        val scheduled = mutableListOf<Scheduled>()
        val executor =
            object : ScheduledThreadPoolExecutor(1) {
                override fun scheduleWithFixedDelay(
                    command: Runnable,
                    initialDelay: Long,
                    delay: Long,
                    unit: TimeUnit,
                ): ScheduledFuture<*> {
                    scheduled += Scheduled(command, initialDelay, delay, unit)
                    return super.schedule({}, 0, TimeUnit.SECONDS)
                }
            }
        recorder = device.launch(own = folder.nextLaunch(writing = executor))
        recorder.start()
        operation("checkout")
        val tick = scheduled.single()
        assertEquals(listOf(30L, 30L), listOf(tick.initialDelay, tick.delay))
        assertEquals(TimeUnit.SECONDS, tick.unit)
        executor.submit(tick.command).get()
        recorder.settle()
        assertEquals("what is scheduled sends the records", listOf("checkout"), names())
    }

    /** The recorder's thread may write a line long after the app logged it. */
    @Test
    fun aLinesTimeIsWhenTheAppLoggedIt() {
        recorder.start()
        val busy = CountDownLatch(1)
        device.threads.writing.execute { busy.await() }
        val logged = device.nowMs
        info("op=nav to=login")
        device.nowMs += 5_000
        busy.countDown()
        recorder.settle()
        val line = Ring(File(dir, "ring.lines")).all().lines.single()
        assertEquals(logged, line.at.toEpochMilliseconds())
    }

    @Test
    fun drainWaitsUntilTheLinesLoggedSoFarAreOnTheDisk() {
        recorder.start()
        device.threads.writing.execute { Thread.sleep(200) }
        info("vigil.crash thread=main")
        recorder.drain(10_000)
        assertEquals(listOf("vigil.crash thread=main"), kept())
    }

    /**
     * A crashing process is not held past the timeout by a recorder that is stuck, and one line
     * says that what it logged last may be lost.
     */
    @Test(timeout = 10_000)
    fun drainReturnsAtItsTimeoutWhenTheRecorderIsBusy() {
        recorder.start()
        val busy = CountDownLatch(1)
        device.threads.writing.execute { busy.await() }
        info("vigil.crash thread=main")
        recorder.drain(50)
        assertEquals("the recorder was still busy when drain returned", 1L, busy.count)
        assertEquals(
            listOf(
                "vigil waited up to 50 ms for the lines logged to reach the disk, " +
                    "and the last may be lost: java.util.concurrent.TimeoutException",
            ),
            errLines(),
        )
        busy.countDown()
    }

    /**
     * An operation ends once: called again and again while the disk is slow, `end` gives the
     * writing thread one piece of work, as an end is outside the bound of the calls that wait.
     */
    @Test
    fun anOperationEndedManyTimesGivesTheWritingThreadOnePieceOfWork() {
        val writing = ScheduledThreadPoolExecutor(1, ThreadPoolExecutor.DiscardPolicy())
        val ending = device.launch(own = folder.nextLaunch(writing = writing))
        ending.start()
        val operation = ending.begin("checkout")
        ending.settle()
        val busy = CountDownLatch(1)
        val isHeld = CountDownLatch(1)
        writing.execute {
            isHeld.countDown()
            busy.await()
        }
        isHeld.await()
        val before = writing.queue.size
        operation.end(Vigil.Outcome.Failed(Declined.CARD))
        repeat(999) { operation.end() }
        val given = writing.queue.size - before
        busy.countDown()
        assertEquals("the pieces of work that 1,000 ends gave", 1, given)
        ending.tickNow()
        assertEquals(listOf("card"), device.sent.flatMap { it.operations }.map { it.word })
    }

    /** A crash's line is the last its process logs, and is written however much waits. */
    @Test
    fun aCrashsLineIsWrittenWhateverWaits() {
        recorder.start()
        recorder.settle()
        val busy = CountDownLatch(1)
        device.threads.writing.execute { busy.await() }
        // empty ones last, which leave no room for a line of any length
        for (line in listOf("x".repeat(1_024), "")) repeat(5_000) { info(line) }
        recorder.log(Severity.FATAL, "vigil.crash thread=main", IllegalStateException(), null)
        busy.countDown()
        recorder.settle()
        assertTrue(kept().last(), kept().last().startsWith("vigil.crash"))
    }

    private fun exit(
        pid: Long,
        atMs: Long,
        release: PlantedRelease? = PlantedRelease("218", "218"),
    ): AndroidExit = exitOf(pid, atMs, 6, release, "ACJtYWluIg==")

    private fun exitBatches() = device.sent.filter { it.exits.isNotEmpty() }

    private fun exits() = exitBatches().map { it.exits.single().exit }

    /**
     * Android returns its whole history at every launch, newest first: each record is sent once,
     * whatever its reason, oldest first, a batch of its own and at once.
     */
    @Test
    fun anExitRecordIsSentOnceInABatchOfItsOwn() {
        val now = device.nowMs
        // swiped away while in the background: an end like any other
        val swiped = exitOf(4711, now + 1_000, reason = 10).copy(importance = 400)
        recorder.start()
        recorder.reportExits { historyOf(exit(4800, now + 2_000), swiped) }
        recorder.settle()
        assertEquals(listOf(swiped, exit(4800, now + 2_000)), exits())
        val ids = exitBatches().map { UUID.fromString(it.batchID) }
        assertEquals("each batch its own id", 2, ids.toSet().size)

        val next = device.launch("220", pid = 2)
        next.start()
        val later = exit(4900, now + 3_000, release = PlantedRelease("219", "219"))
        next.reportExits { historyOf(later, exit(4800, now + 2_000), swiped) }
        next.settle()
        assertEquals(listOf(swiped, exit(4800, now + 2_000), later), exits())
    }

    /**
     * Two exit records that a launch reports together, each under a batch's limit and past it
     * together, both arrive, though vigil could not be reached at first.
     */
    @Test
    fun exitRecordsPastABatchsLimitTogetherAllArrive() {
        val trace = "A".repeat(MAX_TRACE_BYTES * 4 / 3)
        val now = device.nowMs
        device.answer = Sent.Later("offline")
        recorder.start()
        recorder.reportExits {
            historyOf(
                exit(4800, now + 2_000).copy(traceBase64 = trace),
                exit(4801, now + 3_000).copy(traceBase64 = trace),
            )
        }
        recorder.tickNow()
        assertEquals("the start, which failed", listOf(true), device.sent.map { it.launchStart })
        val kept = dir.batchNames().sumOf { File(dir, it).length() }
        assertTrue(
            "the two are past a batch's limit together: $kept bytes, want over $BATCH_LIMIT_BYTES",
            kept > BATCH_LIMIT_BYTES,
        )
        device.answer = Sent.Stored
        device.nowMs += 30_000
        recorder.tickNow()
        assertEquals(listOf(4800L, 4801L), exits().map { it.pid })
    }

    /**
     * The traces of Android's whole history, megabytes each, are not held together: a record is on
     * the disk before the next one's trace is read, oldest first, and that of one queued before is
     * never read.
     */
    @Test
    fun eachExitRecordIsQueuedBeforeTheNextOnesTraceIsRead() {
        recorder.start()
        recorder.settle()
        val queuedAtEachRead = mutableListOf<Int>()
        val history = {
            (16L downTo 1L).map { pid ->
                ExitRecord(exit(pid, device.nowMs + pid).copy(traceBase64 = null)) {
                    queuedAtEachRead += dir.batchNames().size
                    "ACJtYWluIg=="
                }
            }
        }
        recorder.reportExits(history)
        recorder.tickNow()
        assertEquals((0..15).toList(), queuedAtEachRead)
        assertEquals((1L..16L).toList(), exits().map { it.pid })
        recorder.reportExits(history)
        recorder.tickNow()
        assertEquals("read again", 16, queuedAtEachRead.size)
    }

    /**
     * What Android throws at the read must not leave the recorder's thread: it would end the app.
     */
    @Test
    fun exitRecordsAndroidRefusesToGiveAreOneLineAndTheLaunchStillRecords() {
        recorder.start()
        recorder.reportExits { throw SecurityException("no") }
        operation("checkout")
        recorder.tickNow()
        assertEquals(
            listOf("vigil could not read Android's exit records: java.lang.SecurityException: no"),
            errLines(),
        )
        assertEquals(listOf("checkout"), names())
    }

    /**
     * An Error on the recorder's thread, as the heap of an app near its limit has no room for a
     * trace, stops the recorder with one line, as a full disk does: the executor alone would keep
     * it to itself.
     */
    @Test
    fun anErrorOnTheRecordersThreadStopsTheRecorderWithOneLine() {
        recorder.start()
        recorder.settle()
        recorder.reportExits { throw OutOfMemoryError("a trace") }
        operation("checkout")
        recorder.tickNow()
        assertEquals(
            listOf("vigil stopped recording: java.lang.OutOfMemoryError: a trace"),
            errLines(),
        )
        assertEquals("nothing is sent after the stop", 1, device.sent.size)
    }

    /**
     * Android's record of a crashed process has no stack: the one kept at the crash rides in the
     * record of its pid that died after it, whatever reason Android gave, and in no older record of
     * the same pid. A kept stack waits for its record, for a day.
     */
    @Test
    fun aJavaStackJoinsTheExitRecordOfItsPid() {
        recorder.start()
        recorder.settle()
        recorder.keepCrash(4711, IllegalStateException("cart was null"))
        recorder.keepCrash(4999, IllegalStateException("its record never came"))
        val killedWhileItsCrashDialogShowed = exitOf(4711, device.nowMs + 15_000, 9)
        val anotherProcessOfThatPidBefore = exitOf(4711, device.nowMs - 60_000, 6)
        val next = device.launch("220")
        next.start()
        next.reportExits {
            historyOf(killedWhileItsCrashDialogShowed, anotherProcessOfThatPidBefore)
        }
        next.tickNow()
        val stacks =
            device.sent
                .flatMap { it.exits }
                .map { it.exit }
                .associate { it.reason to it.javaStackTrace }
        val kept = stacks[9L].orEmpty()
        assertTrue(
            kept,
            kept.startsWith(
                "java.lang.IllegalStateException: cart was null\n" + "\tat vigil.sdk.RecorderTest.",
            ),
        )
        assertEquals(
            "the older record of the same pid is another process's",
            null,
            stacks[6L],
        )
        assertEquals(
            "the stack its record took is gone; the one whose record has not come waits for it",
            listOf("crash-4999"),
            dir.names().filter { it.startsWith("crash-") },
        )

        // Android writes a record a moment after the process dies: the launch after this one reads
        // it
        val late = exitOf(4999, device.nowMs + 20_000, 4)
        val third = device.launch("220")
        third.start()
        third.reportExits {
            historyOf(late, killedWhileItsCrashDialogShowed, anotherProcessOfThatPidBefore)
        }
        third.tickNow()
        val lateStack = exits().singleOrNull { it.pid == 4999L }?.javaStackTrace.orEmpty()
        assertTrue(
            lateStack,
            lateStack.startsWith("java.lang.IllegalStateException: its record never came\n"),
        )

        // a stack no record took in a day is of a process Android kept no record of
        third.keepCrash(5000, IllegalStateException("no record"))
        device.nowMs += 24 * 60 * 60 * 1000L + 1
        val nextDay = device.launch("220")
        nextDay.start()
        nextDay.reportExits { emptyList() }
        nextDay.tickNow()
        assertEquals(emptyList<String>(), dir.names().filter { it.startsWith("crash-") })
    }

    /**
     * A time that is none, near the ends of what a Long holds, is of no crash: its stack goes, and
     * rides in no record of its pid. A minute past the least, the slack that a crash's time is
     * given is taken off with no overflow: as a time it is before every record, and its stack would
     * ride in one.
     */
    @Test
    fun aKeptStackWhoseTimeIsNoneIsDeletedAndInNoRecord() {
        val times =
            mapOf(
                4711L to Long.MIN_VALUE,
                4712L to Long.MIN_VALUE + 60_000,
                4713L to Long.MAX_VALUE,
            )
        for ((pid, time) in times) {
            File(dir, "crash-$pid").writeText("$time\njava.lang.Error")
            val next = device.launch("220")
            next.start()
            next.reportExits { historyOf(exitOf(pid, device.nowMs, 4)) }
            next.tickNow()
            assertEquals(emptyList<String>(), dir.names().filter { it.startsWith("crash-") })
        }
        assertEquals(times.keys.map { it to null }, exits().map { it.pid to it.javaStackTrace })
    }

    /** The root of a crash's chain is what its reader needs first, and it is printed last. */
    @Test
    fun aCrashsRootIsInItsRecordHoweverLongItsStack() {
        val root = IOException("the disk is full")
        val crash =
            IllegalStateException("cart was null", root).apply {
                stackTrace = Array(9_000) { StackTraceElement("a.B$it", "c", "B.kt", it) }
            }
        val before = crash.stackTraceToString().substringBefore("Caused by: ").toByteArray().size
        assertTrue(
            "the root is past the bound: after $before bytes, want over $MAX_STACK_BYTES",
            before > MAX_STACK_BYTES,
        )
        recorder.keepCrash(4711, crash)
        recorder.start()
        recorder.reportExits { historyOf(exit(4711, device.nowMs)) }
        recorder.tickNow()
        val stack = exitBatches().single().exits.single().exit.javaStackTrace.orEmpty()
        val bytes = stack.toByteArray().size
        assertTrue("$bytes bytes, want at most $MAX_STACK_BYTES", bytes <= MAX_STACK_BYTES)
        assertEquals(
            listOf("java.lang.IllegalStateException: cart was null", "\tat a.B0.c(B.kt:0)"),
            stack.lines().take(2),
        )
        assertEquals(
            "the root's line, and its first frame under it",
            "\tat ${root.stackTrace.first()}",
            stack.lineAfter("Caused by: $root"),
        )
    }

    /**
     * A crash's stack is cut once, as it is kept. This one's frames end a byte within their room,
     * which the line on the cause left out is then past: a second cut would take that line for a
     * frame, and take frames for it.
     */
    @Test
    fun aStackCutAsItWasKeptIsNotCutAgain() {
        val framesRoom = MAX_STACK_BYTES * 3 / 4 - 64
        fun frame(method: String, place: Int) = StackTraceElement("a.B", method, "B.kt", place)
        fun bytes(frame: StackTraceElement) = "\tat $frame\n".toByteArray().size
        // 66 exceptions, of which 64 and the root are kept: a frame each, and the first has the
        // rest
        val causes = (1..65).map { frame("c", 100 + it) }
        val left = framesRoom - 1 - 64 * bytes(causes[0])
        val some = List(left / 100 - 1) { frame("m".repeat(100 - bytes(frame("", 100))), 100) }
        val last = left - some.sumOf(::bytes)
        val firsts = some + frame("m".repeat(last - bytes(frame("", 100))), 100)
        val crash =
            causes
                .foldRight<StackTraceElement, Throwable?>(null) { one, cause ->
                    IllegalStateException("cause", cause).apply { stackTrace = arrayOf(one) }
                }
                .let { cause ->
                    IllegalStateException("cart was null", cause).apply {
                        stackTrace = firsts.toTypedArray()
                    }
                }
        val once = boundedStack(crash.stackTraceToString(), MAX_STACK_BYTES)
        assertEquals(
            "every frame of the first",
            firsts.size,
            once.lines().count { "(B.kt:100)" in it },
        )
        val twice = boundedStack(once, MAX_STACK_BYTES)
        assertTrue(
            "a second cut takes frames: ${once.lines().size} lines, then ${twice.lines().size}",
            twice.lines().size < once.lines().size,
        )
        recorder.keepCrash(4711, crash)
        recorder.start()
        recorder.reportExits { historyOf(exit(4711, device.nowMs)) }
        recorder.tickNow()
        val sentStack = exitBatches().single().exits.single().exit.javaStackTrace.orEmpty()
        assertEquals("its lines", once.lines().size, sentStack.lines().size)
        assertEquals(once, sentStack)
    }

    /**
     * Before Android 11 a crash's own line and its error are all that is left of it: past the bound
     * of a line's message they keep the first words of the message and the stack's root, and one
     * that fits is whole.
     */
    @Test
    fun aCrashsRootIsInItsOwnLineHoweverLongItsMessageAndItsStack() {
        val root = IOException("the disk is full")
        val short = IllegalStateException("cart was null", root)
        val long =
            IllegalStateException("cart was null", root).apply {
                stackTrace = Array(9_000) { StackTraceElement("a.B$it", "c", "B.kt", it) }
            }
        recorder.start()
        recorder.log(Severity.FATAL, "vigil.crash thread=main", short, siteAt(1))
        recorder.log(Severity.FATAL, "購".repeat(30_000), long, siteAt(2))
        recorder.tickNow()
        val messages = kept()
        assertEquals("the lines kept", 2, messages.size)
        assertEquals(messages, device.sent.flatMap { it.errors }.map { it.message })
        val (whole, cut) = messages
        assertEquals("vigil.crash thread=main\n${short.stackTraceToString()}", whole)
        val bytes = cut.toByteArray().size
        assertTrue("$bytes bytes, want at most 65536", bytes <= 64 * 1024)
        val words = cut.lines().first()
        assertTrue(words, words.startsWith("購購") && words.endsWith("_bytes"))
        assertEquals(
            listOf("java.lang.IllegalStateException: cart was null", "\tat a.B0.c(B.kt:0)"),
            cut.lines().drop(1).take(2),
        )
        assertEquals(
            "the root's line, and its first frame under it",
            "\tat ${root.stackTrace.first()}",
            cut.lineAfter("Caused by: $root"),
        )
    }

    /**
     * A crash's stack is kept by the crashing thread while the launch's own recorder thread may be
     * reading the kept stacks to forget the ones whose records came: a stack read half written was
     * taken for one that cannot be read, and deleted, and the crash's record then came with no
     * stack. A kept stack is never seen but whole.
     */
    @Test
    fun aKeptStackIsNeverReadHalfWritten() {
        val crash =
            IllegalStateException("cart was null").apply {
                stackTrace = Array(2_000) { StackTraceElement("a.B$it", "c", "B.kt", it) }
            }
        // a stack is renamed into place whole, never written into its file: writing into this
        // read-only one would fail, and a reader could meet it half written
        val kept = File(dir, "crash-4711").apply { writeText("an older stack") }
        kept.setWritable(false)
        recorder.keepCrash(4711, crash)
        assertEquals("${device.nowMs}\n${crash.stackTraceToString()}", kept.readText())

        // and the recorder thread leaves the file a stack is being written to
        File(dir, "crash-5000.tmp").writeText("")
        recorder.start()
        recorder.reportExits { emptyList() }
        recorder.tickNow()
        assertEquals(
            "a stack being written is left to its writer",
            listOf("crash-5000.tmp"),
            dir.names().filter { it.endsWith(".tmp") },
        )
    }
}
