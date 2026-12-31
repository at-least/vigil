package vigil.sdk

import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.util.UUID
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import vigil.sdk.api.JVMFrame

class VigilTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    /**
     * vigil refuses a launch that names an empty release or one past its bound in bytes: an app
     * with such a versionName throws, and any other goes as it is, never cut.
     */
    @Test
    fun aVersionNameThatVigilRefusesThrowsAtStart() {
        val longest = "é".repeat(Vigil.MAX_RELEASE_TEXT_BYTES / 2)
        for (taken in listOf("2026.11.14", longest)) assertEquals(taken, Vigil.versionOf(taken))
        val fix =
            ", and vigil refuses every batch of such a release: set versionName, of 1 to 1024 " +
                "bytes, in the app's build.gradle defaultConfig"
        for ((none, found) in
            listOf(
                null to "the app has no versionName",
                "" to "the app's versionName is empty",
                longest + "1" to "the app's versionName takes 1025 bytes",
            )) {
            val e = assertThrows(IllegalStateException::class.java) { Vigil.versionOf(none) }
            assertEquals("Vigil.start: $found$fix", e.message)
        }
    }

    @Test
    fun theInstallIdIsKeptAcrossLaunches() {
        val first = Vigil.storedInstallId(File(dir, "vigil"))
        val second = Vigil.storedInstallId(File(dir, "vigil"))
        assertEquals(first.id, second.id)
        assertEquals(listOf(false, false), listOf(first.replaced, second.replaced))
        // the lock the main process and another take turns by; no write left half done
        assertEquals(listOf("install_id", "install_id.lock"), File(dir, "vigil").names().sorted())
    }

    /**
     * Another process than the main one that meets an `install_id` holding no id leaves it to the
     * main process, which replaces it and says so; where there is none, it writes the id the main
     * process then reads.
     */
    @Test
    fun anotherProcessReplacesNoInstallId() {
        File(dir, "install_id").writeText("not-a-uuid")
        assertNull(Vigil.otherProcessInstallId(dir))
        assertEquals("not-a-uuid", File(dir, "install_id").readText())
        assertEquals(true, Vigil.storedInstallId(dir).replaced)

        // an id is written holding the lock, which another process waits on: held here, the write
        // meets it (in one JVM, as an overlap)
        val locked = File(dir, "locked").apply { mkdirs() }
        RandomAccessFile(File(locked, "install_id.lock"), "rw").use { file ->
            file.channel.lock().use {
                assertThrows(java.nio.channels.OverlappingFileLockException::class.java) {
                    Vigil.storedInstallId(locked)
                }
            }
        }

        val fresh = File(dir, "fresh")
        val written = Vigil.otherProcessInstallId(fresh)
        assertEquals(
            Vigil.StoredInstallId(checkNotNull(written), false),
            Vigil.storedInstallId(fresh),
        )
    }

    /**
     * A write the process did not finish left an empty file before the id was renamed into place.
     */
    @Test
    fun anEmptyInstallIdFileIsWrittenAgain() {
        File(dir, "install_id").writeText("")
        val install = Vigil.storedInstallId(dir).id
        assertEquals(36, install.length)
        assertEquals(install, File(dir, "install_id").readText())
    }

    /** vigil refuses a batch whose launch names no lowercase UUID. */
    @Test
    fun anInstallIdFileHoldingNoUuidIsWrittenAgain() {
        for (kept in
            listOf("not-a-uuid", "2E3F4A5B-6C7D-4E8F-9A0B-1C2D3E4F5A6B", "x".repeat(1 shl 20))) {
            File(dir, "install_id").writeText(kept)
            val stored = Vigil.storedInstallId(dir)
            val install = stored.id
            assertEquals(true, stored.replaced)
            assertEquals(install, UUID.fromString(install).toString())
            assertEquals(install, File(dir, "install_id").readText())
        }
    }

    /**
     * An `install_id` that cannot be read at all, a directory in its place, is replaced by a new
     * install, said in a warn line, rather than stopping every later launch's recording.
     */
    @Test
    fun anUnreadableInstallIdIsANewInstallAndSaysSo() {
        File(dir, "install_id/inside").mkdirs()
        val threads = folder.nextLaunch()
        val r =
            Vigil.open(
                dir,
                { id -> launchOf("219", installID = id) },
                { Sent.Stored },
                { 1_000L },
                { 1_000L },
                threads.writing,
                threads.sending,
                1,
            )
        r.tickNow()
        assertEquals(r.installId, File(dir, "install_id").readText())
        assertEquals(
            listOf("vigil.install status=unreadable_id action=new_install"),
            Ring(File(dir, "ring.lines")).all().lines.map { it.message },
        )
    }

    /**
     * An `install_id` that holds a good id and does not read now (a disk's error, no file
     * descriptor left) stays: the launch is given the error, which stops its recording, and the
     * next that reads it is of the same install. So another process leaves it too.
     */
    @Test
    fun anInstallIdThatCannotBeReadNowStays() {
        val kept = Vigil.storedInstallId(dir).id
        val file = File(dir, "install_id")
        file.setReadable(false)
        for (read in listOf(Vigil::storedInstallId, Vigil::otherProcessInstallId)) {
            assertThrows(IOException::class.java) { read(dir) }
        }
        file.setReadable(true)
        assertEquals(kept, file.readText())
        assertEquals(Vigil.StoredInstallId(kept, replaced = false), Vigil.storedInstallId(dir))
    }

    /**
     * A start waits a moment for another process of the app that holds the install's lock, and no
     * longer, as it waits on the app's main thread: past it the launch has an id of its own. The
     * time given here begins once that process has the lock, however long it took to start.
     */
    @Test
    fun aStartWaitsNoLongerThanAMomentForAnotherProcess() {
        whileAnotherProcessHoldsTheLock {
            // on a thread that ends before the folder is deleted, should the start wait on
            val start =
                folder.nextLaunch().sending.submit<IOException> {
                    assertThrows(IOException::class.java) { Vigil.storedInstallId(dir) }
                }
            val e = start.get(10, TimeUnit.SECONDS)
            assertEquals(
                "another process of the app held $dir/install_id.lock for 500 ms",
                e.message,
            )
            assertFalse("it wrote an id without the lock", File(dir, "install_id").exists())
        }
        assertEquals(false, Vigil.storedInstallId(dir).replaced)
    }

    /**
     * An app may start the SDK on a thread that was interrupted: the wait for another process ends
     * as one past its time does, never the app, and the thread is as interrupted as it was.
     */
    @Test
    fun aStartOnAnInterruptedThreadEndsItsWaitAndNotTheApp() {
        whileAnotherProcessHoldsTheLock {
            Thread.currentThread().interrupt()
            val isStillInterrupted: Boolean
            val e =
                try {
                    assertThrows(IOException::class.java) { Vigil.storedInstallId(dir) }
                } finally {
                    // cleared whatever was thrown: left set, it would fail the wait for the other
                    // process in the place of what went wrong
                    isStillInterrupted = Thread.interrupted()
                }
            assertTrue("the thread is still interrupted", isStillInterrupted)
            assertEquals(
                "the thread was interrupted while another process of the app held " +
                    "$dir/install_id.lock",
                e.message,
            )
        }
    }

    /** Runs [body] once another process holds `install_id.lock`, and waits until that one ended. */
    private fun whileAnotherProcessHoldsTheLock(body: () -> Unit) {
        val classPath =
            listOf(InstallIdLockHolder::class.java, Unit::class.java).joinToString(":") {
                checkNotNull(it.protectionDomain).codeSource.location.path
            }
        val holder =
            ProcessBuilder(
                    File("/proc/self/exe").canonicalPath,
                    "-cp",
                    classPath,
                    InstallIdLockHolder::class.java.name,
                    File(dir, "install_id.lock").path,
                )
                .start()
        try {
            assertEquals("held", holder.errorStream.bufferedReader().readLine())
            body()
        } finally {
            holder.outputStream.close()
            holder.waitFor()
        }
    }

    /** An app may name its main process, `<application android:process>`: that one records. */
    @Test
    fun theMainProcessIsTheOneTheApplicationNames() {
        assertTrue("it named none", Vigil.isMainProcess("com.shop", "com.shop"))
        assertTrue("it named one", Vigil.isMainProcess("com.shop.main", "com.shop.main"))
        for (other in listOf("com.shop:remote", "com.shop")) {
            assertFalse(other, Vigil.isMainProcess(other, "com.shop.main"))
        }
    }

    @Test
    fun theInstallIdBeforeStartFails() {
        val e = assertThrows(IllegalStateException::class.java) { StartSlot().installId }
        assertEquals("Vigil.installId before Vigil.start", e.message)
    }

    /**
     * A second start throws before it opens anything: a second recorder on the queue would seal the
     * first's lines and count a second session.
     */
    @Test
    fun aSecondStartThrowsBeforeItOpensTheQueue() {
        val slot = StartSlot()
        slot.begin { Started.OtherProcess("com.shop:remote", "the first's id") }
        var opened = false
        val e =
            assertThrows(IllegalStateException::class.java) {
                slot.begin {
                    opened = true
                    Started.OtherProcess("com.shop:remote", "the second's id")
                }
            }
        assertEquals("Vigil.start was called twice", e.message)
        assertFalse("it opened the queue", opened)
        assertEquals("the first's id", slot.installId)
    }

    /**
     * Two threads that start together open one queue: the second is refused while the first is not
     * done. A start that threw may be called again, as by an app that names its version late.
     */
    @Test
    fun aStartWithinAnothersIsTheSecond() {
        val slot = StartSlot()
        var opened = false
        slot.begin {
            assertThrows(IllegalStateException::class.java) {
                slot.begin {
                    opened = true
                    Started.OtherProcess("com.shop:remote", "the second's id")
                }
            }
            Started.OtherProcess("com.shop:remote", "the first's id")
        }
        assertFalse("it opened the queue", opened)
        assertEquals("the first's id", slot.installId)

        val again = StartSlot()
        assertThrows(IOException::class.java) { again.begin { throw IOException("no version") } }
        again.begin { Started.OtherProcess("com.shop:remote", "its id") }
        assertEquals("its id", again.installId)
    }

    /** An app does not fail over its logging: a call before start is dropped, and said once. */
    @Test
    fun aCallBeforeStartIsDroppedAndSaidOnce() {
        val slot = StartSlot()
        val said = saidOnSystemErr {
            assertNull(slot.recording("a line logged"))
            assertNull(slot.recording("an operation begun"))
        }
        assertEquals("vigil dropped a line logged before Vigil.start\n", said)
    }

    /** Two processes on one queue would delete each other's files: the main one alone records. */
    @Test
    fun anotherProcessRecordsNothingAndSaysSoOnce() {
        val slot = StartSlot()
        slot.begin { Started.OtherProcess("com.shop:remote", "its id") }
        val said = saidOnSystemErr {
            assertNull(slot.recording("an operation begun"))
            assertNull(slot.recording("a line logged"))
        }
        assertEquals(
            "vigil dropped an operation begun in process com.shop:remote: lines and operations " +
                "are recorded in the main process alone\n",
            said,
        )
        assertEquals("its id", slot.installId)
    }

    /**
     * The site is the stack past the SDK's frames, which a renamed class is known by too: an app's
     * logger is a frame of it, its caller the next, at most eight, and an unknown line is none.
     */
    @Test
    fun anErrorsSiteIsTheCallersStackPastTheSDK() {
        val sdk = StackTraceElement(Vigil::class.java.name, "log", "Vigil.kt", 190)
        val logger = StackTraceElement("shop.Log", "e", "Log.kt", 9)
        val caller = StackTraceElement("shop.Checkout", "pay", null, -1)
        val below = (1..10).map { StackTraceElement("shop.Main", "run$it", "Main.kt", it) }
        val site = Vigil.callerSite(listOf(sdk, logger, caller) + below)
        assertEquals(8, site.frames.size)
        assertEquals(JVMFrame("shop.Log", "e", "Log.kt", 9), site.frames[0])
        assertEquals(JVMFrame("shop.Checkout", "pay", null, null), site.frames[1])
    }

    /**
     * A stack read with no throwable made has the read's own frames above the SDK's, one on a JDK
     * and two on Android: passed over whatever a VM names them and however many it makes, so the
     * site begins at the app's logger.
     */
    @Test
    fun aStackReadsOwnFramesArePassedOver() {
        val androidsRead =
            StackTraceElement("dalvik.system.VMStack", "getThreadStackTrace", "VMStack.java", -2)
        val jvmsRead = StackTraceElement("java.lang.Thread", "getStackTrace", "Thread.java", 1602)
        val sdk = StackTraceElement(Vigil::class.java.name, "siteOf", "Vigil.kt", 421)
        val logger = StackTraceElement("shop.Log", "e", "Log.kt", 9)
        val caller = StackTraceElement("shop.Checkout", "pay", "Pay.kt", 21)
        val site = Vigil.siteOfStackReadHere(arrayOf(androidsRead, jvmsRead, sdk, logger, caller))
        assertEquals(
            listOf(
                JVMFrame("shop.Log", "e", "Log.kt", 9),
                JVMFrame("shop.Checkout", "pay", "Pay.kt", 21),
            ),
            site.frames,
        )
    }

    /**
     * A line at `ERROR` or above is an error and takes its site; any other costs no stack. The site
     * begins at the app's own frame, past the frames the JVM made to read the stack.
     */
    @Test
    fun aLineAtErrorOrAboveTakesItsSite() {
        val sited = Vigil.Severity.entries.filter { Vigil.siteOf(it) != null }
        assertEquals(listOf(Vigil.Severity.ERROR, Vigil.Severity.FATAL), sited)
        val first = Vigil.siteOf(Vigil.Severity.ERROR)?.frames?.first()
        assertEquals(VigilTest::class.java.name, first?.className)
        assertEquals("aLineAtErrorOrAboveTakesItsSite", first?.method)
    }

    /**
     * Before Android 11 a crash leaves no exit record: it is an error at the throwable's frames.
     * With exit records it is a line alone, the record the report.
     */
    @Test
    fun aCrashIsAnErrorAtItsFramesWhereAndroidKeepsNoRecord() {
        val e = IllegalStateException("no cart")
        assertNull(Vigil.crashSiteOf(e, exitRecords = true))
        assertEquals(
            "aCrashIsAnErrorAtItsFramesWhereAndroidKeepsNoRecord",
            Vigil.crashSiteOf(e, exitRecords = false)?.frames?.first()?.method,
        )
        val stackless = IllegalStateException("no stack").apply { stackTrace = emptyArray() }
        assertNull("vigil refuses a site with no frame", Vigil.crashSiteOf(stackless, false))
    }

    @Test
    fun eachSeverityIsItsWireValue() {
        assertEquals(
            listOf("info", "warn", "error", "fatal"),
            Vigil.Severity.entries.map { it.wire.rawValue },
        )
    }
}

/**
 * Another process that holds the lock of the file its argument names until its input ends: a lock
 * of the test's own process is another thing to the system.
 */
internal object InstallIdLockHolder {
    @JvmStatic
    fun main(args: Array<String>) {
        RandomAccessFile(args[0], "rw").use { file ->
            file.channel.lock()
            System.err.println("held")
            while (System.`in`.read() >= 0) {
                // nothing is sent: the end is all it waits for
            }
        }
    }
}
