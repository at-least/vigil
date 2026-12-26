package vigil.sdk

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile

/*
 * The calls of java.io.File that change files or list a folder, and answer a failure by a false or a null that a caller
 * can pass over, each here throwing instead: a batch left in place would be sent again at every tick, a folder that does
 * not list would read as an empty queue. The recorder stops at what is thrown, with its one line. checks/ refuses such a
 * call in any other file of the SDK (`silentFileCalls`). It does not refuse a question, `exists`, `isFile`, `length` or
 * `lastModified`, which stands wherever it is asked and answers a failure by false or 0, as for a file that is not there.
 */

/** Deletes [file], a folder with all in it; one that is not there is deleted already. */
internal fun deleteOrThrow(file: File) {
    if (!file.deleteRecursively()) throw IOException("delete $file")
}

/** Makes the folder [dir], and those it is in, where they are not there. */
internal fun makeFolder(dir: File) {
    if (!dir.mkdirs() && !dir.isDirectory) throw IOException("make the folder $dir")
}

/** The files in [dir], in no order. */
internal fun filesIn(dir: File): List<File> =
    dir.listFiles()?.toList() ?: throw IOException("list $dir")

internal fun renameOrThrow(from: File, to: File) {
    if (!from.renameTo(to)) throw IOException("rename $from to $to")
}

/** Writes [bytes] beside [file] and renames them there: a kill leaves the file before. */
internal fun writeAtomically(file: File, bytes: ByteArray) {
    val tmp = File(file.path + ".tmp")
    tmp.writeBytes(bytes)
    renameOrThrow(tmp, file)
}

/**
 * Takes away what follows the last newline of [file], one JSON a line: what a kill cut as it was
 * written, to which the next line would else be joined. Returns whether there was any.
 */
internal fun cutAtLastNewline(file: File): Boolean {
    if (!file.exists()) return false
    RandomAccessFile(file, "rw").use { opened ->
        val length = opened.length()
        var end = length
        val block = ByteArray(BLOCK_BYTES)
        while (end > 0) {
            val from = maxOf(0, end - BLOCK_BYTES)
            opened.seek(from)
            opened.readFully(block, 0, (end - from).toInt())
            val newline = block.lastNewline(before = (end - from).toInt())
            if (newline >= 0) {
                end = from + newline + 1
                break
            }
            end = from
        }
        if (end == length) return false
        opened.setLength(end)
        return true
    }
}

/** The place of the last newline of the first [before] bytes, or -1. */
internal fun ByteArray.lastNewline(before: Int): Int {
    var at = before - 1
    while (at >= 0 && this[at] != NEWLINE) at--
    return at
}

internal const val NEWLINE = '\n'.code.toByte()

private const val BLOCK_BYTES = 8_192
