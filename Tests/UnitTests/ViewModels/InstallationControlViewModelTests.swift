import XCTest
@testable import KsignNext

/// InstallationControlViewModel: refresh shows the stored TLS
/// fingerprint, prepare starts the (real) engine over the fake
/// server and records the session, prepare failures surface an
/// error, and rotating the identity changes the fingerprint.
@MainActor
final class InstallationControlViewModelTests: XCTestCase {

    private var tempDir: URL!
    private var server: FakeInstallationServer!
    private var tlsIdentity: FakeTLSIdentityService!
    private var ipaEngine: FakeIPAEngine!

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
        server = FakeInstallationServer()
        tlsIdentity = FakeTLSIdentityService()
        ipaEngine = FakeIPAEngine()
    }

    override func tearDown() {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeContainer() -> DependencyContainer {
        let files = FileSystemManager(workspaceRoot: tempDir)
        try? files.ensureWorkspaceExists()
        let engine = InstallationEngine(server: server, tlsIdentity: tlsIdentity, fileSystem: files)
        return DependencyContainer(files: files, taskRegistry: TaskRegistry(), ipaEngine: ipaEngine,
                                   tlsIdentityService: tlsIdentity,
                                   installationServer: server, installationEngine: engine)
    }

    private func makeViewModel() -> InstallationControlViewModel {
        InstallationControlViewModel(container: makeContainer())
    }

    // MARK: - Tests

    func testRefreshShowsStoredFingerprint() async {
        let viewModel = makeViewModel()
        await viewModel.refresh()
        XCTAssertEqual(viewModel.fingerprint, String(repeating: "e", count: 64))
        XCTAssertEqual(viewModel.groupedFingerprint,
                       "eeee eeee eeee eeee eeee eeee eeee eeee eeee eeee eeee eeee eeee eeee eeee eeee")
        XCTAssertFalse(viewModel.isServing)
        XCTAssertNil(viewModel.session)
    }

    func testPrepareLoopbackSetsSession() async {
        let viewModel = makeViewModel()
        await viewModel.prepare(ipaURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
                                destination: .thisDevice)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNotNil(viewModel.session)
        XCTAssertEqual(viewModel.session?.manifestURL.scheme, "http")
        XCTAssertEqual(viewModel.session?.installURL.scheme, "itms-services")
        XCTAssertTrue(viewModel.isServing)
        XCTAssertNotNil(viewModel.loopbackURL)
        XCTAssertEqual(viewModel.loopbackURL?.absoluteString, "http://127.0.0.1:4001")
        XCTAssertTrue(server.running)
    }

    func testPrepareFailureSurfacesError() async {
        ipaEngine.errorToThrow = AppError.ipa(.invalidZIP("bad zip"))
        let viewModel = makeViewModel()
        await viewModel.prepare(ipaURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"),
                                destination: .thisDevice)
        XCTAssertNil(viewModel.session)
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.errorMessage!.contains("bad zip"), "error: \(viewModel.errorMessage!)")
        XCTAssertFalse(viewModel.isServing)
    }

    func testRotateIdentityChangesFingerprint() async {
        let viewModel = makeViewModel()
        await viewModel.refresh()
        XCTAssertEqual(viewModel.fingerprint, String(repeating: "e", count: 64))
        await viewModel.rotateIdentity()
        XCTAssertEqual(viewModel.fingerprint, String(repeating: "f", count: 64))
        XCTAssertNotNil(viewModel.noticeMessage)
        XCTAssertEqual(tlsIdentity.rotateCalls, 1)
    }
}
