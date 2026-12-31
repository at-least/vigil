package vigil.sdk

import com.sun.net.httpserver.HttpServer
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.Base64
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.GZIPInputStream
import kotlin.concurrent.thread
import kotlin.random.Random
import kotlinx.serialization.serializer
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import vigil.sdk.api.OneRPCJson
import vigil.sdk.api.SendBatch

/** vigil's v1/SendBatch as ingest answers it: 200, or a status and its error body. */
class HttpSenderTest {
    private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
    private var status = 200
    private var errorBody = ""
    private var storedBody = """{"batchID":"0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b"}"""
    private var location: String? = null
    private var retryAfter: String? = null
    private var path = ""
    private var got = ByteArray(0)
    private var auth = ""
    private var contentType = ""
    private var contentEncoding = ""

    init {
        server.createContext("/") { ex ->
            path = ex.requestURI.path
            auth = ex.requestHeaders.getFirst("Authorization").orEmpty()
            contentType = ex.requestHeaders.getFirst("Content-Type").orEmpty()
            contentEncoding = ex.requestHeaders.getFirst("Content-Encoding").orEmpty()
            val raw = ex.requestBody.readBytes()
            got =
                if (contentEncoding == "gzip") {
                    GZIPInputStream(raw.inputStream()).readBytes()
                } else {
                    raw
                }
            val b = (if (status == 200) storedBody else errorBody).toByteArray()
            ex.responseHeaders.add("Content-Type", "application/json")
            location?.let { ex.responseHeaders.add("Location", it) }
            retryAfter?.let { ex.responseHeaders.add("Retry-After", it) }
            ex.sendResponseHeaders(status, b.size.toLong())
            ex.responseBody.write(b)
            ex.close()
        }
        server.start()
    }

    @After
    fun stop() {
        server.stop(0)
    }

    private val sender = HttpSender("http://127.0.0.1:${server.address.port}/", "key-1")
    private val batch = batchOf(launchOf("219"))

    @Test
    fun aStoredBatchArrivesWholeAsGzippedJsonWithTheBearerKey() {
        assertEquals(Sent.Stored, sender.send(batch))
        assertEquals("/v1/SendBatch", path)
        assertArrayEquals(
            OneRPCJson.encodeToString(serializer<SendBatch.Input>(), batch).toByteArray(),
            got,
        )
        assertEquals("Bearer key-1", auth)
        assertEquals("application/json", contentType)
        assertEquals("gzip", contentEncoding)
    }

    @Test
    fun a400IsRefusedWithVigilsDetail() {
        status = 400
        errorBody =
            """{"errors":[{"code":"PARAMETER_ERROR.INVALID","detail":"the body is not a batch: """ +
                """launch: missing","status":"400","title":"An invalid parameter"}]}"""
        assertEquals(
            Sent.Refused("the body is not a batch: launch: missing"),
            sender.send(batch),
        )
    }

    /** Only a refused batch is deleted: a wrong key or a busy vigil must leave it on the device. */
    @Test
    fun everyOtherAnswerKeepsTheBatchForLaterAndNamesItsStatus() {
        // the JVM's HttpURLConnection gives no error body for a 401 in streaming mode; the status
        // is what decides
        for (http in listOf(401, 404, 413, 429, 500, 503)) {
            status = http
            errorBody =
                """{"errors":[{"code":"BUSY","detail":"send again later","status":"$http",""" +
                    """"title":"Busy"}]}"""
            val sent = sender.send(batch)
            assertTrue("$http: $sent", sent is Sent.Later && sent.reason.startsWith("http $http"))
        }
        assertEquals(Sent.Later("http 503: send again later"), sender.send(batch))
    }

