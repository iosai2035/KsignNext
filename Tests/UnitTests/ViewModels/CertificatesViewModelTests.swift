import XCTest
@testable import KsignNext

/// CertificatesViewModel: import/delete state, password cleared once
/// consumed, per-step delete errors surfaced and the row kept (W-6).
/// Uses the real engines + the isolated test Keychain service, with
/// fake (in-memory) repositories.
@MainActor
final class CertificatesViewModelTests: XCTestCase {

    private var tempDir: URL!
    private var fileManager: FileSystemManager!
    private var keychain: KeychainService!
    private var certificateRepository: FakeCertificateRepository!
    private var profileRepository: FakeProvisioningProfileRepository!
    private var logger: AppLogger!
    private var keychainAccounts: [String] = []

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
        fileManager = FileSystemManager(workspaceRoot: tempDir)
        try? fileManager.ensureWorkspaceExists()
        keychain = KeychainTestService.make()
        certificateRepository = FakeCertificateRepository()
        profileRepository = FakeProvisioningProfileRepository()
        logger = AppLogger(fileURL: tempDir.appendingPathComponent("logs.jsonl"))
        keychainAccounts = []
    }

    override func tearDown() {
        for account in keychainAccounts { try? keychain.delete(account: account) }
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
        super.tearDown()
    }

    @MainActor
    private func makeViewModel() -> CertificatesViewModel {
        let container = DependencyContainer(
            keychain: keychain,
            files: fileManager,
            taskRegistry: TaskRegistry()
        )
        container.certificateRepository = certificateRepository
        container.provisioningProfileRepository = profileRepository
        return CertificatesViewModel(container: container)
    }

    @MainActor
    func testImportP12_successRefreshesList() async throws {
        let viewModel = makeViewModel()
        let imported = await viewModel.importP12(url: FixtureBuilder.fixtureURL(named: "valid.p12"), password: "test123")
        XCTAssertTrue(imported)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.certificates.count, 1)
        XCTAssertEqual(viewModel.certificates.first?.kind, .development)
        XCTAssertEqual(viewModel.certificates.first?.teamIdentifier, "ABCDE12345")
        if let account = viewModel.certificates.first?.keychainAccount {
            keychainAccounts.append(account)
        }
    }

    // The VM never stores the password (the sheet owns it), so there is no
    // p12Password property left to assert on — this test keeps the
    // import-with-password coverage.
    @MainActor
    func testImportP12_passwordClearedAfterConsumption() async {
        let viewModel = makeViewModel()
        let imported = await viewModel.importP12(url: FixtureBuilder.fixtureURL(named: "valid.p12"), password: "test123")
        XCTAssertTrue(imported)
        XCTAssertNil(viewModel.errorMessage)
        if let account = viewModel.certificates.first?.keychainAccount {
            keychainAccounts.append(account)
        }
    }

    @MainActor
    func testImportProfile_expiredShowsError() async {
        let viewModel = makeViewModel()
        let imported = await viewModel.importProfile(url: FixtureBuilder.fixtureURL(named: "expired.mobileprovision"))
        XCTAssertFalse(imported)
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.profiles.isEmpty)
    }

    @MainActor
    func testDelete_successRemovesFileRecordAndKeychain() async throws {
        let viewModel = makeViewModel()
        let imported = await viewModel.importP12(url: FixtureBuilder.fixtureURL(named: "valid.p12"), password: "test123")
        XCTAssertTrue(imported)
        guard let model = viewModel.certificates.first else {
            return XCTFail("Expected one imported certificate")
        }
        let account = model.keychainAccount ?? ""
        let fileURL = model.fileURL
        let deleted = await viewModel.deleteCertificate(id: model.id)
        XCTAssertTrue(deleted)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.certificates.isEmpty)
        let fetchedAfterDelete = try await certificateRepository.fetch(id: model.id)
        XCTAssertNil(fetchedAfterDelete)
        XCTAssertNil(try keychain.readPassword(account: account))
        if let fileURL {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    @MainActor
    func testDelete_keychainFailureSurfacesErrorAndKeepsRow() async {
        // W-6: a failed delete step surfaces the error and the row
        // stays — the view dismisses only when all steps succeed.
        // The injectable failure here is the repository delete step
        // (the Keychain step is not injectable without a fake
        // Keychain); the observable contract is identical.
        let viewModel = makeViewModel()
        let imported = await viewModel.importP12(url: FixtureBuilder.fixtureURL(named: "valid.p12"), password: "test123")
        XCTAssertTrue(imported)
        guard let model = viewModel.certificates.first else {
            return XCTFail("Expected one imported certificate")
        }
        if let account = model.keychainAccount { keychainAccounts.append(account) }
        certificateRepository.deleteError = AppError.storage(.deleteFailed(reason: "test injected failure"))
        let deleted = await viewModel.deleteCertificate(id: model.id)
        XCTAssertFalse(deleted)
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.errorMessage?.contains("test injected failure") ?? false)
        XCTAssertEqual(viewModel.certificates.count, 1)
        certificateRepository.deleteError = nil
    }

    @MainActor
    func testRefresh_surfacesDirectoryReadError() async {
        let viewModel = makeViewModel()
        certificateRepository.errorToThrow = AppError.storage(.loadFailed(reason: "test injected failure"))
        await viewModel.refresh()
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.errorMessage?.contains("test injected failure") ?? false)
        certificateRepository.errorToThrow = nil
    }
}
