package com.particlemapper.receiver.proto

import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** Pairing MACs (docs/PROTOCOL.md §4). All HMAC-SHA256. */
object Pairing {
    private val random = SecureRandom()

    fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        for (p in parts) mac.update(p)
        return mac.doFinal()
    }

    private fun a(s: String) = s.toByteArray(Charsets.US_ASCII)

    fun pinKey(pin: String, nonceS: ByteArray, nonceR: ByteArray) = hmac(a(pin), a("PM1-PIN"), nonceS, nonceR)
    fun pinReceiverProof(key: ByteArray, deviceId: String) = hmac(key, a("PM1-R"), a(deviceId))
    fun pinStudioProof(key: ByteArray, studioId: String) = hmac(key, a("PM1-S"), a(studioId))

    fun unwrapToken(key: ByteArray, wrapped: ByteArray): ByteArray {
        val pad = hmac(key, a("PM1-WRAP"))
        if (wrapped.size != pad.size) throw ProtocolException("bad token length")
        return ByteArray(pad.size) { i -> (wrapped[i].toInt() xor pad[i].toInt()).toByte() }
    }

    fun tokenReceiverProof(token: ByteArray, nonceS: ByteArray, deviceId: String) =
        hmac(token, a("PM1-TOKEN"), nonceS, a(deviceId))

    fun tokenStudioProof(token: ByteArray, nonceR: ByteArray, studioId: String) =
        hmac(token, a("PM1-TOKEN-S"), nonceR, a(studioId))

    fun nonce(): ByteArray = ByteArray(32).also { random.nextBytes(it) }

    fun newPin(): String = String.format(java.util.Locale.ROOT, "%06d", random.nextInt(1_000_000))

    /** Constant-time comparison. */
    fun same(a: ByteArray, b: ByteArray) = MessageDigest.isEqual(a, b)
}
