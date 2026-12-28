package vigil.sdk

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

/** Launches over one directory, each of which may end before its recorder's first tick. */
class LaunchTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    private val device = Device(folder)

    private val sent
        get() = device.sent

    private fun queuedBytes() = dir.batchNames().sumOf { File(dir, it).length() }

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
            val r = device.launch()
            r.start()
            r.reportExits {
                historyOf(exitOf(pid, device.nowMs - 1_000, reason = 4, traceBase64 = trace))
            }
            r.settle()
            device.nowMs += 5_000
        }
        assertEquals(2, sent.count { it.launchStart })
        assertEquals(listOf(1L, 2L), sent.flatMap { it.exits }.map { it.exit.pid })

        device.answer = Sent.Later("offline")
        for (pid in 3L..10L) {
            val r = device.launch()
            r.start()
            r.reportExits {
                historyOf(exitOf(pid, device.nowMs - 1_000, reason = 4, traceBase64 = trace))
            }
            r.settle()
            device.nowMs += 5_000
            assertTrue(
                "${queuedBytes()} bytes after launch $pid",
                queuedBytes() <= QUEUE_LIMIT_BYTES,
            )
        }
        val least = QUEUE_LIMIT_BYTES - 2 * trace.length
        assertTrue(
            "the oldest alone went: ${queuedBytes()} bytes are left, want over $least",
            queuedBytes() > least,
        )
    }

    /**
     * The queue an app runs with, as `Vigil.start` opens it, has a bound, of several batches at
     * their limit: of six such the two oldest go at a launch's start, though vigil answers nothing.
     */
    @Test
    fun anAppsQueueKeepsFourBatchesAtTheirLimit() {
        val earlier = BatchQueue(dir, Long.MAX_VALUE)
        earlier.open(launchOf("218"), nowMs = device.nowMs, pid = 1)
        deleteOrThrow(earlier.batches().single())
        val message = "x".repeat(BATCH_LIMIT_BYTES.toInt() - 2_000)
        repeat(6) {
            val nowMs = device.nowMs
            earlier.append(errorOf(message, atMs = nowMs), atMs = nowMs, nowMs = nowMs)
            earlier.seal()
        }
        val names = earlier.batches().map { it.name }
        val threads = folder.nextLaunch()
        val opened =
            Vigil.open(
                dir,
                { id -> launchOf("219", installID = id) },
                HeldSender(),
                { device.nowMs },
                { device.nowMs },
                threads.writing,
                threads.sending,
                pid = 1,
            )
        opened.tickWrites()
        val left = dir.batchNames().sorted()
        val own = listOf("0000000000008.batch", "0000000000009.batch")
        assertEquals("with the launch's start and the count of the two", names.drop(2) + own, left)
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
            val r = device.launch()
            r.start()
            var passedOn: Throwable? = null
            val said = saidOnSystemErr {
                Vigil.mainProcessHandler(r, exitRecords, { pid }) { _, e -> passedOn = e }
                    .uncaughtException(Thread.currentThread(), crash)
                r.tickNow()
            }
            assertSame("what the handler before was given", crash, passedOn)
            assertTrue(
                said,
                said.contains("could not write a crash's stack: vigil.sdk.SilentError"),
            )
            r.reportExits { historyOf(exitOf(pid, device.nowMs + 100, reason = 4)) }
            r.settle()
            val line = Ring(File(dir, "ring.lines")).last().lastOrNull()?.message.orEmpty()
            assertEquals("vigil.crash thread=${Thread.currentThread().name}", line.lines().first())
            val exit = sent.flatMap { it.exits }.lastOrNull()?.exit
            assertEquals("the exit record sent last", pid, exit?.pid)
            val kept = exit?.javaStackTrace
            assertEquals("a stack was kept: $kept", exitRecords, kept != null)
            for (stack in listOfNotNull(line.substringAfter("\n"), kept)) {
                assertEquals(
                    listOf("java.lang.IllegalStateException", "\tat ${crash.stackTrace.first()}"),
                    stack.lines().take(2),
                )
                val under = stack.lineAfter("Caused by: vigil.sdk.SilentError")
                assertTrue(
                    "under the cause's line: $under, in\n$stack",
                    under.orEmpty().startsWith("\tat vigil.sdk."),
                )
            }
        }
        assertEquals(1, sent.flatMap { it.errors }.size)
    }

    /**
     * Another process of the app records nothing of its own: its crash's stack is kept in the main
     * process's directory under its pid, and the main process's next launch sends it with Android's
     * record of that process, one start and one queue a launch.
     */
    @Test
    fun anotherProcesssCrashIsSentByTheMainProcessWithItsStack() {
        val main = device.launch()
        main.start()
        main.settle()
        var passedOn: Throwable? = null
        val other =
            Vigil.otherProcessHandler(dir, true, { 5001 }, { device.nowMs }) { _, e ->
                passedOn = e
            }
        val crash = IllegalStateException("the remote service broke")
        other.uncaughtException(Thread.currentThread(), crash)
        assertSame("what the handler before was given", crash, passedOn)
        assertEquals(listOf("crash-5001"), dir.names().filter { it.startsWith("crash-") })

        val next = device.launch()
        next.start()
        next.reportExits { historyOf(exitOf(5001, device.nowMs + 100, reason = 4)) }
        next.settle()
        val record = sent.flatMap { it.exits }.single().exit
        assertTrue(
            "the kept stack: ${record.javaStackTrace}",
            record.javaStackTrace.orEmpty().contains("the remote service broke"),
        )
        assertEquals(2, sent.count { it.launchStart })
    }
}
