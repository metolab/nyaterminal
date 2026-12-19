import Foundation
import Observation

public enum TransferDirection: String, Sendable {
    case upload
    case download
}

public enum TransferState: Equatable, Sendable {
    case running
    case completed(bytes: UInt64)
    case failed(String)
}

public struct TransferItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let nodeId: String
    public let fileName: String
    public let remotePath: String
    public let direction: TransferDirection
    public var state: TransferState
    public let startedAt: Date

    public init(
        id: UUID = UUID(),
        nodeId: String,
        fileName: String,
        remotePath: String,
        direction: TransferDirection,
        state: TransferState,
        startedAt: Date = Date()
    ) {
        self.id = id
        self.nodeId = nodeId
        self.fileName = fileName
        self.remotePath = remotePath
        self.direction = direction
        self.state = state
        self.startedAt = startedAt
    }
}

@MainActor
@Observable
public final class TransferQueue {
    public private(set) var items: [TransferItem] = []

    public init() {}

    @discardableResult
    public func begin(
        id: UUID = UUID(),
        nodeId: String,
        fileName: String,
        remotePath: String,
        direction: TransferDirection
    ) -> UUID {
        let item = TransferItem(
            id: id,
            nodeId: nodeId,
            fileName: fileName,
            remotePath: remotePath,
            direction: direction,
            state: .running
        )
        items.insert(item, at: 0)
        if items.count > 25 {
            items.removeLast(items.count - 25)
        }
        return item.id
    }

    public func complete(id: UUID, bytes: UInt64) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].state = .completed(bytes: bytes)
    }

    public func fail(id: UUID, error: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].state = .failed(error)
    }

    public func clearFinished() {
        items.removeAll { item in
            if case .running = item.state { return false }
            return true
        }
    }

    public var activeCount: Int {
        items.filter { if case .running = $0.state { return true }; return false }.count
    }
}
