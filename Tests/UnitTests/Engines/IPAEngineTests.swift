import XCTest
@testable import KsignNext

/// IPAEngine.inspect: the committed minimal-valid.ipa fixture,
/// the malformed-archive controls and the exact error cases.
final class IPAEngineTests: XCTestCase {

    private let engine = IPAEngine()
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

    // MARK: - Helpers

    /// Builds an IPA in `tempDir` from (archive path -> contents)
    /// pairs, using the real ArchiveEngine.
    private func makeIPA(files: [(String, Data)], name: String = "test.ipa") throws -> URL {
        let source = tempDir.appendingPathComponent("src", isDirectory: true)
        try fileManager.createDirectory(at: source, withIntermediateDirectories: true)
        var entries: [(archivePath: String, fileURL: URL)] = []
        for (archivePath, contents) in files {
            let fileURL = source.appendingPathComponent(archivePath)
            try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            try contents.write(to: fileURL)
            entries.append((archivePath, fileURL))
        }
        let ipaURL = tempDir.appendingPathComponent(name)
        try ArchiveEngine().createArchive(files: entries, to: ipaURL)
        return ipaURL
    }

    private func infoPlist(bundleIdentifier: String = "com.example.test",
                           executable: String = "Test") throws -> Data {
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleExecutable": executable,
            "CFBundleName": "Test",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    private func validAppFiles(bundleIdentifier: String = "com.example.test") throws -> [(String, Data)] {
        [
            ("Payload/Test.app/Info.plist", try infoPlist(bundleIdentifier: bundleIdentifier)),
            ("Payload/Test.app/Test", FixtureBuilder.makeMachO()),
        ]
    }

    // MARK: - Valid fixture

    func testMinimalValidFixture() throws {
        let fixture = FixtureBuilder.fixtureURL(named: "minimal-valid.ipa")
        XCTAssertTrue(fileManager.fileExists(atPath: fixture.path), "fixture missing: \(fixture.path)")
        let info = try awaitValue { try await self.engine.inspect(ipaURL: fixture) }
        XCTAssertEqual(info.bundleIdentifier, "com.example.minimal")
        XCTAssertEqual(info.displayName, "Minimal")
        XCTAssertEqual(info.version, "1.0")
        XCTAssertEqual(info.build, "1")
        XCTAssertEqual(info.executableName, "Minimal")
        XCTAssertEqual(info.appName, "Minimal.app")
        XCTAssertEqual(info.architectures.count, 1)
        XCTAssertEqual(info.architectures[0].cpuType, 0x0100000C)
        XCTAssertFalse(info.hasCodeSignature)
    }

    func testBuiltIPAInspects() throws {
        let ipaURL = try makeIPA(files: validAppFiles())
        let info = try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }
        XCTAssertEqual(info.bundleIdentifier, "com.example.test")
        XCTAssertEqual(info.executableName, "Test")
        XCTAssertFalse(info.hasCodeSignature)
    }

    // MARK: - Malformed archives

    func testNotAZIP() throws {
        let ipaURL = tempDir.appendingPathComponent("garbage.ipa")
        try Data("this is not a zip archive".utf8).write(to: ipaURL)
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }) { error in
            guard case AppError.ipa(.invalidZIP) = error else {
                return XCTFail("expected .ipa(.invalidZIP), got \(error)")
            }
        }
    }

    func testEmptyFile() throws {
        let ipaURL = tempDir.appendingPathComponent("empty.ipa")
        try Data().write(to: ipaURL)
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }) { error in
            guard case AppError.ipa(.invalidZIP) = error else {
                return XCTFail("expected .ipa(.invalidZIP), got \(error)")
            }
        }
    }

    func testWrongExtension() throws {
        let zipURL = try makeIPA(files: validAppFiles(), name: "test.zip")
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: zipURL) }) { error in
            guard case AppError.ipa(.notAnIPA) = error else {
                return XCTFail("expected .ipa(.notAnIPA), got \(error)")
            }
        }
    }

    func testMissingPayload() throws {
        let ipaURL = try makeIPA(files: [("Other.app/Info.plist", try infoPlist())])
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }) { error in
            guard case AppError.ipa(.missingPayload) = error else {
                return XCTFail("expected .ipa(.missingPayload), got \(error)")
            }
        }
    }

    func testTwoAppBundles() throws {
        let files = try validAppFiles() + [
            ("Payload/Other.app/Info.plist", try infoPlist(bundleIdentifier: "com.example.other")),
            ("Payload/Other.app/Other", FixtureBuilder.makeMachO()),
        ]
        let ipaURL = try makeIPA(files: files)
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }) { error in
            guard case AppError.ipa(.multipleAppsFound(let count)) = error else {
                return XCTFail("expected .ipa(.multipleAppsFound), got \(error)")
            }
            XCTAssertEqual(count, 2)
        }
    }

    func testMissingInfoPlist() throws {
        let ipaURL = try makeIPA(files: [("Payload/Test.app/Test", FixtureBuilder.makeMachO())])
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }) { error in
            guard case AppError.ipa(.missingInfoPlist) = error else {
                return XCTFail("expected .ipa(.missingInfoPlist), got \(error)")
            }
        }
    }

    func testInvalidPlist() throws {
        let files: [(String, Data)] = [
            ("Payload/Test.app/Info.plist", Data("<not a plist".utf8)),
            ("Payload/Test.app/Test", FixtureBuilder.makeMachO()),
        ]
        let ipaURL = try makeIPA(files: files)
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }) { error in
            guard case AppError.ipa(.invalidInfoPlist) = error else {
                return XCTFail("expected .ipa(.invalidInfoPlist), got \(error)")
            }
        }
    }

    func testMissingExecutableEntry() throws {
        let files: [(String, Data)] = [
            ("Payload/Test.app/Info.plist", try infoPlist(executable: "Missing")),
            ("Payload/Test.app/Test", FixtureBuilder.makeMachO()),
        ]
        let ipaURL = try makeIPA(files: files)
        XCTAssertThrowsError(try awaitValue { try await self.engine.inspect(ipaURL: ipaURL) }) { error in
            guard case AppError.ipa(.missingExecutable) = error else {
                return XCTFail("expected .ipa(.missingExecutable), got \(error)")
            }
        }
    }
}

// MARK: - Async helper

/// Runs an async throwing closure from a synchronous XCTest and
/// rethrows its error, so `XCTAssertThrowsError` can assert on it.
private func awaitValue<T>(_ work: @escaping () async throws -> T) throws -> T {
    var result: Result<T, Error>?
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do { result = .success(try await work()) } catch { result = .failure(error) }
        semaphore.signal()
    }
    semaphore.wait()
    return try result!.get()
}
