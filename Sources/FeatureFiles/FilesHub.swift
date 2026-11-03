import Domain
import Foundation
import HostLink
import Observation
import Transfers

/// One browser per machine, kept so that going elsewhere and back finds it as it was, and the app's transfers as they stand.
@MainActor
@Observable
public final class FilesHub {
    public private(set) var transfers: [TransferRecord] = []
    @ObservationIgnored public let dependencies: FilesDependencies
    @ObservationIgnored private var browsers: [MachineID: FileBrowserModel] = [:]
    @ObservationIgnored private var follower: Task<Void, Never>?

    public init(dependencies: FilesDependencies) {
        self.dependencies = dependencies
    }

    public func start() {
        guard follower == nil else { return }
        let center = dependencies.transfers
        follower = Task { [weak self] in
            for await records in await center.updates() {
                self?.receive(records)
            }
        }
    }

    /// What landed in the directory someone is looking at should be there to see.
    private func receive(_ records: [TransferRecord]) {
        let previous = Dictionary(transfers.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        transfers = records
        for record in records where record.state == .finished && previous[record.id] != .finished {
            guard case .upload(_, let directory, _) = record.request else { continue }
            if let browser = browsers[record.machine], browser.path == directory { browser.reload() }
        }
    }

    public func stop() {
        follower?.cancel()
        follower = nil
    }

    public func browser(for machine: MachineID) -> FileBrowserModel {
        if let browser = browsers[machine] { return browser }
        let browser = FileBrowserModel(machine: machine, dependencies: dependencies)
        browsers[machine] = browser
        return browser
    }

    public func transfers(on machine: MachineID) -> [TransferRecord] {
        transfers.filter { $0.machine == machine }
    }

    public func cancel(_ record: TransferRecord) {
        let center = dependencies.transfers
        Task { await center.cancel(record.id, on: record.machine) }
    }

    public func retry(_ record: TransferRecord) {
        let center = dependencies.transfers
        Task { await center.retry(record.id, on: record.machine) }
    }

    public func resolve(_ record: TransferRecord, _ answer: ConflictAnswer) {
        let center = dependencies.transfers
        Task { await center.resolve(record.id, on: record.machine, answer) }
    }

    public func clearFinished(on machine: MachineID) {
        let center = dependencies.transfers
        Task { await center.clearFinished(on: machine) }
    }
}
