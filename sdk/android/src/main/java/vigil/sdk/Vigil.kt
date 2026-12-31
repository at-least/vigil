@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import android.app.ActivityManager
import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.os.Build
import android.os.Process
import android.os.SystemClock
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ThreadFactory
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.time.Instant
import vigil.sdk.api.AndroidBuild
import vigil.sdk.api.AppLaunch
import vigil.sdk.api.Environment
import vigil.sdk.api.JVMFrame
import vigil.sdk.api.JVMSite
import vigil.sdk.api.LogSeverity
import vigil.sdk.api.Platform

/**
 * vigil's SDK. An app calls [start] once, first thing in `Application.onCreate`, then [log] for
 * what happens, [operation] for each piece of work that its user waits on, and [sendLines] where
 * its user writes to support.
 *
 * Every operation and every error is sent. A line under `ERROR` stays on the device, which keeps
 * the last ones over launches: the few before it go with each error, each failed operation and each
 * crash, and all that are kept where the app calls [sendLines].
 *
 * vigil's SDK names the install itself (a random UUID kept until the app is deleted, never an
 * account), and reads the release as `versionName` and `versionCode`, the version and build the
 * app's release step registers; a debuggable build's environment is `debug`, any other
 * `production`.
 */
public object Vigil {
    public enum class Severity(internal val wire: LogSeverity) {
        INFO(LogSeverity.info),
        WARN(LogSeverity.warn),
        ERROR(LogSeverity.error),
        FATAL(LogSeverity.fatal),
    }

    private val slot = StartSlot()

    /**
     * The id of this install at vigil, which its operations, its errors, its crashes and the lines
     * of [sendLines] are of. An app writes it into the mail to support that its user sends: by it
     * the reader finds the lines.
     */
    public val installId: String
        get() = slot.installId

    /**
     * Starts recording this launch for the vigil server at [url] (`https://vigil.example.com`),
     * sent under [key], the project's ingest key.
     *
     * A disk that cannot be written does not fail the app: it is one line on System.err, [log]
     * drops its lines for the launch, and [installId] lasts for the launch. A second [start]
     * throws, as does that of an app whose versionName is missing, empty or longer than vigil
     * takes, which vigil would refuse every batch of, and one with a [context] that has no
     * ActivityManager, on Android 11 and later; and so does [installId] before [start].
     *
     * It works on the disk before it returns, on the caller's thread: it reads the install's id,
     * and at the first launch writes it, as [installId] answers it from then on. Another process of
     * the app that writes the id meanwhile is waited for a moment and no longer: past it the launch
     * is as one on a disk that cannot be written. An app whose StrictMode refuses disk work on the
     * main thread permits it for this call. The rest, the queue's files among it, is done on a
     * thread of the SDK's own.
     *
     * Only the app's main process records, the one its manifest's `<application>` names. In another
     * (a `:remote` service, WorkManager's or LeakCanary's process, whose `Application.onCreate`
     * runs this too) [start] plants the release and keeps an uncaught exception's stack for
     * Android's record of that process, which the main process sends; its [log] lines are dropped,
     * said once. Two processes on one queue would delete each other's files and count two sessions
     * a launch.
     */
    public fun start(context: Context, url: String, key: String) {
        slot.begin {
            startIn(
                context,
                url,
                key,
                pkg = context.packageManager.getPackageInfo(context.packageName, 0),
                osVersion = Build.VERSION.RELEASE,
                deviceModel = Build.MODEL,
                elapsedMs = SystemClock::elapsedRealtime,
                processStartedElapsedMs = Process.getStartElapsedRealtime(),
                pid = Process.myPid().toLong(),
            )
        }
    }

