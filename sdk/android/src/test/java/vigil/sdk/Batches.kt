@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.PrintStream
import java.util.concurrent.CompletableFuture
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
import vigil.sdk.api.BatchRecord
import vigil.sdk.api.Environment
import vigil.sdk.api.GetSettings
import vigil.sdk.api.Launch
import vigil.sdk.api.LogLine
import vigil.sdk.api.LogSeverity
import vigil.sdk.api.LoggedError
import vigil.sdk.api.Operation
import vigil.sdk.api.OperationBudget
import vigil.sdk.api.Platform
import vigil.sdk.api.SendRecords
import vigil.sdk.api.Settings

/**
 * The names in a folder a test wrote: one that is missing fails, where an empty list would pass for
 * it.
 */
internal fun File.names(): List<String> = checkNotNull(list()) { "$this is no folder" }.toList()

/** The names in a queue's folder that are a batch's: `current.batch` holds the next one's id. */
internal fun File.batchNames(): List<String> =
    names().filter {
        it.endsWith(".batch") && it != "current.batch"
    }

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
 * A sender that answers a call when the test does, so a test sees what the recorder does while a
 * send is under way.
 */
internal class HeldSender : Sender {
    /**
     * A call the recorder made and waits for the answer of: [batch] is null for a settings call.
     */
    class Held(val batch: SendRecords.Input?) {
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

    override fun send(batch: SendRecords.Input): Sent = held(Held(batch))

    override fun ask(call: GetSettings.Input): Sent = held(Held(null))

    private fun held(call: Held): Sent {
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

internal fun launchOf(
    version: String,
    build: String = "1",
    installID: String = "2e3f4a5b-6c7d-4e8f-9a0b-1c2d3e4f5a6b",
) =
    Launch(
        installID = installID,
        version = version,
        build = build,
        environment = Environment.production,
        osVersion = "",
        deviceModel = "",
        platform = Platform.android(AndroidBuild()),
        sampled = true,
        rate = 1.0,
        threshold = LogSeverity.error,
    )

/** The limits of a queue that no test fills. */
internal val noLimits = LogQueue.Limits(batch = Long.MAX_VALUE, queue = Long.MAX_VALUE)

/** Settings as `vigil-admin service set` writes them, no budget unless named. */
internal fun settingsOf(
    rate: Double,
    threshold: LogSeverity = LogSeverity.error,
    budgets: List<OperationBudget> = emptyList(),
) = Settings(rate = rate, threshold = threshold, budgets = budgets)

/** vigil's answer of a stored batch or a settings call, at the rate 1. */
internal val storedAtOne = Sent.Stored(settingsOf(1.0))

/** A sender of a test's own: what it sends, and what it asks for the settings, each answered. */
internal fun senderOf(
    ask: (GetSettings.Input) -> Sent = { storedAtOne },
    send: (SendRecords.Input) -> Sent,
): Sender =
    object : Sender {
        override fun send(batch: SendRecords.Input): Sent = send(batch)

        override fun ask(call: GetSettings.Input): Sent = ask(call)
    }

/** A batch of [launch] with what a test names, the rest empty. */
internal fun batchOf(
    launch: Launch,
    batchID: String = "0b6f3a5e-6c1d-4e5f-9a7b-2c3d4e5f6a7b",
    logs: List<LogLine> = emptyList(),
    exits: List<AndroidExit> = emptyList(),
) =
    SendRecords.Input(
        batchID = batchID,
        launch = launch,
        launchStart = false,
        records = logs.map { BatchRecord.line(it) } + exits.map { BatchRecord.androidExit(it) },
    )

/** The lines a batch holds. */
internal val SendRecords.Input.logs: List<LogLine>
    get() = records.filterIsInstance<BatchRecord.line>().map { it.value }

/** The records of a batch that are no line: its reports. */
internal val SendRecords.Input.reports: List<BatchRecord>
    get() = records.filter { it !is BatchRecord.line }

/** The exit records a batch holds. */
internal val SendRecords.Input.exits: List<AndroidExit>
    get() = records.filterIsInstance<BatchRecord.androidExit>().map { it.value }

/** The operations a batch holds. */
internal val SendRecords.Input.operations: List<Operation>
    get() = records.filterIsInstance<BatchRecord.operation>().map { it.value }

/** The errors the app logged that a batch holds. */
internal val SendRecords.Input.loggedErrors: List<LoggedError>
    get() = records.filterIsInstance<BatchRecord.loggedError>().map { it.value }

/** A line as the SDK writes it, with no attributes and in no operation. */
internal fun lineOf(message: String, atMs: Long = 1, severity: LogSeverity = LogSeverity.info) =
    LogLine(
        at = Instant.fromEpochMilliseconds(atMs),
        severity = severity,
        message = message,
        attributes = emptyList(),
    )

/**
 * An exception that throws as its message is read, by which it can be neither printed nor named.
 */
internal class SilentError : RuntimeException() {
    override val message: String
        get() = throw this
}
