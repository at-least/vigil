package vigil.sdk

import java.io.File
import java.io.RandomAccessFile
import java.util.UUID
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import vigil.sdk.api.SendRecords

/** Launches over one directory, each of which may end before its recorder's first tick. */
class LaunchTest {
    /** The test's own folder, deleted with all it holds at its end, passed or failed. */
    @get:Rule val folder: TemporaryFolder = TemporaryFolder.builder().assureDeletion().build()

    private val dir: File
        get() = folder.root

    private val sent = mutableListOf<SendRecords.Input>()

    @Volatile private var answer: Sent = storedAtOne

    @Volatile private var nowMs = 1_765_400_000_000L
    private val threads = mutableListOf<LaunchThreads>()

    private fun launch(): Recorder {
        val own = LaunchThreads()
        threads += own
        return Recorder(
            dir,
            launchOf("219"),
            senderOf { batch ->
                synchronized(sent) { sent += batch }
                answer
            },
            { nowMs },
            { nowMs },
            own.writing,
            own.sending,
            1,
            null,
            null,
            LogQueue.Limits.APP,
        )
    }

    @After
    fun endTheLaunches() {
        threads.forEach { it.end() }
    }

    private fun queuedBytes() =
        dir.listFiles { f -> f.name.endsWith(".batch") }.orEmpty().sumOf { it.length() }

    /**
     * A launch that dies before its first tick (an app crashing at start) still sends its start and
     * the records it read, and a run of such launches while vigil cannot take them keeps the disk
     * within the queue's limit: the recorder trims, and sends, at start and once records are
     * queued.
     */
    @Test
    fun launchesThatDieBeforeATickSendTheirCrashesAndKeepTheQueuesLimit() {
        val trace = "A".repeat(MAX_TRACE_BYTES * 4 / 3)
        for (pid in 1L..2L) {
            val r = launch()
            r.start()
            r.reportExits { historyOf(exitOf(pid, nowMs - 1_000, reason = 4, traceBase64 = trace)) }
            r.settle()
            nowMs += 5_000
        }
        assertEquals(2, sent.count { it.launchStart })
        assertEquals(listOf(1L, 2L), sent.flatMap { it.exits }.map { it.pid })

        answer = Sent.Later("offline")
        for (pid in 3L..10L) {
            val r = launch()
            r.start()
            r.reportExits { historyOf(exitOf(pid, nowMs - 1_000, reason = 4, traceBase64 = trace)) }
            r.settle()
            nowMs += 5_000
            assertTrue(
                "${queuedBytes()} bytes after launch $pid",
                queuedBytes() <= QUEUE_LIMIT_BYTES,
            )
        }
        assertTrue("the oldest alone went", queuedBytes() > QUEUE_LIMIT_BYTES - 2 * trace.length)
    }

    /**
     * The queue an app runs with, as `Vigil.start` opens it, has a bound, of several batches at
     * their limit: a fifth such batch deletes the oldest, though vigil answers nothing.
     */
    @Test
    fun anAppsQueueKeepsFourBatchesAtTheirLimit() {
        val names = (1..5).map { "176540000000$it-1-0-0-${UUID.randomUUID()}.batch" }
        for (name in names) {
            // a hole of the size, as a trim reads names and sizes alone
            RandomAccessFile(File(dir, name), "rw").use { it.setLength(BATCH_LIMIT_BYTES) }
        }
        val own = LaunchThreads()
        threads += own
        val opened =
            Vigil.open(
                dir,
                { id, sampling ->
                    launchOf("219", installID = id).copy(sampled = sampling.sampled)
                },
                HeldSender(),
                { nowMs },
                { nowMs },
                own.writing,
                own.sending,
                pid = 1,
            )
        opened.tickWrites()
        assertEquals(names.drop(1), dir.names().filter { it.endsWith(".batch") }.sorted())
    }