    /**
     * [start], once nothing is found to have begun: what it began in this process. It is given what
     * [start] reads of the app's package, the device and the process, which a test has none of.
     */
    internal fun startIn(
        context: Context,
        url: String,
        key: String,
        pkg: PackageInfo,
        osVersion: String?,
        deviceModel: String?,
        elapsedMs: () -> Long,
        processStartedElapsedMs: Long,
        pid: Long,
    ): Started {
        val debuggable = context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
        val release =
            PlantedRelease(
                version = versionOf(pkg.versionName),
                build = versionCode(pkg).toString(),
            )
        val now = System::currentTimeMillis
        // the process started before the app's code ran
        val startedAt = now() - (elapsedMs() - processStartedElapsedMs)
        val launch = { installID: String ->
            AppLaunch(
                installID = installID,
                version = release.version,
                build = release.build,
                environment = if (debuggable) Environment.debug else Environment.production,
                osVersion = deviceText(osVersion),
                deviceModel = deviceText(deviceModel),
                platform = Platform.android(AndroidBuild(r8MapID = r8MapId())),
                startedAt = Instant.fromEpochMilliseconds(startedAt),
            )
        }
        val dir = File(context.noBackupFilesDir, "vigil")
        // Android keeps exit records from 11 on, and they alone are what the SDK asks it for
        val am =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                checkNotNull(context.getSystemService(ActivityManager::class.java)) {
                    "Vigil.start: the Context has no ActivityManager, which Android gives every " +
                        "app's: call Vigil.start with the Application, in its onCreate"
                }
            } else {
                null
            }
        // before anything else of the launch: a process that dies right after start is the one
        // whose release matters most
        if (am != null) plantRelease(am, release)
        val process = processName()
        if (process != null && !isMainProcess(process, context.applicationInfo.processName)) {
            return startOtherProcess(process, dir, exitRecords = am != null)
        }
        // what may throw is above: a start that threw has opened no recorder on the queue
        val r =
            open(
                dir,
                launch,
                HttpSender(url, key),
                now,
                // since boot, deep sleep included: an operation the user waited on through it took
                // that long, and a failed send's backoff passes in it
                elapsedMs,
                Executors.newSingleThreadScheduledExecutor(daemon("vigil")),
                Executors.newSingleThreadExecutor(daemon("vigil-send")),
                pid,
            )
        if (am != null) r.reportExits { readExits(am) }
        Thread.setDefaultUncaughtExceptionHandler(
            mainProcessHandler(
                r,
                exitRecords = am != null,
                { Process.myPid().toLong() },
                Thread.getDefaultUncaughtExceptionHandler(),
            ),
        )
        return Started.MainProcess(r)
    }

    /**
     * Makes a thread that lives as long as the process: nothing shuts it down, and it keeps no
     * process alive.
     */
    private fun daemon(name: String) = ThreadFactory { run ->
        Thread(run, name).apply { isDaemon = true }
    }

    /** [start] in another process than the app's main one, as [start] says. */
    private fun startOtherProcess(
        process: String,
        dir: File,
        exitRecords: Boolean,
    ): Started {
        val installId =
            try {
                otherProcessInstallId(dir)
                    ?: UUID.randomUUID().toString().also {
                        System.err.println(
                            "vigil read no install id in process $process, and left it to the " +
                                "main process to replace: this process names itself $it",
                        )
                    }
            } catch (e: IOException) {
                UUID.randomUUID().toString().also {
                    System.err.println(
                        "vigil could not read or write the install's id in process $process ($e): this " +
                            "process names itself $it",
                    )
                }
            }
        Thread.setDefaultUncaughtExceptionHandler(
            otherProcessHandler(
                dir,
                exitRecords,
                { Process.myPid().toLong() },
                System::currentTimeMillis,
                Thread.getDefaultUncaughtExceptionHandler(),
            ),
        )
        return Started.OtherProcess(process, installId)
    }

    /**
     * The main process's handler: it keeps the crash's stack for the exit record, says the crash in
     * a line, and waits a moment for the disk. Internal for a test, which has no Context to [start]
     * with.
     */
    internal fun mainProcessHandler(
        r: Recorder,
        exitRecords: Boolean,
        pid: () -> Long,
        previous: Thread.UncaughtExceptionHandler?,
    ): CrashHandler =
        CrashHandler(
            previous,
            listOf(
                // without exit records (before Android 11) nothing would read the kept stack
                { _, e -> if (exitRecords) r.keepCrash(pid(), e) },
                { thread, e ->
                    r.log(
                        Severity.FATAL,
                        "vigil.crash thread=${thread.name}",
                        e,
                        crashSiteOf(e, exitRecords),
                    )
                },
                { _, _ -> r.drain(CRASH_DRAIN_MS) },
            ),
        )

    /**
     * Another process's handler: it keeps the crash's stack in the main process's directory, under
     * its own pid, written whole, so the main process's next launch joins it to the record.
     * Internal for a test, as [mainProcessHandler] is.
     */
    internal fun otherProcessHandler(
        dir: File,
        exitRecords: Boolean,
        pid: () -> Long,
        now: () -> Long,
        previous: Thread.UncaughtExceptionHandler?,
    ): CrashHandler =
        CrashHandler(
            previous,
            listOf { _, e -> if (exitRecords) keepCrash(dir, pid(), now(), e) },
        )

    /**
     * Whether [process] is the app's main one, [applicationProcess]: the `android:process` of the
     * manifest's `<application>`, and the package's name only where it names none.
     */
    internal fun isMainProcess(process: String, applicationProcess: String): Boolean =
        process == applicationProcess

    /** This process's name, from the kernel: `Application.getProcessName` is API 28's. */
    private fun processName(): String? =
        try {
            File("/proc/self/cmdline").readText().substringBefore('\u0000').ifEmpty { null }
        } catch (e: IOException) {
            System.err.println("vigil could not read its process's name, taken as main: $e")
            null
        }

    /**
     * Keeps [message] at [severity] among the lines on the device, with [attributes] (the first
     * ones by key, as many as vigil takes of one line, a key or a value cut where it is longer than
     * vigil takes: a value says how many bytes went, as a message past its length does).
     *
     * At `ERROR` or above it is also an error, sent with its attributes, the running operation's
     * trace and the lines before it: vigil groups it by where it was logged, the caller's stack,
     * and the first one a launch logs at a site is sent, with how often the site came until then.
     * Only these take the stack, which costs a Throwable. Any other line is sent only as one of
     * those before a problem, or by [sendLines].
     *
     * Before [start] the line is dropped, and the first such line is said once on System.err: a
     * line logged too early does not fail the app. A line is dropped too while the calls before it
     * wait for the disk and fill the memory they may take, as in an app that logs faster than the
     * disk writes: vigil is told how many.
     *
     * A null is written as "null", as Java's joining of strings writes it, so that a Java caller's
     * `log(ERROR, e.getMessage())` ends no app: many an exception has no message.
     */
    // a Java app calls it without attributes too
    @JvmOverloads
    public fun log(
        severity: Severity,
        message: String?,
        attributes: Map<String, String?>? = emptyMap(),
    ) {
        val r = slot.recording("a line logged") ?: return
        r.log(severity, message, null, siteOf(severity), attributes)
    }

    /**
     * Sends the lines kept on the device, those of the launches before among them. The app calls it
     * as its user opens the mail to support, and puts [installId] into that mail, by which its
     * reader finds them. It returns at once and throws nothing. With no network they wait on the
     * device as everything else does, and a later call's take their place; vigil keeps one sending
     * of an install in some minutes.
     */
    public fun sendLines() {
        slot.recording("a call of sendLines")?.sendLines()
    }

    /**
     * Begins the operation [name] (a purchase, a sign-in, a sync: the app's own words, cut where
     * they are longer than vigil takes) and answers it. The app puts its [Operation.traceparent] on
     * each request the operation makes, so the server's side is the same trace, and calls
     * [Operation.end] once it ends. An error logged while it runs, and no later one begun, carries
     * its trace and span. One the launch never ends is sent by the next launch as failed, with the
     * word `not_ended`. What else is to be known of one is logged as a line ([log]), which goes
     * with it where it fails.
     *
     * One named "" is not recorded, nor one begun while many others run, as in an app that never
     * ends them: a `warn` line says so. One begun while too many calls wait for the disk is dropped
     * as a line is, and counted. A null is written as "null", as [log] writes one.
     *
     * Before [start], and in a process other than the main one, the operation is dropped, said once
     * on System.err as a line is, and its header names a trace no launch records.
     */
    public fun operation(name: String?): Operation {
        val r = slot.recording("an operation begun") ?: return Operation.unrecorded()
        return r.begin(name)
    }

    /**
     * Which kind of an outcome an operation had, a constant that an enum of the app's has:
     *
     *     enum class Declined(override val word: String) : Vigil.Word {
     *         NO_STOCK("noStock"),
     *         CARD("card"),
     *     }
     *
     * vigil counts each word apart, so it is no free text, no id and no message of an exception:
     * those are logged as a line.
     */
    public interface Word {
        public val word: String
    }

    /** How an operation ended. */
    public sealed interface Outcome {
        /** Its user got what they asked for; of a kind, [word], where that has kinds. */
        public data class Ok @JvmOverloads constructor(public val word: Word? = null) : Outcome

        /**
         * A rule said no, and its user knows it: no stock, a wrong password, a card that the bank
         * declined. vigil shows a user who is refused again and again.
         */
        public data class Refused(public val word: Word) : Outcome

        /**
         * The app, or a service that it needs, could not: no answer, an answer that does not
         * decode, a disk that is full. Each one is a fault to look into.
         */
        public data class Failed(public val word: Word) : Outcome
    }

    /**
     * An operation [operation] began. [traceparent] is the W3C header, `00-<trace id>-<span
     * id>-01`.
     */
    public class Operation
    internal constructor(
        public val traceparent: String,
        private val ended: (Outcome) -> Unit,
    ) {
        // an atomic, as `end` is called on any thread and cannot wait for the recorder's: asked
        // there, each further call would give it a piece of work, which no bound holds
        private val hasEnded = AtomicBoolean(false)

        /**
         * Records the operation with [outcome], `Ok` where none is given, and its duration; a
         * second call does nothing. One whose word is "" is not recorded: a `warn` line says so.
         */
        @JvmOverloads
        public fun end(outcome: Outcome = Outcome.Ok()) {
            if (hasEnded.compareAndSet(false, true)) ended(outcome)
        }

        internal companion object {
            /** An operation no launch records. */
            fun unrecorded(): Operation = Operation(SpanIds.random().traceparent()) {}
        }
    }

    /**
     * Where an uncaught [e] is a logged error: at its own frames, where Android keeps no exit
     * record (before Android 11); else nowhere, as the next launch sends the exit record with the
     * kept stack.
     */
    internal fun crashSiteOf(e: Throwable, exitRecords: Boolean): JVMSite? =
        // vigil refuses a site with no frame: a throwable made without its stack has none
        if (exitRecords || e.stackTrace.isEmpty()) null else callerSite(e.stackTrace.asList())

    /** Where a line at `ERROR` or above was logged, read from here; none under it. */
    internal fun siteOf(severity: Severity): JVMSite? =
        if (severity >= Severity.ERROR) {
            siteOfStackReadHere(Thread.currentThread().stackTrace)
        } else {
            null
        }

    /**
     * Where the app was when a line was logged, in a [stack] this SDK read of its own thread, with
     * no throwable made: the frames past this SDK's and past the read's own, which are above them
     * however many the VM makes and whatever it names them (the JDK's one is
     * `Thread.getStackTrace`'s; Android's are `VMStack.getThreadStackTrace`'s, a native method's,
     * and `Thread.getStackTrace`'s). A crash's stack is a throwable's, whose frames are the app's
     * from the first: [crashSiteOf] gives it to [callerSite] alone.
     */
    internal fun siteOfStackReadHere(stack: Array<StackTraceElement>): JVMSite {
        val sdk = Vigil::class.java.name
        return callerSite(stack.dropWhile { it.className != sdk })
    }

    /**
     * Where the app was in a [stack]: its frames past this SDK's, innermost first, at most
     * [MAX_SITE_FRAMES] as the API takes. The SDK's frames are known by this class's name at run
     * time, which R8 may have renamed; the frames are sent as they ran, and vigil retraces them
     * with the release's mapping. A wrapper of the app's own is a frame of the site, so the frames
     * go past it to its caller.
     */
    internal fun callerSite(stack: List<StackTraceElement>): JVMSite =
        JVMSite(
            frames =
                stack
                    .dropWhile { it.className == Vigil::class.java.name }
                    .take(MAX_SITE_FRAMES)
                    .map {
                        JVMFrame(
                            className = it.className,
                            method = it.methodName,
                            file = it.fileName,
                            line = it.lineNumber.takeIf { line -> line >= 0 }?.toLong(),
                        )
                    },
        )

    private const val MAX_SITE_FRAMES = 8

    /**
     * [start]'s disk work, apart from it so that a test runs it without a Context. [launch] is
     * given the install's id, read here; [pid] is this process's.
     */
    internal fun open(
        dir: File,
        launch: (installID: String) -> AppLaunch,
        sender: Sender,
        now: () -> Long,
        elapsedMs: () -> Long,
        executor: ScheduledExecutorService,
        sending: ExecutorService,
        pid: Long,
    ): Recorder {
        var diskFailure: IOException? = null
        val stored =
            try {
                storedInstallId(dir)
            } catch (e: IOException) {
                diskFailure = e
                StoredInstallId(UUID.randomUUID().toString(), replaced = false)
            }
        val r =
            Recorder(
                dir,
                launch(stored.id),
                sender,
                now,
                elapsedMs,
                executor,
                sending,
                pid,
                QUEUE_LIMIT_BYTES,
            )
        if (diskFailure == null) r.start() else r.stop(diskFailure)
        if (stored.replaced) {
            r.log(
                Severity.WARN,
                "vigil.install status=unreadable_id action=new_install",
                null,
                null,
            )
        }
        return r
    }

    /**
     * The install's id as `install_id` holds it, or null where it holds none: nothing written. A
     * file that is there and does not read now throws, as it may hold the id.
     */
    internal fun readInstallId(dir: File): String? {
        val file = File(dir, "install_id")
        if (!file.isFile || file.length() > UUID_CHARS) return null
        return file.readText().takeIf { isInstallId(it) }
    }

    /** The install's id, and whether a file that held none was replaced by it. */
    internal data class StoredInstallId(val id: String, val replaced: Boolean)

    /**
     * The install's id, kept in `install_id`; a file that holds no lowercase UUID (empty, as was
     * met, cut, or a directory in its place) is replaced by a new id, as vigil refuses a batch
     * whose launch names none: stopping instead would stop every later launch. A disk that cannot
     * be written throws, and so does a file that cannot be read now, which stays: replaced, a good
     * id would be lost to an error that a later launch does not meet, and the install be another.
     */
    internal fun storedInstallId(dir: File): StoredInstallId {
        // an id kept is read whole without the lock (it is renamed into place): the lock is taken
        // only to write one, so a disk that takes no write still reads it
        readInstallId(dir)?.let {
            return StoredInstallId(it, replaced = false)
        }
        return holdingInstallIdLock(dir) {
            val file = File(dir, "install_id")
            readInstallId(dir)?.let {
                return@holdingInstallIdLock StoredInstallId(it, replaced = false)
            }
            val replaced = file.exists()
            // a file is replaced as the new one is renamed into place, so another process that
            // reads meanwhile meets no gap
            if (file.isDirectory) deleteOrThrow(file)
            StoredInstallId(writtenInstallId(file), replaced)
        }
    }

    /**
     * The install's id in another process than the main one: the id kept, or one written where none
     * is, as the main process would. An `install_id` that holds none is left to the main process,
     * which replaces it: null.
     */
    internal fun otherProcessInstallId(dir: File): String? {
        readInstallId(dir)?.let {
            return it
        }
        return holdingInstallIdLock(dir) {
            val file = File(dir, "install_id")
            readInstallId(dir) ?: if (file.exists()) null else writtenInstallId(file)
        }
    }

    private fun writtenInstallId(file: File): String =
        UUID.randomUUID().toString().also { writeAtomically(file, it.toByteArray()) }

    /**
     * Runs [body] holding `install_id.lock`: the main process and another of the app's start
     * together, and two that each wrote an id would race on `install_id.tmp`, or keep two ids.
     * [start] waits here on the app's thread, so past [INSTALL_ID_LOCK_MS] it throws, as a disk
     * that cannot be written does. The system has no wait for a file's lock that ends.
     */
    private fun <T> holdingInstallIdLock(dir: File, body: () -> T): T {
        makeFolder(dir)
        RandomAccessFile(File(dir, "install_id.lock"), "rw").use { file ->
            val deadline = System.nanoTime() + INSTALL_ID_LOCK_MS * 1_000_000
            var lock = file.channel.tryLock()
            while (lock == null) {
                if (System.nanoTime() >= deadline) {
                    throw IOException(
                        "another process of the app held $dir/install_id.lock for " +
                            "$INSTALL_ID_LOCK_MS ms",
                    )
                }
                try {
                    Thread.sleep(INSTALL_ID_LOCK_POLL_MS)
                } catch (e: InterruptedException) {
                    // the app's own word to its thread, which it still finds there
                    Thread.currentThread().interrupt()
                    throw IOException(
                        "the thread was interrupted while another process of the app held " +
                            "$dir/install_id.lock",
                        e,
                    )
                }
                lock = file.channel.tryLock()
            }
            // closing the file gives the lock back
            return body()
        }
    }

    /**
     * The release's version, the app's `versionName` as it is: one that is none, or empty, or past
     * [MAX_RELEASE_TEXT_BYTES], throws at [start], as vigil refuses every batch of a launch that
     * names such a release, and one that was cut would name another than was registered.
     */
    internal fun versionOf(versionName: String?): String {
        val bytes = versionName?.toByteArray()?.size
        check(versionName != null && bytes in 1..MAX_RELEASE_TEXT_BYTES) {
            val found =
                when (bytes) {
                    null -> "the app has no versionName"
                    0 -> "the app's versionName is empty"
                    else -> "the app's versionName takes $bytes bytes"
                }
            "Vigil.start: $found, and vigil refuses every batch of such a release: set " +
                "versionName, of 1 to $MAX_RELEASE_TEXT_BYTES bytes, in the app's build.gradle " +
                "defaultConfig"
        }
        return versionName
    }

    /** PackageInfoCompat.getLongVersionCode without androidx: versionCodeMajor is from API 28. */
    @Suppress("DEPRECATION")
    private fun versionCode(pkg: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= 28) pkg.longVersionCode else pkg.versionCode.toLong()

    /** How long [start] waits for another process that writes the install's id: a guess. */
    private const val INSTALL_ID_LOCK_MS = 500L

    private const val INSTALL_ID_LOCK_POLL_MS = 10L

    /** The most bytes of a release's version that vigil takes. */
    internal const val MAX_RELEASE_TEXT_BYTES = 1_024

    /** The most bytes of the device's model, and of its system's version, that vigil keeps. */
    internal const val MAX_DEVICE_TEXT_BYTES = 256

    /** What Android says of the device, cut to what vigil keeps of it: "" where it says nothing. */
    internal fun deviceText(said: String?): String = cutBytes(said.orEmpty(), MAX_DEVICE_TEXT_BYTES)

    private const val UUID_CHARS = 36

    private fun isInstallId(text: String): Boolean =
        try {
            UUID.fromString(text).toString() == text
        } catch (expected: IllegalArgumentException) {
            false
        }
}

