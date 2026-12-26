package vigil.sdk

import java.io.File
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.Description
import org.junit.runners.model.Statement

/** The rule that the tests of launches take their folder and their threads from. */
class LaunchFolderTest {
    private val folder = LaunchFolder()

    /** Runs [test] as JUnit runs a test that has the rule. */
    private fun run(test: () -> Unit) {
        val statement =
            object : Statement() {
                override fun evaluate() = test()
            }
        folder.apply(statement, Description.EMPTY).evaluate()
    }

    /** Has [LaunchThreads.writing] write a file into the folder as it is ended, if it is there. */
    private fun LaunchThreads.writeAsTheyEnd(root: File, isWritten: AtomicBoolean) {
        val isRunning = CountDownLatch(1)
        writing.execute {
            isRunning.countDown()
            try {
                Thread.sleep(60_000)
            } catch (_: InterruptedException) {
                isWritten.set(File(root, "written at the end").createNewFile())
            }
        }
        isRunning.await()
    }

    /**
     * A test that throws leaves no thread of its launch, and what one still writes as it ends is
     * written before the folder is deleted.
     */
    @Test
    fun aTestThatThrowsEndsItsLaunchBeforeTheFolderIsDeleted() {
        val isWritten = AtomicBoolean()
        lateinit var root: File
        lateinit var launch: LaunchThreads
        val thrown =
            assertThrows(IOException::class.java) {
                run {
                    root = folder.root
                    launch = folder.nextLaunch().apply { writeAsTheyEnd(root, isWritten) }
                    throw IOException("the test's own")
                }
            }
        assertEquals("the test's own", thrown.message)
        assertEquals(listOf(true, true), launch.haveEnded())
        assertTrue("the folder was there until the thread had ended", isWritten.get())
        assertFalse("the folder is deleted", root.exists())
    }

    /** An app has one launch at a time: the one before has ended as the next gets its threads. */
    @Test
    fun aLaunchEndsBeforeTheNextOpensTheFolder() = run {
        val isWritten = AtomicBoolean()
        val first = folder.nextLaunch().apply { writeAsTheyEnd(folder.root, isWritten) }
        val next = folder.nextLaunch()
        assertEquals(listOf(true, true), first.haveEnded())
        assertTrue("its thread wrote what it was writing", isWritten.get())
        assertEquals(listOf(false, false), next.haveEnded())
    }

    private fun LaunchThreads.haveEnded() = listOf(writing.isTerminated, sending.isTerminated)
}
