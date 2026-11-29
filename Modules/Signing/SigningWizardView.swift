import SwiftUI
import UniformTypeIdentifiers

/// Signing wizard (contract §C): five steps — IPA → identity →
/// options → signing → result. Every step's Continue is gated on
/// real validation; the result step's install buttons hand the
/// signed IPA to the install control through the coordinator, and
/// Share opens the system share sheet for the signed file. There
/// is no dead step: every button does something real.
struct SigningWizardView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @StateObject private var viewModel: SigningWizardViewModel
    @State private var showImporter = false
    @State private var showShareSheet = false

    init(container: DependencyContainer, sourceURL: URL? = nil) {
        _viewModel = StateObject(wrappedValue: SigningWizardViewModel(container: container, sourceURL: sourceURL))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                stepIndicator
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Spacing.lg) {
                        switch viewModel.step {
                        case .ipa: ipaStep
                        case .identity: identityStep
                        case .options: optionsStep
                        case .signing: signingStep
                        case .result: resultStep
                        }
                    }
                    .padding()
                }
                bottomBar
            }
            .navigationTitle(Loc.string("sign.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(Loc.string("common.close")) { coordinator.showSigningWizard = false }
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.init(filenameExtension: "ipa") ?? .data]) { result in
                switch result {
                case .success(let url):
                    Task { await viewModel.inspect(sourceURL: url) }
                case .failure(let error):
                    viewModel.errorMessage = error.localizedDescription
                }
            }
            .sheet(isPresented: $showShareSheet) {
                if let result = viewModel.result {
                    ShareSheet(items: [result.outputURL])
                }
            }
            .task { await viewModel.load() }
        }
    }

    // MARK: - Step indicator

    private var stepIndicator: some View {
        HStack(spacing: DS.Spacing.sm) {
            ForEach(SigningWizardViewModel.Step.allCases, id: \.self) { step in
                VStack(spacing: DS.Spacing.xxs) {
                    Circle()
                        .fill(step.rawValue <= viewModel.step.rawValue
                              ? DS.ColorPalette.accentBrand : Color.secondary.opacity(0.3))
                        .frame(width: 10, height: 10)
                    Text(Loc.string(step.titleKey))
                        .font(.caption2)
                        .foregroundStyle(step == viewModel.step ? .primary : .secondary)
                }
            }
        }
        .padding(.vertical, DS.Spacing.sm)
        .padding(.horizontal)
    }

    // MARK: - Step 1: IPA

    private var ipaStep: some View {
        Group {
            if let url = viewModel.sourceURL, let info = viewModel.appInfo {
                VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                    Text(url.lastPathComponent).font(.headline)
                    Text(Loc.string("sign.ipa.bundle", info.bundleIdentifier)).font(.subheadline).foregroundStyle(.secondary)
                    Text("\(info.displayName) · \(info.version) (\(info.build))").font(.subheadline).foregroundStyle(.secondary)
                    if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber {
                        Text(Loc.string("sign.ipa.size", ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file)))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if info.hasCodeSignature {
                        Text(Loc.string("sign.options.removeSignature")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button(Loc.string("sign.ipa.change")) { showImporter = true }
            } else if let error = viewModel.inspectError {
                Text(error).foregroundStyle(.red)
                Button(Loc.string("sign.pick.ipa")) { showImporter = true }
            } else {
                Text(Loc.string("sign.ipa.none")).foregroundStyle(.secondary)
                Button(Loc.string("sign.pick.ipa")) { showImporter = true }
            }
            if let error = viewModel.errorMessage {
                Text(error).foregroundStyle(.red).font(.caption)
            }
        }
    }

    // MARK: - Step 2: identity

    private var identityStep: some View {
        Group {
            Toggle(Loc.string("sign.identity.adhoc"), isOn: $viewModel.adhoc)
            if viewModel.adhoc {
                Text(Loc.string("sign.identity.adhoc.note")).font(.caption).foregroundStyle(.secondary)
            } else {
                Picker(Loc.string("sign.identity.certificate"), selection: $viewModel.selectedCertificateID) {
                    Text(Loc.string("sign.identity.none")).tag(UUID?.none)
                    ForEach(viewModel.certificates) { certificate in
                        Text(certificate.name).tag(Optional(certificate.id))
                    }
                }
                .pickerStyle(.menu)
                if viewModel.certificates.isEmpty {
                    Text(Loc.string("sign.identity.nocert")).font(.caption).foregroundStyle(.secondary)
                }
                Picker(Loc.string("sign.identity.profile"), selection: $viewModel.selectedProfileID) {
                    Text(Loc.string("sign.identity.none")).tag(UUID?.none)
                    ForEach(viewModel.profiles) { profile in
                        Text(profile.name).tag(Optional(profile.id))
                    }
                }
                .pickerStyle(.menu)
                if viewModel.profiles.isEmpty {
                    Text(Loc.string("sign.identity.noprofile")).font(.caption).foregroundStyle(.secondary)
                }
                if let certificate = viewModel.selectedCertificate, certificate.isExpired {
                    Text(Loc.string("sign.identity.expired.cert")).foregroundStyle(.red).font(.caption)
                }
                if let profile = viewModel.selectedProfile, profile.isExpired {
                    Text(Loc.string("sign.identity.expired.profile")).foregroundStyle(.red).font(.caption)
                }
            }
            if let validationError = viewModel.validationError {
                Text(validationError).foregroundStyle(.red).font(.caption)
            } else {
                Text(Loc.string("sign.validation.ok")).foregroundStyle(.green).font(.caption)
            }
        }
    }

    // MARK: - Step 3: options

    private var optionsStep: some View {
        Group {
            TextField(Loc.string("sign.options.bundleid"), text: $viewModel.bundleIdentifier)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField(Loc.string("sign.options.displayname"), text: $viewModel.displayName)
            TextField(Loc.string("sign.options.version"), text: $viewModel.version)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Toggle(Loc.string("sign.options.removeSignature"), isOn: $viewModel.removeOriginalSignature)
            Toggle(Loc.string("sign.options.verify"), isOn: $viewModel.verifyAfterSigning)
            if !BundleIdentifierValidator.isValid(viewModel.bundleIdentifier) {
                Text(Loc.string("sign.error.bundleid")).foregroundStyle(.red).font(.caption)
            }
        }
    }

    // MARK: - Step 4: signing

    private var signingStep: some View {
        Group {
            Text(Loc.string("sign.progress.title")).font(.headline)
            if let progress = viewModel.progress {
                ProgressView(value: progress.progress)
                Text(progress.message).font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Button(Loc.string("sign.action.cancel"), role: .destructive) {
                viewModel.cancelSigning()
            }
        }
    }

    // MARK: - Step 5: result

    private var resultStep: some View {
        Group {
            if let result = viewModel.result {
                Text(Loc.string("sign.result.title")).font(.headline).foregroundStyle(.green)
                Text(Loc.string("sign.result.path", result.outputURL.path)).font(.caption).foregroundStyle(.secondary)
                Text(Loc.string("sign.result.size", ByteCountFormatter.string(fromByteCount: result.sizeBytes, countStyle: .file))).font(.subheadline)
                Text(Loc.string("sign.result.sha", result.sha256)).font(.caption).textSelection(.enabled)
                Button(Loc.string("sign.result.install.this")) {
                    coordinator.openInstallation(for: result.outputURL, destination: .thisDevice)
                }
                Button(Loc.string("sign.result.install.other")) {
                    coordinator.openInstallation(for: result.outputURL, destination: .anotherDevice)
                }
                Button(Loc.string("sign.result.share")) { showShareSheet = true }
            } else if let error = viewModel.errorMessage {
                Text(Loc.string("sign.result.failed")).font(.headline).foregroundStyle(.red)
                Text(error).font(.subheadline)
                Button(Loc.string("sign.result.retry")) { viewModel.retry() }
            } else {
                Text(Loc.string("sign.result.failed")).font(.headline).foregroundStyle(.red)
                Button(Loc.string("sign.result.retry")) { viewModel.retry() }
            }
        }
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        HStack {
            if viewModel.step != .ipa && viewModel.step != .signing && viewModel.step != .result {
                Button(Loc.string("sign.action.back")) {
                    viewModel.step = SigningWizardViewModel.Step(rawValue: viewModel.step.rawValue - 1) ?? .ipa
                }
            }
            Spacer()
            switch viewModel.step {
            case .ipa:
                Button(Loc.string("sign.action.continue")) { viewModel.step = .identity }
                    .disabled(!viewModel.canContinueFromIPA)
            case .identity:
                Button(Loc.string("sign.action.continue")) { viewModel.step = .options }
                    .disabled(!viewModel.canContinueFromIdentity)
            case .options:
                Button(Loc.string("sign.action.sign")) { viewModel.sign() }
                    .disabled(!viewModel.canSign)
            case .signing:
                EmptyView()
            case .result:
                Button(Loc.string("sign.result.done")) { coordinator.showSigningWizard = false }
            }
        }
        .padding()
    }
}
