import Domain
import Foundation
import HostLink
import Navigation
import Observation
import Transfers

/// One browser for each place the Files panel is at: each tab its own, and a machine's page its own, kept so that going to another
/// tab and back finds the panel where that tab left it, its folder already listed. And the app's transfers as they stand.
@MainActor
@Observable
public final class FilesHub {
    public private(set) var transfers: [TransferRecord] = []
    @ObservationIgnored public let dependencies: FilesDependencies
    @ObservationIgnored private var browsers: [FilesPlace: FileBrowserModel] = [:]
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
            for browser in browsers.values where browser.machine == record.machine && browser.path == directory {
                browser.reload()
            }
        }
    }

    public func stop() {
        follower?.cancel()
        follower = nil
    }

    public func browser(for place: FilesPlace) -> FileBrowserModel {
        if let browser = browsers[place] { return browser }
        let browser = FileBrowserModel(machine: place.machine, dependencies: dependencies)
        browsers[place] = browser
        return browser
    }

    /// Places that went, tabs closed, take their browsers with them, and anything a browser was showing.
    public func keepBrowsers(where isKept: (FilesPlace) -> Bool) {
        for (place, browser) in browsers where !isKept(place) {
            browser.quickLook.end()
            browsers[place] = nil
        }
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
