package vigil.sdk

import java.io.File
import java.net.HttpURLConnection
import java.net.URI
import java.util.Properties
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

/**
 * The app's side of the end-to-end trace, which the server's acceptance test
 * `anAppsFailedRequestAndTheServersErrorAreOneTrace` runs, having written [GIVEN]: a vigil, its app
 * key, a server that carries the servers' SDK, and the file the traces' ids go to.
 */
class TraceTest {
    @get:Rule val folder = LaunchFolder()

    @Test
    fun anOperationsRequestsCarryItsTrace() {
        val file =
            checkNotNull(TraceTest::class.java.getResource(GIVEN)) {
                "no $GIVEN on the test's classpath: run Gradle with -PtraceGiven=<its folder>, as the acceptance test does"
            }
        val properties = Properties().apply { file.openStream().reader().use { load(it) } }
        fun given(key: String): String =
            checkNotNull(properties.getProperty(key)) { "$file gives no `$key`" }
        val server = given("server")
        val traceIds = File(given("traces"))
        val http = HttpSender(given("vigil"), given("key"))
        val answers = CopyOnWriteArrayList<Sent>()
        val threads = folder.nextLaunch()
        // a launch as `Vigil.start` opens it
        val app =
            Vigil.open(
                folder.root,
                { id -> launchOf("219", installID = id) },
                { batch -> http.send(batch).also { answers += it } },
                System::currentTimeMillis,
                { System.nanoTime() / 1_000_000 },
                threads.writing,
                threads.sending,
                pid = 1,
            )
        val traces =
            listOf("GET" to "/cart", "POST" to "/orders").map { (method, path) ->
                val operation = app.begin("$method $path in the app")
                val status = request(method, server + path, operation)
                operation.end(
                    if (status < 500) {
                        Vigil.Outcome.Ok()
                    } else {
                        Vigil.Outcome.Failed(Failure.SERVER)
                    },
                )
                operation.traceparent.split("-")[1] to status
            }
        app.tickNow()
        assertEquals(listOf(200, 500), traces.map { it.second })
        assertEquals(
            "the start and the operations are stored",
            listOf(Sent.Stored, Sent.Stored),
            answers,
        )
        traceIds.writeText(traces.joinToString("\n") { it.first })
    }

    private enum class Failure(override val word: String) : Vigil.Word {
        SERVER("server"),
    }

    /**
     * A request [operation] makes, with its headers, as an app puts them on: the answer's status.
     */
    private fun request(method: String, url: String, operation: Vigil.Operation): Int {
        val connection = URI(url).toURL().openConnection() as HttpURLConnection
        connection.requestMethod = method
        connection.setRequestProperty("traceparent", operation.traceparent)
        return connection.responseCode.also { connection.disconnect() }
    }

    private companion object {
        /** In the folder that e2e/android/build.gradle puts on the classpath. */
        const val GIVEN = "/given.properties"
    }
}
