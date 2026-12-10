package com.particlemapper.receiver

import com.particlemapper.receiver.proto.ClockSync
import com.particlemapper.receiver.proto.Msg
import com.particlemapper.receiver.proto.Pairing
import com.particlemapper.receiver.proto.VideoFrame
import com.particlemapper.receiver.proto.Wire
import com.particlemapper.receiver.proto.hex
import com.particlemapper.receiver.proto.unhex
import com.particlemapper.receiver.video.AnnexB
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.DataInputStream

/** Checks the Kotlin implementation against protocol/test-vectors.json (made by the Python reference). */
class ProtocolVectorsTest {
    private val v: JSONObject = JSONObject(
        javaClass.classLoader!!.getResourceAsStream("test-vectors.json")!!.readBytes().toString(Charsets.UTF_8)
    )

    @Test fun pairingMatchesReference() {
        val p = v.getJSONObject("pairing")
        val nonceS = p.getString("nonceS").unhex()
        val nonceR = p.getString("nonceR").unhex()
        val token = p.getString("token").unhex()
        val key = Pairing.pinKey(p.getString("pin"), nonceS, nonceR)
        assertEquals(p.getString("pinKey"), key.hex())
        assertEquals(p.getString("pinReceiverProof"), Pairing.pinReceiverProof(key, p.getString("deviceId")).hex())
        assertEquals(p.getString("pinStudioProof"), Pairing.pinStudioProof(key, p.getString("studioId")).hex())
        assertEquals(p.getString("token"), Pairing.unwrapToken(key, p.getString("wrappedToken").unhex()).hex())
        assertEquals(p.getString("tokenReceiverProof"), Pairing.tokenReceiverProof(token, nonceS, p.getString("deviceId")).hex())
        assertEquals(p.getString("tokenStudioProof"), Pairing.tokenStudioProof(token, nonceR, p.getString("studioId")).hex())
    }

    @Test fun pingBytes() {
        val m = v.getJSONObject("messages").getJSONObject("ping")
        assertEquals(m.getString("bytes"), Wire.ping(m.getLong("t0")).hex())
    }

    @Test fun pongParses() {
        val m = v.getJSONObject("messages").getJSONObject("pong")
        val msg = Wire.read(DataInputStream(ByteArrayInputStream(m.getString("bytes").unhex())))
        assertEquals(Msg.PONG, msg.type)
        val t = Wire.parsePong(msg.payload)
        assertEquals(m.getLong("t0"), t[0]); assertEquals(m.getLong("t1"), t[1]); assertEquals(m.getLong("t2"), t[2])
    }

    @Test fun videoParses() {
        val m = v.getJSONObject("messages").getJSONObject("video")
        val msg = Wire.read(DataInputStream(ByteArrayInputStream(m.getString("bytes").unhex())))
        assertEquals(Msg.VIDEO, msg.type)
        val f = VideoFrame(msg.payload)
        assertEquals(m.getLong("streamId"), f.streamId)
        assertEquals(m.getLong("frameNumber"), f.frameNumber)
        assertEquals(m.getLong("captureTimeUs"), f.captureTimeUs)
        assertEquals(m.getInt("flags"), f.flags)
        assertEquals(m.getInt("codec"), f.codec)
        assertTrue(f.isKeyframe && f.hasParameterSets)
        assertEquals(m.getString("accessUnit"), f.payload.copyOfRange(VideoFrame.DATA_OFFSET, f.payload.size).hex())
    }

    @Test fun frameAckBytes() {
        val m = v.getJSONObject("messages").getJSONObject("frameAck")
        assertEquals(m.getString("bytes"), Wire.frameAck(m.getLong("streamId"), m.getLong("frameNumber")).hex())
    }

    @Test fun keyframeRequestBytes() {
        val m = v.getJSONObject("messages").getJSONObject("keyframeRequest")
        assertEquals(m.getString("bytes"), Wire.encodeJson(Msg.KEYFRAME_REQUEST, JSONObject().put("reason", "start")).hex())
    }

    @Test fun annexBSplitsLikeReference() {
        val a = v.getJSONObject("annexB")
        val au = a.getString("accessUnit").unhex()
        val types = AnnexB.nalRanges(au).map { AnnexB.h264Type(au[it[0]]) }
        val expected = (0 until a.getJSONArray("nalTypes").length()).map { a.getJSONArray("nalTypes").getInt(it) }
        assertEquals(expected, types)
        val (sps, pps) = AnnexB.h264ParameterSets(au, 0)!!
        assertArrayEquals(byteArrayOf(0, 0, 0, 1), sps.copyOf(4))
        assertEquals(7, AnnexB.h264Type(sps[4]))
        assertEquals(8, AnnexB.h264Type(pps[4]))
    }

    @Test fun clockSyncPicksLowestRtt() {
        val c = v.getJSONObject("clockSync")
        val sync = ClockSync()
        val samples = c.getJSONArray("samples")
        for (i in 0 until samples.length()) {
            val s = samples.getJSONArray(i)
            sync.add(s.getLong(0), s.getLong(1), s.getLong(2), s.getLong(3))
        }
        assertEquals(c.getLong("expectedRttUs"), sync.rttUs)
        assertEquals(c.getLong("expectedOffsetUs"), sync.offsetUs)
    }
}
