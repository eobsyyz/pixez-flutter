package com.perol.pixez

import android.net.http.SslCertificate
import android.os.Build
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.math.BigInteger
import java.nio.charset.StandardCharsets
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * Generates ephemeral in-memory EC P-256 self-signed X.509v3 certificates
 * for loopback-only TLS termination inside the login proxy, and verifies
 * exact SHA-256 certificate pinning in WebViewClient.onReceivedSslError.
 */
object CealerTls {
    data class EphemeralCert(
        val certPem: String,
        val keyPem: String,
        val sha256Hex: String,
    )

    private val ALLOWED_DOMAINS = listOf(
        "pixiv.net",
        "pximg.net",
        "fanbox.cc",
    )

    private val SAN_NAMES = listOf(
        "*.pixiv.net",
        "pixiv.net",
        "*.pximg.net",
        "pximg.net",
        "*.fanbox.cc",
        "fanbox.cc",
    )

    // OID 1.2.840.10045.4.3.2 (ecdsa-with-SHA256)
    private val OID_ECDSA_WITH_SHA256 = derOid(byteArrayOf(0x2A, 0x86.toByte(), 0x48, 0xCE.toByte(), 0x3D, 0x04, 0x03, 0x02))
    // OID 2.5.4.3 (commonName)
    private val OID_COMMON_NAME = derOid(byteArrayOf(0x55, 0x04, 0x03))
    // OID 2.5.29.19 (basicConstraints)
    private val OID_BASIC_CONSTRAINTS = derOid(byteArrayOf(0x55, 0x1D, 0x13))
    // OID 2.5.29.15 (keyUsage)
    private val OID_KEY_USAGE = derOid(byteArrayOf(0x55, 0x1D, 0x0F))
    // OID 2.5.29.37 (extKeyUsage)
    private val OID_EXT_KEY_USAGE = derOid(byteArrayOf(0x55, 0x1D, 0x25))
    // OID 1.3.6.1.5.5.7.3.1 (id-kp-serverAuth)
    private val OID_SERVER_AUTH = derOid(byteArrayOf(0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01))
    // OID 2.5.29.17 (subjectAltName)
    private val OID_SUBJECT_ALT_NAME = derOid(byteArrayOf(0x55, 0x1D, 0x11))

    fun isAllowedHost(rawHost: String?): Boolean {
        val host = rawHost?.trim()?.lowercase(Locale.ROOT) ?: return false
        return ALLOWED_DOMAINS.any { domain -> host == domain || host.endsWith(".$domain") }
    }

    fun generateEphemeralCert(): EphemeralCert {
        val kpg = KeyPairGenerator.getInstance("EC")
        kpg.initialize(ECGenParameterSpec("secp256r1"), SecureRandom())
        val keyPair = kpg.generateKeyPair()

        val serialBytes = ByteArray(15)
        SecureRandom().nextBytes(serialBytes)
        val serial = BigInteger(1, serialBytes).add(BigInteger.ONE)

        val nowMs = System.currentTimeMillis()
        val notBefore = Date(nowMs - 3_600_000L)
        val notAfter = Date(nowMs + 86_400_000L)

        // RFC 5754 §3.2: ecdsa-with-SHA256 AlgorithmIdentifier omits parameters.
        val sigAlgId = derSeq(OID_ECDSA_WITH_SHA256)
        val name = derSeq(
            derSet(
                derSeq(OID_COMMON_NAME, derUtf8String("*.pixiv.net"))
            )
        )
        val validity = derSeq(derUtcTime(notBefore), derUtcTime(notAfter))
        val spki = keyPair.public.encoded

        val sanEntries = SAN_NAMES.map { dns ->
            derTag(0x82, dns.toByteArray(StandardCharsets.US_ASCII))
        }
        val extensions = derTag(
            0xA3,
            derSeq(
                derExtension(OID_BASIC_CONSTRAINTS, critical = true, derSeq()),
                derExtension(OID_KEY_USAGE, critical = true, byteArrayOf(0x03, 0x02, 0x07, 0x80.toByte())),
                derExtension(OID_EXT_KEY_USAGE, critical = false, derSeq(OID_SERVER_AUTH)),
                derExtension(OID_SUBJECT_ALT_NAME, critical = false, derSeq(*sanEntries.toTypedArray())),
            )
        )

        val tbsCert = derSeq(
            derTag(0xA0, derInteger(BigInteger.valueOf(2))), // v3
            derInteger(serial),
            sigAlgId,
            name,
            validity,
            name,
            spki,
            extensions,
        )

        val signer = Signature.getInstance("SHA256withECDSA")
        signer.initSign(keyPair.private)
        signer.update(tbsCert)
        val sigBytes = signer.sign()

        val certDer = derSeq(
            tbsCert,
            sigAlgId,
            derBitString(sigBytes),
        )

        val keyDer = keyPair.private.encoded // PKCS#8 DER
        return EphemeralCert(
            certPem = toPem("CERTIFICATE", certDer),
            keyPem = toPem("PRIVATE KEY", keyDer),
            sha256Hex = sha256Hex(certDer),
        )
    }

