@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.security.SecureRandom
import kotlin.time.Instant
import kotlinx.serialization.Serializable
import vigil.sdk.api.AppOperation
import vigil.sdk.api.Attribute
import vigil.sdk.api.LineBefore
import vigil.sdk.api.Outcome as SentOutcome

/** An operation's trace and span: 32 and 16 lowercase hex digits, never all zero (W3C). */
internal data class SpanIds(val traceID: String, val spanID: String) {
    /** The W3C header: version 00, the ids, and the flags, `01`, as every operation is sent. */
    fun traceparent(): String = "00-$traceID-$spanID-01"

    companion object {
        private val random = SecureRandom()

        fun random(): SpanIds = SpanIds(hex(TRACE_ID_BYTES), hex(SPAN_ID_BYTES))

        private fun hex(size: Int): String {
            val bytes = ByteArray(size)
            do random.nextBytes(bytes) while (bytes.all { it == 0.toByte() })
            return bytes.joinToString("") { "%02x".format(java.util.Locale.ROOT, it) }
        }

        private const val TRACE_ID_BYTES = 16
        private const val SPAN_ID_BYTES = 8
    }
}

/**
 * An operation begun and not yet ended, as `operations.running` keeps it: a launch that dies before
 * its end leaves it there, and the next launch records it as `failed`, `not_ended`.
 */
@Serializable
internal data class Begun(
    val name: String,
    val traceID: String,
    val spanID: String,
    @Serializable(with = TimeMsSerializer::class) val startMs: Long,
) {
    fun failed(word: String, durationMs: Long, before: List<LineBefore>): AppOperation =
        ended(End(SentOutcome.failed, word), durationMs, before)

    /** The record vigil takes: an app's operation is a root, as no request reaches an app. */
    fun ended(end: End, durationMs: Long, before: List<LineBefore>): AppOperation =
        AppOperation(
            name = name,
            traceID = traceID,
            spanID = spanID,
            start = Instant.fromEpochMilliseconds(startMs),
            // vigil refuses a negative duration
            durationMicroseconds = durationMs.coerceAtLeast(0) * MICROSECONDS_PER_MS,
            outcome = end.outcome,
            word = end.word,
            before = before,
        )
}

// no companion's: a private one of a serializable class takes the name its serializer is found by
private const val MICROSECONDS_PER_MS = 1_000

/** An outcome as it is sent: [word] is null of an `ok` that has no kinds, and of nothing else. */
internal class End(val outcome: SentOutcome, val word: String?) {
    companion object {
        fun of(outcome: Vigil.Outcome): End =
            when (outcome) {
                is Vigil.Outcome.Ok -> End(SentOutcome.ok, outcome.word?.let { textOf(it.word) })
                is Vigil.Outcome.Refused -> End(SentOutcome.refused, textOf(outcome.word.word))
                is Vigil.Outcome.Failed -> End(SentOutcome.failed, textOf(outcome.word.word))
            }

        /** Cut as a name is. A class of the app's in Java may answer a null, written as "null". */
        private fun textOf(word: String?): String = cutBytes(word.toString(), MAX_NAME_BYTES)
    }
}

/**
 * The app's attributes, the first [MAX_ATTRIBUTES] ordered by key, each key and value cut to the
 * bytes vigil takes: a line or an error stays far under a batch's limit. The order is the key's
 * code points as sent, unnormalized, which the Swift SDK compares its keys' scalars by (a Swift
 * dictionary keeps no order of its own): a Kotlin String compares by UTF-16 units, and a Swift
 * String with < compares canonically equivalent keys alike.
 *
 * A Java caller may give a map that is null, which is none, and one that holds a null, which is
 * written as "null".
 */
internal fun attributesOf(attributes: Map<out String?, String?>?): List<Attribute> =
    attributes
        .orEmpty()
        .map { (key, value) -> key.toString() to value.toString() }
        .sortedWith { a, b -> compareCodePoints(a.first, b.first) }
        .take(MAX_ATTRIBUTES)
        .map { (key, value) ->
            Attribute(key = cutBytes(key, MAX_NAME_BYTES), value = bounded(value, MAX_VALUE_BYTES))
        }

private fun compareCodePoints(a: String, b: String): Int {
    val x = a.codePoints().toArray()
    val y = b.codePoints().toArray()
    for (i in 0 until minOf(x.size, y.size)) {
        if (x[i] != y[i]) return x[i].compareTo(y[i])
    }
    return x.size.compareTo(y.size)
}

/** The most attributes a line keeps, and the error it is: a guess, measured on no app. */
internal const val MAX_ATTRIBUTES = 32

/**
 * [text] in at most [limit] bytes of UTF-8: of a longer one its beginning and how many bytes were
 * left out, `+N_bytes`, as vigil itself cuts one, which so cuts none of these again
 * (`sdk/testdata/cuts.json`). A name is cut by [cutBytes], with nothing after it.
 */
internal fun bounded(text: String, limit: Int): String {
    val bytes = bytesIn(text)
    if (bytes <= limit) return text
    // no note is longer than the one of all its bytes
    val kept = cutBytes(text, limit - "+${bytes}_bytes".length)
    return "$kept+${bytes - bytesIn(kept)}_bytes"
}

/** [text] cut to at most [limit] bytes of UTF-8, at a code point's start. */
internal fun cutBytes(text: String, limit: Int): String {
    var bytes = 0
    var end = 0
    while (end < text.length) {
        val point = text.codePointAt(end)
        bytes += bytesOf(point)
        if (bytes > limit) return text.substring(0, end)
        end += Character.charCount(point)
    }
    return text
}

/**
 * The bytes of [text] in UTF-8, counted without making them: a crash's stack is cut by the thread
 * that crashes, for which there may be hardly any memory.
 */
internal fun bytesIn(text: String): Int {
    var bytes = 0
    var at = 0
    while (at < text.length) {
        val point = text.codePointAt(at)
        bytes += bytesOf(point)
        at += Character.charCount(point)
    }
    return bytes
}

/** What the code point [point] takes in UTF-8. */
private fun bytesOf(point: Int): Int =
    when {
        point < 0x80 -> 1
        point < 0x800 -> 2
        // half a surrogate pair alone, which is written as "?"
        point in 0xD800..0xDFFF -> 1
        point < 0x10000 -> 3
        else -> 4
    }

/**
 * The most bytes of an operation's name, of its word, or of an attribute's key: a guess, measured
 * on no app.
 */
internal const val MAX_NAME_BYTES = 128

/**
 * The most bytes of an attribute's value, or of an exit record's description and process name: a
 * guess, measured on no app.
 */
internal const val MAX_VALUE_BYTES = 1_024
