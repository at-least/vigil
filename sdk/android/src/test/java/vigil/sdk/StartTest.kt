@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import android.content.Context
import android.content.ContextWrapper
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import com.sun.net.httpserver.HttpServer
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPInputStream
import kotlinx.serialization.serializer
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import vigil.sdk.api.OneRPCJson
import vigil.sdk.api.SendBatch

/** What `Vigil.start` begins from what it is given, seen in what it sends. */
class StartTest {
    @get:Rule val folder = LaunchFolder()

    /** The app of this test's process, its files in [files]. */
    private class App(private val files: File) : ContextWrapper(null) {
        private val info =
            ApplicationInfo().apply {
                processName = File("/proc/self/cmdline").readText().substringBefore('\u0000')
            }

        override fun getApplicationInfo(): ApplicationInfo = info

        override fun getNoBackupFilesDir(): File = files
    }

    @Test
    fun aLaunchNamesTheDevicesSystemAndModelEachCutToWhatVigilKeeps() {
        val bodies = LinkedBlockingQueue<ByteArray>()
        val server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
        server.createContext("/") { ex ->
            bodies.put(GZIPInputStream(ex.requestBody).readBytes())
            ex.sendResponseHeaders(503, -1)
            ex.close()
        }
        server.start()
        val handler = Thread.getDefaultUncaughtExceptionHandler()
        try {
            val app: Context = App(folder.root)
            val started =
                Vigil.startIn(
                    app,
                    "http://${server.address.hostString}:${server.address.port}",
                    "key-1",
                    pkg = packageOf("1.0"),
                    osVersion = "購".repeat(100),
                    deviceModel = "m".repeat(300),
                    elapsedMs = { 5_000 },
                    processStartedElapsedMs = 4_000,
                    pid = 1,
                )
            val recorder =
                checkNotNull(started as? Started.MainProcess) {
                        "wanted startIn to give a Started.MainProcess, and it gave $started"
                    }
                    .recorder
            val body = checkNotNull(bodies.poll(60, TimeUnit.SECONDS)) { "no batch in 60 s" }
            val launch =
                OneRPCJson.decodeFromString(serializer<SendBatch.Input>(), body.decodeToString())
                    .launch
            assertEquals("the system's version", "購".repeat(85), launch.osVersion)
            assertEquals("the model", "m".repeat(256), launch.deviceModel)
            // its threads live as long as the process: from here they write nothing
            recorder.stop(IOException("the test ended"))
            recorder.settle()
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(handler)
            server.stop(0)
        }
    }

    // a device before Android 9, which the tests' SDK_INT of 0 is, has this field alone
    @Suppress("DEPRECATION")
    private fun packageOf(version: String) =
        PackageInfo().apply {
            versionName = version
            versionCode = 1
        }
}
