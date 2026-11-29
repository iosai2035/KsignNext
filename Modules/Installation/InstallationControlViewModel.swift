import Foundation

/// Installation control state (contract §C). The screen works in
/// two modes: from Settings it shows the server + identity state
/// (and lets the user pick an IPA to serve); from a signing result
/// it arrives with a pending IPA + destination and starts the
/// server for it at once.
///
/// Rotating the TLS identity while the server runs also stops the
/// server: the running listener was built with the old identity,
/// and serving on with a rotated identity would keep old QR codes
/// and links working past their invalidation.
@MainActor
final class InstallationControlViewModel: ObservableObject {
    @Published var isServing = false
    @Published var loopbackURL: URL?
    @Published var lanURL: URL?
    @Published var fingerprint: String?
    @Published var lanIP: String?
    @Published var lanIPChanged = false
    @Published var session: InstallationSession?
    @Published var sourceIPA: URL?
    @Published var errorMessage: String?
    @Published var noticeMessage: String?

    private let container: DependencyContainer

    var hasLAN: Bool { lanIP != nil }

    /// The fingerprint grouped in fours, for readability when the
    /// user compares it with the browser's fingerprint.
    var groupedFingerprint: String? {
        guard let fingerprint else { return nil }
        var grouped = ""
        for (index, character) in fingerprint.enumerated() {
            if index > 0, index % 4 == 0 { grouped.append(" ") }
            grouped.append(character)
        }
        return grouped
    }

    init(container: DependencyContainer) {
        self.container = container
    }

    func refresh() async {
        do {
            let tls = try container.resolveTLSIdentityService()
            fingerprint = tls.storedFingerprint()
            lanIP = TLSIdentityService.lanIPv4Address()
        } catch {
            errorMessage = error.localizedDescription
        }
        let engine: InstallationEngineProtocol
        do {
            engine = try container.resolveInstallationEngine()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        isServing = engine.isServing
        loopbackURL = engine.servedLoopbackBaseURL
        lanURL = engine.servedLANBaseURL
        if let host = session?.lanBaseURL?.host, let currentLAN = lanIP {
            lanIPChanged = host != currentLAN
        } else {
            lanIPChanged = false
        }
    }

    /// Starts the server for one IPA (its bundle id / version /
    /// title come from inspecting the file itself).
    func prepare(ipaURL: URL, destination: InstallDestination) async {
        sourceIPA = ipaURL
        errorMessage = nil
        noticeMessage = nil
        do {
            let info = try await container.resolveIPAEngine().inspect(ipaURL: ipaURL)
            let engine = try container.resolveInstallationEngine()
            let session = try await engine.prepareInstall(
                ipaURL: ipaURL, bundleIdentifier: info.bundleIdentifier, bundleVersion: info.version,
                title: info.displayName, destination: destination,
                displayImageURL: nil, fullSizeImageURL: nil, timeout: 600)
            self.session = session
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
            await refresh()
        }
    }

    func stop() async {
        do {
            try await container.resolveInstallationEngine().stopServing()
        } catch {
            errorMessage = error.localizedDescription
        }
        session = nil
        await refresh()
    }

    func rotateIdentity() async {
        errorMessage = nil
        do {
            let tls = try container.resolveTLSIdentityService()
            let identity = try await tls.rotateIdentity()
            fingerprint = identity.fingerprintSHA256
            noticeMessage = Loc.string("install.reset.done")
            if isServing {
                await stop()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }
}
