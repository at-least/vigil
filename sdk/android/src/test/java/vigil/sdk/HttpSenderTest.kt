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

    @After fun stop() = server.stop(0)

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
     * A 429 or a 503 names a time to wait in `Retry-After` or, where that is no number of seconds,
     * in its error's `meta`: a proxy's page that is not vigil's too. One of another status is not a
     * time to send again after.
     */
    @Test
    fun theTimeToWaitIsTheAnswers() {
        fun wait() = (sender.send(batch) as Sent.Later).afterMs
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
            for (none in listOf("0", "-5", "Wed, 21 Oct 2026 07:28:00 GMT")) {
                retryAfter = none
                assertEquals(none, null, wait())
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
                "http 502: not vigil's answer: <html>Bad Gateway</html>" + " ".repeat(176),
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
     * promises a million bytes and stops a byte past the bound, the first are its answer. Read
     * whole, it would be waited for until the call's time is up; the JVM's own connection then ends
     * with its read's 30 s, which the time given here is past.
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
        assertEquals(Sent.Later("http 200: not vigil's answer: " + "x".repeat(200)), sent)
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
     * What answers before it has read the body, and closes, breaks the write of it, and the answer
     * is lost (on Android, of a body past what the connection's buffers hold). The call is then
     * made with no body, and what it is told of waiting goes for the batch; a refusal of it is of
     * the body that it lacks, and says nothing of the batch.
     */
    @Test(timeout = 30_000)
    fun anAnswerThatABrokenWriteLostIsAskedForWithNoBody() {
        val busy =
            """{"errors":[{"code":"BUSY","detail":"too many","status":"429","title":"Busy"}]}"""
        val (told, asked) = brokenThenAnswered("429 Too Many Requests", "Retry-After: 2", busy)
        assertEquals(Sent.Later("http 429: too many", 2_000), told)
        assertEquals("POST /v1/SendBatch HTTP/1.1", asked.first())
        assertTrue("$asked", asked.any { it.equals("Content-Length: 0", ignoreCase = true) })

        val page = brokenThenAnswered("400 Bad Request", "X: y", "bad Host").first
        assertEquals(Sent.Later("http 400: not vigil's answer: bad Host"), page)

        val refusal =
            """{"errors":[{"code":"PARAMETER_ERROR.INVALID","detail":"no body","status":"400",""" +
                """"title":"An invalid parameter"}]}"""
        val refused = brokenThenAnswered("400 Bad Request", "X: y", refusal).first
        assertTrue("$refused", refused is Sent.Later && "no body" !in refused.reason)
    }

    /**
     * What a sender makes of a server that resets its first connection unread and answers the
     * second with [status], [header] and [body], and the head of the second request.
     */
    private fun brokenThenAnswered(
        status: String,
        header: String,
        body: String,
    ): Pair<Sent, List<String>> {
        val head = CompletableFuture<List<String>>()
        ServerSocket(0, 2, InetAddress.getLoopbackAddress()).use { listener ->
            thread {
                runCatching {
                    listener.accept().use { first ->
                        // its head is read, as the JVM makes a call anew whose head it could not
                        // send
                        val lines = first.getInputStream().bufferedReader().lineSequence()
                        lines.takeWhile { it.isNotEmpty() }.count()
                        // closed with no linger: a reset, which loses what the client has not read
                        first.setSoLinger(true, 0)
                    }
                    listener.accept().use { second ->
                        val lines = second.getInputStream().bufferedReader().lineSequence()
                        head.complete(lines.takeWhile { it.isNotEmpty() }.toList())
                        val answer =
                            listOf(
                                    "HTTP/1.1 $status",
                                    header,
                                    "Content-Length: ${body.length}",
                                    "Connection: close",
                                    "",
                                    body,
                                )
                                .joinToString("\r\n")
                        second.getOutputStream().write(answer.toByteArray())
                    }
                }
            }
            val sent = HttpSender("http://127.0.0.1:${listener.localPort}/", "k").send(batch)
            return sent to head.get(10, TimeUnit.SECONDS)
        }
    }

    /** A URL the app gave that is none fails no `start`: every send is later. */
    @Test
    fun noUrlIsLater() {
        assertEquals(
            Sent.Later("vigil.example is not a URL"),
            HttpSender("vigil.example", "k").send(batch),
        )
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
