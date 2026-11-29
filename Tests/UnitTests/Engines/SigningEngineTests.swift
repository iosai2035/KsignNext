import XCTest
@testable import KsignNext

/// SigningEngine pipeline: fake-backend stages and errors, the
/// real-backend ad-hoc end-to-end on a .app built in-test from the
/// test-host executable, and the fail-closed guarantees (cancel,
/// failure leaves no output).
final class SigningEngineTests: XCTestCase {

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

    // MARK: - Fake backend

    private final class FakeZsignBackend: ZsignBackend, @unchecked Sendable {
        var signCalls: [String] = []
        var signResult: Int32 = 0
        var failPathsContaining: [String] = []

        func sign(appPath: String, provisionPath: String?, p12Path: String?, p12Password: String?,
                  entitlementsPath: String?, bundleIdentifier: String?, bundleName: String?,
                  bundleVersion: String?, adhoc: Bool) async throws {
            signCalls.append(appPath)
            let code: Int32
            if failPathsContaining.contains(where: { appPath.contains($0) }) { code = 7 }
            else { code = signResult }
            guard code == 0 else {
                throw AppError.signing(.signingFailed(
                    reason: "Stage signing: file “\(URL(fileURLWithPath: appPath).lastPathComponent)”: backend returned code \(code)."))
            }
        }

        func removeDylibs(appExecutable: String, dylibNames: [String]) async throws {}
        func injectDylib(appExecutable: String, dylibPath: String) async throws {}
        func changeDylibPath(appExecutable: String, oldPath: String, newPath: String) async throws {}
    }

    // MARK: - Helpers

    private func makeEngine(backend: ZsignBackend,
                            verification: VerificationEngineProtocol? = nil,
                            certificateResolver: SigningEngine.CertificateResolver? = nil,
                            provisioningResolver: SigningEngine.ProvisioningResolver? = nil,
                            passwordResolver: SigningEngine.PasswordResolver? = nil) -> SigningEngine {
        SigningEngine(adapter: ZsignAdapter(backend: backend),
                      verificationEngine: verification ?? FakeVerificationEngine(),
                      certificateEngine: CertificateEngine(keychain: keychain, fileManager: files),
                      provisioningEngine: ProvisioningEngine(keychain: keychain, fileManager: files),
                      fileSystem: files,
                      certificateResolver: certificateResolver,
                      provisioningResolver: provisioningResolver,
                      passwordResolver: passwordResolver)
    }

    private func adhocRequest(sourceURL: URL, outputURL: URL,
                              bundleIdentifier: String) -> SigningRequest {
        SigningRequest(sourceURL: sourceURL, outputURL: outputURL,
                       configuration: SigningConfiguration(bundleIdentifier: bundleIdentifier,
                                                           doAdhocSigning: true))
    }

    /// Builds a test IPA from (archive path -> contents) pairs.
    private func makeIPA(files entries: [(String, Data)], name: String = "test.ipa") throws -> URL {
        let source = tempDir.appendingPathComponent("src-\(name)", isDirectory: true)
        try fileManager.createDirectory(at: source, withIntermediateDirectories: true)
        var archiveEntries: [(archivePath: String, fileURL: URL)] = []
        for (archivePath, contents) in entries {
            let fileURL = source.appendingPathComponent(archivePath)
            try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            try contents.write(to: fileURL)
            archiveEntries.append((archivePath, fileURL))
        }
        let ipaURL = tempDir.appendingPathComponent(name)
        try ArchiveEngine().createArchive(files: archiveEntries, to: ipaURL)
        return ipaURL
    }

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

    /// A .app built in-test from the test-host executable, zipped
    /// into an IPA. This is the real-signing input: a real Mach-O
    /// with a real load-command table.
    private func makeHostAppIPA() throws -> URL {
        guard let hostPath = Bundle.main.executablePath else {
            throw AppError.ipa(.fileNotFound(path: "test host executable"))
        }
        let hostData = try Data(contentsOf: URL(fileURLWithPath: hostPath))
        return try makeIPA(files: [
            ("Payload/TestHost.app/Info.plist", try infoPlist(bundleIdentifier: "com.example.testhost", executable: "TestHost")),
            ("Payload/TestHost.app/TestHost", hostData),
        ], name: "testhost.ipa")
    }

    // MARK: - Fake-backend pipeline