/** What [Vigil.start] began in this process. */
internal sealed interface Started {
    val installId: String

    class MainProcess(val recorder: Recorder) : Started {
        override val installId: String
            get() = recorder.installId
    }

    /** Another process of the app's than its main one: it records no lines. */
    class OtherProcess(val process: String, override val installId: String) : Started
}

/**
 * What [Vigil.start] began, once, and what a call of the app's finds of it. Any thread reads it and
 * none waits: what began is one value, set once, and whether a dropped call was said an atomic.
 */
internal class StartSlot {
    @Volatile private var started: Started? = null

    /** Set as a start begins, so that of two at once one is refused and neither waits. */
    private val claimed = AtomicBoolean(false)

    private val dropSaid = AtomicBoolean(false)

    val installId: String
        get() = checkNotNull(started) { "Vigil.installId before Vigil.start" }.installId

    /**
     * Keeps what [make] begins, run only where nothing began: a second start throws before it opens
     * the queue, on which a second recorder would seal the first's lines and count a second
     * session. One that threw began nothing, and start may be called again.
     */
    fun begin(make: () -> Started) {
        check(claimed.compareAndSet(false, true)) { "Vigil.start was called twice" }
        started = runCatching(make).onFailure { claimed.set(false) }.getOrThrow()
    }

