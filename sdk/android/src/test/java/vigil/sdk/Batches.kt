@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.PrintStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.time.Instant
import org.junit.rules.TemporaryFolder
import vigil.sdk.api.AndroidBuild
import vigil.sdk.api.AndroidExit
import vigil.sdk.api.AppError
import vigil.sdk.api.AppExit
import vigil.sdk.api.AppLaunch
import vigil.sdk.api.AppOperation
import vigil.sdk.api.AppRecord
import vigil.sdk.api.Dropped
import vigil.sdk.api.Environment
import vigil.sdk.api.ErrorSeverity
import vigil.sdk.api.JVMFrame
import vigil.sdk.api.JVMSite
import vigil.sdk.api.KeptLines
import vigil.sdk.api.LineBefore
import vigil.sdk.api.LogSeverity
import vigil.sdk.api.LogSite
import vigil.sdk.api.Platform
import vigil.sdk.api.SendBatch

/**
 * The names in a folder a test wrote: one that is missing fails, where an empty list would pass for
 * it.
 */
internal fun File.names(): List<String> = checkNotNull(list()) { "$this is no folder" }.toList()

/** The names in a queue's folder that are a sealed batch's. */
internal fun File.batchNames(): List<String> = names().filter { it.endsWith(".batch") }

/**
 * The line after the first that is [line], or null where this text has no such line or none after
 * it.
 */
internal fun String.lineAfter(line: String): String? =
    lines().zipWithNext().firstOrNull { it.first == line }?.second

/** What is written on System.err while [body] runs, by any thread. */
internal fun saidOnSystemErr(body: () -> Unit): String {
    val said = ByteArrayOutputStream()
    val err = System.err
    System.setErr(PrintStream(said, true))
    try {
        body()
    } finally {
        System.setErr(err)
    }
    return said.toString()
}

/** The two threads of a launch, as `Vigil.start` makes them: [LaunchFolder] makes and ends them. */
class LaunchThreads(val writing: ScheduledExecutorService, val sending: ExecutorService)

/**
 * The test's own folder, deleted with all it holds at its end, passed or failed, and the threads of
 * the launches over it. An app has one launch at a time, so a launch's threads end before the next
 * launch opens the folder, and the last one's before the folder is deleted: one that ran on would
 * write into it meanwhile.
 */
class LaunchFolder : TemporaryFolder(builder().assureDeletion()) {
    private var launch: LaunchThreads? = null

    /**
     * The threads of the next launch, once the launch before has ended. What [writing] is given
     * once it has ended is dropped, as when a process died.
     */
    fun nextLaunch(
        writing: ScheduledExecutorService =
            ScheduledThreadPoolExecutor(1, ThreadPoolExecutor.DiscardPolicy()),
    ): LaunchThreads {
        endTheLaunch()
        return LaunchThreads(writing, Executors.newSingleThreadExecutor()).also { launch = it }
    }

    /**
     * Ends the launch as its process dies, a send under way too, and waits until both its threads
     * have ended: what a test wants done by then it waits for before. The one that writes ends
     * first, as a send that is refused would stop its recorder, which deletes the operations
     * running.
     */
    fun endTheLaunch() {
        for (thread in launch?.let { listOf(it.writing, it.sending) }.orEmpty()) {
            thread.shutdownNow()
            check(thread.awaitTermination(10, TimeUnit.SECONDS)) { "a launch's thread runs on" }
        }
        launch = null
    }

    override fun after() {
        try {
            endTheLaunch()
        } finally {
            super.after()
        }
    }
}

/**
 * A device whose app is launched over the folder of a test: its clocks, vigil's answer, and what
 * the launches sent.
 */
internal class Device(private val folder: LaunchFolder) {
    /** What the launches sent: the thread of each that sends adds to it. */
    val sent = CopyOnWriteArrayList<SendBatch.Input>()

    /** What vigil answers each send. */
    @Volatile var answer: Sent = Sent.Stored

    /** The wall clock, which the monotonic one follows unless [uptimeMs] is set. */
    @Volatile var nowMs = 1_765_400_000_000L

    @Volatile var uptimeMs: Long? = null

    /** The threads of the last launch. */
    lateinit var threads: LaunchThreads

    /** The next launch of the app, in the process [pid], which ends the one before. */
    fun launch(
        version: String = "219",
        pid: Long = 1,
        own: LaunchThreads = folder.nextLaunch(),
        queueLimit: Long = QUEUE_LIMIT_BYTES,
        elapsedMs: () -> Long = { uptimeMs ?: nowMs },
        sender: Sender = Sender { batch ->
            sent += batch
            answer
        },
    ): Recorder {
        threads = own
        return Recorder(
            folder.root,
            launchOf(version),
            sender,
            { nowMs },
            elapsedMs,
            own.writing,
            own.sending,
            pid,
            queueLimit,
        )
    }

    /** What the launches sent but their starts, which hold no record. */
    fun withRecords(): List<SendBatch.Input> = sent.filter { it.records.isNotEmpty() }
}

