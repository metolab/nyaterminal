import Domain
import Foundation
import HostLink
import Testing
@testable import Transfers

private let machine = MachineID()

private func limits(stall: Duration = .milliseconds(300), attempts: Int = 8) -> TransferLimits {
    var limits = TransferLimits()
    limits.retryBase = .milliseconds(5)
    limits.retryMaximum = .milliseconds(20)
    limits.progressInterval = .milliseconds(1)
    limits.chunkSize = 64 * 1024
    limits.cleanupTimeout = .seconds(2)
    limits.stallTimeout = stall
    limits.maxAttempts = attempts
    return limits
}

private func content(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) })
}

/// A connection that stays up while nothing moves. The fake's calls wait, and nothing ends them but a cancel or `abandon`.
@Suite(.timeLimit(.minutes(1))) struct TransferStallTests {
    @Test func aStalledUploadGivesUpItsConnectionAndFinishes() async throws {
        let remote = FakeRemote()
        let local = try TemporaryDirectory()
        let source = try local.write("a.bin", content(400_000))
        remote.stallAfter(bytes: 200_000)
        let center = TransferCenter(provider: remote, limits: limits())
        let id = await center.enqueue(.upload(local: source, toDirectory: RemotePath("/home"), policy: .ask), on: machine)
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .finished)
        #expect(remote.abandons == 1)
        #expect(remote.node("/home/a.bin")?.data == content(400_000))
    }

    @Test func aStalledDownloadGivesUpItsConnectionAndFinishes() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/a.bin", content(400_000))
        remote.stallAfter(bytes: 200_000)
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: limits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/a.bin"), toDirectory: local.url, policy: .ask), on: machine
        )
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .finished)
        #expect(remote.abandons == 1)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("a.bin")) == content(400_000))
    }

    /// Never silent: it says so, and in the end it stops.
    @Test func whatNeverMovesAgainFailsAndSaysSo() async throws {
        let remote = FakeRemote()
        let local = try TemporaryDirectory()
        let source = try local.write("a.bin", content(400_000))
        remote.stallForever()
        let center = TransferCenter(provider: remote, limits: limits(stall: .milliseconds(100), attempts: 2))
        let id = await center.enqueue(.upload(local: source, toDirectory: RemotePath("/home"), policy: .ask), on: machine)
        await center.waitForAll(on: machine)
        guard case .failed = await center.record(id, on: machine)?.state else {
            Issue.record("expected a failure, got \(String(describing: await center.record(id, on: machine)?.state))")
            return
        }
        #expect(remote.abandons == 3)
    }

    @Test func aSlowTransferThatMovesIsLeftAlone() async throws {
        let remote = FakeRemote()
        // Longer in all than the bound, and each chunk well inside it, as suites around this one keep the machine busy.
        remote.delayPerChunk = .milliseconds(300)
        let local = try TemporaryDirectory()
        let source = try local.write("a.bin", content(640 * 1024))
        let center = TransferCenter(provider: remote, limits: limits(stall: .seconds(2)))
        let id = await center.enqueue(.upload(local: source, toDirectory: RemotePath("/home"), policy: .ask), on: machine)
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .finished)
        #expect(remote.abandons == 0)
    }

    /// No bytes move while a big tree is walked, and every answer that comes is progress.
    @Test func walkingABigTreeIsNotAStall() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/tree")
        for index in 0..<12 {
            remote.addDirectory("/home/tree/d\(index)")
            remote.addFile("/home/tree/d\(index)/f", Data([1]))
        }
        remote.failWhen { name, _ in
            if name == "list" { usleep(250_000) }
            return nil
        }
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: limits(stall: .seconds(2)))
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/tree"), toDirectory: local.url, policy: .ask), on: machine
        )
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .finished)
        #expect(remote.abandons == 0)
    }

    @Test func aPersonCancellingDuringAStallIsAnsweredAtOnce() async throws {
        let remote = FakeRemote()
        let local = try TemporaryDirectory()
        let source = try local.write("a.bin", content(400_000))
        remote.stallForever()
        let center = TransferCenter(provider: remote, limits: limits(stall: .seconds(30)))
        let id = await center.enqueue(.upload(local: source, toDirectory: RemotePath("/home"), policy: .ask), on: machine)
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        await center.cancel(id, on: machine)
        await center.waitForAll(on: machine)
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await center.record(id, on: machine)?.state == .cancelled)
    }
}
