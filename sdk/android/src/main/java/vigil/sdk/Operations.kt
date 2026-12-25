@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.security.SecureRandom
import kotlin.time.Instant
import kotlinx.serialization.Serializable
import vigil.sdk.api.Attribute
import vigil.sdk.api.Operation as OperationRecord
import vigil.sdk.api.OperationOutcome

/** An operation's trace and span: 32 and 16 lowercase hex digits, never all zero (W3C). */
internal data class SpanIds(val traceID: String, val spanID: String) {
    /** The W3C header: version 00, the ids, and the flags, `01` for a sampled launch. */
    fun traceparent(sampled: Boolean): String = "00-$traceID-$spanID-${if (sampled) "01" else "00"}"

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
 * vigil's `tracestate` entry for a launch sampled at [rate] by the settings vigil answered: the
 * app's service, which is its platform, and the rate as [Sampling.rateText] writes it.
 */
internal fun tracestate(rate: Double): String = "vigil=s:android;r:${Sampling.rateText(rate)}"

/**
 * An operation begun and not yet ended, as `operations.running` keeps it: a launch that dies before
 * its end leaves it there, and the next launch records it as `failed("not ended")`.
 */
@Serializable
internal data class Begun(
    val name: String,
    val traceID: String,
    val spanID: String,
    val startMs: Long,
    val attributes: List<Attribute>,
) {
    /** The record vigil takes: an app's operation is a root, as no request reaches an app. */
    fun record(outcome: Vigil.Outcome, durationMs: Long, count: Long): OperationRecord =
        OperationRecord(
            name = name,
            traceID = traceID,
            spanID = spanID,
            start = Instant.fromEpochMilliseconds(startMs),
            // vigil refuses a negative duration
            durationMs = durationMs.coerceAtLeast(0),
            outcome =
                when (outcome) {
                    Vigil.Outcome.Ok -> OperationOutcome.ok
                    is Vigil.Outcome.Failed -> OperationOutcome.failed
                },
            reason =
                (outcome as? Vigil.Outcome.Failed)?.let {
                    bounded(it.reason.toString(), MAX_VALUE_BYTES)
                },
            attributes = attributes,
            count = count,
        )
}

/**
 * Whether [operation] is a problem, which a launch outside the sample sends: a failure, or a run
 * past its name's budget in [budgets] (vigil's test, `>`); with no settings, a failure alone.
 */
internal fun isProblem(operation: OperationRecord, budgets: Map<String, Long>?): Boolean =
    operation.outcome == OperationOutcome.failed ||
        budgets?.get(operation.name)?.let { operation.durationMs > it } == true

/**
 * The app's attributes, the first [MAX_ATTRIBUTES] ordered by key, each key and value cut to the
 * bytes vigil takes: a line or an operation stays far under a batch's limit. The order is the key's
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

/** The most attributes a line or an operation keeps: a guess, measured on no app. */
internal const val MAX_ATTRIBUTES = 32

/**
 * [text] in at most [limit] bytes of UTF-8: of a longer one its beginning and how many bytes were
 * left out, `+N_bytes`, as vigil itself cuts one, which so cuts none of these again
 * (`sdk/testdata/cuts.json`). A name is cut by [cutBytes], with nothing after it.
 */
internal fun bounded(text: String, limit: Int): String {
    val bytes = text.toByteArray().size
    if (bytes <= limit) return text
    // no note is longer than the one of all its bytes
    val kept = cutBytes(text, limit - "+${bytes}_bytes".length)
    return "$kept+${bytes - kept.toByteArray().size}_bytes"
}

/** [text] cut to at most [limit] bytes of UTF-8, at a code point's start. */
internal fun cutBytes(text: String, limit: Int): String {
    if (text.toByteArray().size <= limit) return text
    var bytes = 0
    var end = 0
    while (end < text.length) {
        val point = text.codePointAt(end)
        val size = String(Character.toChars(point)).toByteArray().size
        if (bytes + size > limit) break
        bytes += size
        end += Character.charCount(point)
    }
    return text.substring(0, end)
}

/** The most bytes of an operation's name or an attribute's key: a guess, measured on no app. */
internal const val MAX_NAME_BYTES = 128

/**
 * The most bytes of an attribute's value, a failure's reason, or an exit record's description and
 * process name: a guess, measured on no app.
 */
internal const val MAX_VALUE_BYTES = 1_024
