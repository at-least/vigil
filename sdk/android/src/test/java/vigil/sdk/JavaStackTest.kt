package vigil.sdk

import java.io.File
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class JavaStackTest {
    /**
     * An exception and its causes, [length] together, the root last: each has [own] frames of its
     * own and two that all share, and the message [message] makes of its place.
     */
    private fun chain(length: Int, own: Int, message: (Int) -> String): List<Throwable> {
        val shared =
            listOf(
                StackTraceElement("app.shop.Main", "run", "Main.kt", 8),
                StackTraceElement("android.os.Looper", "loop", "Looper.java", 9),
            )
        val made = mutableListOf<Throwable>()
        for (place in (0 until length).reversed()) {
            made +=
                IllegalStateException(message(place), made.lastOrNull()).apply {
                    val frames =
                        List(own) { StackTraceElement("app.shop.Step$place", "at$it", "S.kt", it) }
                    stackTrace = (frames + shared).toTypedArray()
                }
        }
        return made.reversed()
    }

    private fun String.heads(): List<String> =
        lines().filter { !it.startsWith("\t") && it.isNotEmpty() }

    private fun String.bytes(): Int = toByteArray().size

    /**
     * Whatever makes a stack longer than its bound (deep exceptions, long messages, a chain of a
     * thousand), the root's own line and its first frame are kept, and those of every exception of
     * a chain that is not cut itself.
     */
    @Test
    fun aCutStackKeepsTheRootOfAChainOfAnyLength() {
        val plain = { place: Int -> "cause $place" }
        val long = { place: Int -> "cause $place " + "購".repeat(20_000) }
        val chains =
            listOf(
                chain(1, 5_000, plain),
                chain(4, 1_000, long),
                chain(65, 200, plain),
                chain(1_000, 3, plain),
                chain(100, 200, long),
            )
        for (chain in chains) {
            val whole = chain.first().stackTraceToString()
            val cut = boundedStack(whole, MAX_STACK_BYTES)
            val what = "a chain of ${chain.size} in ${whole.bytes()} bytes"
            assertTrue("$what, want over $MAX_STACK_BYTES", whole.bytes() > MAX_STACK_BYTES)
            assertTrue(
                "$what cut to ${cut.bytes()} bytes, want at most $MAX_STACK_BYTES",
                cut.bytes() <= MAX_STACK_BYTES,
            )
            assertEquals(what, minOf(chain.size, 65), cut.heads().size)
            val last = chain.size - 1
            val lastHead = cut.heads().lastOrNull().orEmpty()
            assertTrue("$what ends in \"$lastHead\", want cause $last", "cause $last" in lastHead)
            val lost =
                ((0 until minOf(chain.size, 64)) + last).filter { place ->
                    "\tat app.shop.Step$place.at0(S.kt:0)\n" !in cut
                }
            assertEquals("$what: the places whose first frame is lost", emptyList<Int>(), lost)
            assertEquals("$what, cut again", cut, boundedStack(cut, MAX_STACK_BYTES))
        }
    }

    /**
     * Which frames are kept is told by the frames alone: vigil groups a crash by them, and one
     * fault's messages differ from crash to crash.
     */
    @Test
    fun theFramesThatACutStackKeepsDoNotTurnOnItsMessages() {
        fun framesKept(length: Int): List<String> {
            val chain = chain(5, 1_000) { "x".repeat(length) }
            return boundedStack(chain.first().stackTraceToString(), MAX_STACK_BYTES)
                .lines()
                .filter {
                    it.startsWith("\t")
                }
        }
        val short = framesKept(1)
        assertEquals(
            "the exceptions of 5 that lost frames",
            5,
            short.count { it.endsWith("other lines left out") },
        )
        for (length in listOf(300, 60_000)) {
            assertEquals("messages of $length characters", short, framesKept(length))
        }
    }

    /**
     * A chain whose stack cannot be printed is written by its classes to its root, however long it
     * is: the cut keeps the root and says how many causes went.
     */
    @Test
    fun aChainThatCannotBePrintedKeepsItsRoot() {
        val causes =
            (1..68).fold<Int, Throwable>(IOException("the disk is full")) { cause, place ->
                IllegalStateException("cause $place", cause)
            }
        val crash = SilentError().apply { initCause(causes) }
        lateinit var stack: String
        saidOnSystemErr { stack = stackOf(crash) }
        assertEquals("the exceptions written", 70, stack.heads().size)
        val cut = boundedStack(stack, MAX_STACK_BYTES)
        assertEquals("Caused by: java.io.IOException", cut.heads().lastOrNull())
        assertEquals(
            listOf("\t... 5 causes left out"),
            cut.lines().filter { it.endsWith("causes left out") },
        )
    }

    /** A chain that is a circle is written once around. */
    @Test
    fun aCircleThatCannotBePrintedIsWrittenOnce() {
        val other = IOException("closed")
        val crash = SilentError().apply { initCause(other) }
        other.initCause(crash)
        lateinit var stack: String
        saidOnSystemErr { stack = stackOf(crash) }
        assertEquals(
            listOf("vigil.sdk.SilentError", "Caused by: java.io.IOException"),
            stack.heads(),
        )
    }

    /**
     * `sdk/testdata/cut-stack.txt` is what this SDK makes of a chain of 70, with long messages and
     * a suppressed exception in it. vigil's own test reads the file by its reader of a Java stack.
     * A stack is as it was where it has no more causes than are kept of one and its messages and
     * its frames are each within their part of the bound ([boundedStack]).
     */
    @Test
    fun aStackIsCutAsVigilsTestReadsOne() {
        val chain =
            chain(70, 7) {
                "cause $it" + if (it % 10 == 3) " " + "of many words ".repeat(20) else ""
            }
        chain[5].addSuppressed(
            IOException("closed").apply { stackTrace = chain[5].stackTrace.copyOf(1) },
        )
        val cut = boundedStack(chain.first().stackTraceToString(), 16 * 1024)
        val now = File("build/cut-stack.txt").apply { writeText(cut) }
        assertEquals(
            "where the change is meant: cp sdk/android/$now sdk/testdata/cut-stack.txt",
            File("../testdata/cut-stack.txt").readText(),
            cut,
        )
        val short = chain(5, 4) { "cause $it" }.first().stackTraceToString()
        assertEquals(short, boundedStack(short, MAX_STACK_BYTES))
    }
}
