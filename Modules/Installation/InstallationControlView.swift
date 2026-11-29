import SwiftUI
import UniformTypeIdentifiers

/// Installation server control (contract §C): server state, the
/// loopback / LAN URLs, the TLS fingerprint (grouped, for comparison
/// with the browser's fingerprint on the other device), the QR code
/// and the install link, Start/Stop per destination, and TLS
/// identity reset. When the server is not running, the screen still
/// shows the fingerprint + identity state — the identity exists
/// independently of the server.
///
/// Reached from Settings (pick an IPA to serve) or from a signing
/// result (the coordinator's pending install starts at once).
struct InstallationControlView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @StateObject private var viewModel: InstallationControlViewModel
    @State private var showImporter = false
    @State private var showResetConfirm = false

    init(container: DependencyContainer) {
        _viewModel = StateObject(wrappedValue: InstallationControlViewModel(container: container))
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Text(Loc.string("install.title"))
                    Spacer()
                    Text(viewModel.isServing ? Loc.string("install.running") : Loc.string("install.stopped"))
                        .foregroundStyle(viewModel.isServing ? .green : .secondary)
                }
                if let loopback = viewModel.loopbackURL {
                    Text(Loc.string("install.loopback", loopback.absoluteString))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let lan = viewModel.lanURL {
                    Text(Loc.string("install.lan", lan.absoluteString))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !viewModel.hasLAN {
                    Text(Loc.string("install.lan.none"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section(Loc.string("install.fingerprint")) {
                if let fingerprint = viewModel.groupedFingerprint {
                    Text(fingerprint).font(.caption).textSelection(.enabled)
                } else {
                    Text(Loc.string("install.fingerprint.none"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let session = viewModel.session {
                Section(Loc.string("install.qr.title")) {
                    QRCodeImage(text: session.installURL.absoluteString)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Link(Loc.string("install.url.title"), destination: session.installURL)
                    Text(Loc.string("install.expires", session.expiresAt.formatted(date: .omitted, time: .shortened)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Text(Loc.string("install.warning.cert"))
                        .font(.caption).foregroundStyle(.secondary)
                    if viewModel.lanIPChanged {
                        Text(Loc.string("install.warning.lanip"))
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            Section {
                if let ipa = viewModel.sourceIPA {
                    Text(ipa.lastPathComponent).font(.subheadline)
                } else {
                    Text(Loc.string("install.ipa.none")).font(.caption).foregroundStyle(.secondary)
                    Button(Loc.string("install.choose.ipa")) { showImporter = true }
                }
                if viewModel.isServing {
                    Button(Loc.string("install.stop"), role: .destructive) {
                        Task { await viewModel.stop() }
                    }
                } else {
                    Button(Loc.string("install.start.this")) {
                        if let ipa = viewModel.sourceIPA {
                            Task { await viewModel.prepare(ipaURL: ipa, destination: .thisDevice) }
                        } else { showImporter = true }
                    }
                    .disabled(viewModel.sourceIPA == nil)
                    Button(Loc.string("install.start.other")) {
                        if let ipa = viewModel.sourceIPA {
                            Task { await viewModel.prepare(ipaURL: ipa, destination: .anotherDevice) }
                        } else { showImporter = true }
                    }
                    .disabled(viewModel.sourceIPA == nil || !viewModel.hasLAN)
                    if viewModel.sourceIPA == nil {
                        Text(Loc.string("install.ipa.none")).font(.caption).foregroundStyle(.secondary)
                    } else if !viewModel.hasLAN {
                        Text(Loc.string("install.error.nolan")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Button(Loc.string("install.reset"), role: .destructive) { showResetConfirm = true }
            }
            if let notice = viewModel.noticeMessage {
                Section { Text(notice).font(.caption).foregroundStyle(.green) }
            }
            if let error = viewModel.errorMessage {
                Section { Text(error).font(.caption).foregroundStyle(.red) }
            }
        }
        .navigationTitle(Loc.string("install.title"))
        .dsSideMenuButton()
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.init(filenameExtension: "ipa") ?? .data]) { result in
            switch result {
            case .success(let url):
                viewModel.sourceIPA = url
            case .failure(let error):
                viewModel.errorMessage = error.localizedDescription
            }
        }
        .alert(Loc.string("install.reset"), isPresented: $showResetConfirm) {
            Button(Loc.string("install.reset"), role: .destructive) {
                Task { await viewModel.rotateIdentity() }
            }
            Button(Loc.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(Loc.string("install.reset.confirm"))
        }
        .task {
            await viewModel.refresh()
            if let pending = coordinator.pendingInstall {
                coordinator.pendingInstall = nil
                await viewModel.prepare(ipaURL: pending.ipaURL, destination: pending.destination)
            }
        }
    }
}