    /**
     * Each step of a crash handler runs whatever the one before it threw, which is said, and the
     * crash is passed on to the handler before it (the system's, which ends the process).
     */
    @Test
    fun aStepOfACrashHandlerThatThrowsTakesNoOtherWithIt() {
        val ran = mutableListOf<String>()
        val handler =
            CrashHandler(
                { _, _ -> ran += "the handler before" },
                listOf(
                    { _, _ -> throw OutOfMemoryError("no room") },
                    { _, _ -> ran += "the second step" },
                    { _, _ -> throw SilentError() },
                    { _, _ -> ran += "the last step" },
                ),
            )
        val said = saidOnSystemErr {
            handler.uncaughtException(Thread.currentThread(), RuntimeException("x"))
        }
        assertEquals(listOf("the second step", "the last step", "the handler before"), ran)
        assertEquals(
            "vigil's crash handler threw: java.lang.OutOfMemoryError: no room\n" +
                "vigil's crash handler threw: vigil.sdk.SilentError\n",
            said,
        )
    }

    /**
     * A crash whose text cannot be made, as an exception of the app's throws from its own message,
     * is reported by the classes of its chain and their frames: from Android 11 in the kept stack
     * and its line, before it in the line and the logged error, all that is left of it there.
     */
    @Test
    fun aCrashWhoseMessageThrowsIsReportedByItsClassesAndFrames() {
        val crash = IllegalStateException(null as String?, SilentError())
        for ((pid, exitRecords) in listOf(4711L to true, 4712L to false)) {
            val r = launch()
            r.start()
            var passedOn: Throwable? = null
            val said = saidOnSystemErr {
                Vigil.mainProcessHandler(r, exitRecords, { pid }) { _, e -> passedOn = e }
                    .uncaughtException(Thread.currentThread(), crash)
                r.tickNow()
            }
            assertTrue("the crash reached the handler before", passedOn === crash)
            assertTrue(
                said,
                said.contains("could not write a crash's stack: vigil.sdk.SilentError"),
            )
            r.reportExits { historyOf(exitOf(pid, nowMs + 100, reason = 4)) }
            r.settle()
            val line = sent.flatMap { it.logs }.last().message
            assertEquals("vigil.crash thread=${Thread.currentThread().name}", line.lines().first())
            val kept = sent.flatMap { it.exits }.last().javaStackTrace
            assertEquals(exitRecords, kept != null)
            for (stack in listOfNotNull(line.substringAfter("\n"), kept)) {
                val lines = stack.lines()
                assertEquals("java.lang.IllegalStateException", lines[0])
                assertEquals("\tat ${crash.stackTrace[0]}", lines[1])
                val cause = lines.indexOf("Caused by: vigil.sdk.SilentError")
                assertTrue(stack, cause > 1 && lines[cause + 1].startsWith("\tat vigil.sdk."))
            }
        }
        assertEquals(1, sent.flatMap { it.loggedErrors }.size)
    }

    /**
     * Another process of the app records nothing of its own: its crash's stack is kept in the main
     * process's directory under its pid, and the main process's next launch sends it with Android's
     * record of that process, one start and one queue a launch.
     */
    @Test
    fun anotherProcesssCrashIsSentByTheMainProcessWithItsStack() {
        val main = launch()
        main.start()
        main.settle()
        var passedOn: Throwable? = null
        val other =
            Vigil.otherProcessHandler(dir, true, { 5001 }, { nowMs }) { _, e -> passedOn = e }
        val crash = IllegalStateException("the remote service broke")
        other.uncaughtException(Thread.currentThread(), crash)
        assertTrue("the crash reached the handler before", passedOn === crash)
        assertEquals(listOf("crash-5001"), dir.names().filter { it.startsWith("crash-") })

        val next = launch()
        next.start()
        next.reportExits { historyOf(exitOf(5001, nowMs + 100, reason = 4)) }
        next.settle()
        val record = sent.flatMap { it.exits }.single()
        assertTrue(
            "the kept stack: ${record.javaStackTrace}",
            record.javaStackTrace.orEmpty().contains("the remote service broke"),
        )
        assertEquals(2, sent.count { it.launchStart })
    }
}

/**
 * An exception that throws as its message is read, by which it can be neither printed nor named.
 */
private class SilentError : RuntimeException() {
    override val message: String
        get() = throw this
}
