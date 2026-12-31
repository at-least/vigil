package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.MalformedURLException
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URISyntaxException
import java.net.URL
import java.util.Timer
import java.util.TimerTask
import java.util.zip.GZIPOutputStream
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine
import vigil.sdk.api.OneRPCCallException
import vigil.sdk.api.OneRPCRefused
import vigil.sdk.api.OneRPCRequest
import vigil.sdk.api.OneRPCResponse
import vigil.sdk.api.OneRPCSignedInTransport
import vigil.sdk.api.OneRPCUnreadableAnswer
import vigil.sdk.api.OneRPCUnwritableInput
import vigil.sdk.api.SendBatch
import vigil.sdk.api.sendBatch

/**
 * How long a call may take, its answer's last byte among it: a guess, measured on no app, which
 * leaves a batch at its limit the time a slow network needs.
 */
private const val CALL_TIMEOUT_MS = 5 * 60 * 1000L

/** What vigil said to a batch. */
internal sealed interface Sent {
    /** Stored, now or before. */
    data object Stored : Sent

    /** A 400 with vigil's error body: vigil never stores this batch, which is deleted. */
    data class Refused(val reason: String) : Sent

    /**
     * Every other answer (a 401, a 429, a 503, and whatever does not read as vigil's or is longer
     * than is read of one, a 200 and a 400 among them) and the network: the same batch, later.
     * [afterMs] is the time that a 429 or a 503 named, null where none did.
     */
    data class Later(val reason: String, val afterMs: Long? = null) : Sent
}

/**
 * vigil's one call. It returns once it was answered or has failed, for as long as the network
 * takes, so [Recorder] makes it on a thread that writes nothing.
 */
internal fun interface Sender {
    fun send(batch: SendBatch.Input): Sent
}

/**
 * Sends a batch with the API's `sendBatch`, over an [OneRPCSignedInTransport] that POSTs its body
 * gzipped (java.util.zip) on the platform's HttpURLConnection: the SDK brings no HTTP library into
 * the app, so it cannot meet another version of one there. A call may take [callTimeoutMs], its
 * answer's last byte among it.
 */