    /**
     * A 429 or a 503 names a time to wait in `Retry-After` or, where that is no number of seconds
     * past 0, in its error's `meta`: a proxy's page that is not vigil's too. One of another status
     * is not a time to send again after.
     */
    @Test
    fun theTimeToWaitIsTheAnswers() {
        fun wait(): Long? {
            val of = "http $status, Retry-After $retryAfter, $errorBody"
            return later(of, sender.send(batch)).afterMs
        }
        fun vigils(meta: String) =
            """{"errors":[{"code":"BUSY","detail":"later","status":"$status","title":"Busy"$meta}]}"""
        for (http in listOf(429, 503)) {
            status = http
            retryAfter = null
            errorBody = vigils("")
            assertEquals("none named", null, wait())
            errorBody = vigils(""","meta":{"retry_after_seconds":7}""")
            assertEquals(7_000L, wait())
            retryAfter = "2"
            assertEquals("the header first", 2_000L, wait())
            errorBody = "<html>Busy</html>"
            assertEquals("a proxy's", 2_000L, wait())
            val noTimes = listOf("0", "-5", "Wed, 21 Oct 2026 07:28:00 GMT")
            for (none in noTimes) {
                retryAfter = none
                errorBody = "<html>Busy</html>"
                assertEquals(none, null, wait())
                errorBody = vigils(""","meta":{"retry_after_seconds":7}""")
                assertEquals("$none hides none of the body's", 7_000L, wait())
                errorBody = vigils(""","meta":{"retry_after_seconds":0}""")
                assertEquals("$none and 0", null, wait())
            }
            retryAfter = "${Long.MAX_VALUE}"
            assertEquals(Int.MAX_VALUE * 1_000L, wait())
        }
        status = 500
        retryAfter = "2"
        assertEquals(null, wait())
    }

    /**
     * A 200 of something in front of vigil (Caddy's empty one where no route matches) stored
     * nothing, nor did one that names another batch: this one stays on the device.
     */
    @Test
    fun a200ThatIsNotVigilsAnswerIsLater() {
        val long = "x".repeat(300)
        val another = """{"batchID":"2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b"}"""
        for ((body, said) in
            listOf(
                "" to "an empty body",
                "{}" to "{}",
                long to long.take(200),
                another to "it names another batch",
            )) {
            storedBody = body
            assertEquals(
                Sent.Later("http 200: not vigil's answer: $said"),
                sender.send(batch),
            )
        }
    }

    @Test
    fun a400ThatNamesNoErrorIsRefused() {
        status = 400
        errorBody = """{"errors":[]}"""
        assertEquals(Sent.Refused("no detail"), sender.send(batch))
    }

    /**
     * A 400 that does not read as vigil's error body is another's (a captive portal's page, a
     * proxy's whose TLS or Host is set up wrong), which would empty the queue in one tick: the
     * batch stays.
     */
    @Test
    fun a400ThatIsNotVigilsIsLater() {
        status = 400
        for ((body, said) in
            listOf(
                "<html>Bad Request</html>" to "<html>Bad Request</html>",
                "" to "an empty body",
                """{"error":"bad request"}""" to """{"error":"bad request"}""",
            )) {
            errorBody = body
            assertEquals(
                Sent.Later("http 400: not vigil's answer: $said"),
                sender.send(batch),
            )
        }
    }

    /** What is no answer of vigil's is said as it is, whatever its status, cut by its bytes. */
    @Test
    fun aProxysPageIsSaidAsItIsCutShort() {
        status = 502
        errorBody = "<html>Bad Gateway</html>" + " ".repeat(1_000_000)
        assertEquals(
            Sent.Later(
                "http 502: not vigil's answer, as it is longer than 65536 bytes: " +
                    "<html>Bad Gateway</html>" +
                    " ".repeat(176),
            ),
            sender.send(batch),
        )
        errorBody = "購".repeat(100)
        assertEquals(
            "200 bytes, not characters",
            Sent.Later("http 502: not vigil's answer: " + "購".repeat(66)),
            sender.send(batch),
        )
    }

