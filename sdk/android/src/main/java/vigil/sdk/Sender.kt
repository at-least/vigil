package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.MalformedURLException
import java.net.SocketTimeoutException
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
internal const val CALL_TIMEOUT_MS = 5 * 60 * 1000L

/** What vigil said to a batch. */
internal sealed interface Sent {
    /** Stored, now or before. */
    data object Stored : Sent

    /** A 400 with vigil's error body: vigil never stores this batch, which is deleted. */
    data class Refused(val reason: String) : Sent

    /**
     * Every other answer (a 401, a 429, a 503, and whatever does not read as vigil's, a 200 and a
     * 400 among them) and the network: the same batch, later. [afterMs] is the time that a 429 or a
     * 503 named, null where none did.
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
            URL(base).takeIf { it.protocol in HTTP_SCHEMES }?.let { base }
                ?: throw MalformedURLException("$url is not an http or https URL")
        } catch (e: MalformedURLException) {
            System.err.println("vigil was given no URL it can send to: $e")
            null
        }

    override fun send(batch: SendBatch.Input): Sent {
        val base = base ?: return Sent.Later("$url is not a URL")
        return try {
            answerTo(batch, Transport(base))
        } catch (broken: BrokenCall) {
            answerToNoBody(batch, base, broken)
        }
    }

    /**
     * What answers at vigil's address to the call with no body, asked where a call broke once it
     * was connected: a server that answers before it has read a body of some hundred KB, and
     * closes, breaks the write of the rest, and on Android HttpURLConnection then gives no answer.
     * That answer (a proxy's own, vigil's 429) goes by what the call is and not by its batch, so
     * this one is the same. What only a call with a body is told, or none, says nothing of the
     * batch: it is later for what [broken] says.
     */
    private fun answerToNoBody(
        batch: SendBatch.Input,
        base: String,
        broken: BrokenCall,
    ): Sent.Later =
        try {
            answerTo(batch, Transport(base, withBody = false)) as? Sent.Later
                ?: Sent.Later("${broken.cause}")
        } catch (again: BrokenCall) {
            Sent.Later("${broken.cause}, and with no body: ${again.cause}")
        }

    /** The answer to [batch], or what failed the call; one that broke throws [BrokenCall]. */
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
                is OneRPCUnwritableInput -> Sent.Refused(e.toString())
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
                                    transport.retryAfterSeconds ?: first?.meta?.retryAfterSeconds,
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
        } catch (e: BrokenCall) {
            throw e
        } catch (e: IOException) {
            Sent.Later(e.toString())
        } catch (e: RuntimeException) {
            // HttpURLConnection refuses a header or a permission this way: one failed send, said
            // once a streak
            Sent.Later(e.toString())
        }

    /** The time a [status] that means later names by [seconds]; none that is no time to wait. */
    private fun waitNamed(status: Int, seconds: Long?): Long? =
        seconds
            ?.takeIf { status in LATER_STATUSES && it > 0 }
            // what is longer than any backoff is cut to one by who waits
            ?.let { minOf(it, Int.MAX_VALUE.toLong()) * 1_000 }

    /** The API's requests sent to [base]. */
    private inner class Transport(private val base: String, private val withBody: Boolean = true) :
        OneRPCSignedInTransport {
        /** What the answer's `Retry-After` says, where it is a number of seconds. */
        var retryAfterSeconds: Long? = null
            private set

        override suspend fun send(request: OneRPCRequest): OneRPCResponse {
            val zipped = if (withBody) zipped(request.body.orEmpty()) else ByteArray(0)
            val (answer, retryAfter) = post(URL(base + request.path), request.verb.name, zipped)
            retryAfterSeconds = retryAfter?.trim()?.toLongOrNull()
            return answer
        }
    }

    private fun zipped(body: String): ByteArray =
        ByteArrayOutputStream()
            .also { out -> GZIPOutputStream(out).use { it.write(body.toByteArray()) } }
            .toByteArray()

    /**
     * One request, its body gzipped; the answer's body is read up to [MAX_ANSWER_BYTES]. The whole
     * call is ended past [callTimeoutMs], from a thread of its own: HttpURLConnection has no
     * timeout for what the network does not take of a body, and its own for reading begins anew at
     * each byte, an answer's head among it, so either would hold up every send of the launch.
     */
    private fun post(url: URL, verb: String, zipped: ByteArray): Pair<OneRPCResponse, String?> {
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
    ): Pair<OneRPCResponse, String?> {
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
        c.connect()
        return try {
            c.outputStream.use { it.write(zipped) }
            val status = c.responseCode
            val body = (if (status < 400) c.inputStream else c.errorStream)
            val read = body?.use { readAtMost(it, MAX_ANSWER_BYTES) }
            val text = read?.toString(Charsets.UTF_8).orEmpty()
            OneRPCResponse(status, text) to c.getHeaderField("Retry-After")
        } catch (e: SocketTimeoutException) {
            // nothing broke: it was waited for, and again it would be
            throw e
        } catch (e: IOException) {
            throw BrokenCall(e)
        }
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

/** What failed a call that had its connection: whether it was answered is not known. */
private class BrokenCall(cause: IOException) : IOException(cause)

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
 * [block] run to its end on this thread: the API's client functions suspend only in
 * [OneRPCSignedInTransport.send], and [HttpSender]'s returns without suspending, so no coroutine
 * library is needed.
 */
private fun <T> inPlace(block: suspend () -> T): T {
    var result: Result<T>? = null
    block.startCoroutine(Continuation(EmptyCoroutineContext) { result = it })
    return checkNotNull(result) { "the API's call suspended" }.getOrThrow()
}