internal class HttpSender(
    private val url: String,
    private val key: String,
    private val callTimeoutMs: Long = CALL_TIMEOUT_MS,
) : Sender {
    /**
     * What a request's path is appended to, or null for a URL the app gave that is none, or of
     * another scheme than http's (an `ftp:` or `file:` URL opens no HttpURLConnection): every send
     * is then later, and `start` never fails.
     */
    private val base: String? =
        try {
            val base = url.trimEnd('/') + "/"
            urlOf(base).takeIf { it.protocol in HTTP_SCHEMES }?.let { base }
                ?: throw MalformedURLException("$url is not an http or https URL")
        } catch (e: MalformedURLException) {
            System.err.println("vigil was given no URL it can send to: $e")
            null
        }

    override fun send(batch: SendBatch.Input): Sent {
        val base = base ?: return Sent.Later("$url is not a URL")
        return answerTo(batch, Transport(base))
    }

    /** The answer to [batch], or what failed the call. */
    private fun answerTo(batch: SendBatch.Input, transport: Transport): Sent =
        try {
            val stored = inPlace { transport.sendBatch(batch) }.batchID
            if (stored == batch.batchID) {
                Sent.Stored
            } else {
                Sent.Later("http 200: not vigil's answer: it names another batch")
            }
        } catch (e: OneRPCCallException) {
            when (e) {
                // a batch JSON cannot hold is one it never will
                is OneRPCUnwritableInput -> {
                    Sent.Refused(e.toString())
                }
                is OneRPCRefused -> {
                    val first = e.error.errors.firstOrNull()
                    val said =
                        cutBytes(first?.detail.orEmpty().ifEmpty { "no detail" }, MAX_REASON_BYTES)
                    when (e.status) {
                        400 -> Sent.Refused(said)
                        else ->
                            Sent.Later(
                                "http ${e.status}: $said",
                                waitNamed(
                                    e.status,
                                    headsSeconds = transport.retryAfterSeconds,
                                    bodysSeconds = first?.meta?.retryAfterSeconds,
                                ),
                            )
                    }
                }
                // a proxy's or a captive portal's, whose 200 stored no batch and whose 400 refused
                // none: taken for vigil's, it would delete the whole queue in one tick
                is OneRPCUnreadableAnswer -> {
                    val page = e.response.body.ifEmpty { "an empty body" }
                    val said = cutBytes(page, MAX_REASON_BYTES)
                    Sent.Later(
                        "http ${e.response.status}: not vigil's answer: $said",
                        waitNamed(e.response.status, transport.retryAfterSeconds),
                    )
                }
            }
        } catch (e: CutAnswer) {
            val said = cutBytes(e.beginning, MAX_REASON_BYTES)
            Sent.Later(
                "http ${e.status}: not vigil's answer, as it is longer than $MAX_ANSWER_BYTES " +
                    "bytes: $said",
                waitNamed(e.status, transport.retryAfterSeconds),
            )
        } catch (e: IOException) {
            // among them a call that broke as what answered closed before it had read the body,
            // whose answer Android's HttpURLConnection loses: no other call asks for it, as hardly
            // a batch, sealed at a megabyte and gzipped, passes the 256 KB that a proxy reads of a
            // body it answers early, and all it could tell is the time to wait that a 429 names
            Sent.Later(e.toString())
        } catch (e: RuntimeException) {
            // HttpURLConnection refuses a header or a permission this way: one failed send, said
            // once a streak
            Sent.Later(e.toString())
        }

    /**
     * The time a [status] that means later names, in its head or else in its body: the first of
     * [headsSeconds] and [bodysSeconds] that is a time to wait.
     */
    private fun waitNamed(status: Int, headsSeconds: Long?, bodysSeconds: Long? = null): Long? =
        listOf(headsSeconds, bodysSeconds)
            .firstOrNull { it != null && it > 0 }
            ?.takeIf { status in LATER_STATUSES }
            // what is longer than any backoff is cut to one by who waits
            ?.let { minOf(it, Int.MAX_VALUE.toLong()) * 1_000 }

    /** The API's requests sent to [base]. */
    private inner class Transport(private val base: String) : OneRPCSignedInTransport {
        /** What the answer's `Retry-After` says, where it is a number of seconds. */
        var retryAfterSeconds: Long? = null
            private set

        override suspend fun send(request: OneRPCRequest): OneRPCResponse {
            val answer =
                post(
                    urlOf(base + request.path),
                    request.verb.name,
                    zipped(request.body.orEmpty()),
                )
            retryAfterSeconds = answer.retryAfter?.trim()?.toLongOrNull()
            val text = String(answer.body, 0, minOf(answer.body.size, MAX_ANSWER_BYTES))
            // thrown before the API's client reads it: up to the cut it may be JSON of vigil's
            if (answer.body.size > MAX_ANSWER_BYTES) throw CutAnswer(answer.status, text)
            return OneRPCResponse(answer.status, text)
        }
    }

    private fun zipped(body: String): ByteArray =
        ByteArrayOutputStream()
            .also { out -> GZIPOutputStream(out).use { it.write(body.toByteArray()) } }
            .toByteArray()

    /**
     * One request, its body gzipped; the answer's body is read up to a byte past
     * [MAX_ANSWER_BYTES], by which one that is longer is told. The whole call is ended past
     * [callTimeoutMs], from a thread of its own: HttpURLConnection has no timeout for what the
     * network does not take of a body, and its own for reading begins anew at each byte, an
     * answer's head among it, so either would hold up every send of the launch.
     */
    private fun post(url: URL, verb: String, zipped: ByteArray): Answer {
        val c = url.openConnection() as HttpURLConnection
        val timer = Timer("vigil-call-timeout", true)
        val end = Disconnect(c)
        // again each second: one that is ended as it writes may connect anew to read an answer
        timer.schedule(end, callTimeoutMs, 1_000)
        val answer = runCatching { exchange(c, verb, zipped) }
        timer.cancel()
        c.disconnect()
        // what the closed connection threw, or gave as the end of a body, is no answer
        if (end.hasRun) {
            throw SocketTimeoutException("no whole answer in $callTimeoutMs ms").apply {
                initCause(answer.exceptionOrNull())
            }
        }
        return answer.getOrThrow()
    }

    /** Sends [zipped] by [c], and reads the answer and its `Retry-After`. */
    private fun exchange(
        c: HttpURLConnection,
        verb: String,
        zipped: ByteArray,
    ): Answer {
        c.requestMethod = verb
        c.doOutput = true
        // what answers at vigil's address may name any other: left to follow it, Android would ask
        // that one by a GET, which stores nothing, and tell it the key
        c.instanceFollowRedirects = false
        c.connectTimeout = TIMEOUT_MS
        c.readTimeout = TIMEOUT_MS
        c.setFixedLengthStreamingMode(zipped.size)
        c.setRequestProperty("Content-Type", "application/json")
        c.setRequestProperty("Content-Encoding", "gzip")
        c.setRequestProperty("Authorization", "Bearer $key")
        c.outputStream.use { it.write(zipped) }
        val status = c.responseCode
        val body = if (status < 400) c.inputStream else c.errorStream
        val read = body?.use { readAtMost(it, MAX_ANSWER_BYTES + 1) } ?: ByteArray(0)
        return Answer(status, read, c.getHeaderField("Retry-After"))
    }

    private companion object {
        /** To connect, and for each read of the answer. */
        const val TIMEOUT_MS = 30_000

        val HTTP_SCHEMES = setOf("http", "https")
        const val MAX_ANSWER_BYTES = 64 * 1024
        const val MAX_REASON_BYTES = 200

        /** Too many requests, and unavailable. */
        val LATER_STATUSES = setOf(429, 503)
    }
}

