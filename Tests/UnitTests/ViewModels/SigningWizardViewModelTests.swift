import XCTest
@testable import KsignNext

/// SigningWizardViewModel: initial state, inspect success/failure
/// through the container's IPA engine, and the ad-hoc sign paths
/// (success reaches `.result` with a result; failure reaches
/// `.result` with an error, never a result).
@MainActor
final class SigningWizardViewModelTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
    }

    override func tearDown() {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeContainer(signingEngine: SigningEngineProtocol = FakeSigningEngine(),
                               ipaEngine: IPAEngineProtocol = IPAEngine()) -> DependencyContainer {
        DependencyContainer(files: FileSystemManager(workspaceRoot: tempDir), taskRegistry: TaskRegistry(),
                            signingEngine: signingEngine, ipaEngine: ipaEngine)
    }

    /// Polls until `condition` is true or 10 seconds pass.
    private func waitUntil(_ condition: @escaping () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    // MARK: - State

    func testInitialState() {
        let viewModel = SigningWizardViewModel(container: makeContainer())
        XCTAssertEqual(viewModel.step, .ipa)
        XCTAssertNil(viewModel.sourceURL)
        XCTAssertNil(viewModel.appInfo)
        XCTAssertFalse(viewModel.canSign)
        XCTAssertFalse(viewModel.isSigning)
        XCTAssertNil(viewModel.result)
    }

    func testInspectSuccessFillsAppInfo() async {
        let viewModel = SigningWizardViewModel(container: makeContainer())
        await viewModel.inspect(sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"))
        XCTAssertEqual(viewModel.appInfo?.bundleIdentifier, "com.example.minimal")
        XCTAssertEqual(viewModel.bundleIdentifier, "com.example.minimal")
        XCTAssertEqual(viewModel.displayName, "Minimal")
        XCTAssertEqual(viewModel.version, "1.0")
        XCTAssertNil(viewModel.inspectError)
        XCTAssertTrue(viewModel.canContinueFromIPA)
    }

    func testInspectFailureSurfacesError() async {
        let ipaEngine = FakeIPAEngine()
        ipaEngine.errorToThrow = AppError.ipa(.invalidZIP("not a zip"))
        let viewModel = SigningWizardViewModel(container: makeContainer(ipaEngine: ipaEngine))
        await viewModel.inspect(sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"))
        XCTAssertNil(viewModel.appInfo)
        XCTAssertNotNil(viewModel.inspectError)
        XCTAssertTrue(viewModel.inspectError!.contains("not a zip"), "error: \(viewModel.inspectError!)")
        XCTAssertFalse(viewModel.canContinueFromIPA)
    }

    // MARK: - Sign paths (ad-hoc: no certificate or profile needed)

    func testAdhocSignSuccessReachesResult() async {
        let viewModel = SigningWizardViewModel(container: makeContainer())
        viewModel.adhoc = true
        await viewModel.inspect(sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"))
        XCTAssertTrue(viewModel.canSign)
        viewModel.sign()
        let reachedResult = await waitUntil { viewModel.step == .result }
        XCTAssertTrue(reachedResult)
        XCTAssertNotNil(viewModel.result)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertFalse(viewModel.isSigning)
        XCTAssertEqual(viewModel.result?.bundleIdentifier, "com.example.minimal")
    }

    func testSignFailureShowsError() async {
        let signingEngine = FakeSigningEngine()
        signingEngine.errorToThrow = AppError.signing(.signingFailed(reason: "boom"))
        let viewModel = SigningWizardViewModel(container: makeContainer(signingEngine: signingEngine))
        viewModel.adhoc = true
        await viewModel.inspect(sourceURL: FixtureBuilder.fixtureURL(named: "minimal-valid.ipa"))
        viewModel.sign()
        let reachedResult = await waitUntil { viewModel.step == .result }
        XCTAssertTrue(reachedResult)
        XCTAssertNil(viewModel.result)
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.errorMessage!.contains("boom"), "error: \(viewModel.errorMessage!)")
        XCTAssertFalse(viewModel.isSigning)
    }
}
