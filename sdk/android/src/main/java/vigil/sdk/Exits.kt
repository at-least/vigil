@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import android.annotation.TargetApi
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import java.io.IOException
import java.io.InputStream
import java.io.PrintStream
import kotlin.io.encoding.Base64
import kotlin.time.Instant
import vigil.sdk.api.AndroidExit

/*
 * How a process ended is Android's own record (ApplicationExitInfo, API 30), which a later
 * launch reads and sends unchanged (the platform's report, mapped into no
 * shape of vigil's). The record names no app version and an update may come between the
 * death and the launch that reads it, so [plantRelease] leaves the release in the process's state
 * summary, which the record returns. Nothing else goes there: Android refuses a summary over
 * 128 bytes. The build's R8 map id needs no planting: the record's frames carry it.
 *
 * A process has one state summary: an app that also calls setProcessStateSummary writes over
 * vigil's, and that process's records then carry no release. The prefix tells the two apart.
 */
private const val SUMMARY_PREFIX = "vigil\n"

/** Android refuses a longer state summary. */
private const val MAX_SUMMARY_BYTES = 128

/**
 * The most bytes of a record's trace sent: its batch, the trace in base64 beside the record's other
 * fields, stays under the batch limit. A longer trace is left out of its record.
 */
internal const val MAX_TRACE_BYTES = 2 shl 20

/** A release Android carries from a process's death to the launch that reads its record. */
internal data class PlantedRelease(val version: String, val build: String)

/** The summary naming [release], or null when it is past what Android takes. */
internal fun stateSummary(release: PlantedRelease): ByteArray? =
    (SUMMARY_PREFIX + release.version + "\n" + release.build).toByteArray().takeIf {
        it.size <= MAX_SUMMARY_BYTES
    }

/**
 * The release [summary] names: null for a process vigil's SDK never started in, a summary that is
 * the app's own, or one an SDK before version and build were two fields planted.
 */
internal fun releaseOf(summary: ByteArray?): PlantedRelease? {
    val text = summary?.toString(Charsets.UTF_8) ?: return null
    if (!text.startsWith(SUMMARY_PREFIX)) return null
    val fields = text.removePrefix(SUMMARY_PREFIX).split("\n")
    return if (fields.size == 2) PlantedRelease(fields[0], fields[1]) else null
}

private const val MAP_ID_FILE_PREFIX = "r8-map-id-"

/** A map id is a SHA-256 in hex; a longer file name is no map id. */
private const val MAX_MAP_ID_CHARS = 64

/**
 * The build's R8 map id, which its mapping.txt names (pg_map_id): R8 writes it into every class it
 * processes, this SDK's own among them, as the source file `r8-map-id-<map id>`, which a stack
 * frame carries as its file name. Null for a build R8 did not process (a debug build), or whose R8
 * rules have -renamesourcefileattribute. [stack] is this call's own unless a test gives one.
 */
internal fun r8MapId(stack: Array<StackTraceElement> = Throwable().stackTrace): String? =
    stack.firstNotNullOfOrNull { frame ->
        frame.fileName
            ?.takeIf { it.startsWith(MAP_ID_FILE_PREFIX) }
            ?.removePrefix(MAP_ID_FILE_PREFIX)
            ?.takeIf { it.isNotEmpty() && it.length <= MAX_MAP_ID_CHARS }
    }

/**
 * Android may throttle or refuse the call with a RuntimeException: one line, as a disk failure is.
 * A release past the summary's 128 bytes is not planted, and its records name none.
 */
@TargetApi(30)
internal fun plantRelease(am: ActivityManager, release: PlantedRelease) {
    val summary = stateSummary(release)
    if (summary == null) {
        System.err.println(
            "vigil could not plant the release for this process's exit record: " +
                "version and build are past Android's 128 bytes",
        )
        return
    }
    try {
        am.setProcessStateSummary(summary)
    } catch (e: RuntimeException) {
        System.err.println(
            "vigil could not plant the release for this process's exit record: $e",
        )
    }
}

/**
 * A record of Android's history: [exit] without its trace, which [trace] reads and answers in
 * base64. A trace is megabytes and Android keeps up to 16 records of an app
 * (`config_app_exit_info_history_list_size`), so the queue reads one, writes it and lets it go
 * before the next.
 */
internal class ExitRecord(val exit: AndroidExit, val trace: () -> String?)

/** Every record Android still keeps for this app, newest first, its texts cut. */
@TargetApi(30)
internal fun readExits(am: ActivityManager): List<ExitRecord> =
    am.getHistoricalProcessExitReasons(null, 0, 0).map { info ->
        ExitRecord(exitOf(info)) {
            traceOf({ info.traceInputStream }, info.pid)?.let { Base64.encode(it) }
        }
    }

