import XCTest
import CryptoKit
@testable import KsignNext

/// TLSIdentityService: on-device P-256 identity generation,
/// fingerprint = SHA-256 of the DER, 365-day validity, SAN
/// contents, rotation and persistence across service instances.
/// No bundled or shared key is ever involved.
final class TLSIdentityServiceTests: XCTestCase {

    private var keychain: KeychainService!
    private var defaults: UserDefaults!
    private let suiteName = "com.ksignnext.app.tests.tls"

    override func setUp() {
        super.setUp()
        keychain = KeychainTestService.make()
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        try? keychain.delete(account: TLSIdentityService.keychainAccount)
    }

    override func tearDown() {
        try? keychain.delete(account: TLSIdentityService.keychainAccount)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeService() -> TLSIdentityService {
        TLSIdentityService(keychain: keychain, defaults: defaults,
                           deviceName: { "Test Device" })
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Generation

    func testGenerateReturnsIdentityWithFingerprint() async throws {
        let identity = try await makeService().currentIdentity()
        XCTAssertEqual(identity.fingerprintSHA256.count, 64)
        XCTAssertTrue(identity.fingerprintSHA256.allSatisfy { $0.isHexDigit })
        XCTAssertEqual(identity.commonName, "Test Device")
        XCTAssertTrue(identity.notAfter > Date())
        XCTAssertFalse(identity.certificateDER.isEmpty)
    }

    func testCertificateDERParses() async throws {
        let identity = try await makeService().currentIdentity()
        XCTAssertNotNil(SecCertificateCreateWithData(nil, identity.certificateDER as CFData),
                        "generated certificate DER must parse")
    }

    func testFingerprintIsSHA256OfDER() async throws {
        let identity = try await makeService().currentIdentity()
        XCTAssertEqual(identity.fingerprintSHA256, sha256Hex(identity.certificateDER))
    }

    func testValidityIs365Days() async throws {
        let identity = try await makeService().currentIdentity()
        let span = identity.notAfter.timeIntervalSince(identity.notBefore)
        XCTAssertEqual(span, 365 * 24 * 3600, accuracy: 120,
                       "validity must be 365 days, got \(span / 86_400) days")
    }

    func testSANContainsLoopbackAndLocalhost() async throws {
        let identity = try await makeService().currentIdentity()
        let der = identity.certificateDER
        // SAN IP tag 0x87, length 4, 127.0.0.1.
        let loopback: [UInt8] = [0x87, 0x04, 127, 0, 0, 1]
        XCTAssertNotNil(der.range(of: Data(loopback)), "SAN must contain 127.0.0.1")
        XCTAssertNotNil(der.range(of: Data("localhost".utf8)), "SAN must contain localhost")
    }

    // MARK: - Rotation and persistence

    func testRotateChangesFingerprint() async throws {
        let service = makeService()
        let first = try await service.currentIdentity()
        let rotated = try await service.rotateIdentity()
        XCTAssertNotEqual(rotated.fingerprintSHA256, first.fingerprintSHA256)
        XCTAssertNotEqual(rotated.certificateDER, first.certificateDER)
        XCTAssertEqual(rotated.fingerprintSHA256, sha256Hex(rotated.certificateDER))
    }

    func testIdentityPersistsAcrossInstances() async throws {
        let first = try await makeService().currentIdentity()
        let second = try await makeService().currentIdentity()
        XCTAssertEqual(second.fingerprintSHA256, first.fingerprintSHA256)
        XCTAssertEqual(second.certificateDER, first.certificateDER)
    }

    func testMissingKeychainItemRegenerates() async throws {
        let service = makeService()
        let first = try await service.currentIdentity()
        try keychain.delete(account: TLSIdentityService.keychainAccount)
        let regenerated = try await service.currentIdentity()
        XCTAssertNotEqual(regenerated.fingerprintSHA256, first.fingerprintSHA256,
                          "without the stored private key the identity must regenerate")
    }

    func testPrivateKeySEC1DERIsStableAndStructured() async throws {
        let service = makeService()
        _ = try await service.currentIdentity()
        let first = try await service.privateKeySEC1DER()
        let second = try await service.privateKeySEC1DER()
        XCTAssertEqual(first, second, "the stored key must be stable across reads")
        // SEC1 ECPrivateKey for P-256 is fixed-size (121 bytes):
        // SEQUENCE { INTEGER 1, OCTET STRING 32B, [0] P-256,
        // [1] BIT STRING 65B }.
        XCTAssertEqual(first.count, 121, "SEC1 DER for P-256 is 121 bytes")
        XCTAssertEqual(Array(first.prefix(5)), [0x30, 0x77, 0x02, 0x01, 0x01],
                       "SEC1 DER starts SEQUENCE, INTEGER 1")
    }
}