/**
 * A sender that answers a call when the test does, so a test sees what the recorder does while a
 * send is under way.
 */
internal class HeldSender : Sender {
    /** A call the recorder made and waits for the answer of. */
    class Held(val batch: SendBatch.Input) {
        internal val answered = CompletableFuture<() -> Sent>()

        fun answer(sent: Sent) {
            answered.complete { sent }
        }

        fun fail(thrown: Throwable) {
            answered.complete { throw thrown }
        }
    }

    private val made = LinkedBlockingQueue<Held>()
    private val calls = AtomicInteger()

    /** How many calls the recorder made. */
    val count: Int
        get() = calls.get()

    /**
     * The next call the recorder makes, or made and the test has not taken yet. It is waited for
     * longer than any machine takes, and less than a test that waits for no end.
     */
    fun next(): Held =
        checkNotNull(made.poll(60, TimeUnit.SECONDS)) { "the recorder made no call in 60 s" }

    override fun send(batch: SendBatch.Input): Sent {
        val call = Held(batch)
        calls.incrementAndGet()
        made.put(call)
        return call.answered.get()()
    }
}

/** An exit record with the fields a test names, the rest zero. */
internal fun exitOf(
    pid: Long,
    atMs: Long,
    reason: Long,
    release: PlantedRelease? = null,
    traceBase64: String? = null,
) =
    AndroidExit(
        releaseVersion = release?.version,
        releaseBuild = release?.build,
        reason = reason,
        status = 0,
        importance = 0,
        pssKB = 0,
        rssKB = 0,
        at = Instant.fromEpochMilliseconds(atMs),
        processName = "",
        pid = pid,
        traceBase64 = traceBase64,
    )

/** Android's history of [exits], whose traces are read as the queue comes to each. */
internal fun historyOf(vararg exits: AndroidExit): List<ExitRecord> = exits.map { exit ->
    ExitRecord(exit.copy(traceBase64 = null)) { exit.traceBase64 }
}

internal const val INSTALL = "2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b"

internal fun launchOf(version: String, build: String = "1", installID: String = INSTALL) =
    AppLaunch(
        installID = installID,
        startedAt = Instant.fromEpochMilliseconds(1_765_399_999_000L),
        version = version,
        build = build,
        environment = Environment.production,
        osVersion = "",
        deviceModel = "",
        platform = Platform.android(AndroidBuild()),
    )

/** A batch of [launch] with [records], sent at the epoch. */
internal fun batchOf(launch: AppLaunch, records: List<AppRecord> = emptyList()) =
    SendBatch.Input(
        batchID = "0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b",
        sentAt = Instant.fromEpochMilliseconds(0),
        launch = launch,
        launchStart = false,
        records = records,
    )

/** The operations a batch holds. */
internal val SendBatch.Input.operations: List<AppOperation>
    get() = records.filterIsInstance<AppRecord.operation>().map { it.value }

/** The errors a batch holds. */
internal val SendBatch.Input.errors: List<AppError>
    get() = records.filterIsInstance<AppRecord.loggedError>().map { it.value }

/** The exits a batch holds, each with the lines before it. */
internal val SendBatch.Input.exits: List<AppExit>
    get() = records.filterIsInstance<AppRecord.androidExit>().map { it.value }

/** The lines for support a batch holds. */
internal val SendBatch.Input.lines: List<KeptLines>
    get() = records.filterIsInstance<AppRecord.lines>().map { it.value }

/** The counts of what the SDK threw away that a batch holds. */
internal val SendBatch.Input.dropped: List<Dropped>
    get() = records.filterIsInstance<AppRecord.dropped>().map { it.value }

/** A line as the SDK writes it, with no attributes. */
internal fun lineOf(message: String, atMs: Long = 1, severity: LogSeverity = LogSeverity.info) =
    LineBefore(
        at = Instant.fromEpochMilliseconds(atMs),
        severity = severity,
        message = message,
        attributes = emptyList(),
    )

/** A site at the line [line] of one method of the app's. */
internal fun siteAt(line: Long) =
    JVMSite(listOf(JVMFrame("shop.Checkout", "pay", "Checkout.kt", line)))

/** A logged error as the SDK writes it, at [siteAt]. */
internal fun errorOf(
    message: String,
    atMs: Long,
    line: Long = 12,
    before: List<LineBefore> = emptyList(),
) =
    AppRecord.loggedError(
        AppError(
            at = Instant.fromEpochMilliseconds(atMs),
            severity = ErrorSeverity.error,
            message = message,
            attributes = emptyList(),
            count = 1,
            site = LogSite.jvm(siteAt(line)),
            before = before,
        ),
    )

/** The words of the app's that the tests end their operations with. */
internal enum class Declined(override val word: String) : Vigil.Word {
    NO_STOCK("noStock"),
    CARD("card"),
}

/**
 * An exception that throws as its message is read, by which it can be neither printed nor named.
 */
internal class SilentError : RuntimeException() {
    override val message: String
        get() = throw this
}
