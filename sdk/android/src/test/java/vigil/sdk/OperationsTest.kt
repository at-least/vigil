@file:OptIn(kotlin.time.ExperimentalTime::class)

package vigil.sdk

import java.io.File
import java.lang.reflect.Proxy
import java.util.concurrent.CountDownLatch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import vigil.sdk.Vigil.Severity
import vigil.sdk.api.Attribute
import vigil.sdk.api.Outcome

/** The operations of an app's launches, and the attributes of its lines. */
class OperationsTest {
    @get:Rule val folder = LaunchFolder()

    private val dir: File
        get() = folder.root

    private val device = Device(folder)

    private fun started(pid: Long = 1, version: String = "219") =
        device.launch(version, pid).apply { start() }

    private fun Recorder.info(message: String) = log(Severity.INFO, message, null, null)

    private fun sent() = device.sent.flatMap { it.operations }

    /** What support reads of the lines on the device. */
    private fun kept() = Ring(File(dir, "ring.lines")).all().lines

    /** Kills the last launch's process, once its threads did what they were given. */
    private fun Recorder.kill() {
        settle()
        folder.endTheLaunch()
    }

    /**
     * Every operation of a launch that ends is sent, once, however it ended and at once with the
     * others: `ok` too, with its word where it has kinds.
     */
    @Test
    fun everyOperationThatEndsIsSentOnce() {
        val r = started()
        val outcomes =
            listOf(
                Vigil.Outcome.Ok(),
                Vigil.Outcome.Ok(Declined.CARD),
                Vigil.Outcome.Refused(Declined.NO_STOCK),
                Vigil.Outcome.Failed(Declined.CARD),
            )
        for (n in 0 until 240) {
            val operation = r.begin("checkout $n")
            device.nowMs += 40
            operation.end(outcomes[n % 4])
            operation.end(Vigil.Outcome.Failed(Declined.CARD))
        }
        r.tickNow()
        assertEquals((0 until 240).map { "checkout $it" }, sent().map { it.name })
        val ends =
            listOf(
                Outcome.ok to null,
                Outcome.ok to "card",
                Outcome.refused to "noStock",
                Outcome.failed to "card",
            )
        assertEquals((0 until 240).map { ends[it % 4] }, sent().map { it.outcome to it.word })
        assertEquals(
            "by the monotonic clock",
            setOf(40_000L),
            sent().map { it.durationMicroseconds }.toSet(),
        )
        assertEquals(240, sent().map { it.spanID }.toSet().size)
        assertEquals(
            "a root, as no request reaches an app",
            setOf(null),
            sent().map { it.parentSpanID }.toSet(),
        )
    }

    /** An operation's header names its trace and span, sampled: every one is sent. */
    @Test
    fun anOperationsHeaderSaysThatItIsSent() {
        val r = started()
        val operation = r.begin("checkout")
        val startMs = device.nowMs
        operation.end()
        r.tickNow()
        val record = sent().single()
        assertEquals("00-${record.traceID}-${record.spanID}-01", operation.traceparent)
        assertEquals(startMs, record.start.toEpochMilliseconds())
        assertEquals("01", Vigil.Operation.unrecorded().traceparent.substringAfterLast("-"))
    }

    /** `operations.running` holds the ones running alone, and none once they ended. */
    @Test
    fun theFileOfTheRunningHoldsThoseRunningAlone() {
        val r = started()
        val running = File(dir, "operations.running")
        val outer = r.begin("checkout")
        r.begin("pay").end()
        r.settle()
        assertEquals(1, running.readLines().size)
        outer.end()
        r.settle()
        assertEquals(false, running.exists())
    }

