package vigil.sdk

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import kotlinx.serialization.serializer
import vigil.sdk.api.LineBefore
import vigil.sdk.api.OneRPCJson
import vigil.sdk.api.OneRPCMisfit
import vigil.sdk.api.OneRPCUnreadableJson
import vigil.sdk.api.oneRPCRead

/** The bytes of the last lines that a device keeps: a guess, measured on no app. */
internal const val RING_BYTES = 512L * 1024

/** The most lines that come with a problem, the last before it: a guess, measured on no app. */
internal const val LINES_BEFORE = 50

/**
 * The last lines that the app logged, over launches, in one [file] of one JSON a line: they stay on
 * the device, and go with a problem that they came before, or whole where the app asks for it
 * ([Vigil.sendLines]). Each write reaches the OS before [append] returns, which outlives the
 * process.
 *
 * The ring is the last [bound] bytes of the file, from the first line that begins in them. The file
 * grows a quarter past that before it is cut to it, so that a line costs its own writing, and one
 * in some hundreds that of the ring.
 *
 * An empty line stands where a launch began: the lines after the last one are the last launch's, as
 * no other thing in the file says whose a line is.
 *
 * Not thread-safe: [Recorder] calls it from its writing thread alone.
 */
internal class Ring(private val file: File, private val bound: Long = RING_BYTES) {
    private var out: FileOutputStream? = null
    private var length = 0L

    /** What the launches before left: whether a kill had cut the last line, which is gone. */
    fun open(): Boolean {
        val wasCut = cutAtLastNewline(file)
        out = FileOutputStream(file, true)
        length = file.length()
        return wasCut
    }

    /** From here on the lines are of the launch that runs. */
    fun beginLaunch() = write(byteArrayOf(NEWLINE))

    fun append(line: LineBefore) =
        write((OneRPCJson.encodeToString(serializer<LineBefore>(), line) + "\n").toByteArray())

    private fun write(bytes: ByteArray) {
        checkNotNull(out) { "Ring.append before open" }.write(bytes)
        length += bytes.size
        if (length > bound + bound / 4) cut()
    }

    /** Writes the file anew with the ring alone, a block at a time. */
    private fun cut() {
        out?.close()
        out = null
        val shorter = File(file.path + ".tmp")
        FileInputStream(file).use { whole ->
            whole.goToTheRing()
            FileOutputStream(shorter).use { whole.copyTo(it) }
        }
        renameOrThrow(shorter, file)
        out = FileOutputStream(file, true)
        length = file.length()
    }

    /** Goes to where the first line of the ring begins, past what is left of one cut in two. */
    private fun FileInputStream.goToTheRing() {
        val past = channel.size() - bound
        if (past <= 0) return
        channel.position(past - 1)
        val block = ByteArray(DEFAULT_BUFFER_SIZE)
        var at = past - 1
        while (true) {
            val read = read(block)
            if (read < 0) return
            val newline = (0 until read).firstOrNull { block[it] == NEWLINE }
            if (newline != null) {
                channel.position(at + newline + 1)
                return
            }
            at += read
        }
    }

    /** Lines read, oldest first, and how many there do not read. */
    class Lines(val lines: List<LineBefore>, val unreadable: Int)

    /** The whole ring. */
    fun all(): Lines = newest(Int.MAX_VALUE, ofTheLastLaunch = false)

    /** The last [LINES_BEFORE], whichever launch wrote them. */
    fun last(): List<LineBefore> = newest(LINES_BEFORE, ofTheLastLaunch = false).lines

    /** The last [LINES_BEFORE] of those that the last launch wrote. */
    fun lastOfTheLastLaunch(): List<LineBefore> = newest(LINES_BEFORE, ofTheLastLaunch = true).lines

    /**
     * The newest [most] lines, read back from the end. Those that do not read are left out, and
     * said on System.err with why the last does not.
     */
    private fun newest(most: Int, ofTheLastLaunch: Boolean): Lines {
        val ring = bytes()
        val lines = ArrayDeque<LineBefore>()
        var unreadable = 0
        var why: OneRPCMisfit? = null
        var end = ring.size
        while (end > 0 && lines.size < most) {
            val start = ring.lastNewline(before = end - 1) + 1
            if (start == end - 1) {
                if (ofTheLastLaunch) break
            } else {
                val text = String(ring, start, end - 1 - start, Charsets.UTF_8)
                try {
                    lines.addFirst(oneRPCRead(text, serializer<LineBefore>(), "a line"))
                } catch (e: OneRPCUnreadableJson) {
                    unreadable++
                    why = why ?: e.why
                }
            }
            end = start
        }
        if (why != null) {
            System.err.println(
                "vigil could not read $unreadable lines of ${file.name}, the last: ${why.inWords()}",
            )
        }
        return Lines(lines, unreadable)
    }

    /** The bytes of the ring, which begin with a line and end with one. */
    private fun bytes(): ByteArray =
        FileInputStream(file).use {
            it.goToTheRing()
            val size = (it.channel.size() - it.channel.position()).toInt()
            readAtMost(it, size).also { read ->
                if (read.size < size) throw IOException("read $file")
            }
        }
}
