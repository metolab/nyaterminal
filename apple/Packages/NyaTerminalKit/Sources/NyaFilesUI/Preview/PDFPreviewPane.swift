import PDFKit
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Native PDFKit preview pane:
/// - Reuses the background-parsed `PDFDocument` (zero second main-thread parse)
/// - Supports password unlocking for encrypted PDFs
/// - Supports `⌘F` / Find bar with Next/Previous match cycling
struct PDFPreviewPane: View {
    let content: PDFPreviewContent
    let findTriggerToken: UInt64

    @Environment(\.colorScheme) private var colorScheme
    @State private var unlockedDocument: PDFDocument?
    @State private var passwordInput: String = ""
    @State private var unlockError: String?

    @State private var isFindBarVisible: Bool = false
    @State private var findQuery: String = ""
    @State private var matches: [PDFSelection] = []
    @State private var currentMatchIndex: Int = 0
    @State private var activeSelection: PDFSelection?
    @FocusState private var findFieldFocused: Bool

    private var activeDocument: PDFDocument? {
        unlockedDocument ?? content.documentBox?.document
    }

    private var isLocked: Bool {
        if let doc = activeDocument {
            return doc.isLocked
        }
        return content.isLocked
    }

    private var effectivePageCount: Int {
        activeDocument?.pageCount ?? content.pageCount
    }

    var body: some View {
        VStack(spacing: 0) {
            if isFindBarVisible && !isLocked && effectivePageCount > 0 {
                pdfFindBar
                Divider().opacity(0.6)
            }

            if isLocked, let doc = activeDocument {
                lockedPDFOverlay(for: doc)
            } else if effectivePageCount <= 0 {
                VStack(spacing: 10) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Unable to Render PDF Document")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("The file may be encrypted, corrupted, or empty.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                #if canImport(AppKit)
                MacPDFViewRepresentable(
                    url: content.localURL,
                    document: activeDocument,
                    activeSelection: activeSelection,
                    isDark: colorScheme == .dark
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #else
                IOSPDFViewRepresentable(
                    url: content.localURL,
                    document: activeDocument,
                    activeSelection: activeSelection,
                    isDark: colorScheme == .dark
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #endif
            }
        }
        .onChange(of: content.localURL) { _, _ in
            unlockedDocument = nil
            passwordInput = ""
            unlockError = nil
            clearFind()
        }
        .onChange(of: findTriggerToken) { _, token in
            guard token > 0, !isLocked, effectivePageCount > 0 else { return }
            isFindBarVisible = true
            findFieldFocused = true
        }
    }

    private func lockedPDFOverlay(for doc: PDFDocument) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.doc")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            Text("This PDF Is Password Protected")
                .font(.headline)
            HStack(spacing: 8) {
                SecureField("Password", text: $passwordInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
                    .onSubmit { attemptUnlock(doc) }
                Button("Unlock") { attemptUnlock(doc) }
                    .buttonStyle(.borderedProminent)
            }
            if let unlockError {
                Text(unlockError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func attemptUnlock(_ doc: PDFDocument) {
        if doc.unlock(withPassword: passwordInput) {
            unlockError = nil
            passwordInput = ""
            unlockedDocument = doc
        } else {
            unlockError = "Incorrect password"
        }
    }

    private var pdfFindBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Find in PDF…", text: $findQuery)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($findFieldFocused)
                    .onSubmit { stepMatch(delta: 1) }
                    .onChange(of: findQuery) { _, next in
                        runSearch(next)
                    }
                if !findQuery.isEmpty {
                    Text(matches.isEmpty ? "0" : "\(currentMatchIndex + 1)/\(matches.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(matches.isEmpty ? .orange : .secondary)
                    Button {
                        findQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .frame(maxWidth: 300)

            HStack(spacing: 2) {
                Button { stepMatch(delta: -1) } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(matches.isEmpty)

                Button { stepMatch(delta: 1) } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(matches.isEmpty)
            }

            Spacer(minLength: 8)

            Button("Done") {
                clearFind()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        #if os(macOS)
        .onExitCommand { clearFind() }
        #endif
    }

    private func runSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty, let doc = activeDocument else {
            matches = []
            currentMatchIndex = 0
            activeSelection = nil
            return
        }
        let found = doc.findString(trimmed, withOptions: [.caseInsensitive])
        matches = found
        currentMatchIndex = 0
        activeSelection = found.first
    }

    private func stepMatch(delta: Int) {
        guard !matches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex + delta + matches.count) % matches.count
        activeSelection = matches[currentMatchIndex]
    }

    private func clearFind() {
        isFindBarVisible = false
        findQuery = ""
        matches = []
        currentMatchIndex = 0
        activeSelection = nil
    }
}

#if canImport(AppKit)
private struct MacPDFViewRepresentable: NSViewRepresentable {
    let url: URL
    let document: PDFDocument?
    let activeSelection: PDFSelection?
    let isDark: Bool

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.clipsToBounds = true
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        view.backgroundColor = bgColor(isDark: isDark)
        view.document = document ?? PDFDocument(url: url)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        view.backgroundColor = bgColor(isDark: isDark)
        let desired = document
        if let desired {
            if view.document !== desired {
                view.document = desired
                view.autoScales = true
            }
        } else if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
            view.autoScales = true
        }
        if context.coordinator.lastSelection !== activeSelection {
            context.coordinator.lastSelection = activeSelection
            view.setCurrentSelection(activeSelection, animate: true)
            if let sel = activeSelection {
                view.go(to: sel)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var lastSelection: PDFSelection?
    }

    private func bgColor(isDark: Bool) -> NSColor {
        isDark
            ? NSColor(srgbRed: 0x18 / 255.0, green: 0x1A / 255.0, blue: 0x1E / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xEE / 255.0, alpha: 1)
    }
}
#else
private struct IOSPDFViewRepresentable: UIViewRepresentable {
    let url: URL
    let document: PDFDocument?
    let activeSelection: PDFSelection?
    let isDark: Bool

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.pageBreakMargins = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        view.backgroundColor = bgColor(isDark: isDark)
        view.document = document ?? PDFDocument(url: url)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        view.backgroundColor = bgColor(isDark: isDark)
        let desired = document
        if let desired {
            if view.document !== desired {
                view.document = desired
                view.autoScales = true
            }
        } else if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
            view.autoScales = true
        }
        if context.coordinator.lastSelection !== activeSelection {
            context.coordinator.lastSelection = activeSelection
            view.setCurrentSelection(activeSelection, animate: true)
            if let sel = activeSelection {
                view.go(to: sel)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var lastSelection: PDFSelection?
    }

    private func bgColor(isDark: Bool) -> UIColor {
        isDark
            ? UIColor(red: 0x18 / 255.0, green: 0x1A / 255.0, blue: 0x1E / 255.0, alpha: 1)
            : UIColor(red: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xEE / 255.0, alpha: 1)
    }
}
#endif
