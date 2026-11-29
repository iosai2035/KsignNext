import XCTest
@testable import KsignNext

/// InstallManifest: the exact itms-services plist shape, the
/// validation of every field, install-URL encoding, optional
/// image assets, and the atomic write.
final class InstallManifestTests: XCTestCase {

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

    private func manifestDictionary(from data: Data) throws -> [String: Any] {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw AppError.ipa(.invalidPlist("Not a plist dictionary."))
        }
        return plist
    }

    // MARK: - Shape

    func testValidPlistBytes() throws {
        let packageURL = URL(string: "http://127.0.0.1:4001/app.ipa")!
        let data = try InstallManifest.plistData(packageURL: packageURL,
                                                 bundleIdentifier: "com.example.app",
                                                 bundleVersion: "2.0", title: "Example App",
                                                 displayImageURL: nil, fullSizeImageURL: nil)
        let plist = try manifestDictionary(from: data)
        let items = plist["items"] as? [[String: Any]]
        XCTAssertEqual(items?.count, 1)
        let item = items![0]
        let assets = item["assets"] as? [[String: Any]]
        XCTAssertEqual(assets?.count, 1)
        XCTAssertEqual(assets?[0]["kind"] as? String, "software-package")
        XCTAssertEqual(assets?[0]["url"] as? String, packageURL.absoluteString)
        let metadata = item["metadata"] as? [String: Any]
        XCTAssertEqual(metadata?["bundle-identifier"] as? String, "com.example.app")
        XCTAssertEqual(metadata?["bundle-version"] as? String, "2.0")
        XCTAssertEqual(metadata?["kind"] as? String, "software")
        XCTAssertEqual(metadata?["title"] as? String, "Example App")
    }

    func testImageAssetsIncludedWhenGiven() throws {
        let packageURL = URL(string: "http://127.0.0.1:4001/app.ipa")!
        let display = URL(string: "http://127.0.0.1:4001/icon-57.png")!
        let fullSize = URL(string: "http://127.0.0.1:4001/icon-512.png")!
        let data = try InstallManifest.plistData(packageURL: packageURL,
                                                 bundleIdentifier: "com.example.app",
                                                 bundleVersion: "1.0", title: "App",
                                                 displayImageURL: display, fullSizeImageURL: fullSize)
        let plist = try manifestDictionary(from: data)
        let assets = (plist["items"] as? [[String: Any]])?[0]["assets"] as? [[String: Any]]
        XCTAssertEqual(assets?.count, 3)
        let kinds = assets?.compactMap { $0["kind"] as? String } ?? []
        XCTAssertTrue(kinds.contains("display-image"))
        XCTAssertTrue(kinds.contains("full-size-image"))
        XCTAssertTrue(kinds.contains("software-package"))
    }

    // MARK: - Validation

    func testEmptyBundleIdentifierThrows() {
        XCTAssertThrowsError(try InstallManifest.plistData(
            packageURL: URL(string: "http://127.0.0.1:4001/app.ipa")!,
            bundleIdentifier: "", bundleVersion: "1.0", title: "App",
            displayImageURL: nil, fullSizeImageURL: nil)) { error in
            guard case AppError.validation(.emptyValue(let field)) = error, field == "bundleIdentifier" else {
                return XCTFail("expected .validation(.emptyValue(bundleIdentifier)), got \(error)")
            }
        }
    }

    func testEmptyVersionOrTitleThrows() {
        let packageURL = URL(string: "http://127.0.0.1:4001/app.ipa")!
        XCTAssertThrowsError(try InstallManifest.plistData(
            packageURL: packageURL, bundleIdentifier: "com.example.app",
            bundleVersion: "", title: "App",
            displayImageURL: nil, fullSizeImageURL: nil)) { error in
            guard case AppError.validation = error else {
                return XCTFail("expected .validation, got \(error)")
            }
        }
        XCTAssertThrowsError(try InstallManifest.plistData(
            packageURL: packageURL, bundleIdentifier: "com.example.app",
            bundleVersion: "1.0", title: "",
            displayImageURL: nil, fullSizeImageURL: nil)) { error in
            guard case AppError.validation = error else {
                return XCTFail("expected .validation, got \(error)")
            }
        }
    }

    func testNonHTTPackageURLThrows() {
        XCTAssertThrowsError(try InstallManifest.plistData(
            packageURL: URL(string: "ftp://example.com/app.ipa")!,
            bundleIdentifier: "com.example.app", bundleVersion: "1.0", title: "App",
            displayImageURL: nil, fullSizeImageURL: nil)) { error in
            guard case AppError.validation = error else {
                return XCTFail("expected .validation, got \(error)")
            }
        }
    }

    // MARK: - Install URL + write

    func testInstallURLRoundTripsManifestURLWithQuery() throws {
        let manifestURL = URL(string: "http://127.0.0.1:4001/manifest.plist?token=abc")!
        let installURL = try InstallManifest.installURL(manifestURL: manifestURL)
        XCTAssertEqual(installURL.scheme, "itms-services")
        let components = URLComponents(url: installURL, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.queryItems?.first { $0.name == "action" }?.value, "download-manifest")
        XCTAssertEqual(components?.queryItems?.first { $0.name == "url" }?.value, manifestURL.absoluteString,
                       "the manifest URL must survive the install URL intact, query and all")
    }

    func testWriteCreatesFileAtomically() throws {
        let packageURL = URL(string: "http://127.0.0.1:4001/app.ipa")!
        let dir = tempDir.appendingPathComponent("manifest-dir", isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let written = try InstallManifest.write(packageURL: packageURL,
                                                bundleIdentifier: "com.example.app",
                                                bundleVersion: "1.0", title: "App",
                                                displayImageURL: nil, fullSizeImageURL: nil, to: dir)
        XCTAssertTrue(fileManager.fileExists(atPath: written.path))
        XCTAssertEqual(written.lastPathComponent, "manifest.plist")
        let data = try Data(contentsOf: written)
        let plist = try manifestDictionary(from: data)
        XCTAssertNotNil(plist["items"])
        // No partial file is left beside it.
        let contents = try fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(contents.count, 1, "atomic write leaves exactly one file")
    }
}
