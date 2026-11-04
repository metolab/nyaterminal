import DesignSystem
import Foundation
import SwiftUI

/// The open source software in the app, and the notices its licences ask a binary to carry (libssh2's BSD licence, OpenSSL's Apache
/// licence, and the MIT ones). The text is `Resources/Acknowledgements.txt`, made from each project's own licence file. Pushed on
/// iOS. A sheet on a Mac, where a push in the Settings window grows it.
struct AcknowledgementsSection: View {
    @State private var isShown = false

    var body: some View {
        Section {
            if PlatformTraits.isMac {
                LabeledContent {
                    Button(L10n.text("settings.acknowledgements.show")) { isShown = true }
                        .accessibilityIdentifier("settings.acknowledgements")
                } label: {
                    Text(verbatim: L10n.text("settings.acknowledgements"))
                }
                .sheet(isPresented: $isShown) { sheet }
            } else {
                NavigationLink {
                    AcknowledgementsView()
                } label: {
                    Text(verbatim: L10n.text("settings.acknowledgements"))
                }
                .accessibilityIdentifier("settings.acknowledgements")
            }
        }
    }

    private var sheet: some View {
        NavigationStack {
            AcknowledgementsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("settings.done")) { isShown = false }
                    }
                }
        }
        .frame(width: 600, height: 520)
    }
}

struct AcknowledgementsView: View {
    private static let text: String = {
        guard let url = Bundle.module.url(forResource: "Acknowledgements", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }()

    var body: some View {
        ScrollView {
            Text(verbatim: Self.text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(L10n.text("settings.acknowledgements"))
        .accessibilityIdentifier("acknowledgements.text")
    }
}