    /** The recorder, or null after saying once on System.err that [what] was dropped. */
    fun recording(what: String): Recorder? {
        val why =
            when (val found = started) {
                is Started.MainProcess -> return found.recorder
                is Started.OtherProcess ->
                    "in process ${found.process}: lines and operations are recorded in the main " +
                        "process alone"
                null -> "before Vigil.start"
            }
        if (!dropSaid.getAndSet(true)) System.err.println("vigil dropped $what $why")
        return null
    }
}

/**
 * Runs [steps], what this process does of a crash before it ends, each whatever the one before it
 * threw, which is said on System.err: a crash's line is not lost with its kept stack. The handler
 * before this one (the system's, which ends the process) runs after them whatever happens: a
 * crashed thread left without it neither ends the process nor leaves a record of the crash.
 */
internal class CrashHandler(
    private val previous: Thread.UncaughtExceptionHandler?,
    private val steps: List<(Thread, Throwable) -> Unit>,
) : Thread.UncaughtExceptionHandler {
    override fun uncaughtException(thread: Thread, e: Throwable) {
        try {
            for (step in steps) {
                runCatching { step(thread, e) }
                    .onFailure {
                        System.err.println("vigil's crash handler threw: ${nameOf(it)}")
                    }
            }
        } finally {
            previous?.uncaughtException(thread, e)
        }
    }
}

private const val CRASH_DRAIN_MS = 500L
