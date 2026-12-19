import NyaCore
import SwiftUI

/// Clean inspector card + toggleable Hex/ASCII dump for binary/archive files and folders.
struct BinaryFallbackPane: View {
    let item: PreviewItem
    let binary: BinaryPreviewContent?
    let onCopyFile: () -> Void
    let onSaveAs: () -> Void
    let onTryText: (() -> Void)?

    @State private var showHexDump: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            if showHexDump, let sample = binary?.sampleBytes {
                hexDumpView(sample)
            } else {
                infoCardView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: item.id) { _, _ in
            showHexDump = false
        }
    }

    private var infoCardView: some View {
        ScrollView {
            VStack(spacing: 18) {
                FileIcon(name: item.name, kind: item.iconKind)
                    .frame(width: 72, height: 72)

                VStack(spacing: 4) {
                    Text(item.name)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Text(FileTypes.kindText(of: item.name, kind: item.iconKind))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 8) {
                    metaRow("Path", item.path, mono: true)
                    if !item.isDirectory {
                        let sizeBytes = binary?.totalSize ?? item.size
                        metaRow(
                            "Size",
                            "\(FileMetadataFormatter.formatSize(sizeBytes, isDirectory: false)) (\(sizeBytes) bytes)"
                        )
                    }
                    if let mod = item.modifiedDate {
                        metaRow("Modified", FileMetadataFormatter.formatFullDate(mod))
                    }
                    if item.mode > 0 {
                        metaRow("Permissions", FileTypes.formatPermissions(item.mode, kind: item.iconKind), mono: true)
                    }
                    if let target = item.symlinkTarget {
                        metaRow("Symlink Target", target, mono: true)
                    }
                }
                .padding(14)
                .frame(maxWidth: 480)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.separator.opacity(0.35), lineWidth: 0.5)
                )

                #if os(iOS)
                VStack(spacing: 10) {
                    if !item.isDirectory {
                        Button(action: onSaveAs) {
                            Label("Share / Save…", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }

                    HStack(spacing: 10) {
                        Button(action: onCopyFile) {
                            Label("Copy Path", systemImage: "link")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        if let binary, !binary.sampleBytes.isEmpty {
                            Button {
                                showHexDump = true
                            } label: {
                                Label("Hex Dump", systemImage: "number.square")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if let onTryText, binary?.canTryText == true {
                        Button(action: onTryText) {
                            Label("View as Text", systemImage: "doc.plaintext")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: 420)
                #else
                HStack(spacing: 10) {
                    Button {
                        onCopyFile()
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)

                    if !item.isDirectory {
                        Button {
                            onSaveAs()
                        } label: {
                            Label("Save As…", systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if let binary, !binary.sampleBytes.isEmpty {
                        Button {
                            showHexDump = true
                        } label: {
                            Label("Hex Dump", systemImage: "number.square")
                        }
                        .buttonStyle(.bordered)
                    }

                    if let onTryText, binary?.canTryText == true {
                        Button("View as Text", action: onTryText)
                            .buttonStyle(.bordered)
                    }
                }
                #endif
            }
            #if os(iOS)
            .padding(.horizontal, 18)
            .padding(.vertical, 22)
            #else
            .padding(28)
            #endif
            .frame(maxWidth: .infinity)
        }
        .scrollContentBackground(.hidden)
    }

    private func metaRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(mono ? .footnote.monospaced() : .footnote)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #else
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .trailing)
            Text(value)
                .font(mono ? .caption.monospaced() : .caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #endif
    }

    private func hexDumpView(_ data: Data) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("Hex Preview (first \(data.count) bytes)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Back to Info") {
                    showHexDump = false
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04))
            Divider()

            ScrollView([.vertical, .horizontal]) {
                Text(Self.formatHexDump(data))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
        }
    }

    static func formatHexDump(_ data: Data) -> String {
        let bytes = Array(data)
        var lines: [String] = []
        lines.reserveCapacity((bytes.count + 15) / 16)
        for offset in stride(from: 0, to: bytes.count, by: 16) {
            let chunk = bytes[offset..<min(offset + 16, bytes.count)]
            let addr = String(format: "%08x", offset)
            var hexPart = ""
            var asciiPart = ""
            for i in 0..<16 {
                if i == 8 { hexPart += " " }
                if i < chunk.count {
                    let b = chunk[chunk.startIndex + i]
                    hexPart += String(format: "%02x ", b)
                    asciiPart.append((b >= 0x20 && b <= 0x7E) ? Character(UnicodeScalar(b)) : ".")
                } else {
                    hexPart += "   "
                }
            }
            lines.append("\(addr)  \(hexPart) |\(asciiPart)|")
        }
        return lines.joined(separator: "\n")
    }
}
