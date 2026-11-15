import Foundation
import Security
import CryptoKit
import Network

/// A self-signed P-256 identity for the host's QUIC/TLS listener, kept in a file (not the keychain, which would prompt).
/// The phone pins its SHA-256 fingerprint at pairing time.
public final class TLSIdentity {
    public let certificateDER: Data
    public let identity: SecIdentity
    public var fingerprint: Data { Data(SHA256.hash(data: certificateDER)) }
    public var fingerprintHex: String { fingerprint.map { String(format: "%02x", $0) }.joined() }

    /// Loads the identity from `directory`, creating it on first use. Files are created with 0600 permissions.
    public static func loadOrCreate(in directory: URL, commonName: String = "Portkey") throws -> TLSIdentity {
        let keyURL = directory.appendingPathComponent("host-key.bin"), certURL = directory.appendingPathComponent("host-cert.der")
        let fm = FileManager.default
        if let k = try? Data(contentsOf: keyURL), let c = try? Data(contentsOf: certURL) {
            return try TLSIdentity(keyData: k, certificateDER: c)
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let (keyData, cert) = try makeSelfSigned(commonName: commonName)
        fm.createFile(atPath: keyURL.path, contents: keyData, attributes: [.posixPermissions: 0o600])
        fm.createFile(atPath: certURL.path, contents: cert, attributes: [.posixPermissions: 0o644])
        return try TLSIdentity(keyData: keyData, certificateDER: cert)
    }

    public init(keyData: Data, certificateDER: Data) throws {
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(keyData as CFData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                                                kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, &err)
        else { throw err!.takeRetainedValue() as Error }
        guard let cert = SecCertificateCreateWithData(nil, certificateDER as CFData) else { throw TransportError.badCertificate }
        guard let id = SecIdentityCreate(nil, cert, key) else { throw TransportError.badCertificate }
        self.certificateDER = certificateDER
        self.identity = id
    }

    var secIdentity: sec_identity_t { sec_identity_create(identity)! }

    // MARK: - minimal X.509 v3 builder (ECDSA P-256, self-signed)

    static func makeSelfSigned(commonName: String) throws -> (keyData: Data, certificate: Data) {
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, &err),
              let pub = SecKeyCopyPublicKey(key),
              let pubData = SecKeyCopyExternalRepresentation(pub, &err) as Data?,
              let keyData = SecKeyCopyExternalRepresentation(key, &err) as Data?
        else { throw err!.takeRetainedValue() as Error }

        let ecdsaSHA256 = DER.seq([DER.oid([1, 2, 840, 10045, 4, 3, 2])])
        let name = DER.seq([DER.set([DER.seq([DER.oid([2, 5, 4, 3]), DER.utf8(commonName)])])])
        let now = Date()
        let validity = DER.seq([DER.utcTime(now.addingTimeInterval(-86_400)), DER.utcTime(now.addingTimeInterval(20 * 365 * 86_400))])
        let spki = DER.seq([DER.seq([DER.oid([1, 2, 840, 10045, 2, 1]), DER.oid([1, 2, 840, 10045, 3, 1, 7])]), DER.bitString(pubData)])
        var serial = Data((0 ..< 16).map { _ in UInt8.random(in: 0 ... 255) }); serial[0] &= 0x7F
        let tbs = DER.seq([DER.explicit(0, DER.integer(Data([2]))), DER.integer(serial), ecdsaSHA256, name, validity, name, spki])
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &err) as Data?
        else { throw err!.takeRetainedValue() as Error }
        return (keyData, DER.seq([tbs, ecdsaSHA256, DER.bitString(sig)]))
    }
}

public enum TransportError: Error { case badCertificate, protocolError(String) }

enum DER {
    static func tlv(_ tag: UInt8, _ body: Data) -> Data {
        var d = Data([tag]); let n = body.count
        if n < 0x80 { d.append(UInt8(n)) }
        else { let b = withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }.drop { $0 == 0 }; d.append(0x80 | UInt8(b.count)); d.append(contentsOf: b) }
        d.append(body); return d
    }
    static func seq(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func integer(_ v: Data) -> Data { tlv(0x02, (v.first ?? 0) & 0x80 != 0 ? Data([0]) + v : v) }
    static func bitString(_ v: Data) -> Data { tlv(0x03, Data([0]) + v) }
    static func utf8(_ s: String) -> Data { tlv(0x0C, Data(s.utf8)) }
    static func explicit(_ n: UInt8, _ inner: Data) -> Data { tlv(0xA0 | n, inner) }
    static func utcTime(_ date: Date) -> Data {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyMMddHHmmss'Z'"; return tlv(0x17, Data(f.string(from: date).utf8))
    }
    static func oid(_ parts: [UInt]) -> Data {
        var body = Data([UInt8(parts[0] * 40 + parts[1])])
        for p in parts.dropFirst(2) {
            var stack: [UInt8] = [UInt8(p & 0x7F)]; var v = p >> 7
            while v > 0 { stack.insert(UInt8(0x80 | (v & 0x7F)), at: 0); v >>= 7 }
            body.append(contentsOf: stack)
        }
        return tlv(0x06, body)
    }
}

/// TLS options for the phone: no CA validation; instead the leaf certificate must hash to `pinned`.
/// With `pinned == nil` (first pairing) any certificate is accepted and its fingerprint reported, trust on first use.
func clientTLSVerify(_ sec: sec_protocol_options_t, pinned: Data?, seen: @escaping (Data) -> Void) {
    sec_protocol_options_set_verify_block(sec, { _, trust, complete in
        let t = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(t) as? [SecCertificate], let leaf = chain.first else { complete(false); return }
        let fp = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        seen(fp)
        complete(pinned == nil || pinned == fp)
    }, DispatchQueue.global())
}
