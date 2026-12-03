import Foundation
import Security
import SwiftASN1
import X509

public enum CertificateFactoryError: Error, Equatable {
    /// The key cannot sign a certificate: not P-256, or not a private key.
    case unsupportedKey(String)
    case buildFailed(String)
}

/// Makes the one self-signed certificate each install presents in TLS (docs/M3-DESIGN.md §2.2).
///
/// Nothing ever validates the certificate's fields: both sides pin the SHA-256 of these exact
/// bytes. The fields are still filled in the way a TLS stack expects a leaf to look.
public enum CertificateFactory {
    /// How long the certificate claims to be valid. Nothing checks it.
    public static let lifetime: TimeInterval = 30 * 365.25 * 86_400

    /// - Parameters:
    ///   - commonName: `"rd-agent"` or `"rd-client"`. Never a device or user name: the certificate
    ///     is sent in the clear to whoever connects.
    ///   - key: A P-256 private key. It may live in the Secure Enclave; only its signing
    ///     operation is used.
    /// - Returns: The certificate, DER encoded.
    public static func selfSigned(
        commonName: String, key: SecKey, now: Date = Date()
    ) throws(CertificateFactoryError) -> Data {
        let privateKey: Certificate.PrivateKey
        do {
            privateKey = try Certificate.PrivateKey(key)
        } catch {
            throw .unsupportedKey(String(describing: error))
        }
        do {
            let name = try DistinguishedName { CommonName(commonName) }
            let certificate = try Certificate(
                version: .v3,
                serialNumber: Certificate.SerialNumber(),
                publicKey: privateKey.publicKey,
                notValidBefore: now.addingTimeInterval(-86_400),
                notValidAfter: now.addingTimeInterval(lifetime),
                issuer: name,
                subject: name,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true))
                    try ExtendedKeyUsage([.serverAuth, .clientAuth])
                },
                issuerPrivateKey: privateKey)
            var serializer = DER.Serializer()
            try serializer.serialize(certificate)
            return Data(serializer.serializedBytes)
        } catch {
            throw .buildFailed(String(describing: error))
        }
    }
}

/// P-256 keys as `SecKey`s.
enum P256Key {
    /// A new software key that exists only in this process.
    static func makeInMemory() throws(IdentityStoreError) -> SecKey {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw .keyGenerationFailed(describe(error))
        }
        return key
    }

    static func describe(_ error: Unmanaged<CFError>?) -> String {
        guard let error = error?.takeRetainedValue() else { return "unknown error" }
        return "\(CFErrorGetDomain(error) as String) \(CFErrorGetCode(error))"
    }

    /// The status code inside a `SecKey` error, or `errSecInternalError` if there is none.
    static func status(_ error: Unmanaged<CFError>?) -> Int32 {
        guard let error = error?.takeRetainedValue() else { return errSecInternalError }
        return Int32(truncatingIfNeeded: CFErrorGetCode(error))
    }
}
