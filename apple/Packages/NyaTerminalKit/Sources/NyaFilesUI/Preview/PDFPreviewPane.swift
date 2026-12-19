import PDFKit
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Native PDFKit preview pane (zero Quick Look dependency, smooth continuous scrolling, adaptive canvas, & zoom).
struct PDFPreviewPane: View {
    let content: PDFPreviewContent
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if content.pageCount <= 0 {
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
            MacPDFViewRepresentable(url: content.localURL, isDark: colorScheme == .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #else
            IOSPDFViewRepresentable(url: content.localURL, isDark: colorScheme == .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
    }
}

#if canImport(AppKit)
private struct MacPDFViewRepresentable: NSViewRepresentable {
    let url: URL
    let isDark: Bool

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.clipsToBounds = true
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        view.backgroundColor = bgColor(isDark: isDark)
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        view.backgroundColor = bgColor(isDark: isDark)
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
            view.autoScales = true
        }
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
    let isDark: Bool

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.pageBreakMargins = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        view.backgroundColor = bgColor(isDark: isDark)
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        view.backgroundColor = bgColor(isDark: isDark)
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
            view.autoScales = true
        }
    }

    private func bgColor(isDark: Bool) -> UIColor {
        isDark
            ? UIColor(red: 0x18 / 255.0, green: 0x1A / 255.0, blue: 0x1E / 255.0, alpha: 1)
            : UIColor(red: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xEE / 255.0, alpha: 1)
    }
}
#endif