    /**
     * An operation a killed launch never ended is failed, `not_ended`, at the next start, under the
     * launch that began it, its duration to the last line which that launch logged, and with its
     * last lines; one that ended is sent as it did.
     */
    @Test
    fun anOperationNotEndedIsAFailureAtTheNextStart() {
        val first = started()
        first.begin("checkout")
        first.begin("sync").end()
        device.nowMs += 5_000
        first.info("still paying")
        first.kill()

        val second = started(pid = 2, version = "220")
        second.info("of the launch after")
        second.tickNow()
        val batch = device.withRecords().single()
        assertEquals("219", batch.launch.version)
        val (sync, notEnded) = batch.operations
        assertEquals("sync" to Outcome.ok, sync.name to sync.outcome)
        assertEquals("checkout" to 5_000_000L, notEnded.name to notEnded.durationMicroseconds)
        assertEquals(Outcome.failed to "not_ended", notEnded.outcome to notEnded.word)
        assertEquals(listOf("still paying"), notEnded.before.map { it.message })

        second.begin("pay")
        second.kill()
        started(pid = 3).tickNow()
        assertEquals("it is sent once", listOf("sync", "checkout", "pay"), sent().map { it.name })
        assertEquals("before any line since", 0L, sent().last().durationMicroseconds)
    }

    /**
     * A launch stopped by its disk before its queue opened leaves the operations the launch before
     * never ended: the next launch records them.
     */
    @Test
    fun aLaunchStoppedBeforeItsQueueOpenedLeavesTheNotEndedToTheNext() {
        started().apply {
            begin("checkout")
            kill()
        }
        // the ring opens first, which a directory in its place refuses
        val ring = File(dir, "ring.lines")
        ring.delete()
        File(ring, "in the way").mkdirs()
        val said = saidOnSystemErr { started(pid = 2).settle() }
        assertTrue(said, said.startsWith("vigil stopped recording: "))
        assertTrue("the ring's way cleared", ring.deleteRecursively())
        started(pid = 3).tickNow()
        assertEquals(listOf("checkout" to "not_ended"), sent().map { it.name to it.word })
    }

    /** One with an empty name or an empty word is not recorded, said in a line. */
    @Test
    fun anEmptyNameAndAnEmptyWordAreRefusedInALine() {
        val r = started()
        r.begin("").end()
        val blank =
            object : Vigil.Word {
                override val word = ""
            }
        r.begin("checkout").end(Vigil.Outcome.Refused(blank))
        r.begin("sync").end()
        r.tickNow()
        assertEquals(listOf("sync"), sent().map { it.name })
        assertEquals(
            listOf("empty_name", "empty_word").map {
                "vigil.operation status=refused reason=$it"
            },
            kept().map { it.message },
        )
        assertEquals("none is left running", false, File(dir, "operations.running").exists())
    }

    /**
     * A name and a word are cut to the 128 bytes vigil takes, at a character's start, and an app
     * that never ends an operation cannot grow what the SDK keeps of them: past 100 running, one
     * more is not recorded, said in a line and counted.
     */
    @Test
    fun anOperationIsCutToWhatVigilTakesAndItsRunningOnesAreBounded() {
        val r = started()
        val long =
            object : Vigil.Word {
                override val word = "r".repeat(2_000)
            }
        r.begin("a" + "é".repeat(200)).end(Vigil.Outcome.Failed(long))
        repeat(100) { r.begin("leak") }
        r.begin("one too many").end()
        r.tickNow()
        r.tickNow()
        val cut = sent().single()
        assertEquals("a" + "é".repeat(63) to "r".repeat(128), cut.name to cut.word)
        assertEquals(
            listOf("vigil.operation status=refused reason=too_many_running running=100"),
            kept().map { it.message },
        )
        assertEquals(
            listOf("records" to 1L),
            device.sent.flatMap { it.dropped }.map { it.what.rawValue to it.count },
        )
    }