/** [info]'s record, but for its trace. */
@TargetApi(30)
private fun exitOf(info: ApplicationExitInfo): AndroidExit {
    val release = releaseOf(info.processStateSummary)
    return AndroidExit(
        releaseVersion = release?.version,
        releaseBuild = release?.build,
        reason = info.reason.toLong(),
        status = info.status.toLong(),
        importance = info.importance.toLong(),
        pssKB = info.pss,
        rssKB = info.rss,
        at = Instant.fromEpochMilliseconds(info.timestamp),
        description = info.description?.let { bounded(it, MAX_VALUE_BYTES) },
        processName = cutBytes(info.processName, MAX_VALUE_BYTES),
        pid = info.pid.toLong(),
    )
}

/**
 * The trace of [pid]'s exit record that [open] gives: none where it is empty. One that cannot be
 * read (Android opens it across IPC, and throws a RuntimeException where that fails), or is past
 * [MAX_TRACE_BYTES], leaves its record without one, said on [err]; the record is still the death.
 */
internal fun traceOf(
    open: () -> InputStream?,
    pid: Int,
    err: PrintStream = System.err,
): ByteArray? {
    val read =
        try {
            open()?.use { readAtMost(it, MAX_TRACE_BYTES + 1) }
        } catch (e: IOException) {
            unreadTrace(pid, e, err)
        } catch (e: RuntimeException) {
            unreadTrace(pid, e, err)
        } ?: return null
    if (read.isEmpty()) return null
    if (read.size > MAX_TRACE_BYTES) {
        err.println(
            "vigil left out the trace of pid $pid's exit record: past $MAX_TRACE_BYTES bytes",
        )
        return null
    }
    return read
}

private fun unreadTrace(pid: Int, e: Exception, err: PrintStream): ByteArray? {
    err.println("vigil could not read the trace of pid $pid's exit record: $e")
    return null
}

/**
 * At most [limit] bytes of [stream]: what is past them is never read. [beforeEachRead] ends the
 * reading by what it throws.
 */
internal fun readAtMost(
    stream: InputStream,
    limit: Int,
    beforeEachRead: () -> Unit = {},
): ByteArray {
    val bytes = ByteArray(limit)
    var read = 0
    while (read < limit) {
        beforeEachRead()
        val n = stream.read(bytes, read, limit - read)
        if (n < 0) break
        read += n
    }
    return bytes.copyOf(read)
}

/** [text] cut to at most [limit] characters, never between the two halves of a surrogate pair. */
internal fun cut(text: String, limit: Int): String {
    if (text.length <= limit) return text
    val end = if (text[limit - 1].isHighSurrogate()) limit - 1 else limit
    return text.substring(0, end)
}

/**
 * Whether vigil reads [exit] as a problem, as its ingest does (server/Sources/Reports/
 * AndroidExit.swift, `outcome`): a crash, a native crash, an ANR, a crash whose Java stack this SDK
 * kept, a record with a thread dump whatever its reason (an ANR the user closed), or a kill for
 * memory or resources (or a SIGKILL) while the app was visible. A launch outside the sample sends
 * these alone.
 */
internal fun isProblem(exit: AndroidExit): Boolean {
    val visible = exit.importance <= IMPORTANCE_VISIBLE
    return when (exit.reason) {
        REASON_CRASH,
        REASON_CRASH_NATIVE,
        REASON_ANR -> true
        REASON_LOW_MEMORY,
        REASON_EXCESSIVE_RESOURCE_USAGE,
        REASON_MEMORY_LIMITER -> visible
        REASON_SIGNALED -> exit.status == SIGKILL && visible
        else -> false
    // a thread dump is a hang whatever the reason (an ANR the user closed is one the user
    // requested), and a kept Java stack a crash
    } || exit.traceBase64 != null || exit.javaStackTrace != null
}

// ApplicationExitInfo's reasons and ActivityManager.RunningAppProcessInfo's IMPORTANCE_VISIBLE, as
// numbers: a JVM test has no Android behind those constants
private const val REASON_SIGNALED = 2L
private const val REASON_LOW_MEMORY = 3L
private const val REASON_CRASH = 4L
private const val REASON_CRASH_NATIVE = 5L
private const val REASON_ANR = 6L
private const val REASON_EXCESSIVE_RESOURCE_USAGE = 9L
private const val REASON_MEMORY_LIMITER = 17L
private const val IMPORTANCE_VISIBLE = 200L
private const val SIGKILL = 9L
