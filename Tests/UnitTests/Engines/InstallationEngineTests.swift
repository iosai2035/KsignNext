import XCTest
import CryptoKit
@testable import KsignNext

/// InstallationEngine.prepareInstall: loopback and LAN sessions,
/// the manifest's contents, the served IPA bytes, validateIPA
/// controls, and the no-listener-left-running failure guarantee.
final class InstallationEngineTests: XCTestCase {

    private let fileManager = FileManager.default
    private var tempDir: URL!
    private var files: FileSystemManager!
    private var server: NIOInstallationServer!
    private var engine: InstallationEngine!
    private var tlsDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
        files = FileSystemManager(workspaceRoot: tempDir)
        try? files.ensureWorkspaceExists()
        server = NIOInstallationServer()
        tlsDefaults = UserDefaults(suiteName: "com.ksignnext.app.tests.engine")!
        tlsDefaults.removePersistentDomain(forName: "com.ksignnext.app.tests.engine")
        let tlsIdentity = TLSIdentityService(keychain: KeychainTestService.make(),
                                             defaults: tlsDefaults,
                                             deviceName: { "Test Device" })
        engine = InstallationEngine(server: server, tlsIdentity: tlsIdentity, fileSystem: files)
    }

    override func tearDown() {
        Task { [server] in
            await server?.stop()
            await server?.shutdownGroup()
        }
        tlsDefaults.removePersistentDomain(forName: "com.ksignnext.app.tests.engine")
        if let tempDir { try? fileManager.removeItem(at: tempDir) }
        super.tearDown()
    }

    // MARK: - Helpers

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

    private func fetch(url: URL, session: URLSession = .shared) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw AppError.network(.underlying("No HTTP response from \(url)."))
        }
        return (data, http)
    }

    private func manifestDictionary(from data: Data) throws -> [String: Any] {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let items = plist["items"] as? [[String: Any]],
              let first = items.first else {
            throw AppError.ipa(.invalidPlist("Manifest has no items."))
        }
        return first
    }

    // MARK: - Sessions

    func testPrepareInstallThisDevice() async throws {
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let sourceBytes = try Data(contentsOf: source)
        let session = try await engine.prepareInstall(ipaURL: source, bundleIdentifier: "com.example.minimal",
                                                      bundleVersion: "1.0", title: "Minimal",
                                                      destination: .thisDevice,
                                                      displayImageURL: nil, fullSizeImageURL: nil,
                                                      timeout: 60)
        XCTAssertEqual(session.manifestURL.scheme, "http")
        XCTAssertEqual(session.installURL.scheme, "itms-services")
        XCTAssertNotNil(session.loopbackBaseURL)
        XCTAssertNil(session.lanBaseURL)
        XCTAssertNil(session.tlsFingerprint)
        XCTAssertTrue(session.expiresAt > Date())
        // The manifest parses and names the app; its package URL is
        // the loopback server and serves the exact IPA bytes.
        let (manifestData, manifestResponse) = try await fetch(url: session.manifestURL)
        XCTAssertEqual(manifestResponse.statusCode, 200)
        let item = try manifestDictionary(from: manifestData)
        let metadata = item["metadata"] as? [String: Any]
        XCTAssertEqual(metadata?["bundle-identifier"] as? String, "com.example.minimal")
        XCTAssertEqual(metadata?["bundle-version"] as? String, "1.0")
        XCTAssertEqual(metadata?["title"] as? String, "Minimal")
        let assets = item["assets"] as? [[String: Any]]
        let package = assets?.first { $0["kind"] as? String == "software-package" }
        let packageURLString = package?["url"] as? String
        XCTAssertNotNil(packageURLString)
        XCTAssertTrue(packageURLString!.hasPrefix("http://127.0.0.1:"), "package URL: \(packageURLString!)")
        let (ipaData, ipaResponse) = try await fetch(url: URL(string: packageURLString!)!)
        XCTAssertEqual(ipaResponse.statusCode, 200)
        XCTAssertEqual(ipaData, sourceBytes)
    }

    func testPrepareInstallAnotherDevice() async throws {
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let session = try await engine.prepareInstall(ipaURL: source, bundleIdentifier: "com.example.minimal",
                                                      bundleVersion: "1.0", title: "Minimal",
                                                      destination: .anotherDevice,
                                                      displayImageURL: nil, fullSizeImageURL: nil,
                                                      timeout: 60)
        XCTAssertEqual(session.manifestURL.scheme, "https")
        XCTAssertEqual(session.installURL.scheme, "itms-services")
        XCTAssertNotNil(session.lanBaseURL)
        XCTAssertNil(session.loopbackBaseURL)
        guard let fingerprint = session.tlsFingerprint else {
            return XCTFail("LAN session must carry the TLS fingerprint")
        }
        XCTAssertEqual(fingerprint.count, 64)
        // The manifest is reachable over TLS only with the pinned
        // fingerprint; its package URL is the LAN (https) server.
        let delegate = FingerprintPinningDelegate(expectedFingerprint: fingerprint)
        let pinned = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let (manifestData, manifestResponse) = try await fetch(url: session.manifestURL, session: pinned)
        XCTAssertEqual(manifestResponse.statusCode, 200)
        let item = try manifestDictionary(from: manifestData)
        let assets = item["assets"] as? [[String: Any]]
        let package = assets?.first { $0["kind"] as? String == "software-package" }
        let packageURLString = package?["url"] as? String
        XCTAssertNotNil(packageURLString)
        XCTAssertTrue(packageURLString!.hasPrefix("https://"), "package URL: \(packageURLString!)")
    }

    func testPrepareInstallThisDeviceWithImages() async throws {
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let display = URL(string: "http://127.0.0.1:4001/icon-57.png")!
        let fullSize = URL(string: "http://127.0.0.1:4001/icon-512.png")!
        let session = try await engine.prepareInstall(ipaURL: source, bundleIdentifier: "com.example.minimal",
                                                      bundleVersion: "1.0", title: "Minimal",
                                                      destination: .thisDevice,
                                                      displayImageURL: display, fullSizeImageURL: fullSize,
                                                      timeout: 60)
        let (manifestData, _) = try await fetch(url: session.manifestURL)
        let item = try manifestDictionary(from: manifestData)
        let assets = item["assets"] as? [[String: Any]]
        let kinds = assets?.compactMap { $0["kind"] as? String } ?? []
        XCTAssertTrue(kinds.contains("display-image"), "manifest must carry the display image: \(kinds)")
        XCTAssertTrue(kinds.contains("full-size-image"), "manifest must carry the full-size image: \(kinds)")
        XCTAssertTrue(kinds.contains("software-package"))
    }

    func testStopServingStopsServer() async throws {
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        _ = try await engine.prepareInstall(ipaURL: source, bundleIdentifier: "com.example.minimal",
                                            bundleVersion: "1.0", title: "Minimal",
                                            destination: .thisDevice,
                                            displayImageURL: nil, fullSizeImageURL: nil,
                                            timeout: 60)
        XCTAssertTrue(engine.isServing)
        await engine.stopServing()
        XCTAssertFalse(engine.isServing)
        XCTAssertFalse(server.isRunning)
        XCTAssertNil(server.loopbackBaseURL)
    }

    // MARK: - validateIPA

    func testValidateIPAErrors() throws {
        let missing = tempDir.appendingPathComponent("missing.ipa")
        XCTAssertThrowsError(try InstallationEngine.validateIPA(at: missing)) { error in
            guard case AppError.ipa(.fileNotFound) = error else {
                return XCTFail("expected .ipa(.fileNotFound), got \(error)")
            }
        }
        let wrongExt = tempDir.appendingPathComponent("test.zip")
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: wrongExt)
        XCTAssertThrowsError(try InstallationEngine.validateIPA(at: wrongExt)) { error in
            guard case AppError.ipa(.notAnIPA) = error else {
                return XCTFail("expected .ipa(.notAnIPA), got \(error)")
            }
        }
        let empty = tempDir.appendingPathComponent("empty.ipa")
        try Data().write(to: empty)
        XCTAssertThrowsError(try InstallationEngine.validateIPA(at: empty)) { error in
            guard case AppError.ipa(.invalidZIP) = error else {
                return XCTFail("expected .ipa(.invalidZIP) for empty, got \(error)")
            }
        }
        let garbage = tempDir.appendingPathComponent("garbage.ipa")
        try Data("not a zip".utf8).write(to: garbage)
        XCTAssertThrowsError(try InstallationEngine.validateIPA(at: garbage)) { error in
            guard case AppError.ipa(.invalidZIP) = error else {
                return XCTFail("expected .ipa(.invalidZIP) for bad magic, got \(error)")
            }
        }
        let valid = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let size = try InstallationEngine.validateIPA(at: valid)
        XCTAssertGreaterThan(size, 0)
    }

    // MARK: - Failure leaves no listener

    func testFailedPrepareLeavesNoListenerRunning() async throws {
        let missing = tempDir.appendingPathComponent("missing.ipa")
        do {
            _ = try await engine.prepareInstall(ipaURL: missing, bundleIdentifier: "com.example.test",
                                                bundleVersion: "1.0", title: "Test",
                                                destination: .thisDevice,
                                                displayImageURL: nil, fullSizeImageURL: nil,
                                                timeout: 60)
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .ipa(.fileNotFound) = error else {
                return XCTFail("expected .ipa(.fileNotFound), got \(error)")
            }
        }
        XCTAssertFalse(server.isRunning, "a failed prepare must not leave a listener running")
        XCTAssertFalse(engine.isServing)
    }
}
