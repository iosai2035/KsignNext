import SwiftUI
import UniformTypeIdentifiers

/// Applications tab (contract §C.1 — documented exception).
/// Honest Phase 1 empty state, one line, no buttons: the engines
/// land in Phases 3–4, so there is nothing to show and nothing fake
/// to tap. Phase 2 adds one real action: "Sign an IPA" opens the
/// signing wizard with the picked file.
struct ApplicationsView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @State private var showImporter = false

    var body: some View {
        VStack {
            Spacer()
            Text(Loc.string("apps.phase3"))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding()
                .accessibilityLabel(Loc.string("apps.phase3"))
            Button(Loc.string("apps.sign")) {
                showImporter = true
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel(Loc.string("apps.sign"))
            Spacer()
        }
        .navigationTitle(Loc.string("tab.applications"))
        .dsLargeTitle()
        .dsSideMenuButton()
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.init(filenameExtension: "ipa") ?? .data]) { result in
            switch result {
            case .success(let url):
                coordinator.openSigningWizard(sourceURL: url)
            case .failure(let error):
                coordinator.showErrorMessage(error.localizedDescription)
            }
        }
    }
}
