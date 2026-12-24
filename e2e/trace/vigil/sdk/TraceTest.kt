package vigil.sdk

import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.Properties
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import vigil.sdk.api.GetSettings
import vigil.sdk.api.SendRecords

/**
 * The app's side of the end-to-end trace, which the server's acceptance test
 * `anAppsFailedRequestAndTheServersLinesAreOneTrace` runs, having written [GIVEN]: a vigil, its app
 * key, a server that carries the servers' SDK, and the file the traces' ids go to.
 */
class TraceTest {
    /** The test's own folder, deleted with all it holds at its end, passed or failed. */
    @get:Rule val folder: TemporaryFolder = TemporaryFolder.builder().assureDeletion().build()

    @Test
    fun anOperationsRequestsCarryItsTrace() {
        val given = Properties().apply { File(GIVEN).reader().use { load(it) } }
        val server = given.getProperty("server")
        val http =
            HttpSender(given.getProperty("vigil"), given.getProperty("key")) {
                System.nanoTime() / 1_000_000
            }
        val answers = mutableListOf<Sent>()
        val sender =
            object : Sender {
                override fun send(batch: SendRecords.Input) =
                    http.send(batch).also { answers += it }

                override fun ask(call: GetSettings.Input) = http.ask(call).also { answers += it }
            }
        val dir = folder.root
        // an install whose fraction, 0.696 (sdk/testdata/sampling.json), is under the test's rate
        writeAtomically(
            File(dir, "install_id"),
            "2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b".toByteArray(),
        )

        // the first launch asks vigil for the rate that the second is sampled by
        launch(dir, sender) {}
        val traces =
            launch(dir, sender) { app ->
                listOf("GET" to "/cart", "POST" to "/orders").map { (method, path) ->
                    val operation = app.begin("$method $path in the app", emptyMap())
                    val status = request(method, server + path, operation)
                    operation.end(
                        if (status < 500) {
                            Vigil.Outcome.Ok
                        } else {
                            Vigil.Outcome.Failed("http $status")
                        },
                    )
                    operation.traceparent.split("-")[1] to status
                }
            }
        assertEquals(listOf(200, 500), traces.map { it.second })
        assertEquals(
            "every answer is a stored one: $answers",
            emptyList<Sent>(),
            answers.filter { it !is Sent.Stored },
        )
        File(given.getProperty("traces")).writeText(traces.joinToString("\n") { it.first })
    }

    /** A launch as `Vigil.start` opens it, in which [work] runs, and whose tick then sends. */
    private fun <T> launch(dir: File, sender: Sender, work: (Recorder) -> T): T {
        val threads = LaunchThreads()
        try {
            val app =
                Vigil.open(
                    dir,
                    { id, sampling ->
                        launchOf("219", installID = id)
                            .copy(
                                sampled = sampling.sampled,
                                rate = sampling.rate,
                                threshold = sampling.threshold,
                            )
                    },
                    sender,
                    System::currentTimeMillis,
                    { System.nanoTime() / 1_000_000 },
                    threads.writing,
                    threads.sending,
                    pid = 1,
                )
            return work(app).also { app.tickNow() }
        } finally {
            threads.end()
        }
    }

    /**
     * A request [operation] makes, with its headers, as an app puts them on: the answer's status.
     */
    private fun request(method: String, url: String, operation: Vigil.Operation): Int {
        val connection = URL(url).openConnection() as HttpURLConnection
        connection.requestMethod = method
        connection.setRequestProperty("traceparent", operation.traceparent)
        connection.setRequestProperty("tracestate", operation.tracestate)
        return connection.responseCode.also { connection.disconnect() }
    }

    private companion object {
        /** From sdk/android, where Gradle runs its tests. */
        const val GIVEN = "../../e2e/android/build/trace/given.properties"
    }
}
