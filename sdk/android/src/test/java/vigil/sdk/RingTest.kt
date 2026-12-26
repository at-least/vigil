@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.BasicFileAttributes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

/** The last lines of an app, in one file over its launches. */
class RingTest {
    @get:Rule val folder = LaunchFolder()

    private val file: File
        get() = File(folder.root, "ring.lines")

    private fun opened(bound: Long = RING_BYTES) = Ring(file, bound).apply { open() }

    private fun Ring.messages() = all().lines.map { it.message }

    /**
     * Over launches the ring is the newest lines in its bound, whole and in order, the oldest gone;
     * its file never passes the bound by more than a quarter.
     */
    @Test
    fun theNewestLinesInTheBoundAreKeptOverLaunches() {
        var logged = 0
        for (launch in 1..4) {
            val ring = opened()
            ring.beginLaunch()
            repeat(1_500) {
                ring.append(lineOf("line ${logged++} ${"x".repeat(300)}"))
                assertTrue("${file.length()} bytes", file.length() <= RING_BYTES / 4 * 5)
            }
            val kept = ring.messages().map { it.split(" ")[1].toInt() }
            assertEquals("launch $launch", (kept.first() until logged).toList(), kept)
        }
        val kept = opened().messages()
        assertTrue("the oldest went", kept.size < 1_500)
        val bytes = opened().all().lines.sumOf { it.message.length }
        assertTrue("$bytes bytes of messages of $RING_BYTES", bytes > RING_BYTES / 2)
    }

    /**
     * A line costs its own writing: the file is written anew once in a quarter of the bound, not at
     * each line.
     */
    @Test
    fun theRingIsCutOnceInAQuarterOfItsBound() {
        val bound = 40_000L
        val ring = opened(bound)
        var written = 0L
        var anew = 0
        var last = fileKey()
        repeat(5_000) {
            val before = file.length()
            ring.append(lineOf("line $it"))
            val now = fileKey()
            if (now != last) anew++ else written += file.length() - before
            last = now
        }
        assertTrue("it was cut", anew > 0)
        assertTrue("written anew $anew times", anew <= written / (bound / 4))
    }

    private fun fileKey(): Any? =
        Files.readAttributes(file.toPath(), BasicFileAttributes::class.java).fileKey()

    /** Each line is with the system as `append` returns: a process killed then has written it. */
    @Test
    fun aLineIsInItsFileAsItIsAppended() {
        val ring = opened()
        ring.append(lineOf("the last words"))
        assertEquals(listOf("the last words"), Ring(file).messages())
    }

    /** The last lines are the newest 50, over launches or of the last launch alone. */
    @Test
    fun theLastLinesAreFiftyAndThoseOfTheLastLaunchItsOwn() {
        val first = opened()
        first.beginLaunch()
        for (n in 1..60) first.append(lineOf("first $n"))
        assertEquals((11..60).map { "first $it" }, first.lastOfTheLastLaunch().map { it.message })
        val second = opened()
        second.beginLaunch()
        assertEquals("one that logged nothing", emptyList<String>(), second.lastOfTheLastLaunch())
        for (n in 1..3) second.append(lineOf("second $n"))
        val own = (1..3).map { "second $it" }
        assertEquals(own, second.lastOfTheLastLaunch().map { it.message })
        assertEquals((14..60).map { "first $it" } + own, second.last().map { it.message })
    }

    /** A line that a kill cut goes, and what is written after it reads. */
    @Test
    fun aCutLineIsTakenAwayAndSaid() {
        opened().append(lineOf("whole"))
        file.appendBytes("{\"at".toByteArray())
        val next = Ring(file)
        assertEquals(true, next.open())
        next.append(lineOf("after"))
        assertEquals(listOf("whole", "after"), next.messages())
        assertEquals(false, Ring(file).open())
    }

    /** A line that does not read is left out, counted, and said with why and none of its text. */
    @Test
    fun aLineThatDoesNotReadIsLeftOutAndCounted() {
        file.writeText("""{"at":1,"severity":"info"}""" + "\n{}\n")
        val ring = opened()
        ring.append(lineOf("whole"))
        val said = saidOnSystemErr {
            val all = ring.all()
            assertEquals(listOf("whole"), all.lines.map { it.message })
            assertEquals(2, all.unreadable)
        }
        assertEquals(
            "vigil could not read 2 lines of ring.lines, the last: at: missing\n",
            said,
        )
    }
}
