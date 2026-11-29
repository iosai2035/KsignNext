import Foundation

/// Signing wizard state (contract §C). Steps: IPA → identity →
/// options → signing → result. Every step's Continue is gated on
/// real validation; the result step's install buttons hand the
/// signed IPA to the install control through the coordinator.
///
/// Cancel works through Task cancellation: the sign task is held
/// here, and cancelling it trips the engine's stage-boundary
/// `Task.checkCancellation()` checks, so the operation aborts, the
/// workspace is deleted, and no output file is left behind.
@MainActor
final class SigningWizardViewModel: ObservableObject {
    enum Step: Int, CaseIterable {
        case ipa, identity, options, signing, result
        var titleKey: String {
            switch self {
            case .ipa: return "sign.step.ipa"
            case .identity: return "sign.step.identity"
            case .options: return "sign.step.options"
            case .signing: return "sign.step.signing"
            case .result: return "sign.step.result"
            }
        }
    }

    @Published var step: Step = .ipa
    @Published var sourceURL: URL?
    @Published var appInfo: AppInfo?
    @Published var inspectError: String?
    @Published var certificates: [CertificateModel] = []
    @Published var profiles: [ProvisioningModel] = []
    @Published var selectedCertificateID: UUID?
    @Published var selectedProfileID: UUID?
    @Published var adhoc = false
    @Published var bundleIdentifier = ""
    @Published var displayName = ""
    @Published var version = ""
    @Published var removeOriginalSignature = true
    @Published var verifyAfterSigning = true
    @Published var isSigning = false
    @Published var progress: SigningProgress?
    @Published var result: SignedResult?
    @Published var errorMessage: String?

    private let container: DependencyContainer
    private var signingTask: Task<Void, Never>?

    var selectedCertificate: CertificateModel? {
        certificates.first(where: { $0.id == selectedCertificateID })
    }
    var selectedProfile: ProvisioningModel? {
        profiles.first(where: { $0.id == selectedProfileID })
    }

    /// The live validation line for the identity step. `nil` means
    /// "ready to sign" (the view shows the ready string instead).
    var validationError: String? {
        if adhoc { return nil }
        guard let certificate = selectedCertificate, let profile = selectedProfile else {
            return Loc.string("sign.validation.select")
        }
        if certificate.isExpired { return Loc.string("sign.identity.expired.cert") }
        if profile.isExpired { return Loc.string("sign.identity.expired.profile") }
        if let certTeam = certificate.teamIdentifier, !certTeam.isEmpty, certTeam != profile.teamIdentifier {
            return Loc.string("sign.validation.team")
        }
        if !profile.allows(bundleID: bundleIdentifier) {
            return Loc.string("sign.validation.coverage", bundleIdentifier)
        }
        return nil
    }

    var canContinueFromIPA: Bool { sourceURL != nil && appInfo != nil }
    var canContinueFromIdentity: Bool { validationError == nil }
    var canSign: Bool {
        BundleIdentifierValidator.isValid(bundleIdentifier) && validationError == nil
    }

    init(container: DependencyContainer, sourceURL: URL? = nil) {
        self.container = container
        self.sourceURL = sourceURL
    }

    func load() async {
        await refreshIdentityLists()
        if let sourceURL { await inspect(sourceURL: sourceURL) }
    }

    func refreshIdentityLists() async {
        do {
            certificates = try await container.resolveCertificateRepository().fetchAll()
            profiles = try await container.resolveProvisioningProfileRepository().fetchAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func inspect(sourceURL: URL) async {
        self.sourceURL = sourceURL
        appInfo = nil
        inspectError = nil
        // Picker URLs are security-scoped; hold access across the read.
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        do {
            let info = try await container.resolveIPAEngine().inspect(ipaURL: sourceURL)
            appInfo = info
            bundleIdentifier = info.bundleIdentifier
            displayName = info.displayName
            version = info.version
        } catch {
            inspectError = error.localizedDescription
        }
    }

    func sign() {
        guard let sourceURL, canSign, !isSigning else { return }
        let configuration = SigningConfiguration(
            bundleIdentifier: bundleIdentifier,
            displayName: displayName.isEmpty ? nil : displayName,
            version: version.isEmpty ? nil : version,
            certificateID: adhoc ? nil : selectedCertificateID,
            provisioningProfileID: adhoc ? nil : selectedProfileID,
            doAdhocSigning: adhoc,
            removeOriginalSignature: removeOriginalSignature,
            verifyAfterSigning: verifyAfterSigning)
        isSigning = true
        progress = nil
        result = nil
        errorMessage = nil
        step = .signing
        signingTask = Task { [weak self] in
            guard let self else { return }
            // Picker URLs are security-scoped; hold access for the
            // whole sign (workspace URLs return false and need no stop).
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
            do {
                let useCase = try self.container.makeSignApplicationUseCase()
                let result = try await useCase.execute(
                    sourceURL: sourceURL, configuration: configuration,
                    progress: { [weak self] update in
                        Task { @MainActor [weak self] in self?.progress = update }
                    })
                await MainActor.run {
                    self.result = result
                    self.isSigning = false
                    self.step = .result
                }
            } catch {
                await MainActor.run {
                    self.isSigning = false
                    if error is CancellationError
                        || (error as? AppError) == AppError.signing(.cancelled)
                        || (error as? AppError) == AppError.cancelled {
                        // Cancelled: back to options, no error shown.
                        self.step = .options
                    } else {
                        self.errorMessage = error.localizedDescription
                        self.step = .result
                    }
                }
            }
        }
    }

    func cancelSigning() {
        signingTask?.cancel()
        signingTask = nil
    }

    func retry() {
        errorMessage = nil
        result = nil
        progress = nil
        step = .options
    }
}
