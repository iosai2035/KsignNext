import XCTest
@testable import KsignNext

/// SignApplicationUseCase: ad-hoc success records `.succeeded`,
/// engine failure records `.failed` and rethrows the original
/// error, missing ids are typed errors, the password lookup is
/// consulted for non-ad-hoc, and a verification failure deletes
/// the output and records `.failed` — never `.succeeded`.
final class SignApplicationUseCaseTests: XCTestCase {

    private let fileManager = FileManager.default
    private var tempDir: URL!
    private var files: FileSystemManager!
    private var logger: AppLogger!
    private var engine: FakeSigningEngine!
    private var certRepository: FakeCertRepository!
    private var profileRepository: FakeProfileRepository!
    private var certEngine: FakeCertEngine!
    private var operationRepository: FakeSigningOperationRepository!

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
        files = FileSystemManager(workspaceRoot: tempDir)
        try? files.ensureWorkspaceExists()
        logger = AppLogger(fileURL: tempDir.appendingPathComponent("logs.jsonl"))
        engine = FakeSigningEngine()
        certRepository = FakeCertRepository()
        profileRepository = FakeProfileRepository()
        certEngine = FakeCertEngine()
        operationRepository = FakeSigningOperationRepository()
    }

    override func tearDown() {
        if let tempDir { try? fileManager.removeItem(at: tempDir) }
        super.tearDown()
    }

    // MARK: - Private fakes (Phase 1's shared fakes do not exist;
    // these are local to this file, not the Phase 1 fix)

    private final class FakeCertRepository: CertificateRepository, @unchecked Sendable {
        var store: [UUID: CertificateModel] = [:]
        func fetchAll() async throws -> [CertificateModel] { Array(store.values) }
        func fetch(id: UUID) async throws -> CertificateModel? { store[id] }
        func fetch(fingerprint: String) async throws -> CertificateModel? {
            store.values.first { $0.fingerprint == fingerprint }
        }
        func save(_ certificate: CertificateModel) async throws { store[certificate.id] = certificate }
        func delete(id: UUID) async throws {
            guard store.removeValue(forKey: id) != nil else {
                throw AppError.storage(.notFound(id: id.uuidString))
            }
        }
    }

    private final class FakeProfileRepository: ProvisioningProfileRepository, @unchecked Sendable {
        var store: [UUID: ProvisioningModel] = [:]
        func fetchAll() async throws -> [ProvisioningModel] { Array(store.values) }
        func fetch(id: UUID) async throws -> ProvisioningModel? { store[id] }
        func fetch(uuid: String) async throws -> ProvisioningModel? {
            store.values.first { $0.uuid == uuid }
        }
        func save(_ profile: ProvisioningModel) async throws { store[profile.id] = profile }
        func delete(id: UUID) async throws {
            guard store.removeValue(forKey: id) != nil else {
                throw AppError.storage(.notFound(id: id.uuidString))
            }
        }
    }

    private final class FakeCertEngine: CertificateEngineProtocol, @unchecked Sendable {
        var storedPasswordResult: String? = "secret"
        var storedPasswordCalls: [UUID] = []

        func storedPassword(for certificate: CertificateModel) throws -> String? {
            storedPasswordCalls.append(certificate.id)
            return storedPasswordResult
        }

        static func passwordAccount(for id: UUID) -> String { "test-password-\(id.uuidString)" }

        func parseP12(at url: URL, password: String) async throws -> CertificateModel {
            throw AppError.signing(.signingFailed(reason: "FakeCertEngine: parseP12 not stubbed"))
        }
        func parseCertificate(at url: URL) async throws -> CertificateModel {
            throw AppError.signing(.signingFailed(reason: "FakeCertEngine: parseCertificate not stubbed"))
        }
        func parseProvisioningProfile(at url: URL) async throws -> ProvisioningModel {
            throw AppError.signing(.signingFailed(reason: "FakeCertEngine: parseProvisioningProfile not stubbed"))
        }
        func validatePair(certificate: CertificateModel, profile: ProvisioningModel) async throws {}
        func status(of certificate: CertificateModel) async -> CertificateStatus { .valid }
        func importP12(at url: URL, password: String) async throws -> CertificateModel {
            throw AppError.signing(.signingFailed(reason: "FakeCertEngine: importP12 not stubbed"))
        }
        func importProvisioningProfile(at url: URL) async throws -> ProvisioningModel {
            throw AppError.signing(.signingFailed(reason: "FakeCertEngine: importProvisioningProfile not stubbed"))
        }
    }

    // MARK: - Helpers

    private func makeUseCase() -> SignApplicationUseCase {
        SignApplicationUseCase(engine: engine, certificateRepository: certRepository,
                               provisioningRepository: profileRepository, certificateEngine: certEngine,
                               operationRepository: operationRepository, fileSystem: files, logger: logger)
    }

    private func signedFolderContents() throws -> [URL] {
        let signed = try files.folder(.signed)
        guard fileManager.fileExists(atPath: signed.path) else { return [] }
        return try fileManager.contentsOfDirectory(at: signed, includingPropertiesForKeys: nil)
    }

    private func onlyRecord() async throws -> SigningOperationModel {
        let records = try await operationRepository.fetchAll()
        XCTAssertEqual(records.count, 1, "exactly one operation must be recorded")
        return records[0]
    }

    // MARK: - Success / failure recording

    func testAdhocSuccessRecordsSucceeded() async throws {
        let useCase = makeUseCase()
        let result = try await useCase.execute(
            sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
            configuration: SigningConfiguration(bundleIdentifier: "com.example.minimal",
                                                doAdhocSigning: true)) { _ in }
        XCTAssertEqual(result.bundleIdentifier, "com.example.minimal")
        let record = try await onlyRecord()
        XCTAssertEqual(record.status, .succeeded)
        XCTAssertEqual(record.outputSHA256, result.sha256)
        XCTAssertEqual(record.outputSizeBytes, result.sizeBytes)
        XCTAssertNotNil(record.outputPath)
        XCTAssertNil(record.errorMessage)
    }

    func testEngineFailureRecordsFailedAndRethrows() async throws {
        engine.errorToThrow = AppError.signing(.signingFailed(reason: "boom"))
        let useCase = makeUseCase()
        do {
            _ = try await useCase.execute(
                sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
                configuration: SigningConfiguration(bundleIdentifier: "com.example.minimal",
                                                    doAdhocSigning: true)) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.signingFailed(let detail)) = error else {
                return XCTFail("expected .signing(.signingFailed), got \(error)")
            }
            XCTAssertTrue(detail.contains("boom"))
        }
        let record = try await onlyRecord()
        XCTAssertEqual(record.status, .failed)
        XCTAssertTrue(record.errorMessage?.contains("boom") ?? false, "record: \(String(describing: record.errorMessage))")
        XCTAssertEqual(try signedFolderContents().count, 0, "no output file may remain after failure")
    }

    func testMissingCertificateThrowsInvalidCertificate() async throws {
        let useCase = makeUseCase()
        do {
            _ = try await useCase.execute(
                sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
                configuration: SigningConfiguration(bundleIdentifier: "com.example.test",
                                                    certificateID: UUID())) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.invalidCertificate) = error else {
                return XCTFail("expected .signing(.invalidCertificate), got \(error)")
            }
        }
        let record = try await onlyRecord()
        XCTAssertEqual(record.status, .failed)
    }

    func testMissingProfileThrowsMissingProvisioningProfile() async throws {
        let cert = FixtureBuilder.makeCertificateModel()
        try await certRepository.save(cert)
        let useCase = makeUseCase()
        do {
            _ = try await useCase.execute(
                sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
                configuration: SigningConfiguration(bundleIdentifier: "com.example.test",
                                                    certificateID: cert.id,
                                                    provisioningProfileID: UUID())) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.missingProvisioningProfile) = error else {
                return XCTFail("expected .signing(.missingProvisioningProfile), got \(error)")
            }
        }
        let record = try await onlyRecord()
        XCTAssertEqual(record.status, .failed)
    }

    func testPasswordLookupConsultedForNonAdhoc() async throws {
        let cert = FixtureBuilder.makeCertificateModel()
        let profile = FixtureBuilder.makeProvisioningModel()
        try await certRepository.save(cert)
        try await profileRepository.save(profile)
        let useCase = makeUseCase()
        _ = try await useCase.execute(
            sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
            configuration: SigningConfiguration(bundleIdentifier: "com.example.test",
                                                certificateID: cert.id,
                                                provisioningProfileID: profile.id)) { _ in }
        XCTAssertEqual(certEngine.storedPasswordCalls, [cert.id],
                       "the use case must resolve the P12 password before signing")
        let record = try await onlyRecord()
        XCTAssertEqual(record.status, .succeeded)
    }

    func testVerificationFailureDeletesOutputAndRecordsFailed() async throws {
        engine.createOutputFile = true
        engine.verifyReport = VerificationReport(passed: false, failures: ["no code signature"])
        let useCase = makeUseCase()
        do {
            _ = try await useCase.execute(
                sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
                configuration: SigningConfiguration(bundleIdentifier: "com.example.minimal",
                                                    doAdhocSigning: true)) { _ in }
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.verificationFailed(let detail)) = error else {
                return XCTFail("expected .signing(.verificationFailed), got \(error)")
            }
            XCTAssertTrue(detail.contains("no code signature"))
        }
        XCTAssertEqual(try signedFolderContents().count, 0,
                       "the unverified output must be deleted, not recorded as success")
        let record = try await onlyRecord()
        XCTAssertEqual(record.status, .failed)
        XCTAssertNil(record.outputPath)
    }
}