    /**
     * What answers at vigil's address may name any other, whose answer is none of vigil's: a
     * redirect is an answer like any that stored nothing, and the batch stays.
     */
    @Test
    fun aRedirectIsNotFollowed() {
        val asked = AtomicInteger()
        val elsewhere = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        elsewhere.createContext("/") { ex ->
            asked.incrementAndGet()
            ex.sendResponseHeaders(400, -1)
            ex.close()
        }
        elsewhere.start()
        try {
            location = "http://127.0.0.1:${elsewhere.address.port}/"
            for (moved in listOf(301, 302, 303, 307, 308)) {
                status = moved
                assertEquals(
                    Sent.Later("http $moved: not vigil's answer: an empty body"),
                    sender.send(batch),
                )
            }
            assertEquals("the other address was asked nothing", 0, asked.get())
        } finally {
            elsewhere.stop(0)
        }
    }

    /**
     * A call has one end, whatever it waits for: an answer that comes a byte at a time, in its head
     * or in its body, and a body that the network does not take. Else it would hold up every send
     * of the launch, and nothing would say so.
     */
    @Test(timeout = 30_000)
    fun aHeadThatTricklesFailsItsSendAlone() {
        val sent = sentTo { it.trickle("HTTP/1.1 200 OK", "X-Slow: ") }
        assertEquals(noWholeAnswer, sent)
    }

    @Test(timeout = 30_000)
    fun anAnswerThatTricklesFailsItsSendAlone() {
        val sent = sentTo { it.trickle("HTTP/1.1 200 OK", "Content-Length: 1000000", "", "") }
        assertEquals(noWholeAnswer, sent)
    }

    @Test(timeout = 30_000)
    fun aBodyTheNetworkDoesNotTakeFailsItsSendAlone() {
        // random, as gzip leaves little of any other: far more than a socket's buffers hold
        val text = Base64.getEncoder().encodeToString(Random(1).nextBytes(32 shl 20))
        val large = batchOf(launchOf("219"), listOf(errorOf(text, atMs = 1)))
        // the body is left unread until the sender is done with it
        assertEquals(noWholeAnswer, sentTo(large) { it.done.get() })
    }

    /**
     * An answer is read to its bound and no further, as what answers may be no vigil: of one that
     * promises a million bytes and stops a byte past the bound, that byte tells that it is longer.
     * Read whole, it would be waited for until the call's time is up; the JVM's own connection then
     * ends with its read's 30 s, which the time given here is past.
     */
    @Test(timeout = 60_000)
    fun anAnswerIsReadNoFurtherThanItsBound() {
        val sent =
            sentTo(callTimeoutMs = 10_000) {
                val head =
                    listOf("HTTP/1.1 200 OK", "Content-Length: 1000000", "", "")
                        .joinToString("\r\n")
                it.socket.getOutputStream().write((head + "x".repeat(65_537)).toByteArray())
                it.done.get()
            }
        assertEquals(
            Sent.Later(
                "http 200: not vigil's answer, as it is longer than 65536 bytes: " +
                    "x".repeat(200),
            ),
            sent,
        )
    }

    /**
     * [sent], which is to keep the batch for later; of any other kind it fails, saying what came of
     * [what].
     */
    private fun later(what: String, sent: Sent): Sent.Later {
        assertTrue("$what: wanted a batch kept for later, came $sent", sent is Sent.Later)
        return sent as Sent.Later
    }

    /**
     * [json], and spaces behind it until it is one byte longer than is read of an answer, or as
     * long as the most where it [fits]: up to the cut it reads as vigil's either way.
     */
    private fun padded(json: String, fits: Boolean) = json.padEnd(65_536 + if (fits) 0 else 1)

    private val refusal =
        """{"errors":[{"code":"BUSY","detail":"no","status":"400","title":"Busy",""" +
            """"meta":{"retry_after_seconds":7}}]}"""