    func testAdhocPipelineStagesInOrder() async throws {
        let backend = FakeZsignBackend()
        let engine = makeEngine(backend: backend)
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let output = tempDir.appendingPathComponent("signed.ipa")
        var stages: [SigningStage] = []
        let result = try await engine.sign(adhocRequest(sourceURL: source, outputURL: output,
                                                         bundleIdentifier: "com.example.minimal")) { progress in
            stages.append(progress.stage)
        }
        XCTAssertEqual(result.bundleIdentifier, "com.example.minimal")
        XCTAssertEqual(result.outputURL, output)
        XCTAssertTrue(fileManager.fileExists(atPath: output.path))
        XCTAssertGreaterThan(result.sizeBytes, 0)
        XCTAssertEqual(result.sha256.count, 64)
        XCTAssertEqual(backend.signCalls.count, 1, "only the main app is signed (no nested bundles)")
        XCTAssertTrue(backend.signCalls[0].hasSuffix("Minimal.app"))
        // Stages progress in pipeline order, ending in .completed.
        // .signing appears twice: once for the nested pass (step 6,
        // even with no nested bundles) and once for the main app.
        let expected: [SigningStage] = [.preparing, .validating, .removingSignature,
                                         .signing, .signing, .verifying, .completed]
        XCTAssertEqual(stages, expected, "stages must run in pipeline order: \(stages)")
    }