    fun matchesPinnedCertificate(cert: SslCertificate?, expectedSha256Hex: String?): Boolean {
        if (cert == null || expectedSha256Hex.isNullOrBlank()) return false
        val der = extractDerBytes(cert) ?: return false
        val actual = sha256Hex(der)
        return MessageDigest.isEqual(
            actual.toByteArray(StandardCharsets.US_ASCII),
            expectedSha256Hex.lowercase(Locale.ROOT).toByteArray(StandardCharsets.US_ASCII),
        )
    }

    private fun extractDerBytes(cert: SslCertificate): ByteArray? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            cert.x509Certificate?.encoded?.let { return it }
        }
        return try {
            SslCertificate.saveState(cert).getByteArray("x509-certificate")
        } catch (_: Throwable) {
            null
        }
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            sb.append(String.format(Locale.ROOT, "%02x", b))
        }
        return sb.toString()
    }

    private fun toPem(label: String, der: ByteArray): String {
        val b64 = Base64.encodeToString(der, Base64.NO_WRAP)
        val sb = StringBuilder()
        sb.append("-----BEGIN ").append(label).append("-----\n")
        var i = 0
        while (i < b64.length) {
            val end = minOf(i + 64, b64.length)
            sb.append(b64, i, end).append('\n')
            i = end
        }
        sb.append("-----END ").append(label).append("-----\n")
        return sb.toString()
    }

    private fun derExtension(oid: ByteArray, critical: Boolean, value: ByteArray): ByteArray {
        val parts = if (critical) {
            arrayOf(oid, byteArrayOf(0x01, 0x01, 0xFF.toByte()), derOctetString(value))
        } else {
            arrayOf(oid, derOctetString(value))
        }
        return derSeq(*parts)
    }

    private fun derSeq(vararg items: ByteArray): ByteArray = derTag(0x30, concat(*items))
    private fun derSet(vararg items: ByteArray): ByteArray = derTag(0x31, concat(*items))
    private fun derOid(encodedBody: ByteArray): ByteArray = derTag(0x06, encodedBody)
    private fun derOctetString(data: ByteArray): ByteArray = derTag(0x04, data)
    private fun derUtf8String(text: String): ByteArray =
        derTag(0x0C, text.toByteArray(StandardCharsets.UTF_8))
    private fun derInteger(value: BigInteger): ByteArray = derTag(0x02, value.toByteArray())
    private fun derBitString(data: ByteArray): ByteArray {
        val out = ByteArray(data.size + 1)
        out[0] = 0x00 // 0 unused bits
        System.arraycopy(data, 0, out, 1, data.size)
        return derTag(0x03, out)
    }

    private fun derUtcTime(date: Date): ByteArray {
        val fmt = SimpleDateFormat("yyMMddHHmmss'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("GMT")
        return derTag(0x17, fmt.format(date).toByteArray(StandardCharsets.US_ASCII))
    }

    private fun derTag(tag: Int, body: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(tag)
        val len = body.size
        when {
            len < 0x80 -> out.write(len)
            len <= 0xFF -> {
                out.write(0x81)
                out.write(len)
            }
            len <= 0xFFFF -> {
                out.write(0x82)
                out.write((len shr 8) and 0xFF)
                out.write(len and 0xFF)
            }
            else -> {
                out.write(0x83)
                out.write((len shr 16) and 0xFF)
                out.write((len shr 8) and 0xFF)
                out.write(len and 0xFF)
            }
        }
        out.write(body)
        return out.toByteArray()
    }

    private fun concat(vararg items: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        for (item in items) out.write(item)
        return out.toByteArray()
    }
}
