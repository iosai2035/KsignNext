import XCTest
@testable import KsignNext

/// VerificationEngine: the unsigned fixture fails with named
/// checks, a really-signed .app passes, and the profile / bundle /
/// unreadable-input controls behave exactly as documented.
final class VerificationEngineTests: XCTestCase {

    private let fileManager = FileManager.default
    private var tempDir: URL!
    private var files: FileSystemManager!
    private var keychain: KeychainService!

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
        files = FileSystemManager(workspaceRoot: tempDir)
        try? files.ensureWorkspaceExists()
        keychain = KeychainTestService.make()
    }

    override func tearDown() {
        if let tempDir { try? fileManager.removeItem(at: tempDir) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func engine() -> VerificationEngine { VerificationEngine(fileSystem: files) }

    private func infoPlist(bundleIdentifier: String, executable: String) throws -> Data {
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleExecutable": executable,
            "CFBundleName": executable,
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// Signs a .app built in-test from the test-host executable
    /// with the REAL zsign backend and returns the signed IPA.
    private func signedHostIPA() async throws -> URL {
        guard let hostPath = Bundle.main.executablePath else {
            throw AppError.ipa(.fileNotFound(path: "test host executable"))
        }
        let source = tempDir.appendingPathComponent("host-src", isDirectory: true)
        let appDir = source.appendingPathComponent("Payload/TestHost.app", isDirectory: true)
        try fileManager.createDirectory(at: appDir, withIntermediateDirectories: true)
        try Data(contentsOf: URL(fileURLWithPath: hostPath))
            .write(to: appDir.appendingPathComponent("TestHost"))
        try infoPlist(bundleIdentifier: "com.example.testhost", executable: "TestHost")
            .write(to: appDir.appendingPathComponent("Info.plist"))
        let ipaURL = tempDir.appendingPathComponent("testhost.ipa")
        try ArchiveEngine().createArchive(fromDirectory: source, to: ipaURL)
        let signingEngine = SigningEngine(
            adapter: ZsignAdapter(backend: ZsignBridgeBackend()),
            verificationEngine: VerificationEngine(fileSystem: files),
            certificateEngine: CertificateEngine(keychain: keychain, fileManager: files),
            provisioningEngine: ProvisioningEngine(keychain: keychain, fileManager: files),
            fileSystem: files)
        let output = tempDir.appendingPathComponent("testhost-signed.ipa")
        _ = try await signingEngine.sign(
            SigningRequest(sourceURL: ipaURL, outputURL: output,
                           configuration: SigningConfiguration(bundleIdentifier: "com.example.testhost",
                                                               doAdhocSigning: true))) { _ in }
        return output
    }

    // MARK: - Unsigned fixture

    func testUnsignedFixtureFailsWithNamedChecks() async throws {
        let fixture = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let report = try await engine().verify(signedIPAURL: fixture,
                                               expectedBundleIdentifier: "com.example.minimal",
                                               expectProfile: false)
        XCTAssertFalse(report.passed)
        XCTAssertEqual(report.failures.count, 2)
        XCTAssertTrue(report.failures.contains { $0.contains("no code signature (LC_CODE_SIGNATURE)") },
                      "failures: \(report.failures)")
        XCTAssertTrue(report.failures.contains { $0.contains("_CodeSignature/CodeResources is missing") },
                      "failures: \(report.failures)")
    }

    // MARK: - Really signed IPA

    func testSignedHostAppPasses() async throws {
        let signed = try await signedHostIPA()
        let report = try await engine().verify(signedIPAURL: signed,
                                               expectedBundleIdentifier: "com.example.testhost",
                                               expectProfile: false)
        XCTAssertTrue(report.passed, "failures: \(report.failures)")
        XCTAssertTrue(report.failures.isEmpty)
    }

    func testWrongBundleIdentifierFails() async throws {
        let signed = try await signedHostIPA()
        let report = try await engine().verify(signedIPAURL: signed,
                                               expectedBundleIdentifier: "com.example.wrong",
                                               expectProfile: false)
        XCTAssertFalse(report.passed)
        XCTAssertTrue(report.failures.contains { $0.contains("does not match the expected") },
                      "failures: \(report.failures)")
    }

    func testMissingCodeResourcesFails() async throws {
        let signed = try await signedHostIPA()
        // Extract, delete _CodeSignature/CodeResources, re-archive.
        let extracted = tempDir.appendingPathComponent("extracted", isDirectory: true)
        try fileManager.createDirectory(at: extracted, withIntermediateDirectories: true)
        _ = try ArchiveEngine().extractAll(from: signed, to: extracted)
        let codeResources = extracted
            .appendingPathComponent("Payload/TestHost.app/_CodeSignature/CodeResources")
        try fileManager.removeItem(at: codeResources)
        let stripped = tempDir.appendingPathComponent("stripped.ipa")
        try ArchiveEngine().createArchive(fromDirectory: extracted, to: stripped)
        let report = try await engine().verify(signedIPAURL: stripped,
                                               expectedBundleIdentifier: "com.example.testhost",
                                               expectProfile: false)
        XCTAssertFalse(report.passed)
        XCTAssertTrue(report.failures.contains { $0.contains("_CodeSignature/CodeResources is missing") },
                      "failures: \(report.failures)")
    }

    func testProfileExpectedButMissingFails() async throws {
        let signed = try await signedHostIPA()
        let report = try await engine().verify(signedIPAURL: signed,
                                               expectedBundleIdentifier: "com.example.testhost",
                                               expectProfile: true)
        XCTAssertFalse(report.passed)
        XCTAssertTrue(report.failures.contains { $0.contains("embedded.mobileprovision is missing") },
                      "failures: \(report.failures)")
    }

    // MARK: - Unreadable input

    func testUnreadableIPAThrows() async {
        let missing = tempDir.appendingPathComponent("does-not-exist.ipa")
        do {
            _ = try await engine().verify(signedIPAURL: missing,
                                          expectedBundleIdentifier: "com.example.test",
                                          expectProfile: false)
            XCTFail("expected throw for a missing file")
        } catch let error as AppError {
            guard case .ipa(.fileNotFound) = error else {
                return XCTFail("expected .ipa(.fileNotFound), got \(error)")
            }
        } catch {
            XCTFail("expected AppError, got \(error)")
        }
    }
}
