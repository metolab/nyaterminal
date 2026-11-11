import CoreGraphics
import Domain
import Foundation
import HostLink
import ImageIO
import Observation
import Transfers

/// A look at a file without downloading it: text and images, within limits. Bytes only ever become characters on screen or pixels
/// out of ImageIO, so a preview cannot run anything, and it has a limit on what it reads and on what it decodes to.
@MainActor
@Observable
public final class FilePreviewModel: Identifiable {
    public nonisolated static let textLimit = 1024 * 1024
    public nonisolated static let imageLimit = 32 * 1024 * 1024
    public nonisolated static let imagePixelLimit = 2048

    public enum Content: Sendable {
        case loading
        case text(String, isCut: Bool)
        case image(CGImage)
        case tooLarge
        case notPreviewable
        case failed(FileBrowserFailure)
    }

    public nonisolated let id = UUID()
    public let row: FileRow
    /// The line to open text at, from a path followed in a terminal.
    public let line: Int?
    public private(set) var content: Content = .loading
    @ObservationIgnored private let provider: any FileSystemProviding
    @ObservationIgnored private let machine: MachineID

    init(row: FileRow, provider: any FileSystemProviding, machine: MachineID, line: Int?) {
        self.row = row
        self.line = line
        self.provider = provider
        self.machine = machine
    }

    public func load() async {
        let (provider, machine, row) = (provider, machine, row)
        do {
            let fileSystem = try await provider.fileSystem(for: machine)
            content = try await Self.read(row, from: fileSystem)
        } catch {
            content = .failed(FileBrowserFailure(error, path: row.path.value))
        }
    }

    private nonisolated static func read(
        _ row: FileRow, from fileSystem: any RemoteFileSystem
    ) async throws -> Content {
        let attributes = try await fileSystem.stat(row.path)
        guard attributes.type == .file else { return .notPreviewable }
        let size = attributes.size ?? 0
        if isImage(row.name) {
            guard size <= UInt64(imageLimit) else { return .tooLarge }
            let data = try await readUpTo(imageLimit, of: row.path, from: fileSystem)
            return await Task.detached { decodeImage(data).map(Content.image) ?? .notPreviewable }.value
        }
        let data = try await readUpTo(textLimit, of: row.path, from: fileSystem)
        return decodeText(data, isCut: size > UInt64(data.count))
    }

    private nonisolated static func readUpTo(
        _ limit: Int, of path: RemotePath, from fileSystem: any RemoteFileSystem
    ) async throws -> Data {
        let reader = try await fileSystem.openRead(path, offset: 0)
        var data = Data()
        do {
            // Closing the preview cancels its task, and a big file stops coming down at the next chunk.
            while data.count < limit, let chunk = try await reader.read() {
                try Task.checkCancellation()
                data.append(chunk)
            }
        } catch {
            await reader.close()
            throw error
        }
        await reader.close()
        return data.count > limit ? data.prefix(limit) : data
    }

    /// What only the system's Quick Look can show: documents, PDFs, audio, video and 3D.
    nonisolated static func isForQuickLook(_ name: String) -> Bool {
        [
            "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "rtf", "mov", "mp4",
            "m4v", "avi", "mp3", "m4a", "aac", "wav", "aiff", "aif", "caf", "flac", "usdz", "reality"
        ].contains((name as NSString).pathExtension.lowercased())
    }

    private nonisolated static func isImage(_ name: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif",
            "bmp"].contains((name as NSString).pathExtension.lowercased())
    }

    /// A NUL says this is not text. A cut in the middle of a character costs that character.
    nonisolated static func decodeText(_ data: Data, isCut: Bool) -> Content {
        guard !data.contains(0) else { return .notPreviewable }
        if let text = String(bytes: data, encoding: .utf8) { return .text(text, isCut: isCut) }
        // Mostly not UTF-8 is another encoding or not text, and either way it would read as noise.
        guard let valid = decodedLossily(data) else { return .notPreviewable }
        return .text(valid, isCut: isCut)
    }

    private nonisolated static func decodedLossily(_ data: Data) -> String? {
        var text = ""
        var decoder = UTF8()
        var bytes = data.makeIterator()
        var broken = 0
        decoding: while true {
            switch decoder.decode(&bytes) {
            case .scalarValue(let scalar): text.unicodeScalars.append(scalar)
            case .error:
                broken += 1
                text.unicodeScalars.append("\u{FFFD}")
            case .emptyInput: break decoding
            }
        }
        return broken * 20 > max(data.count, 1) ? nil : text
    }

    /// A thumbnail, whatever size the file claims to be, so that a small file saying it is a billion pixels costs nothing.
    private nonisolated static func decodeImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: imagePixelLimit,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