    /**
     * An answer longer than is read of one is vigil's of no kind, whatever stands before the cut:
     * taken for a stored or a refused one, it would delete a batch that vigil may never have had.
     * The time that its head names counts.
     */
    @Test
    fun anAnswerThatWasCutIsLaterWhateverItSays() {
        val stored = storedBody
        for ((http, json) in
            listOf(200 to stored, 400 to refusal, 429 to refusal, 503 to refusal, 500 to refusal)) {
            status = http
            storedBody = padded(json, fits = false)
            errorBody = storedBody
            retryAfter = "2"
            val said = storedBody.take(200)
            assertEquals(
                Sent.Later(
                    "http $http: not vigil's answer, as it is longer than 65536 bytes: $said",
                    if (http == 429 || http == 503) 2_000L else null,
                ),
                sender.send(batch),
            )
            retryAfter = null
            assertEquals("$http", null, later("$http", sender.send(batch)).afterMs)
        }
    }

    /** An answer of the most bytes that are read is whole. */
    @Test
    fun anAnswerOfTheMostBytesIsRead() {
        storedBody = padded(storedBody, fits = true)
        assertEquals(Sent.Stored, sender.send(batch))
        status = 400
        errorBody = padded(refusal, fits = true)
        assertEquals(Sent.Refused("no"), sender.send(batch))
        status = 503
        assertEquals(Sent.Later("http 503: no", 7_000L), sender.send(batch))
    }

    /** A connection a test answers byte for byte, and whether the sender is done with it. */
    private class Raw(val socket: Socket, val done: CompletableFuture<Unit>) {
        /** Writes [lines], then a byte every few milliseconds until the sender hangs up. */
        fun trickle(vararg lines: String) {
            socket.getOutputStream().write(lines.joinToString("\r\n").toByteArray())
            while (!done.isDone) {
                socket.getOutputStream().write('x'.code)
                runCatching { done.get(5, TimeUnit.MILLISECONDS) }
            }
        }
    }

    /** What a call that [sentTo] gives its 500 ms ends as where no whole answer comes. */
    private val noWholeAnswer =
        Sent.Later("java.net.SocketTimeoutException: no whole answer in 500 ms")

    /**
     * What [sent] came to at an address where [answer] is given its connection, on a thread that
     * has ended as this returns.
     */
    private fun sentTo(
        sent: SendBatch.Input = batch,
        callTimeoutMs: Long = 500,
        answer: (Raw) -> Unit,
    ): Sent {
        val done = CompletableFuture<Unit>()
        val listener = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        // a write to a connection that the sender hung up throws
        val answering = thread { runCatching { listener.accept().use { answer(Raw(it, done)) } } }
        try {
            return HttpSender("http://127.0.0.1:${listener.localPort}/", "k", callTimeoutMs)
                .send(sent)
        } finally {
            done.complete(Unit)
            // ends the wait for a connection that never came
            listener.close()
            answering.join()
        }
    }

    /**
     * A URL the app gave that is none fails no `start`: every send is later. One with no scheme,
     * which `URI.toURL` says by an IllegalArgumentException on a JDK and by a MalformedURLException
     * on Android; and one that is no URI, by a space in it, which `URL(String)` took.
     */
    @Test
    fun noUrlIsLater() {
        for (url in listOf("vigil.example", "http://vigil.example/a b")) {
            assertEquals(url, Sent.Later("$url is not a URL"), HttpSender(url, "k").send(batch))
        }
    }

    /** A URL of another scheme than http's is no endpoint: every send waits, none throws. */
    @Test
    fun aURLOfAnotherSchemeIsLater() {
        for (url in listOf("ftp://example.com", "file:///tmp/vigil", "jar:file:/x!/y")) {
            val sent = HttpSender(url, "k").send(batch)
            assertTrue("$url: $sent", sent is Sent.Later)
        }
    }

    /**
     * A header HttpURLConnection refuses throws no exception out of the sender: the send is later.
     */
    @Test
    fun aRefusedHeaderIsLater() {
        val sent = HttpSender("http://127.0.0.1:${server.address.port}/", "key\r\nX: y").send(batch)
        assertTrue("$sent", sent is Sent.Later)
    }

    @Test
    fun noServerIsLater() {
        server.stop(0)
        val sent = sender.send(batch)
        assertTrue("$sent", sent is Sent.Later)
    }
}
