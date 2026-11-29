import XCTest
@testable import KsignNext

/// ZsignAdapter over the vendored zsign C bridge. The fake-backend
/// tests prove the adapter maps calls and codes; the real-backend
/// tests prove the app links the real zsign (a missing path must
/// fail with `.signingFailed` — never a backend-unavailable error,
/// which does not exist in this build).
final class ZsignAdapterTests: XCTestCase {

    private let fileManager = FileManager.default
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FixtureBuilder.temporaryDirectory()
    }

    override func tearDown() {
        if let tempDir { try? fileManager.removeItem(at: tempDir) }
        super.tearDown()
    }

    // MARK: - Fake backend

    private final class FakeZsignBackend: ZsignBackend, @unchecked Sendable {
        var signCalls: [(appPath: String, provisionPath: String?, p12Path: String?,
                         bundleID: String?, bundleName: String?, bundleVersion: String?, adhoc: Bool)] = []
        var signResult = 0
        var changeCalls: [(executablePath: String, oldPath: String, newPath: String)] = []
        var changeResult = 0

        func sign(appPath: String, provisionPath: String?, p12Path: String?, p12Password: String?,
                  entitlementsPath: String?, bundleIdentifier: String?, bundleName: String?,
                  bundleVersion: String?, adhoc: Bool) async throws {
            signCalls.append((appPath, provisionPath, p12Path, bundleIdentifier, bundleName, bundleVersion, adhoc))
            guard signResult == 0 else {
                throw AppError.signing(.signingFailed(
                    reason: "Stage signing: file “\(URL(fileURLWithPath: appPath).lastPathComponent)”: backend returned code \(signResult)."))
            }
        }

        func removeDylibs(appExecutable: String, dylibNames: [String]) async throws {}

        func injectDylib(appExecutable: String, dylibPath: String) async throws {}

        func changeDylibPath(appExecutable: String, oldPath: String, newPath: String) async throws {
            changeCalls.append((appExecutable, oldPath, newPath))
            guard changeResult == 0 else {
                throw AppError.signing(.signingFailed(
                    reason: "Stage change-dylib-path: file “\(URL(fileURLWithPath: appExecutable).lastPathComponent)”: backend returned code \(changeResult)."))
            }
        }
    }

    // MARK: - Adapter mapping (fake backend)

    func testSignForwardsAllArguments() async throws {
        let backend = FakeZsignBackend()
        let adapter = ZsignAdapter(backend: backend)
        try await adapter.sign(appPath: "/tmp/App.app", provisionPath: "/tmp/profile.mobileprovision",
                               p12Path: "/tmp/cert.p12", p12Password: "secret",
                               entitlementsPath: "/tmp/ent.plist", bundleIdentifier: "com.example.app",
                               bundleName: "App", bundleVersion: "2", adhoc: false)
        XCTAssertEqual(backend.signCalls.count, 1)
        let call = backend.signCalls[0]
        XCTAssertEqual(call.appPath, "/tmp/App.app")
        XCTAssertEqual(call.provisionPath, "/tmp/profile.mobileprovision")
        XCTAssertEqual(call.p12Path, "/tmp/cert.p12")
        XCTAssertEqual(call.bundleID, "com.example.app")
        XCTAssertEqual(call.bundleName, "App")
        XCTAssertEqual(call.bundleVersion, "2")
        XCTAssertFalse(call.adhoc)
    }

    func testSignAdhocPassesAdhocFlag() async throws {
        let backend = FakeZsignBackend()
        let adapter = ZsignAdapter(backend: backend)
        try await adapter.sign(appPath: "/tmp/App.app", provisionPath: nil, p12Path: nil,
                               p12Password: nil, entitlementsPath: nil, bundleIdentifier: nil,
                               bundleName: nil, bundleVersion: nil, adhoc: true)
        XCTAssertTrue(backend.signCalls[0].adhoc)
        XCTAssertNil(backend.signCalls[0].provisionPath)
        XCTAssertNil(backend.signCalls[0].p12Path)
    }

    func testNonZeroSignCodeThrowsSigningFailed() async {
        let backend = FakeZsignBackend()
        backend.signResult = 3
        let adapter = ZsignAdapter(backend: backend)
        do {
            try await adapter.sign(appPath: "/tmp/App.app", provisionPath: nil, p12Path: nil,
                                   p12Password: nil, entitlementsPath: nil, bundleIdentifier: nil,
                                   bundleName: nil, bundleVersion: nil, adhoc: true)
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.signingFailed(let detail)) = error else {
                return XCTFail("expected .signing(.signingFailed), got \(error)")
            }
            XCTAssertTrue(detail.contains("3"), "detail names the zsign code: \(detail)")
            XCTAssertTrue(detail.contains("App.app"), "detail names the app: \(detail)")
        } catch {
            XCTFail("expected AppError, got \(error)")
        }
    }

    // MARK: - Real backend (link proof)

    func testRealBackendMissingPathThrowsSigningFailed() async {
        let adapter = ZsignAdapter(backend: ZsignBridgeBackend())
        do {
            try await adapter.sign(appPath: "/nonexistent/NoSuch.app", provisionPath: nil, p12Path: nil,
                                   p12Password: nil, entitlementsPath: nil, bundleIdentifier: nil,
                                   bundleName: nil, bundleVersion: nil, adhoc: true)
            XCTFail("expected throw")
        } catch let error as AppError {
            guard case .signing(.signingFailed) = error else {
                return XCTFail("expected .signing(.signingFailed), got \(error)")
            }
        } catch {
            XCTFail("expected AppError, got \(error)")
        }
    }

    func testRealChangeDylibPathRoundTrip() throws {
        // Copy the test-host executable (a real Mach-O), inject a
        // dylib path, then change it — the old name must be gone and
        // the new name present. This proves the C bridge rewrites
        // load commands on a real binary.
        guard let hostPath = Bundle.main.executablePath else {
            return XCTFail("no test-host executable")
        }
        let copyURL = tempDir.appendingPathComponent("HostCopy")
        try fileManager.copyItem(atPath: hostPath, toPath: copyURL.path)
        let adapter = ZsignAdapter(backend: ZsignBridgeBackend())
        let injected = "/tmp/TestInject.dylib"
        let renamed = "@rpath/TestInject.dylib"
        try awaitValue {
            try await adapter.injectDylib(appExecutable: copyURL.path, dylibPath: injected)
            try await adapter.changeDylibPath(appExecutable: copyURL.path, oldPath: injected, newPath: renamed)
        }
        let bytes = try Data(contentsOf: copyURL)
        XCTAssertFalse(bytes.range(of: Data(injected.utf8)) != nil, "old dylib name still present")
        XCTAssertNotNil(bytes.range(of: Data(renamed.utf8)), "new dylib name missing")
    }

    func testRealChangeDylibPathTooLongFailsWithoutModifying() throws {
        guard let hostPath = Bundle.main.executablePath else {
            return XCTFail("no test-host executable")
        }
        let copyURL = tempDir.appendingPathComponent("HostCopy2")
        try fileManager.copyItem(atPath: hostPath, toPath: copyURL.path)
        let adapter = ZsignAdapter(backend: ZsignBridgeBackend())
        try awaitValue {
            try await adapter.injectDylib(appExecutable: copyURL.path, dylibPath: "/tmp/Short.dylib")
        }
        let before = try Data(contentsOf: copyURL)
        let longName = String(repeating: "x", count: 512)
        do {
            try awaitValue {
                try await adapter.changeDylibPath(appExecutable: copyURL.path,
                                                  oldPath: "/tmp/Short.dylib", newPath: longName)
            }
            XCTFail("expected throw for an over-long replacement name")
        } catch let error as AppError {
            guard case .signing(.signingFailed) = error else {
                return XCTFail("expected .signing(.signingFailed), got \(error)")
            }
        }
        let after = try Data(contentsOf: copyURL)
        XCTAssertEqual(before, after, "failed change must leave the binary byte-identical")
    }
}

// MARK: - Async helper

private func awaitValue(_ work: @escaping () async throws -> Void) throws {
    var result: Result<Void, Error>?
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do { try await work(); result = .success(()) } catch { result = .failure(error) }
        semaphore.signal()
    }
    semaphore.wait()
    try result!.get()
}
