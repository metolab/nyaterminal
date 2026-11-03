import SwiftUI

/// Copies text to the clipboard and says so for a moment.
public struct CopyButton: View {
    private let text: String
    private let label: String
    private let identifier: String
    @State private var didCopy = false

    public init(text: String, label: String, identifier: String) {
        self.text = text
        self.label = label
        self.identifier = identifier
    }

    public var body: some View {
        Button {
            Clipboard.copy(text)
            didCopy = true
        } label: {
            Label {
                Text(verbatim: didCopy ? L10n.text("copy.done") : label)
            } icon: {
                Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
            }
        }
        .task(id: didCopy) {
            guard didCopy else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { didCopy = false }
        }
        .accessibilityIdentifier(identifier)
    }
}

/// Text that is compared or copied character by character: fingerprints and public keys. It wraps
/// anywhere, stays selectable, and VoiceOver reads it as one element.
public struct CodeBlock: View {
    private let text: String
    private let identifier: String
    private let accessibilityName: String

    public init(_ text: String, accessibilityName: String, identifier: String) {
        self.text = text
        self.accessibilityName = accessibilityName
        self.identifier = identifier
    }

    public var body: some View {
        Text(verbatim: text)
            .font(Typeface.code)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.medium)
            .background(Palette.insetSurface, in: RoundedRectangle(cornerRadius: Radius.medium))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: accessibilityName))
            .accessibilityValue(Text(verbatim: text))
            .accessibilityIdentifier(identifier)
    }
}

/// A host key as shown for a decision: which algorithm, which fingerprint.
public struct FingerprintCard: View {
    private let caption: String
    private let algorithm: String
    private let fingerprint: String
    private let identifier: String

    public init(caption: String, algorithm: String, fingerprint: String, identifier: String) {
        self.caption = caption
        self.algorithm = algorithm
        self.fingerprint = fingerprint
        self.identifier = identifier
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            // One above the other when large type leaves no room for both, rather than either breaking in the middle of a word.
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(verbatim: caption).font(Typeface.sectionTitle).fixedSize()
                    Spacer()
                    algorithmTag.fixedSize()
                }
                VStack(alignment: .leading, spacing: Spacing.small) {
                    Text(verbatim: caption).font(Typeface.sectionTitle)
                    algorithmTag
                }
            }
            CodeBlock(fingerprint, accessibilityName: caption, identifier: identifier)
        }
    }

    @ViewBuilder private var algorithmTag: some View {
        if !algorithm.isEmpty { Tag(algorithm) }
    }
}
