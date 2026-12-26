@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.PrintStream
import java.util.Locale
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import kotlin.time.Instant
import kotlinx.serialization.serializer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import vigil.sdk.Vigil.Severity
import vigil.sdk.api.AndroidExit
import vigil.sdk.api.JVMFrame
import vigil.sdk.api.JVMSite
import vigil.sdk.api.LogLine
import vigil.sdk.api.LogSeverity
import vigil.sdk.api.LogSite
import vigil.sdk.api.OneRPCJson
import vigil.sdk.api.SendRecords

class RecorderTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    /** What the launches sent: the thread of each that sends adds to it. */
    private val sent = CopyOnWriteArrayList<SendRecords.Input>()

    @Volatile private var answer: Sent = storedAtOne

    @Volatile private var nowMs = 1_000_000L

    /** The monotonic clock of the launches that a test gives it. */
    @Volatile private var uptimeMs = 0L

    /** The threads of the last launch. */
    private lateinit var threads: LaunchThreads

    /**
     * A launch of the app over the one directory: a second call is the next launch, which ends the
     * one before.
     */
    private fun launch(
        version: String,
        own: LaunchThreads = folder.nextLaunch(),
        elapsedMs: () -> Long = { nowMs },
        limits: LogQueue.Limits = LogQueue.Limits.APP,
        answerNext: () -> Sent = { answer },
    ): Recorder {
        threads = own
        return Recorder(
            dir,
            launchOf(version).copy(deviceModel = "M511CD", installID = INSTALL),
            senderOf { batch ->
                sent += batch
                answerNext()
            },
            { nowMs },
            elapsedMs,
            own.writing,
            own.sending,
            PID,
            null,
            null,
            limits,
        )
    }

    private lateinit var recorder: Recorder

    /** After the rule has made the folder, which no property has at its own start. */
    @Before
    fun launchTheApp() {
        recorder = launch("219")
    }

    private fun SendRecords.Input.messages() = logs.map { it.message }

    /** What was sent of the launches' lines: every launch's first batch, its start, left out. */
    private fun lineBatches() = sent.filter { it.logs.isNotEmpty() }

    private fun info(message: String) = recorder.log(Severity.INFO, message, null, null)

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

    /**
     * What went wrong: a first launch's line that its settings are kept, SamplingTest's, left out.
     */
    private fun errLines() =
        err.toString().lines().filter {
            it.isNotEmpty() && !it.startsWith("vigil kept the settings it asked for: ")
        }

    @Test
    fun aTicksLinesAreOneBatchWithTheLaunchAndAStoredBatchIsDeleted() {
        recorder.start()
        info("op=app action=start")
        recorder.log(
            Severity.WARN,
            "op=http status=fail path=/v3",
            IllegalStateException("offline"),
            null,
        )
        recorder.tickNow()
        val batch = lineBatches().single()
        assertEquals(INSTALL, batch.launch.installID)
        assertEquals("M511CD", batch.launch.deviceModel)
        assertEquals("219", batch.launch.version)
        assertEquals(listOf(LogSeverity.info, LogSeverity.warn), batch.logs.map { it.severity })
        assertEquals("op=app action=start", batch.logs[0].message)
        assertEquals(Instant.fromEpochMilliseconds(1_000_000L), batch.logs[0].at)
        val failure = batch.logs[1].message
        assertTrue(
            failure,
            failure.startsWith(
                "op=http status=fail path=/v3\njava.lang.IllegalStateException: offline",
            ),
        )
        recorder.tickNow()
        assertEquals("a stored batch is deleted", 2, sent.size)
    }

    /**
     * A line with a site is also a logged error, sent once a launch for each site in a batch of its
     * own, at the tick after it with the times the site came until then; every call is a line too,
     * and the site sends no more in the launch.
     */
    @Test
    fun aSiteLoggedManyTimesInOneLaunchIsOneEvent() {
        recorder.start()
        val pay = JVMSite(listOf(JVMFrame("shop.Checkout", "pay", "Checkout.kt", 12)))
        val load = JVMSite(listOf(JVMFrame("shop.Checkout", "load", "Checkout.kt", 30)))
        repeat(3) { recorder.log(Severity.ERROR, "order $it failed", null, pay) }
        recorder.log(Severity.FATAL, "no profile", null, load)
        recorder.log(Severity.WARN, "slow", null, null)
        recorder.tickNow()
        val logged = sent.flatMap { it.loggedErrors }
        assertEquals(listOf("order 0 failed", "no profile"), logged.map { it.message })
        assertEquals(listOf(LogSeverity.error, LogSeverity.fatal), logged.map { it.severity })
        assertEquals(listOf(LogSite.jvm(pay), LogSite.jvm(load)), logged.map { it.site })
        assertEquals(listOf(3L, 1L), logged.map { it.count })
        val ownBatches = sent.filter { it.loggedErrors.isNotEmpty() }
        assertEquals(listOf(1, 1), ownBatches.map { it.reports.size + it.logs.size })
        assertEquals(5, sent.flatMap { it.logs }.size)

        recorder.log(Severity.ERROR, "order 3 failed", null, pay)
        recorder.tickNow()
        assertEquals("sent once a launch", 2, sent.flatMap { it.loggedErrors }.size)
    }

    /**
     * A crashing process's drain makes its held logged errors batches with their counts, and a
     * launch killed before its tick leaves them held: the next launch sends them as they were
     * written.
     */
    @Test
    fun aHeldLoggedErrorIsSentWhenTheProcessCrashesOrIsKilled() {
        answer = Sent.Later("offline")
        recorder.start()
        val pay = JVMSite(listOf(JVMFrame("shop.Checkout", "pay", "Checkout.kt", 12)))
        recorder.log(Severity.ERROR, "order 0 failed", null, pay)
        recorder.log(Severity.ERROR, "order 1 failed", null, pay)
        recorder.drain(5_000)
        folder.endTheLaunch()
        val load = JVMSite(listOf(JVMFrame("shop.Checkout", "load", "Checkout.kt", 30)))
        val killed = launch("219")
        killed.start()
        killed.log(Severity.ERROR, "no profile", null, load)
        killed.log(Severity.ERROR, "no profile again", null, load)
        // no tick, no drain: the process is killed once its thread wrote what it was given
        killed.settle()
        folder.endTheLaunch()
        answer = storedAtOne
        val next = launch("219")
        next.start()
        next.tickNow()
        val logged = sent.flatMap { it.loggedErrors }.map { it.message to it.count }.toSet()
        assertEquals(setOf("order 0 failed" to 2L, "no profile" to 1L), logged)
    }

    /**
     * The wait doubles from the tick's 30 s to its longest, 30 min, and every retry is the batch as
     * sealed.
     */
    @Test
    fun aBatchVigilCannotTakeNowIsSentAgainWholeAfterEachBackoff() {
        // before start, which sends the start's batch
        answer = Sent.Later("unavailable")
        recorder.start()
        info("op=nav to=login")
        recorder.tickNow()
        assertEquals(1, sent.size)
        for (seconds in listOf(30, 60, 120, 240, 480, 960, 1800, 1800)) {
            val before = sent.size
            nowMs += seconds * 1000L - 1
            recorder.tickNow()
            assertEquals(
                "no send 1 ms before the ${seconds}s backoff ends (failure $before)",
                before,
                sent.size,
            )
            nowMs += 1
            recorder.tickNow()
            assertEquals(
                "a send when the ${seconds}s backoff ends (failure $before)",
                before + 1,
                sent.size,
            )
        }
        assertEquals(
            "every retry is the same batch, batchID included",
            setOf(sent[0]),
            sent.toSet(),
        )
        assertEquals(true to emptyList<LogLine>(), sent[0].launchStart to sent[0].logs)
    }

    /**
     * The wait after a failed send is measured by the monotonic clock: the device's date set right,
     * a day back or a day on, neither holds a send up nor sends sooner.
     */
    @Test
    fun theWaitAfterAFailedSendIsNotMeasuredByTheDevicesDate() {
        val day = 24 * 60 * 60 * 1000L
        answer = Sent.Later("unavailable")
        for (step in listOf(-day, day)) {
            sent.clear()
            uptimeMs = 0
            val failing = launch("219", elapsedMs = { uptimeMs })
            failing.start()
            failing.settle()
            nowMs += step
            uptimeMs = 29_999
            failing.tickNow()
            assertEquals("30 s have not passed, the date $step ms off", 1, sent.size)
            uptimeMs = 30_000
            failing.tickNow()
            assertEquals("30 s have passed, the date $step ms off", 2, sent.size)
        }
    }

    /**
     * A device that sleeps through the whole wait as a send fails sends no later batch before the
     * one that failed: the next call is the next tick's, and is the first batch's.
     */
    @Test
    fun aSendThatFailedIsFollowedByNoCallUntilTheNextTick() {
        plantBatch(1, lines = 1, bytes = 1_000, letter = 'a')
        plantBatch(2, lines = 1, bytes = 1_000, letter = 'b')
        val answers = ArrayDeque(listOf<Sent>(Sent.Later("offline")))
        val asleep =
            launch(
                "219",
                // 30 s pass between two readings, the whole of the first wait
                elapsedMs = {
                    uptimeMs += 30_000
                    uptimeMs
                },
                answerNext = { answers.removeFirstOrNull() ?: storedAtOne },
            )
        val calls = { sent.map { batch -> batch.messages().joinToString { it.take(1) } } }
        asleep.start()
        asleep.settle()
        assertEquals("the calls before the next tick", listOf("a"), calls())
        asleep.tickNow()
        assertEquals("with the start's batch, the last", listOf("a", "a", "b", ""), calls())
    }

    /** A refused batch is deleted, said in a warn line once a launch for each reason. */
    @Test
    fun aRefusedBatchIsDeletedAndSaysSo() {
        val refused = "vigil.send status=refused reason=release is required"
        // the start's batch, sent at start
        answer = Sent.Refused("release is required")
        recorder.start()
        recorder.settle()
        answer = storedAtOne
        info("op=nav to=login")
        recorder.tickNow()
        // a batch of lines, refused for another reason
        answer = Sent.Refused("the body is not a batch")
        info("op=nav to=home")
        recorder.tickNow()
        answer = storedAtOne
        recorder.tickNow()
        assertEquals(4, sent.size)
        assertEquals(listOf(refused, "op=nav to=login"), sent[1].messages())
        assertEquals(
            listOf("vigil.send status=refused reason=the body is not a batch"),
            sent[3].messages(),
        )
        assertEquals(LogSeverity.warn, sent[3].logs.single().severity)
    }

    /**
     * A launch vigil refuses every batch of sends its refusal's line once: said at every refusal,
     * the line's own batch would be refused in turn, and sent again at every tick.
     */
    @Test
    fun aLaunchVigilRefusesStopsSending() {
        answer = Sent.Refused("release is required")
        recorder.start()
        recorder.settle()
        repeat(4) { recorder.tickNow() }
        assertEquals("the start's batch, then its refusal's line", 2, sent.size)
    }

    /**
     * A disk that stops taking writes stops the recorder for the launch with one line: the lines
     * logged after it are dropped, also once the disk takes writes again, and the app's calls
     * return.
     */
    @Test
    fun aDiskFailureStopsTheRecorderForTheLaunchWithOneLine() {
        recorder.start()
        info("op=nav to=login")
        recorder.settle()
        assertEquals("the start, sent at once", 1, sent.size)
        dir.setWritable(false)
        recorder.tickNow()
        recorder.tickNow()
        info("op=nav to=home")
        dir.setWritable(true)
        recorder.tickNow()
        assertEquals("nothing is sent after the stop", emptyList<SendRecords.Input>(), sent.drop(1))
        assertEquals("one line for the stop: ${errLines()}", 1, errLines().size)
        assertTrue(
            errLines().single(),
            errLines().single().startsWith("vigil stopped recording: java.io."),
        )
    }

    @Test
    fun aBatchThatCannotBeSentSaysSoOncePerRunOfFailures() {
        answer = Sent.Later("unavailable: ingest is behind")
        recorder.start()
        info("op=nav to=login")
        recorder.tickNow()
        nowMs += 31_000
        recorder.tickNow()
        assertEquals(2, sent.size)
        assertEquals(
            listOf("vigil could not send, will retry: unavailable: ingest is behind"),
            errLines(),
        )
        answer = storedAtOne
        nowMs += 61_000
        recorder.tickNow()
        info("op=nav to=home")
        answer = Sent.Later("deadline_exceeded: ")
        recorder.tickNow()
        assertEquals(
            listOf(
                "vigil could not send, will retry: unavailable: ingest is behind",
                "vigil could not send, will retry: deadline_exceeded: ",
            ),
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
        val launch = { id: String, _: Sampling -> launchOf("219", installID = id) }
        val broken =
            Vigil.open(
                file,
                launch,
                senderOf { error("sent") },
                { nowMs },
                { nowMs },
                own.writing,
                own.sending,
                PID,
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

    @Test
    fun the500thLineSealsABatchWithoutWaitingForTheTick() {
        recorder.start()
        repeat(502) { info("line $it") }
        recorder.tickNow()
        assertEquals(listOf(500, 2), lineBatches().map { it.logs.size })
        assertEquals((0 until 502).map { "line $it" }, sent.flatMap { it.messages() })
    }

    /** A batch stays far under the limit however long the app's lines are. */
    @Test
    fun aLongLineIsCutAndAMegabyteOfLinesSealsABatch() {
        recorder.start()
        repeat(20) { info("a".repeat(100_000)) }
        recorder.tickNow()
        val batches = lineBatches()
        assertEquals(
            "each line cut to its 64 KiB, a batch sealed once past 1 MiB",
            listOf(16, 4),
            batches.map { it.logs.size },
        )
        assertEquals(
            setOf("a".repeat(65_523) + "+34477_bytes"),
            batches.flatMap { it.messages() }.toSet(),
        )
    }

    /**
     * vigil takes a message's bytes, not its characters: one of three bytes each is cut to a third.
     * The line and its logged error both say how much went.
     */
    @Test
    fun aLongMessageIsCutByItsBytes() {
        recorder.start()
        val pay = JVMSite(listOf(JVMFrame("shop.Checkout", "pay", "Checkout.kt", 12)))
        recorder.log(Severity.ERROR, "購".repeat(30_000), null, pay)
        recorder.tickNow()
        val cut = "購".repeat(21_841) + "+24477_bytes"
        assertEquals(listOf(cut), lineBatches().flatMap { it.messages() })
        assertEquals(listOf(cut), sent.flatMap { it.loggedErrors }.map { it.message })
    }

    /**
     * Every launch seals its first batch as its start, whatever else it does, which the server
     * counts its session by; no later batch of it is one.
     */
    @Test
    fun aLaunchsFirstBatchIsItsStart() {
        recorder.start()
        info("op=app action=start")
        recorder.tickNow()
        nowMs += 60_000
        val next = launch("220")
        next.start()
        next.tickNow()
        assertEquals(
            listOf(
                Triple("219", true, emptyList()),
                Triple(
                    "219",
                    false,
                    listOf(
                        lineOf("op=app action=start", atMs = 1_000_000L),
                    ),
                ),
                Triple("220", true, emptyList()),
            ),
            sent.map { Triple(it.launch.version, it.launchStart, it.logs) },
        )
    }

    /**
     * A process killed mid-write leaves a partial line: the next launch sends the whole lines under
     * the release that wrote them, and says in a line of its own how many it could not read.
     */
    @Test
    fun aKilledLaunchsLinesAreSentUnderItsReleaseAndTheNextSaysTheTailWasCut() {
        recorder.start()
        info("op=nav to=login")
        recorder.settle()
        File(dir, "current.lines").appendBytes("{\"at".toByteArray())

        val next = launch("220")
        next.start()
        next.tickNow()
        assertEquals(
            listOf(
                "219" to listOf("op=nav to=login"),
                "220" to listOf("vigil.queue status=unreadable dropped_lines=1"),
            ),
            lineBatches().map { it.launch.version to it.messages() },
        )
        assertEquals(LogSeverity.warn, lineBatches()[1].logs.single().severity)
    }

    /**
     * A batch file of [bytes], sealed at [atMs] with [lines] lines, as an earlier launch left it.
     */
    private fun plantBatch(atMs: Long, lines: Int, bytes: Int, letter: Char) {
        val body =
            OneRPCJson.encodeToString(
                serializer<SendRecords.Input>(),
                batchOf(launchOf("218"), UUID.randomUUID().toString(), logs = listOf(lineOf(""))),
            )
        val padded =
            body.replace(
                """"message":""""",
                """"message":"""" + "$letter".repeat(bytes - body.length) + "\"",
            )
        File(dir, "%013d-%d-0-0-%s.batch".format(Locale.ROOT, atMs, lines, UUID.randomUUID()))
            .writeText(padded)
    }

    /**
     * Past the queue's limit, here 5 MiB, the oldest of the batches vigil cannot take now is
     * deleted, and a line says how many lines went with it: 2.75 MiB and 2 MiB fit, 0.75 MiB more
     * does not.
     */
    @Test
    fun aQueuePastItsLimitIsTrimmedWhileVigilCannotBeReached() {
        val mib = 1 shl 20
        plantBatch(1, lines = 2, bytes = mib * 11 / 4, letter = 'a')
        plantBatch(2, lines = 1, bytes = 2 * mib, letter = 'c')
        plantBatch(3, lines = 1, bytes = mib * 3 / 4, letter = 'd')
        answer = Sent.Later("unavailable")
        recorder = launch("219", limits = LogQueue.Limits(BATCH_LIMIT_BYTES, queue = 5L * mib))
        recorder.start()
        recorder.tickNow()
        sent.clear()
        answer = storedAtOne
        nowMs += 30_000
        recorder.tickNow()
        // the line is sealed by the next tick
        recorder.tickNow()
        assertEquals(
            listOf(
                listOf("c"),
                listOf("d"),
                emptyList(),
                listOf(
                    "vigil.queue status=full dropped_lines=2 " +
                        "dropped_payloads=0 dropped_starts=0",
                ),
            ),
            sent.map { batch -> batch.messages().map { if (it.length > 100) it.take(1) else it } },
        )
    }

    /**
     * vigil refuses a body past its limit, so no batch past it is kept: one exactly at it is sent,
     * one a byte past it is deleted unsent, whatever fits beside it.
     */
    @Test
    fun theSDKsKeepNoBatchPastTheBodyLimit() {
        val limit = BATCH_LIMIT_BYTES.toInt()
        // the batch past the limit is the newer: deleting the oldest first would take both
        plantBatch(1, lines = 1, bytes = limit, letter = 'b')
        plantBatch(2, lines = 1, bytes = limit + 1, letter = 'a')
        val queue = LogQueue(dir, LogQueue.Limits.APP)
        assertEquals(LogQueue.Dropped(lines = 1), queue.dropTooLarge())
        assertEquals(listOf(BATCH_LIMIT_BYTES), queue.batches().map { it.length() })

        queue.batches().single().delete()
        // a batch of a start, an exit record and a line past the limit: the line counts each kind
        // in
        // the Swift SDK's words, an exit record a payload
        plantBatch(3, lines = 1, bytes = limit + 1, letter = 'c')
        val planted = File(dir, dir.batchNames().single())
        planted.renameTo(File(dir, planted.name.replace("-1-0-0-", "-1-1-1-")))
        recorder.start()
        recorder.tickNow()
        recorder.tickNow()
        assertEquals(
            "the start, then the line that counts the batch past the limit, never sent",
            listOf(
                emptyList(),
                listOf(
                    "vigil.queue status=full dropped_lines=1 " +
                        "dropped_payloads=1 dropped_starts=1",
                ),
            ),
            sent.map { it.messages() },
        )
    }

    /**
     * A batch file that holds no batch this SDK reads (one without a field, an older SDK's) is
     * deleted unsent, said as a refused batch is, and the batches after it are sent.
     */
    @Test
    fun aBatchFileThatCannotBeReadIsDeletedAndSaysSo() {
        File(dir, "%013d-1-0-0-%s.batch".format(Locale.ROOT, 1, UUID.randomUUID()))
            .writeText("""{"batchID":"$INSTALL"}""")
        recorder.start()
        recorder.tickNow()
        recorder.tickNow()
        assertEquals(
            listOf(
                emptyList(),
                listOf(
                    "vigil.send status=refused reason=the file holds no batch this SDK reads",
                ),
            ),
            sent.map { it.messages() },
        )
        assertEquals(emptyList<String>(), dir.batchNames())
    }

    /**
     * A held problem that a killed launch left broken is said once, at its send: with the count it
     * was written with it is renamed, and not read.
     */
    @Test
    fun aHeldFileThatCannotBeReadIsSaidOnceAtItsSend() {
        File(dir, "%013d-0-1-0-x.batch.held".format(Locale.ROOT, 1)).writeText("{")
        recorder.start()
        recorder.tickNow()
        assertEquals(
            listOf(
                "vigil could not read the batch 0000000000001-0-1-0-x.batch: not JSON: it ends " +
                    "too early",
            ),
            errLines(),
        )
    }

    /**
     * A file of the SDK's own that does not read (cut, an older SDK's, nested past what is read) is
     * said on System.err at each read, with what is wrong in it and none of its text, and the
     * launch records on.
     */
    @Test
    fun aFileThatCannotBeReadSaysWhyAndTheLaunchRecordsOn() {
        File(dir, "current.launch").writeText("""{"installID":"""")
        File(dir, "ring.lines").writeText("""{"at":1,"severity":"info"}""" + "\n{}\n")
        File(dir, "operations.running").writeText("""{"name":"pay","startMs":"12""" + "\n")
        val nested = "[".repeat(65) + "]".repeat(65)
        File(dir, "%013d-1-0-0-x.batch".format(Locale.ROOT, 1)).writeText("""{"x":$nested}""")
        recorder.start()
        recorder.settle()
        info("op=nav to=login")
        recorder.tickNow()
        val ring =
            "vigil could not read 2 of the 2 lines of ring.lines, the first: message: missing"
        assertEquals(
            listOf(
                "vigil could not read current.launch, the launch before: not JSON: it ends too " +
                    "early",
                ring,
                "vigil could not read 1 of the 1 lines of operations.running, the first: not JSON: " +
                    "it ends too early",
                "vigil could not read the batch 0000000000001-1-0-0-x.batch: nested deeper " +
                    "than 64",
                // as the launch's line is sealed into it, which writes it anew
                ring,
            ),
            errLines(),
        )
        assertEquals(
            listOf(
                "vigil.queue status=unreadable dropped_lines=1",
                "vigil.send status=refused reason=the file holds no batch this SDK reads",
                "op=nav to=login",
            ),
            lineBatches().flatMap { it.messages() },
        )
    }

    /**
     * Two exit records that a launch reports together, each under a batch's limit and past it
     * together, both arrive, though vigil could not be reached at first.
     */
    @Test
    fun exitRecordsPastABatchsLimitTogetherAllArrive() {
        val trace = "A".repeat(MAX_TRACE_BYTES * 4 / 3)
        answer = Sent.Later("offline")
        recorder.start()
        recorder.reportExits {
            historyOf(
                exit(4800, 2_000).copy(traceBase64 = trace),
                exit(4801, 3_000).copy(traceBase64 = trace),
            )
        }
        recorder.tickNow()
        assertEquals("the start, which failed", listOf(true), sent.map { it.launchStart })
        val kept = dir.batchNames().sumOf { File(dir, it).length() }
        assertTrue(
            "the two are past a batch's limit together: $kept bytes, want over $BATCH_LIMIT_BYTES",
            kept > BATCH_LIMIT_BYTES,
        )
        answer = storedAtOne
        nowMs += 30_000
        recorder.tickNow()
        assertEquals(listOf(4800L, 4801L), exitBatches().map { it.exits.single().pid })
    }

    /** The largest record the SDK reads, every field at its bound, is a batch under the limit. */
    @Test
    fun theLargestExitRecordIsABatchUnderTheLimit() {
        val widest = "\u0001".repeat(128 * 1024)
        val record =
            exit(4800, 2_000)
                .copy(
                    description = "\u0001".repeat(1024),
                    processName = "\u0001".repeat(1024),
                    javaStackTrace = widest,
                    traceBase64 = "A".repeat((MAX_TRACE_BYTES + 2) / 3 * 4),
                )
        val launch = launchOf("v".repeat(256)).copy(deviceModel = "m".repeat(256))
        val body =
            OneRPCJson.encodeToString(
                serializer<SendRecords.Input>(),
                batchOf(launch, exits = listOf(record)),
            )
        val bytes = body.toByteArray().size
        assertTrue("$bytes bytes, want at most $BATCH_LIMIT_BYTES", bytes <= BATCH_LIMIT_BYTES)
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
        val scheduling = launch("219", folder.nextLaunch(writing = executor))
        scheduling.start()
        scheduling.log(Severity.INFO, "op=app action=start", null, null)
        val tick = scheduled.single()
        assertEquals(listOf(30L, 30L), listOf(tick.initialDelay, tick.delay))
        assertEquals(TimeUnit.SECONDS, tick.unit)
        executor.submit(tick.command).get()
        scheduling.settle()
        assertEquals(
            "what is scheduled sends the lines",
            listOf(listOf("op=app action=start")),
            lineBatches().map { it.messages() },
        )
    }

    /** The recorder's thread may write a line long after the app logged it. */
    @Test
    fun aLinesTimeIsWhenTheAppLoggedIt() {
        recorder.start()
        val busy = CountDownLatch(1)
        threads.writing.execute { busy.await() }
        info("op=nav to=login")
        nowMs += 5_000
        busy.countDown()
        recorder.tickNow()
        assertEquals(
            Instant.fromEpochMilliseconds(1_000_000L),
            lineBatches().single().logs.single().at,
        )
    }

    @Test
    fun drainWaitsUntilTheLinesLoggedSoFarAreOnTheDisk() {
        recorder.start()
        threads.writing.execute { Thread.sleep(200) }
        info("vigil.crash thread=main")
        recorder.drain(10_000)
        assertEquals(
            "the lines on the disk when drain returns",
            1,
            File(dir, "current.lines").readLines().size,
        )
    }

    /**
     * A crashing process is not held past the timeout by a recorder that is stuck, and one line
     * says that what it logged last may be lost.
     */
    @Test(timeout = 10_000)
    fun drainReturnsAtItsTimeoutWhenTheRecorderIsBusy() {
        recorder.start()
        val busy = CountDownLatch(1)
        threads.writing.execute { busy.await() }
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
     * An app that logs faster than the disk writes holds no more of its lines in memory than a
     * bound: the calls past it are dropped, an operation's begin among them, and the tick says how
     * many. Each line here takes 1,024 bytes and what a call holds beside its texts, 256.
     */
    @Test
    fun theCallsThatWaitForTheDiskAreBounded() {
        recorder.start()
        recorder.settle()
        val busy = CountDownLatch(1)
        threads.writing.execute { busy.await() }
        val line = "x".repeat(1_024)
        repeat(100_000) { info(line) }
        // what is left of the bound is less than its attribute takes
        val dropped = recorder.begin("checkout", mapOf("cart" to line))
        busy.countDown()
        dropped.end()
        // the first says what was dropped, in a line that the second sends
        repeat(2) { recorder.tickNow() }
        val written = (4 shl 20) / (1_024 + 256)
        assertEquals(
            mapOf(
                "x" to written,
                "vigil.queue status=full dropped_lines=${100_001 - written} " +
                    "dropped_payloads=0 dropped_starts=0" to 1,
            ),
            sent.flatMap { it.messages() }.groupingBy { if (it == line) "x" else it }.eachCount(),
        )
        assertEquals("no begin, no end", 0, sent.sumOf { it.operations.size })
        info("the room is given back")
        recorder.tickNow()
        assertEquals(listOf("the room is given back"), sent.lastOrNull()?.messages())
    }

    /**
     * An operation ends once: called again and again while the disk is slow, `end` gives the
     * writing thread one piece of work, as an end is outside the bound of the calls that wait.
     */
    @Test
    fun anOperationEndedManyTimesGivesTheWritingThreadOnePieceOfWork() {
        val writing = ScheduledThreadPoolExecutor(1, ThreadPoolExecutor.DiscardPolicy())
        val ending = launch("219", folder.nextLaunch(writing = writing))
        ending.start()
        val operation = ending.begin("checkout", emptyMap())
        ending.settle()
        val busy = CountDownLatch(1)
        val isHeld = CountDownLatch(1)
        writing.execute {
            isHeld.countDown()
            busy.await()
        }
        isHeld.await()
        val before = writing.queue.size
        repeat(1_000) { operation.end(Vigil.Outcome.Failed("end $it")) }
        val given = writing.queue.size - before
        busy.countDown()
        assertEquals("the pieces of work that 1,000 ends gave", 1, given)
        ending.tickNow()
        assertEquals(listOf("end 0"), sent.flatMap { it.operations }.map { it.reason })
    }

    /** A crash's line is the last its process logs, and before Android 11 all it leaves. */
    @Test
    fun aCrashsLineIsWrittenWhateverWaits() {
        recorder.start()
        recorder.settle()
        val busy = CountDownLatch(1)
        threads.writing.execute { busy.await() }
        // empty ones last, which leave no room for a line of any length
        for (line in listOf("x".repeat(1_024), "")) repeat(5_000) { info(line) }
        recorder.log(Severity.FATAL, "vigil.crash thread=main", IllegalStateException(), null)
        busy.countDown()
        recorder.tickNow()
        assertEquals(1, sent.flatMap { it.messages() }.count { it.startsWith("vigil.crash") })
    }

    private fun exit(
        pid: Long,
        atMs: Long,
        release: PlantedRelease? = PlantedRelease("218", "218"),
    ): AndroidExit = exitOf(pid, atMs, 6, release, "ACJtYWluIg==")

    private fun exitBatches() = sent.filter { it.exits.isNotEmpty() }

    /**
     * Android returns its whole history at every launch, newest first: each record is sent once,
     * oldest first, a batch of its own under the launch that read it, whole.
     */
    @Test
    fun anExitRecordIsSentOnceInABatchOfItsOwnByTheLaunchThatReadIt() {
        recorder.start()
        recorder.reportExits { historyOf(exit(4800, 2_000), exit(4711, 1_000, release = null)) }
        recorder.tickNow()
        assertEquals(
            listOf(listOf(exit(4711, 1_000, release = null)), listOf(exit(4800, 2_000))),
            exitBatches().map { it.exits },
        )
        assertEquals(listOf("219", "219"), exitBatches().map { it.launch.version })
        assertEquals(listOf(INSTALL, INSTALL), exitBatches().map { it.launch.installID })
        assertEquals(
            "each batch its own id",
            2,
            exitBatches().map { UUID.fromString(it.batchID) }.toSet().size,
        )

        val next = launch("220")
        next.start()
        next.reportExits {
            historyOf(
                exit(4900, 3_000, release = PlantedRelease("219", "219")),
                exit(4800, 2_000),
                exit(4711, 1_000, release = null),
            )
        }
        next.tickNow()
        assertEquals(3, exitBatches().size)
        assertEquals(
            listOf(exit(4900, 3_000, release = PlantedRelease("219", "219"))),
            exitBatches()[2].exits,
        )
        assertEquals(
            "the batch is the reading launch's; the record keeps the dead process's release",
            "220",
            exitBatches()[2].launch.version,
        )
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
                ExitRecord(exit(pid, 1_000 * pid).copy(traceBase64 = null)) {
                    queuedAtEachRead += dir.batchNames().size
                    "ACJtYWluIg=="
                }
            }
        }
        recorder.reportExits(history)
        recorder.tickNow()
        assertEquals((0..15).toList(), queuedAtEachRead)
        assertEquals((1L..16L).toList(), exitBatches().map { it.exits.single().pid })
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
        info("op=app action=start")
        recorder.tickNow()
        assertEquals(
            listOf(
                "vigil could not read Android's exit records: java.lang.SecurityException: no",
            ),
            errLines(),
        )
        assertEquals(listOf("op=app action=start"), lineBatches().single().messages())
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
        info("op=app action=start")
        recorder.tickNow()
        assertEquals(
            listOf("vigil stopped recording: java.lang.OutOfMemoryError: a trace"),
            errLines(),
        )
        assertEquals("nothing is sent after the stop", 1, sent.size)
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
        val killedWhileItsCrashDialogShowed = exitOf(4711, nowMs + 15_000, 9)
        val anotherProcessOfThatPidBefore = exitOf(4711, nowMs - 60_000, 6)
        val next = launch("220")
        next.start()
        next.reportExits {
            historyOf(killedWhileItsCrashDialogShowed, anotherProcessOfThatPidBefore)
        }
        next.tickNow()
        val stacks = sent.flatMap { it.exits }.associate { it.reason to it.javaStackTrace }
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
        val late = exitOf(4999, nowMs + 20_000, 4)
        val third = launch("220")
        third.start()
        third.reportExits {
            historyOf(late, killedWhileItsCrashDialogShowed, anotherProcessOfThatPidBefore)
        }
        third.tickNow()
        val lateStack =
            sent.flatMap { it.exits }.singleOrNull { it.pid == 4999L }?.javaStackTrace.orEmpty()
        assertTrue(
            lateStack,
            lateStack.startsWith("java.lang.IllegalStateException: its record never came\n"),
        )

        // a stack no record took in a day is of a process Android kept no record of
        third.keepCrash(5000, IllegalStateException("no record"))
        nowMs += 24 * 60 * 60 * 1000L + 1
        val nextDay = launch("220")
        nextDay.start()
        nextDay.reportExits { emptyList() }
        nextDay.tickNow()
        assertEquals(emptyList<String>(), dir.names().filter { it.startsWith("crash-") })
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
        recorder.reportExits { historyOf(exit(4711, nowMs)) }
        recorder.tickNow()
        val stack = exitBatches().single().exits.single().javaStackTrace.orEmpty()
        val bytes = stack.toByteArray().size
        assertTrue("$bytes bytes, want at most $MAX_STACK_BYTES", bytes <= MAX_STACK_BYTES)
        assertEquals(
            listOf("java.lang.IllegalStateException: cart was null", "\tat a.B0.c(B.kt:0)"),
            stack.lines().take(2),
        )
        assertHasTheRoot(stack)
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
        recorder.reportExits { historyOf(exit(4711, nowMs)) }
        recorder.tickNow()
        val sentStack = exitBatches().single().exits.single().javaStackTrace.orEmpty()
        assertEquals("its lines", once.lines().size, sentStack.lines().size)
        assertEquals(once, sentStack)
    }

    /** A stack that an older SDK kept at no bound is cut as it is sent, its root in it. */
    @Test
    fun aStackThatWasKeptUncutIsCut() {
        val crash =
            IllegalStateException("cart was null", IOException("the disk is full")).apply {
                stackTrace = Array(9_000) { StackTraceElement("a.B$it", "c", "B.kt", it) }
            }
        File(dir, "crash-4711").writeText("$nowMs\n${crash.stackTraceToString()}")
        recorder.start()
        recorder.reportExits { historyOf(exit(4711, nowMs)) }
        recorder.tickNow()
        assertEquals(
            boundedStack(crash.stackTraceToString(), MAX_STACK_BYTES),
            exitBatches().single().exits.single().javaStackTrace,
        )
    }

    /**
     * Before Android 11 a crash's own line is all that is left of it: past the bound of a line's
     * message it keeps the first words of the message and the stack's root, and one that fits is
     * whole.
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
        recorder.log(Severity.FATAL, "vigil.crash thread=main", short, null)
        recorder.log(Severity.FATAL, "購".repeat(30_000), long, null)
        recorder.tickNow()
        val messages = lineBatches().flatMap { it.messages() }
        assertEquals("the lines sent", 2, messages.size)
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
        assertHasTheRoot(cut)
    }

    /** [stack] has the line of the root, that the disk is full, and a frame of it under it. */
    private fun assertHasTheRoot(stack: String) {
        val under = stack.lineAfter("Caused by: java.io.IOException: the disk is full")
        val heads = stack.lines().filter { !it.startsWith("\t") }
        assertTrue(
            "under the root's line: $under; the lines that are no frame: $heads",
            under.orEmpty().startsWith("\tat "),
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
        assertEquals("$nowMs\n${crash.stackTraceToString()}", kept.readText())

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

    private companion object {
        const val INSTALL = "2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b"
        const val PID = 4242L
    }
}