/** What came back of a call: its [body] as far as it was read, and its `Retry-After`. */
private class Answer(val status: Int, val body: ByteArray, val retryAfter: String?)

/**
 * An answer longer than is read of one, whose [beginning] is what was read: vigil's own is far
 * under that, and what is not known whole is taken for none of its.
 */
private class CutAnswer(val status: Int, val beginning: String) :
    IOException("an answer of status $status was cut")

/** Ends [connection], whatever its call waits for. */
private class Disconnect(private val connection: HttpURLConnection) : TimerTask() {
    // set by the timer's thread and read by the call's, which waits in the network and hears none
    @Volatile var hasRun = false

    override fun run() {
        hasRun = true
        // an exception that leaves the thread ends the app
        runCatching { connection.disconnect() }
            .onFailure {
                System.err.println("vigil could not end a call past its time: $it")
            }
    }
}

/**
 * [text] as a URL, by `URI` where the JDK's `URL(String)` is deprecated: a text that is no URL was
 * no URI or a URI with no scheme, which is said as `URL(String)` said it, by a
 * MalformedURLException, which is what [HttpSender] catches.
 */
private fun urlOf(text: String): URL =
    try {
        URI(text).toURL()
    } catch (e: URISyntaxException) {
        throw MalformedURLException(e.message).apply { initCause(e) }
    } catch (e: IllegalArgumentException) {
        // a URI with no scheme, which a JDK from 20 says so; Android by a MalformedURLException
        throw MalformedURLException(e.message).apply { initCause(e) }
    }

/**
 * [block] run to its end on this thread: the API's client functions suspend only in
 * [OneRPCSignedInTransport.send], and [HttpSender]'s returns without suspending, so no coroutine
 * library is needed.
 */
private fun <T> inPlace(block: suspend () -> T): T {
    var result: Result<T>? = null
    block.startCoroutine(Continuation(EmptyCoroutineContext) { result = it })
    return checkNotNull(result) { "the API's call suspended" }.getOrThrow()
}