    /** A null that a Java caller gives is written as Java's joining of strings writes it. */
    @Test
    fun aNullIsWrittenAsTheWord() {
        val r = started()
        val nulls = HashMap<String?, String?>()
        nulls[null] = "a value"
        nulls["reason"] = null
        // Java's Map<String, String>, whose key Kotlin takes for no null
        @Suppress("UNCHECKED_CAST") val attributes = nulls as Map<String, String?>
        r.log(Severity.INFO, null, null, null, attributes)
        r.begin(null).end()
        r.tickNow()
        val line = kept().single()
        assertEquals("null", line.message)
        assertEquals(
            listOf(Attribute("null", "a value"), Attribute("reason", "null")),
            line.attributes,
        )
        assertEquals("null", sent().single().name)
    }

    /** The first 32 attributes by key are kept, each cut to what vigil takes. */
    @Test
    fun attributesAreTheFirstByKeyCutToWhatVigilTakes() {
        val many = (1..40).associate { "k".repeat(200) + it to "v".repeat(2_000) }
        val cut = attributesOf(many)
        assertEquals(32, cut.size)
        assertEquals(
            setOf(128 to "v".repeat(1_013) + "+987_bytes"),
            cut.map { it.key.length to it.value }.toSet(),
        )
        // keys apart within their first bytes, given last first: the 32 kept are the first by key
        val apart = (40 downTo 1).associate { "k" + it.toString().padStart(2, '0') to "v" }
        assertEquals(
            "the first 32 by key",
            (1..32).map { "k" + it.toString().padStart(2, '0') },
            attributesOf(apart).map { it.key },
        )
        assertEquals(
            "by code point, as Swift orders scalars: U+1F600 after U+FFFD, where UTF-16 puts it first",
            listOf("\uFFFD", "\uD83D\uDE00"),
            attributesOf(mapOf("\uD83D\uDE00" to "a", "\uFFFD" to "b")).map { it.key },
        )
        assertEquals(
            "unnormalized: e and a combining acute before f, as their scalars are, where é is after",
            listOf("e\u0301", "f"),
            attributesOf(mapOf("f" to "a", "e\u0301" to "b")).map { it.key },
        )
    }

    /**
     * A line's attributes are the map as it was when the app logged it: the recorder's thread reads
     * the line later, and an app that reuses its map would otherwise send what it holds then, or
     * have the thread fail on it while the app writes it.
     */
    @Test
    fun aLinesAttributesAreTheMapAsLogged() {
        val r = started()
        val busy = CountDownLatch(1)
        device.threads.writing.submit { busy.await() }
        val attributes = mutableMapOf("cart" to "3 items")
        r.log(Severity.INFO, "opened the cart", null, null, attributes)
        attributes["cart"] = "9 items"
        busy.countDown()
        r.settle()
        assertEquals(listOf(Attribute("cart", "3 items")), kept().single().attributes)
    }

    /**
     * What this SDK cuts of a text ends as what vigil cuts of one, to the byte: Python wrote the
     * cuts apart from every SDK and from vigil, whose own test reads them too.
     */
    @Test
    fun aCutTextSaysHowManyOfItsBytesWent() {
        val cases =
            Json.parseToJsonElement(File("../testdata/cuts.json").readText())
                .jsonObject
                .getValue("cases")
                .jsonArray
                .map { it.jsonObject }
        assertTrue("${cases.size} cases", cases.size >= 9)
        for (case in cases) {
            val text = case.getValue("text").jsonPrimitive.content
            val limit = case.getValue("limit").jsonPrimitive.int
            assertEquals(case.getValue("cut").jsonPrimitive.content, bounded(text, limit))
        }
    }

    /** A word of a class of the app's in Java may be null: the operation ends with that text. */
    @Test
    fun anOperationEndsWithAWordOfJavaThatIsNull() {
        val type = Vigil.Word::class.java
        // made at run time, as Kotlin compiles no word that answers null
        val word = Proxy.newProxyInstance(type.classLoader, arrayOf(type)) { _, _, _ -> null }
        val r = started()
        r.begin("checkout").end(Vigil.Outcome.Refused(word as Vigil.Word))
        r.tickNow()
        assertEquals(listOf(Outcome.refused to "null"), sent().map { it.outcome to it.word })
    }
}
