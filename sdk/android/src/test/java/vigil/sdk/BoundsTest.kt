package vigil.sdk

import java.io.ByteArrayInputStream
import java.io.InputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the SDK reads from the device or the app is read up to a bound, never whole. */
class BoundsTest {
    @Test
    fun aStreamIsReadUpToItsLimitAndNoFurther() {
        var read = 0
        val endless =
            object : InputStream() {
                override fun read(): Int {
                    read++
                    return 7
                }
            }
        assertEquals(1000, readAtMost(endless, 1000).size)
        assertEquals("bytes read of an endless stream", 1000, read)
        assertEquals(
            listOf<Byte>(1, 2),
            readAtMost(ByteArrayInputStream(byteArrayOf(1, 2)), 10).toList(),
        )
    }

    @Test
    fun aTextIsCutAtItsLimitAndNeverInsideACodePoint() {
        assertEquals("abc", cutBytes("abcdef", 3))
        assertEquals("abc", cutBytes("abc", 3))
        assertEquals("a", cutBytes("a😀b", 4))
        assertEquals("a😀", cutBytes("a😀b", 5))
    }

    /** The bytes counted of a text are those it is written in, of half a surrogate pair too. */
    @Test
    fun theBytesOfATextAreCountedAsItIsWritten() {
        val points = listOf(0, 0x7F, 0x80, 0x7FF, 0x800, 0xD7FF, 0xE000, 0xFFFF, 0x10000, 0x10FFFF)
        val texts = points.map { String(Character.toChars(it)) } + listOf("\uD83D", "\uDE00a")
        for (text in texts + texts.joinToString("-")) {
            assertEquals(text.toByteArray().size, bytesIn(text))
        }
    }

    /** The two texts of the device are cut to the bytes that vigil keeps, not to characters. */
    @Test
    fun aDevicesTextIsCutToTheBytesThatVigilKeeps() {
        assertEquals("購".repeat(85), Vigil.deviceText("購".repeat(256)))
        assertEquals("Pixel 9", Vigil.deviceText("Pixel 9"))
        assertEquals("", Vigil.deviceText(null))
    }

    /** The bytes that this thread has taken of the heap, as the JVM that runs the tests counts. */
    private fun allocated(): Long {
        // by name, as Android's own classes, which the tests are compiled with, have none of it
        val threads =
            Class.forName("java.lang.management.ManagementFactory")
                .getMethod("getThreadMXBean")
                .invoke(null)
        return Class.forName("com.sun.management.ThreadMXBean")
            .getMethod("getCurrentThreadAllocatedBytes")
            .invoke(threads) as Long
    }

    /**
     * A text is cut in little more memory than the cut one takes, as a crash's stack is cut by the
     * thread that crashes, for which there may be hardly any; one that fits takes none.
     */
    @Test
    fun aTextIsCutInTheMemoryOfTheCutOne() {
        val limit = MAX_STACK_BYTES
        for (text in listOf("x".repeat(3 * limit), "購".repeat(limit), "😀".repeat(limit))) {
            // what the first call of each loads is not the text's
            bounded(text, 100)
            allocated()
            val before = allocated()
            val cut = bounded(text, limit)
            val taken = allocated() - before
            assertEquals(true, cut.endsWith("_bytes"))
            assertTrue("$taken bytes taken for a text of $limit", taken < 6 * limit)
            val then = allocated()
            assertSame(cut, bounded(cut, limit))
            val more = allocated() - then
            assertTrue("$more bytes taken for a text that fits", more < 4_096)
        }
    }
}
