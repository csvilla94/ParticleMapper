package com.particlemapper.receiver

import com.particlemapper.receiver.net.PairingStore
import com.particlemapper.receiver.net.StreamConfig
import com.particlemapper.receiver.net.StudioClient
import com.particlemapper.receiver.proto.VideoFrame
import com.particlemapper.receiver.video.AnnexB
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.util.concurrent.TimeUnit

/**
 * Runs the real Kotlin StudioClient against tools/pm_testsender.py (a separate implementation
 * of the studio side): PIN pairing, then a second session authenticated by the stored token,
 * then checks the video frames. Skipped when python3 or ffmpeg is missing.
 */
class LoopbackWithTestSenderTest {
    private val repo = generateSequence(File("").absoluteFile) { it.parentFile }
        .first { File(it, "tools/pm_testsender.py").exists() }

    private class MemoryStore : PairingStore {
        val tokens = HashMap<String, ByteArray>()
        override fun token(studioId: String) = tokens[studioId]
        override fun saveToken(studioId: String, token: ByteArray) { tokens[studioId] = token }
        override fun forget(studioId: String) { tokens.remove(studioId) }
        override fun pairedStudios() = tokens.keys.toList()
    }

    private class Recorder : StudioClient.Listener {
        val frames = ArrayList<VideoFrame>()
        var config: StreamConfig? = null
        var method = ""
        var pin = ""
        override fun onPairingPin(pin: String, studioName: String) { this.pin = pin }
        override fun onAuthenticated(studioId: String, studioName: String, method: String) { this.method = method }
        override fun onStreamStart(config: StreamConfig) { this.config = config }
        override fun onVideo(frame: VideoFrame) { frames.add(frame) }
    }

    private fun available(cmd: String) = try {
        ProcessBuilder(cmd, "-version").redirectErrorStream(true).start().waitFor(10, TimeUnit.SECONDS)
    } catch (_: Exception) { false }

    private fun session(port: Int, state: File, senderPin: String?, store: MemoryStore): Recorder {
        val args = mutableListOf("python3", File(repo, "tools/pm_testsender.py").path, "--port", "$port", "--once",
            "--size", "640x360", "--fps", "30", "--bitrate", "1500", "--frames", "60", "--quiet",
            "--state", state.path)
        if (senderPin != null) args += listOf("--pin", senderPin)
        val sender = ProcessBuilder(args).redirectErrorStream(true).redirectOutput(File(state.parentFile, "sender-$port.log")).start()
        try {
            Thread.sleep(800)
            val rec = Recorder()
            val client = StudioClient(store, rec, pinGenerator = { "135790" })
            val hello = JSONObject().put("proto", 1).put("deviceId", "kotlin-test-device").put("name", "JVM test")
                .put("decoders", JSONArray()).put("pairedStudios", JSONArray(store.pairedStudios()))
            val reason = client.run("127.0.0.1", port, hello)
            assertEquals("done", reason)
            assertTrue("clock synced", client.clock.synced)
            return rec
        } finally {
            sender.destroy()
            sender.waitFor(5, TimeUnit.SECONDS)
        }
    }

    @Test fun pairsStreamsAndReconnectsWithToken() {
        assumeTrue(available("python3") && available("ffmpeg"))
        val dir = Files.createTempDirectory("pmtest").toFile()
        val state = File(dir, "studio.json")
        val store = MemoryStore()

        val first = session(47921, state, "135790", store)
        assertEquals("pin", first.method)
        assertEquals(1, store.tokens.size)
        checkStream(first)

        val second = session(47922, state, null, store)
        assertEquals("token", second.method)
        checkStream(second)
        dir.deleteRecursively()
    }

    private fun checkStream(r: Recorder) {
        val cfg = r.config!!
        assertEquals(640, cfg.width); assertEquals(360, cfg.height); assertEquals("h264", cfg.codec)
        assertTrue("got ${r.frames.size} frames", r.frames.size >= 55)
        val first = r.frames.first()
        assertTrue(first.isKeyframe && first.hasParameterSets)
        assertTrue(AnnexB.h264ParameterSets(first.payload, VideoFrame.DATA_OFFSET) != null)
        r.frames.zipWithNext().forEach { (a, b) -> assertEquals(a.frameNumber + 1, b.frameNumber) }
    }
}
