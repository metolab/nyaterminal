import PDFKit
import SwiftUI

/// Native PDFKit preview pane (zero Quick Look dependency, smooth continuous scrolling & zoom).
struct PDFPreviewPane: View {
    let content: PDFPreviewContent

    var body: some View {
        #if canImport(AppKit)
        MacPDFViewRepresentable(url: content.localURL)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        IOSPDFViewRepresentable(url: content.localURL)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }
}

#if canImport(AppKit)
private struct MacPDFViewRepresentable: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
            view.autoScales = true
        }
    }
}
#else
private struct IOSPDFViewRepresentable: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}
#endif
