package vigil.sdk

import java.util.Collections
import java.util.IdentityHashMap

/**
 * The most bytes of a kept stack: escaped, it fits beside [MAX_TRACE_BYTES] of trace in base64 in
 * one exit record's batch.
 */
internal const val MAX_STACK_BYTES = 128 * 1024

/**
 * The most causes of an exception that are kept, the first of them and the root: vigil reads no
 * more of one. Each then has some 20 frames at the least.
 */
private const val MAX_CAUSES = 64

/** The bytes a line that says what was left out takes at the most. */
private const val NOTE_BYTES = 64

/** What a cause's own line begins with: `printStackTrace` indents those of a suppressed one. */
private const val CAUSE = "Caused by: "

/** What a line after an exception's message begins with. */
private val AFTER_THE_MESSAGE = listOf("\tat ", "\t... ", "\tSuppressed: ")

private val MORE = Regex("""\t\.\.\. ([0-9]{1,9}) more""")

/** An exception of a printed chain: its own line with its message's others, then its frames. */
private class Printed(val head: List<String>, val frames: List<String>)

/**
 * What `printStackTrace` writes of [throwable]. Where that throws, as an exception of the app's may
 * from its own message and the JVM does with no memory or stack left, it is said on System.err, and
 * the classes of its chain with their frames stand in its place, to the root, which [boundedStack]
 * keeps.
 */
internal fun stackOf(throwable: Throwable): String = runCatching {
    throwable.stackTraceToString()
}
    .getOrElse { why ->
        System.err.println("vigil could not write a crash's stack: ${nameOf(why)}")
        chainOf(throwable).joinToString(CAUSE) { one ->
            one.stackTrace.joinToString("", "${one.javaClass.name}\n") { "\tat $it\n" }
        }
    }

/**
 * [throwable] and its causes, the root last. A chain may be a circle, which ends at the first
 * exception that came before: the same one, as an exception's own `equals` may say it of another.
 */
private fun chainOf(throwable: Throwable): List<Throwable> {
    val seen = Collections.newSetFromMap(IdentityHashMap<Throwable, Boolean>())
    return generateSequence(throwable) { it.cause }.takeWhile(seen::add).toList()
}

/** [thrown] as it names itself, or by its class where that throws. */
internal fun nameOf(thrown: Throwable): String = runCatching {
    thrown.toString()
}
    .getOrElse { thrown.javaClass.name }

/**
 * [text], what `printStackTrace` writes, in at most [limit] bytes of UTF-8, with the root of its
 * chain whatever its length: the root is printed last, and a cut at the text's end would lose it.
 *
 * A quarter of the bytes is the exceptions' own lines and messages, the rest their frames. Where
 * the chain's messages are past theirs, each is cut to an equal share by [bounded]. Where the
 * frames are, each exception keeps the first that an equal share holds, and a line in the place of
 * the others says how many went, and how many lines beside them (a suppressed exception's). So the
 * frames that are kept turn on the frames alone: a fault has the same ones, and the same group at
 * vigil, whatever its messages say. Of more than [MAX_CAUSES] the first and the root are kept, and
 * a line before the root says how many went. vigil's reader of a Java stack counts what both lines
 * say (`sdk/testdata/cut-stack.txt`).
 */
internal fun boundedStack(text: String, limit: Int): String {
    val chain = printed(text)
    val left = chain.size - 1 - MAX_CAUSES
    val kept = if (left > 0) chain.take(MAX_CAUSES) + chain.last() else chain
    val headsRoom = limit / 4
    val headRoom =
        if (kept.sumOf { bytes(it.head) } > headsRoom) headsRoom / kept.size else headsRoom
    val framesRoom = limit - headsRoom - NOTE_BYTES
    val frameRoom =
        if (kept.sumOf { bytes(it.frames) } > framesRoom) framesRoom / kept.size else framesRoom
    val lines = mutableListOf<String>()
    kept.forEachIndexed { place, one ->
        if (left > 0 && place == kept.size - 1) lines += "\t... $left causes left out"
        lines += bounded(one.head.joinToString("\n"), headRoom - 1)
        lines += firstFrames(one.frames, frameRoom)
    }
    return lines.joinToString("\n", postfix = "\n")
}

/**
 * [message] and under it [stack], in at most [limit] bytes of UTF-8. Where they are longer, the
 * message is cut to a quarter by [bounded] and the stack to the rest by [boundedStack], so the
 * chain's root stays: before Android 11 a crash's own line is all that is left of it.
 */
internal fun withStack(message: String, stack: String, limit: Int): String {
    val whole = "$message\n$stack"
    if (whole.toByteArray().size <= limit) return whole
    val head = bounded(message, limit / 4) + "\n"
    return head + boundedStack(stack, limit - head.toByteArray().size)
}

private fun printed(text: String): List<Printed> {
    val lines = text.removeSuffix("\n").split("\n")
    val starts = lines.indices.filter { it == 0 || lines[it].startsWith(CAUSE) }
    return starts.mapIndexed { place, start ->
        val own = lines.subList(start, starts.getOrElse(place + 1) { lines.size })
        val head = own.takeWhile { line -> AFTER_THE_MESSAGE.none(line::startsWith) }
        Printed(head, own.drop(head.size))
    }
}

/** The first of [lines] in at most [room] bytes, with the line that says what others there were. */
private fun firstFrames(lines: List<String>, room: Int): List<String> {
    if (bytes(lines) <= room) return lines
    var free = room - NOTE_BYTES
    val kept = lines.takeWhile {
        free -= bytes(it)
        free >= 0
    }
    val others = lines.drop(kept.size)
    val frames = others.sumOf(::framesOf)
    val rest = others.count { framesOf(it) == 0L }
    return kept + "\t... $frames frames and $rest other lines left out"
}

/** The frames that [line] stands for: `... N more` are the last N of the exception before it. */
private fun framesOf(line: String): Long =
    if (line.startsWith("\tat ")) {
        1
    } else {
        MORE.matchEntire(line)?.let { it.groupValues[1].toLong() } ?: 0
    }

/** The bytes of [line] with its end. */
private fun bytes(line: String): Int = line.toByteArray().size + 1

private fun bytes(lines: List<String>): Int = lines.sumOf(::bytes)
