import XCTest
import CryptoKit
@testable import KsignNext

/// InstallationServer (real NIO server): loopback HTTP serving,
/// 404/405 rules, LAN TLS with a pinned fingerprint, stop closing
/// both listeners, double-start rejection, and the R-L3 regression
/// (rapid connect/disconnect must not wedge the server).
final class InstallationServerTests: XCTestCase {

    private let fileManager = FileManager.default
    private var tempDir: URL!
    private var server: NIOInstallationServer!

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
        server = NIOInstallationServer()
    }

    override func tearDown() {
        Task { [server] in
            await server?.stop()
            await server?.shutdownGroup()
        }
        if let tempDir { try? fileManager.removeItem(at: tempDir) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func writeFile(named name: String, contents: Data) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try contents.write(to: url)
        return url
    }

    private func fetch(url: URL, method: String = "GET", session: URLSession = .shared) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppError.network(.underlying("No HTTP response from \(url)."))
        }
        return (data, http)
    }

    /// A URLSession delegate that trusts ONLY the server certificate
    /// whose SHA-256 fingerprint matches `expectedFingerprint`.
    /// This is the test's trust decision — it never accepts any
    /// certificate and never falls back to the system trust store.
    private final class FingerprintPinningDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
        let expectedFingerprint: String

        init(expectedFingerprint: String) { self.expectedFingerprint = expectedFingerprint }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard let trust = challenge.protectionSpace.serverTrust,
                  let certificate = SecTrustGetCertificateAtIndex(trust, 0),
                  let der = SecCertificateCopyData(certificate) as Data? else {
                return completionHandler(.cancelAuthenticationChallenge, nil)
            }
            let fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            guard fingerprint == expectedFingerprint else {
                return completionHandler(.cancelAuthenticationChallenge, nil)
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }

    private func makeTLSIdentity() async throws -> TLSIdentityService {
        let keychain = KeychainTestService.make()
        let defaults = UserDefaults(suiteName: "com.ksignnext.app.tests.server")!
        defaults.removePersistentDomain(forName: "com.ksignnext.app.tests.server")
        return TLSIdentityService(keychain: keychain, defaults: defaults,
                                  deviceName: { "Test Device" })
    }

    // MARK: - Loopback HTTP

    func testLoopbackServesRegisteredFiles() async throws {
        let ipa = try writeFile(named: "app.ipa", contents: Data("fake-ipa-bytes".utf8))
        let manifest = try writeFile(named: "manifest.plist", contents: Data("fake-manifest".utf8))
        let base = try await server.startLoopback(
            serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream"),
                      InstallationServerFile(route: "/manifest.plist", fileURL: manifest, contentType: "application/x-plist")],
            timeout: 60)
        XCTAssertTrue(server.isRunning)
        let (ipaData, ipaResponse) = try await fetch(url: base.appendingPathComponent("app.ipa"))
        XCTAssertEqual(ipaResponse.statusCode, 200)
        XCTAssertEqual(ipaData, Data("fake-ipa-bytes".utf8))
        let (manifestData, manifestResponse) = try await fetch(url: base.appendingPathComponent("manifest.plist"))
        XCTAssertEqual(manifestResponse.statusCode, 200)
        XCTAssertEqual(manifestData, Data("fake-manifest".utf8))
    }

    func testUnknownRoute404() async throws {
        let ipa = try writeFile(named: "app.ipa", contents: Data("fake-ipa-bytes".utf8))
        let base = try await server.startLoopback(
            serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream")],
            timeout: 60)
        let (_, response) = try await fetch(url: base.appendingPathComponent("nope.plist"))
        XCTAssertEqual(response.statusCode, 404)
    }

    func testNonGET405() async throws {
        let ipa = try writeFile(named: "app.ipa", contents: Data("fake-ipa-bytes".utf8))
        let base = try await server.startLoopback(
            serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream")],
            timeout: 60)
        let (_, response) = try await fetch(url: base.appendingPathComponent("app.ipa"), method: "POST")
        XCTAssertEqual(response.statusCode, 405)
    }

    func testStartingSameListenerTwiceThrows() async throws {
        let ipa = try writeFile(named: "app.ipa", contents: Data("fake-ipa-bytes".utf8))
        _ = try await server.startLoopback(
            serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream")],
            timeout: 60)
        do {
            _ = try await server.startLoopback(
                serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream")],
                timeout: 60)
            XCTFail("expected throw on double start")
        } catch let error as AppError {
            guard case .network(.underlying(let detail)) = error else {
                return XCTFail("expected .network(.underlying), got \(error)")
            }
            XCTAssertTrue(detail.contains("already running"), "detail: \(detail)")
        }
    }

    // MARK: - LAN TLS

    /// Step 1 of the LAN-TLS path, isolated: starting the LAN
    /// listener must return an https base URL. (Fix #17: the
    /// combined fetch test kept failing with no assertion detail in
    /// the CI log, so the start step is its own test — a failure
    /// here names `startLAN`, a pass here names the TLS fetch.)
    func testStartLANBindsAndReturnsHTTPSBase() async throws {
        let identityService = try await makeTLSIdentity()
        let identity = try await identityService.currentIdentity()
        let privateKeyDER = try await identityService.privateKeySEC1DER()
        let manifest = try writeFile(named: "manifest.plist", contents: Data("tls-manifest".utf8))
        // The CI log prints no assertion detail, so surface the thrown
        // error in the failure message itself (type + description +
        // the attempted LAN address) for the next diagnosis round.
        let lanIP = TLSIdentityService.lanIPv4Address() ?? "nil"
        let base: URL
        do {
            base = try await server.startLAN(
                serving: [InstallationServerFile(route: "/manifest.plist", fileURL: manifest,
                                                 contentType: "application/x-plist")],
                tlsCertificateDER: identity.certificateDER,
                tlsPrivateKeySEC1DER: privateKeyDER,
                timeout: 60)
        } catch {
            XCTFail("startLAN threw \(type(of: error)): \(error) (lanIPv4Address: \(lanIP))")
            throw error
        }
        XCTAssertEqual(base.scheme, "https")
        XCTAssertNotNil(base.port)
    }

    // MARK: - LAN diagnostics (fix #19)

    /// Step 1 of the LAN path in isolation: the NIOSSL setup only
    /// (certificate + key parse, server configuration, context
    /// creation), no bind. The CI log carries no assertion detail, so
    /// the pass/fail PATTERN names the failing step: this test failing
    /// exonerates the bind; passing names the bind (or a later step).
    func testLANStep_TLSSetupSucceeds() async throws {
        let identityService = try await makeTLSIdentity()
        let identity = try await identityService.currentIdentity()
        let privateKeyDER = try await identityService.privateKeySEC1DER()
        try server.validateTLSSetup(certificateDER: identity.certificateDER, privateKeyDER: privateKeyDER)
    }

    // MARK: - LAN diagnostics (fix #20)

    /// Step 0 of the LAN path: the identity material only (no
    /// NIOSSL). Failing here proves the failure was never in
    /// `buildTLSContext` — it is in the identity/keychain setup
    /// that the TLS-setup step test also runs.
    func testLANStep_IdentityMaterial() async throws {
        let identityService = try await makeTLSIdentity()
        let identity = try await identityService.currentIdentity()
        let privateKeyDER = try await identityService.privateKeySEC1DER()
        XCTAssertFalse(identity.certificateDER.isEmpty)
        XCTAssertEqual(privateKeyDER.count, 121, "SEC1 DER for P-256 is 121 bytes")
    }

    /// Step 1a: the certificate parse only.
    func testLANStep_CertificateParses() async throws {
        let identityService = try await makeTLSIdentity()
        let identity = try await identityService.currentIdentity()
        try server.validateCertificateDER(identity.certificateDER)
    }

    /// Step 1b: the private-key parse only (SEC1 DER since fix #20).
    func testLANStep_PrivateKeyParses() async throws {
        let identityService = try await makeTLSIdentity()
        _ = try await identityService.currentIdentity()
        let privateKeyDER = try await identityService.privateKeySEC1DER()
        try server.validatePrivateKeyDER(privateKeyDER)
    }

    /// Step 2 of the LAN path in isolation: the LAN-IP bind only, no
    /// TLS and no 0.0.0.0 fallback. Failing here proves the bind to
    /// the specific LAN address fails in this environment; passing
    /// here with the full startLAN test failing names the TLS
    /// pipeline (or a later step).
    func testLANStep_LANBindSucceeds() async throws {
        let base = try await server.bindLANListenerForDiagnostics(timeout: 60)
        XCTAssertNotNil(base.port)
        XCTAssertTrue(server.isRunning)
    }

    func testLANServesOverTLSWithPinnedFingerprint() async throws {
        let identityService = try await makeTLSIdentity()
        let identity = try await identityService.currentIdentity()
        let privateKeyDER = try await identityService.privateKeySEC1DER()
        let manifest = try writeFile(named: "manifest.plist", contents: Data("tls-manifest".utf8))
        let base = try await server.startLAN(
            serving: [InstallationServerFile(route: "/manifest.plist", fileURL: manifest,
                                             contentType: "application/x-plist")],
            tlsCertificateDER: identity.certificateDER,
            tlsPrivateKeySEC1DER: privateKeyDER,
            timeout: 60)
        XCTAssertEqual(base.scheme, "https")
        // Fetch through the advertised LAN URL: the listener binds
        // the LAN IPv4 address (not 0.0.0.0), so loopback does not
        // reach it — clients use the LAN URL, as in production.
        // The certificate SAN carries the LAN IP, so the pinned
        // fingerprint check passes for this host.
        let delegate = FingerprintPinningDelegate(expectedFingerprint: identity.fingerprintSHA256)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let (data, response) = try await fetch(url: base.appendingPathComponent("manifest.plist"), session: session)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(data, Data("tls-manifest".utf8))
    }

    // MARK: - Stop / R-L3

    func testStopClosesBothListeners() async throws {
        let identityService = try await makeTLSIdentity()
        let identity = try await identityService.currentIdentity()
        let privateKeyDER = try await identityService.privateKeySEC1DER()
        let ipa = try writeFile(named: "app.ipa", contents: Data("fake-ipa-bytes".utf8))
        let loopbackBase = try await server.startLoopback(
            serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream")],
            timeout: 60)
        _ = try await server.startLAN(
            serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream")],
            tlsCertificateDER: identity.certificateDER,
            tlsPrivateKeySEC1DER: privateKeyDER,
            timeout: 60)
        XCTAssertTrue(server.isRunning)
        await server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertNil(server.loopbackBaseURL)
        XCTAssertNil(server.lanBaseURL)
        do {
            _ = try await fetch(url: loopbackBase.appendingPathComponent("app.ipa"))
            XCTFail("expected connection failure after stop")
        } catch {
            // Any transport error proves the listener is closed.
        }
    }

    func testRapidConnectDisconnectThenNormalFetch() async throws {
        let ipa = try writeFile(named: "app.ipa", contents: Data("fake-ipa-bytes".utf8))
        let base = try await server.startLoopback(
            serving: [InstallationServerFile(route: "/app.ipa", fileURL: ipa, contentType: "application/octet-stream")],
            timeout: 60)
        // R-L3 regression: pending request heads were once never
        // removed on channel close, wedging the server after aborted
        // connections. Twenty aborted connections must not affect
        // the next normal fetch.
        for _ in 0..<20 {
            let task = URLSession.shared.dataTask(with: base.appendingPathComponent("app.ipa"))
            task.resume()
            task.cancel()
        }
        // Let the cancellations land.
        try await Task.sleep(nanoseconds: 200_000_000)
        let (data, response) = try await fetch(url: base.appendingPathComponent("app.ipa"))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(data, Data("fake-ipa-bytes".utf8))
    }
}