    func testNestedFrameworkFailureNamesTheFile() async throws {
        let backend = FakeZsignBackend()
        backend.failPathsContaining = ["Foo.framework"]
        let engine = makeEngine(backend: backend)
        let source = try makeIPA(files: [
            ("Payload/Test.app/Info.plist", try infoPlist(bundleIdentifier: "com.example.test", executable: "Test")),
            ("Payload/Test.app/Test", FixtureBuilder.makeMachO()),
            ("Payload/Test.app/Frameworks/Foo.framework/Info.plist", try infoPlist(bundleIdentifier: "com.example.foo", executable: "Foo")),
            ("Payload/Test.app/Frameworks/Foo.framework/Foo", FixtureBuilder.makeMachO()),
        ])
        let output = tempDir.appendingPathComponent("nested-signed.ipa")
        do {
            _ = try await engine.sign(adhocRequest(sourceURL: source, outputURL: output,
                                                    bundleIdentifier: "com.example.test")) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.signingFailed(let detail)) = error else {
                return XCTFail("expected .signing(.signingFailed), got \(error)")
            }
            XCTAssertTrue(detail.contains("Foo.framework"), "error must name the failing file: \(detail)")
            XCTAssertTrue(detail.contains("signing-nested"), "error must name the stage: \(detail)")
        }
        XCTAssertFalse(fileManager.fileExists(atPath: output.path), "failed sign must leave no output")
    }

    func testCancelBeforeSigningThrowsCancelledAndLeavesNoOutput() async throws {
        let backend = FakeZsignBackend()
        let engine = makeEngine(backend: backend)
        let operationID = UUID()
        await engine.cancel(operationID: operationID)
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let output = tempDir.appendingPathComponent("cancelled.ipa")
        let request = SigningRequest(operationID: operationID, sourceURL: source, outputURL: output,
                                     configuration: SigningConfiguration(bundleIdentifier: "com.example.minimal",
                                                                         doAdhocSigning: true))
        do {
            _ = try await engine.sign(request) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.cancelled) = error else {
                return XCTFail("expected .signing(.cancelled), got \(error)")
            }
        }
        XCTAssertFalse(fileManager.fileExists(atPath: output.path))
    }

    func testBackendFailureLeavesNoOutput() async throws {
        let backend = FakeZsignBackend()
        backend.signResult = 9
        let engine = makeEngine(backend: backend)
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let output = tempDir.appendingPathComponent("failed.ipa")
        do {
            _ = try await engine.sign(adhocRequest(sourceURL: source, outputURL: output,
                                                    bundleIdentifier: "com.example.minimal")) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.signingFailed(let detail)) = error else {
                return XCTFail("expected .signing(.signingFailed), got \(error)")
            }
            XCTAssertTrue(detail.contains("Stage signing:"), "error must name the stage: \(detail)")
        }
        XCTAssertFalse(fileManager.fileExists(atPath: output.path))
    }

    // MARK: - Identity validation (real engines, fake backend)

    func testExpiredCertificateRejected() async throws {
        let backend = FakeZsignBackend()
        let cert = FixtureBuilder.makeCertificateModel(expirationDate: Date().addingTimeInterval(-3600))
        let profile = FixtureBuilder.makeProvisioningModel()
        let engine = makeEngine(backend: backend,
                                certificateResolver: { _ in cert },
                                provisioningResolver: { _ in profile },
                                passwordResolver: { _ in "" })
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let output = tempDir.appendingPathComponent("expired.ipa")
        let request = SigningRequest(sourceURL: source, outputURL: output,
                                     configuration: SigningConfiguration(bundleIdentifier: "com.example.test",
                                                                         certificateID: cert.id,
                                                                         provisioningProfileID: profile.id))
        do {
            _ = try await engine.sign(request) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .certificate(.expired) = error else {
                return XCTFail("expected .certificate(.expired), got \(error)")
            }
        }
    }

    func testProfileBundleMismatchRejected() async throws {
        let backend = FakeZsignBackend()
        // The profile lists certificates as base64-encoded DER, and
        // validatePair compares the SHA-256 of the decoded DER with
        // the certificate fingerprint — so the fixture certificate's
        // fingerprint must be the SHA-256 of the DER blob the profile
        // lists. A raw hex fingerprint is not a listed certificate:
        // it base64-decodes to other bytes whose hash never matches,
        // and validatePair would reject it before the bundle-ID
        // check ever runs.
        let certDER = Data([0x30, 0x03, 0x02, 0x01, 0x05])
        let cert = FixtureBuilder.makeCertificateModel(fingerprint: FixtureBuilder.sha256Hex(certDER))
        // The certificate must be listed in the profile or the real
        // validatePair rejects it first; the mismatch is then caught
        // by the bundle-ID coverage check.
        let profile = FixtureBuilder.makeProvisioningModel(certificates: [certDER.base64EncodedString()])
        let engine = makeEngine(backend: backend,
                                certificateResolver: { _ in cert },
                                provisioningResolver: { _ in profile },
                                passwordResolver: { _ in "" })
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let output = tempDir.appendingPathComponent("mismatch.ipa")
        let request = SigningRequest(sourceURL: source, outputURL: output,
                                     configuration: SigningConfiguration(bundleIdentifier: "com.example.other",
                                                                         certificateID: cert.id,
                                                                         provisioningProfileID: profile.id))
        do {
            _ = try await engine.sign(request) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.bundleIdentifierMismatch(let expected, let found)) = error else {
                return XCTFail("expected .signing(.bundleIdentifierMismatch), got \(error)")
            }
            XCTAssertEqual(found, "com.example.other")
            XCTAssertTrue(expected.contains("com.example.test"))
        }
    }

    func testNonAdhocWithoutProfileRejected() async throws {
        let backend = FakeZsignBackend()
        let cert = FixtureBuilder.makeCertificateModel()
        let engine = makeEngine(backend: backend,
                                certificateResolver: { _ in cert },
                                passwordResolver: { _ in "" })
        let source = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        let output = tempDir.appendingPathComponent("noprofile.ipa")
        let request = SigningRequest(sourceURL: source, outputURL: output,
                                     configuration: SigningConfiguration(bundleIdentifier: "com.example.test",
                                                                         certificateID: cert.id))
        do {
            _ = try await engine.sign(request) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.missingProvisioningProfile) = error else {
                return XCTFail("expected .signing(.missingProvisioningProfile), got \(error)")
            }
        }
    }

    // MARK: - Real backend (proves the real zsign path)

    func testRealBackendAdhocEndToEnd() async throws {
        let engine = SigningEngine(adapter: ZsignAdapter(backend: ZsignBridgeBackend()),
                                   verificationEngine: VerificationEngine(fileSystem: files),
                                   certificateEngine: CertificateEngine(keychain: keychain, fileManager: files),
                                   provisioningEngine: ProvisioningEngine(keychain: keychain, fileManager: files),
                                   fileSystem: files)
        let source = try makeHostAppIPA()
        let output = tempDir.appendingPathComponent("real-signed.ipa")
        let result = try await engine.sign(adhocRequest(sourceURL: source, outputURL: output,
                                                         bundleIdentifier: "com.example.testhost")) { _ in }
        XCTAssertTrue(fileManager.fileExists(atPath: output.path))
        XCTAssertGreaterThan(result.sizeBytes, 0)
        XCTAssertEqual(result.sha256.count, 64)
        // The real verification engine confirms the real signature
        // artefacts are present in the real signed output.
        let report = try await VerificationEngine(fileSystem: files)
            .verify(signedIPAURL: output, expectedBundleIdentifier: "com.example.testhost", expectProfile: false)
        XCTAssertTrue(report.passed, "verification failures: \(report.failures)")
        XCTAssertTrue(report.failures.isEmpty)
    }
}
