import CryptoKit
import Foundation
import Security

public enum TLSIdentityError: Error, Equatable {
    /// `SecPKCS12Import` failed, most often because of a wrong passphrase or corrupt data.
    case importFailed(status: Int32)
    case noIdentityInArchive
    case certificateUnavailable(status: Int32)
    /// The data is not a DER-encoded X.509 certificate.
    case invalidCertificate
    /// The private key is not the one the certificate was issued for.
    case keyDoesNotMatchCertificate
}

/// A private key plus its certificate, as presented to the peer during the TLS handshake.
///
/// M1 loaded a self-signed development identity from PKCS#12 data (tests still do). From M3 the
/// key is generated in-process and paired with its certificate by `make(certificateDER:privateKey:)`;
/// the rest of the stack only sees this type.
public struct TLSIdentity: @unchecked Sendable {
    // `sec_identity_t` is an immutable, reference-counted object that Security documents as safe
    // to share between threads; it just isn't annotated `Sendable`.
    public let secIdentity: sec_identity_t
    /// The leaf certificate, DER encoded.
    public let certificateDER: Data
    /// SHA-256 of `certificateDER`. This is what the peer pins in M3.
    public let certificateFingerprint: CertificateFingerprint

    /// Imports the first identity in a PKCS#12 archive, keeping it in memory only: nothing is
    /// written to the keychain.
    ///
    /// Use an RSA key when creating the archive with the system `openssl` (LibreSSL). A P-256
    /// key exported by LibreSSL makes `SecPKCS12Import` raise an Objective-C exception, which
    /// Swift cannot catch.
    public static func importPKCS12(_ data: Data, passphrase: String) throws(TLSIdentityError) -> TLSIdentity {
        let options: [CFString: Any] = [
            kSecImportExportPassphrase: passphrase,
            kSecImportToMemoryOnly: true,
        ]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            throw .importFailed(status: status)
        }
        guard
            let entries = items as? [[CFString: Any]],
            let value = entries.lazy.compactMap({ $0[kSecImportItemIdentity] }).first
        else {
            throw .noIdentityInArchive
        }
        // The dictionary value is documented to be a SecIdentity; the CF cast cannot fail.
        let identity = value as! SecIdentity

        var certificate: SecCertificate?
        let copyStatus = SecIdentityCopyCertificate(identity, &certificate)
        guard copyStatus == errSecSuccess, let certificate, let secIdentity = sec_identity_create(identity) else {
            throw .certificateUnavailable(status: copyStatus)
        }
        let der = SecCertificateCopyData(certificate) as Data
        return TLSIdentity(
            secIdentity: secIdentity, certificateDER: der,
            certificateFingerprint: CertificateFingerprint(sha256OfDER: der))
    }
}

extension TLSIdentity {
    /// Pairs a certificate with its private key. The key may live in the Secure Enclave.
    ///
    /// Nothing is read from or written to the Keychain: the identity exists only in this process.
    public static func make(certificateDER: Data, privateKey: SecKey) throws(TLSIdentityError) -> TLSIdentity {
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw .invalidCertificate
        }
        // `SecIdentityCreate` does not reliably refuse a mismatched key, so compare the public keys here.
        guard
            let certificateKey = SecCertificateCopyKey(certificate),
            let publicKey = SecKeyCopyPublicKey(privateKey),
            let expected = SecKeyCopyExternalRepresentation(certificateKey, nil) as Data?,
            let actual = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
            expected == actual
        else {
            throw .keyDoesNotMatchCertificate
        }
        guard
            let identity = SecIdentityCreate(nil, certificate, privateKey),
            let secIdentity = sec_identity_create(identity)
        else {
            throw .keyDoesNotMatchCertificate
        }
        let der = SecCertificateCopyData(certificate) as Data
        return TLSIdentity(
            secIdentity: secIdentity, certificateDER: der,
            certificateFingerprint: CertificateFingerprint(sha256OfDER: der))
    }
}

extension CertificateFingerprint {
    /// The fingerprint of a DER-encoded certificate.
    public init(sha256OfDER der: Data) {
        // SHA-256 always yields 32 bytes, so the failable initializer cannot fail here.
        self.init(bytes: Array(SHA256.hash(data: der)))!
    }
}
