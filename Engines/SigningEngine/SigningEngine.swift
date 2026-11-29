import CryptoKit
import Foundation
import Security

/// Full signing pipeline: prepare → validate → edit Info.plist →
/// remove old signature → sign nested bundles → sign main app →
/// verify → package.
///
/// The actual signing is done by the injected `ZsignAdapter` (the
/// real zsign C bridge — there is no fallback backend). This engine
/// owns the pipeline, the workspace, progress reporting,
/// cancellation, and cleanup.
///
/// Success is reported ONLY by returning a `SignedResult` — and
/// only after the signed IPA file exists at the output URL, is
/// non-empty, and (when enabled) passes structural verification.
/// Any failure throws the typed error AND reports `.failed` through
/// `progress`; a finished progress stream is never, by itself, a
/// success signal.
public actor SigningEngine: SigningEngineProtocol {

    public typealias CertificateResolver = @Sendable (UUID) async -> CertificateModel?
    public typealias ProvisioningResolver = @Sendable (UUID) async -> ProvisioningModel?
    public typealias PasswordResolver = @Sendable (UUID) async -> String?

    private let adapter: ZsignAdapter
    private let archive: ArchiveEngine
    private let ipaEngine: IPAEngineProtocol
    private let verificationEngine: VerificationEngineProtocol
    private let certificateEngine: CertificateEngineProtocol
    private let provisioningEngine: ProvisioningEngineProtocol
    private let fileSystem: FileSystemManager
    private let certificateResolver: CertificateResolver?
    private let provisioningResolver: ProvisioningResolver?
    private let passwordResolver: PasswordResolver?
    /// Every pipeline stage is logged here with the operation id
    /// (P0: the logs must trace every stage of the signing cycle).
    private let logger: AppLogger

    private var cancelledOperations: Set<UUID> = []
    private var workspaces: [UUID: URL] = [:]

    public init(adapter: ZsignAdapter,
                archive: ArchiveEngine = ArchiveEngine(),
                ipaEngine: IPAEngineProtocol = IPAEngine(),
                verificationEngine: VerificationEngineProtocol = VerificationEngine(),
                certificateEngine: CertificateEngineProtocol,
                provisioningEngine: ProvisioningEngineProtocol,
                fileSystem: FileSystemManager = .shared,
                certificateResolver: CertificateResolver? = nil,
                provisioningResolver: ProvisioningResolver? = nil,
                passwordResolver: PasswordResolver? = nil,
                logger: AppLogger = .shared) {
        self.adapter = adapter
        self.archive = archive
        self.ipaEngine = ipaEngine
        self.verificationEngine = verificationEngine
        self.certificateEngine = certificateEngine
        self.provisioningEngine = provisioningEngine
        self.fileSystem = fileSystem
        self.certificateResolver = certificateResolver
        self.provisioningResolver = provisioningResolver
        self.passwordResolver = passwordResolver
        self.logger = logger
    }

    // MARK: - Signing

    public func sign(_ request: SigningRequest,
                     progress: @escaping @Sendable (SigningProgress) -> Void) async throws -> SignedResult {
        let started = Date()
        let id = request.operationID
        do {
            let result = try await run(request, progress: progress, started: started)
            await logger.info("Signing completed: \(result.outputURL.lastPathComponent) (\(result.sizeBytes) bytes, SHA-256 \(result.sha256.prefix(12))…).", operationID: id)
            progress(SigningProgress(operationID: id, stage: .completed, progress: 1.0, message: "Signing completed."))
            return result
        } catch {
            await logger.logError(error, operationID: id, context: "SigningEngine")
            progress(SigningProgress(operationID: id, stage: .failed, progress: 0, message: error.localizedDescription))
            throw error
        }
    }

    private func run(_ request: SigningRequest,
                     progress: @escaping @Sendable (SigningProgress) -> Void,
                     started: Date) async throws -> SignedResult {
        let id = request.operationID
        let config = request.configuration
        func report(_ stage: SigningStage, _ value: Double, _ message: String) async {
            await logger.info("Signing stage \(stage.rawValue): \(message)", operationID: id)
            progress(SigningProgress(operationID: id, stage: stage, progress: value, message: message))
        }
        func checkCancelled() throws {
            if cancelledOperations.contains(id) || Task.isCancelled {
                throw AppError.signing(.cancelled)
            }
        }

        // 1. prepare
        await report(.preparing, 0.05, "Preparing the IPA…")
        try checkCancelled()
        guard FileManager.default.fileExists(atPath: request.sourceURL.path) else {
            throw AppError.ipa(.fileNotFound(path: request.sourceURL.path))
        }
        guard request.sourceURL.pathExtension.lowercased() == "ipa" else {
            throw AppError.ipa(.notAnIPA(request.sourceURL))
        }
        guard (try fileSystem.fileSize(at: request.sourceURL)) > 0 else {
            throw AppError.ipa(.invalidZIP("IPA file is empty."))
        }
        let workspace = try fileSystem.createTempDirectory(named: "sign-\(id.uuidString)")
        workspaces[id] = workspace
        defer {
            fileSystem.cleanupTempDirectory(workspace)
            workspaces[id] = nil
        }
        _ = try archive.extractAll(from: request.sourceURL, to: workspace)
        let payload = workspace.appendingPathComponent("Payload", isDirectory: true)
        let appURLs = try FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "app" }
        guard appURLs.count == 1, let appURL = appURLs.first else {
            if appURLs.isEmpty { throw AppError.ipa(.noAppBundleFound) }
            throw AppError.ipa(.multipleAppsFound(count: appURLs.count))
        }

        // 2. validate
        await report(.validating, 0.15, "Validating the app and the signing identity…")
        try checkCancelled()
        let appInfo = try await ipaEngine.inspect(ipaURL: request.sourceURL)
        guard BundleIdentifierValidator.isValid(config.bundleIdentifier) else {
            throw AppError.validation(.invalidBundleIdentifier(config.bundleIdentifier))
        }
        let certificate: CertificateModel?
        let profile: ProvisioningModel?
        if config.doAdhocSigning {
            certificate = nil
            profile = nil
        } else {
            guard let certificateID = config.certificateID,
                  let resolved = await certificateResolver?(certificateID) else {
                throw AppError.signing(.invalidCertificate(reason: "No certificate was selected."))
            }
            certificate = resolved
            if let profileID = config.provisioningProfileID {
                profile = await provisioningResolver?(profileID)
                guard let profile else {
                    throw AppError.signing(.missingProvisioningProfile)
                }
            } else {
                profile = nil
            }
            if let certificate, let profile {
                try await certificateEngine.validatePair(certificate: certificate, profile: profile)
            }
            if let profile {
                guard provisioningEngine.allows(bundleID: config.bundleIdentifier, profile: profile) else {
                    throw AppError.signing(.bundleIdentifierMismatch(
                        expected: profile.appIdentifier, found: config.bundleIdentifier))
                }
                if let certTeam = certificate?.teamIdentifier, !certTeam.isEmpty,
                   certTeam != profile.teamIdentifier {
                    throw AppError.signing(.teamIdentifierMismatch(expected: profile.teamIdentifier, found: certTeam))
                }
            } else {
                throw AppError.signing(.missingProvisioningProfile)
            }
        }
        // Custom entitlements: every requested key must exist in the
        // profile, and application-identifier must match the profile.
        if let entitlementsURL = config.entitlementsURL, let profile {
            let requested = try readEntitlements(at: entitlementsURL)
            for key in requested.keys where profile.entitlements[key] == nil {
                throw AppError.signing(.unsupportedEntitlement(key: key))
            }
            if let appID = requested["application-identifier"] as? String, appID != profile.appIdentifier {
                throw AppError.signing(.bundleIdentifierMismatch(expected: profile.appIdentifier, found: appID))
            }
        }
        // Executable pre-checks: arm64, not encrypted, room for a
        // code-signature load command when none exists yet.
        let executableURL = appURL.appendingPathComponent(appInfo.executableName)
        let executableWindow = try readPrefix(of: executableURL, maxBytes: IPAEngine.executableInspectionWindow)
        guard (try MachOEngine.architectures(of: executableWindow)).contains(where: { $0.isArm64 }) else {
            throw AppError.ipa(.unsupportedArchitecture("No arm64 slice in the executable."))
        }
        if try MachOEngine.isEncrypted(data: executableWindow) {
            throw AppError.signing(.unsupportedArchitecture(
                "The executable is encrypted (App Store binary) and cannot be re-signed."))
        }
        let hasSignature = try MachOEngine.hasCodeSignature(data: executableWindow)
        if !hasSignature {
            let free = try MachOEngine.codeSignatureFreeSpace(data: executableWindow)
            guard let free, free >= 16 else {
                throw AppError.signing(.signingFailed(reason:
                    "Stage validate: executable “\(appInfo.executableName)” has \(free.map(String.init) ?? "unknown") free bytes for a code-signature load command; at least 16 are required."))
            }
        }

        // 3. expiry re-check, immediately before signing
        if let certificate, let expiration = certificate.expirationDate, expiration < Date() {
            throw AppError.certificate(.expired(expirationDate: expiration))
        }
        if let profile, let expiration = profile.expirationDate, expiration < Date() {
            throw AppError.certificate(.provisioningExpired(expirationDate: expiration))
        }

        // 4. P12 password early check (non-adhoc only)
        var p12Path: String?
        var p12Password: String?
        var provisionPath: String?
        if let certificate, !config.doAdhocSigning {
            guard let p12URL = certificate.fileURL else {
                throw AppError.signing(.invalidCertificate(reason: "The certificate has no stored P12 file."))
            }
            p12Path = p12URL.path
            let password = await passwordResolver?(certificate.id) ?? ""
            p12Password = password
            try checkP12Password(p12URL: p12URL, password: password)
            provisionPath = profile?.fileURL?.path
        }

        // 5. edit Info.plist + strip old signature / profile
        await report(.removingSignature, 0.25, "Updating the app bundle…")
        try checkCancelled()
        try editInfoPlist(at: appURL, config: config)
        if config.removeOriginalSignature {
            let codeSignature = appURL.appendingPathComponent("_CodeSignature", isDirectory: true)
            if FileManager.default.fileExists(atPath: codeSignature.path) {
                try fileSystem.delete(at: codeSignature)
            }
        }
        if config.removeProvisioning {
            let embedded = appURL.appendingPathComponent("embedded.mobileprovision")
            if FileManager.default.fileExists(atPath: embedded.path) {
                try fileSystem.delete(at: embedded)
            }
        }

        // 6. nested signing, deepest-first (frameworks + appex only)
        await report(.signing, 0.35, "Signing nested bundles…")
        let nested = nestedSigningTargets(in: appURL)
        for (index, target) in nested.enumerated() {
            try checkCancelled()
            if target.pathExtension == "appex" {
                try repointAppexBundleID(at: target, oldMainID: appInfo.bundleIdentifier, newMainID: config.bundleIdentifier)
            }
            do {
                try await adapter.sign(appPath: target.path, provisionPath: provisionPath, p12Path: p12Path,
                                       p12Password: p12Password, entitlementsPath: nil,
                                       bundleIdentifier: nil, bundleName: nil, bundleVersion: nil,
                                       adhoc: config.doAdhocSigning)
            } catch {
                throw AppError.signing(.signingFailed(reason:
                    "Stage signing-nested: file “\(target.lastPathComponent)”: \(error.localizedDescription)"))
            }
            await report(.signing, 0.35 + 0.25 * Double(index + 1) / Double(max(nested.count, 1)),
                   "Signed \(target.lastPathComponent)…")
        }

        // 7. main sign
        await report(.signing, 0.65, "Signing the app…")
        try checkCancelled()
        if !config.doAdhocSigning, !config.removeProvisioning, let profileFile = profile?.fileURL {
            let embedded = appURL.appendingPathComponent("embedded.mobileprovision")
            if FileManager.default.fileExists(atPath: embedded.path) {
                try fileSystem.delete(at: embedded)
            }
            try FileManager.default.copyItem(at: profileFile, to: embedded)
        }
        do {
            try await adapter.sign(appPath: appURL.path, provisionPath: provisionPath, p12Path: p12Path,
                                   p12Password: p12Password,
                                   entitlementsPath: config.entitlementsURL?.path,
                                   bundleIdentifier: config.bundleIdentifier,
                                   bundleName: config.displayName,
                                   bundleVersion: config.version,
                                   adhoc: config.doAdhocSigning)
        } catch {
            throw AppError.signing(.signingFailed(reason:
                "Stage signing: file “\(appURL.lastPathComponent)”: \(error.localizedDescription)"))
        }

        // 8. verify (when enabled; the use case verifies unconditionally too)
        if config.verifyAfterSigning {
            await report(.verifying, 0.8, "Verifying the signature…")
            try checkCancelled()
            let stagingVerify = try package(workspace: workspace, outputURL: stagingURL(for: id))
            let report = try await verificationEngine.verify(
                signedIPAURL: stagingVerify, expectedBundleIdentifier: config.bundleIdentifier,
                expectProfile: !config.doAdhocSigning && !config.removeProvisioning)
            guard report.passed else {
                try? FileManager.default.removeItem(at: stagingVerify)
                throw AppError.signing(.verificationFailed(reason: report.failures.joined(separator: "; ")))
            }
            try moveOutput(from: stagingVerify, to: request.outputURL)
        } else {
            // No verification requested: still package, then the use
            // case verifies independently before recording success.
            await report(.packaging, 0.9, "Packaging the signed IPA…")
            let staging = try package(workspace: workspace, outputURL: stagingURL(for: id))
            try moveOutput(from: staging, to: request.outputURL)
        }

        // 9. prove the output, then report success
        let size = try fileSystem.fileSize(at: request.outputURL)
        guard size > 0 else {
            throw AppError.signing(.packagingFailed(reason: "The signed IPA at the output path is empty."))
        }
        let sha = try sha256Hex(of: request.outputURL)
        return SignedResult(outputURL: request.outputURL, sha256: sha, sizeBytes: size,
                            bundleIdentifier: config.bundleIdentifier,
                            duration: Date().timeIntervalSince(started))
    }

    // MARK: - Verification / cancel / cleanup

    public func verify(_ signedURL: URL, bundleIdentifier: String, expectProfile: Bool) async throws -> VerificationReport {
        try await verificationEngine.verify(signedIPAURL: signedURL,
                                            expectedBundleIdentifier: bundleIdentifier,
                                            expectProfile: expectProfile)
    }

    public func cancel(operationID: UUID) async {
        cancelledOperations.insert(operationID)
    }

    public func cleanup(operationID: UUID) async {
        cancelledOperations.remove(operationID)
        if let workspace = workspaces[operationID] {
            fileSystem.cleanupTempDirectory(workspace)
            workspaces[operationID] = nil
        }
    }

    // MARK: - Helpers

    private func stagingURL(for operationID: UUID) throws -> URL {
        try fileSystem.folder(.temp).appendingPathComponent("\(operationID.uuidString).ipa")
    }

    /// Archives the workspace (which contains `Payload/…`) into the
    /// staging IPA, then moves it to the final output, replacing any
    /// previous file there. The output must exist afterwards.
    private func package(workspace: URL, outputURL: URL) throws -> URL {
        try archive.createArchive(fromDirectory: workspace, to: outputURL)
        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            throw AppError.signing(.packagingFailed(reason: "The packaged IPA was not created."))
        }
        return outputURL
    }

    private func moveOutput(from staging: URL, to output: URL) throws {
        if FileManager.default.fileExists(atPath: output.path) {
            try FileManager.default.removeItem(at: output)
        }
        do {
            try fileSystem.move(from: staging, to: output)
        } catch {
            throw AppError.signing(.packagingFailed(reason: error.localizedDescription))
        }
    }

    private func readPrefix(of url: URL, maxBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maxBytes) else {
            throw AppError.ipa(.unreadable(path: url.path))
        }
        return data
    }

    private func readEntitlements(at url: URL) throws -> [String: Any] {
        let data = try fileSystem.readData(at: url)
        do {
            let object = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let dict = object as? [String: Any] else {
                throw AppError.ipa(.invalidEntitlements("Entitlements file is not a dictionary."))
            }
            return dict
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError.ipa(.invalidEntitlements(error.localizedDescription))
        }
    }

    private func editInfoPlist(at appURL: URL, config: SigningConfiguration) throws {
        let plistURL = appURL.appendingPathComponent("Info.plist")
        let data = try fileSystem.readData(at: plistURL)
        var plist: [String: Any]
        do {
            let object = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let dict = object as? [String: Any] else {
                throw AppError.ipa(.invalidInfoPlist(reason: "Info.plist is not a dictionary."))
            }
            plist = dict
        } catch let error as AppError {
            throw error
        } catch {
            throw AppError.ipa(.invalidInfoPlist(reason: error.localizedDescription))
        }
        plist["CFBundleIdentifier"] = config.bundleIdentifier
        if let displayName = config.displayName {
            plist["CFBundleDisplayName"] = displayName
            plist["CFBundleName"] = displayName
        }
        if let version = config.version {
            plist["CFBundleShortVersionString"] = version
        }
        let newData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try fileSystem.writeAtomically(newData, to: plistURL)
    }

    /// Nested signing targets, deepest-first: frameworks inside each
    /// `.appex` under `PlugIns/`, then the `.appex` itself, then
    /// top-level `Frameworks/*.framework`.
    private func nestedSigningTargets(in appURL: URL) -> [URL] {
        let fileManager = FileManager.default
        var targets: [URL] = []
        let plugIns = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        if let appexURLs = try? fileManager.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "appex" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            for appex in appexURLs {
                let frameworks = appex.appendingPathComponent("Frameworks", isDirectory: true)
                if let nested = try? fileManager.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)
                    .filter({ $0.pathExtension == "framework" })
                    .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    targets.append(contentsOf: nested)
                }
                targets.append(appex)
            }
        }
        let frameworks = appURL.appendingPathComponent("Frameworks", isDirectory: true)
        if let top = try? fileManager.contentsOfDirectory(at: frameworks, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "framework" })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            targets.append(contentsOf: top)
        }
        return targets
    }

    /// Re-points an `.appex` bundle id under the new main id when it
    /// was nested under the old main id (`oldMain.suffix` →
    /// `newMain.suffix`). Leaves any other id untouched.
    private func repointAppexBundleID(at appexURL: URL, oldMainID: String, newMainID: String) throws {
        let plistURL = appexURL.appendingPathComponent("Info.plist")
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return }
        let data = try fileSystem.readData(at: plistURL)
        guard var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let current = plist["CFBundleIdentifier"] as? String else { return }
        let prefix = oldMainID + "."
        guard current.hasPrefix(prefix) else { return }
        plist["CFBundleIdentifier"] = newMainID + current.dropFirst(oldMainID.count)
        let newData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try fileSystem.writeAtomically(newData, to: plistURL)
    }

    /// Early password check: the bridge would fail late with a bare
    /// code, so a wrong P12 password is caught here with the typed
    /// error. The password is a transient local — never logged or
    /// stored. `SecPKCS12Import` re-reads the file; the bridge reads
    /// it again at sign time.
    private func checkP12Password(p12URL: URL, password: String) throws {
        let data = try fileSystem.readData(at: p12URL)
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(data as CFData, options, &items)
        switch status {
        case errSecSuccess:
            return
        case errSecAuthFailed:
            throw AppError.signing(.invalidPassword)
        default:
            throw AppError.signing(.invalidCertificate(reason: "The P12 file could not be read (OSStatus \(status))."))
        }
    }

    private func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
