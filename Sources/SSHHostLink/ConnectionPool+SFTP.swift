import Foundation
import HostLink
import SSHKit

/// The dedicated SFTP connection, its client, and what is using it. Each connection has its own usage, so that a lease left on
/// an old one cannot keep a new one from closing when idle.
struct SFTPLink {
    let connection: SSHConnection
    let client: SFTPClient
    let usage: SFTPUsage
}

/// The dedicated SFTP connection. See "SSHHostLink pool" in docs/ARCHITECTURE.md.
extension ConnectionPool {
    /// The SFTP connection, for tests that end its subsystem.
    var sftpConnectionForTesting: SSHConnection? { sftp?.connection }

    /// The client, and a lease on its connection taken here, before anything can suspend: the reaper cannot close a connection that a
    /// caller has just been handed. A client whose subsystem ended is given up with its connection, and a new one made.
    func sftpClient() async throws -> (client: SFTPClient, lease: SFTPLease) {
        try ensureOpen()
        if let current = sftp {
            if current.client.isAlive { return (current.client, SFTPLease(current.usage)) }
            sftp = nil
            Task { await current.connection.close() }
        }
        let task: Task<SFTPLink, any Error>
        if let sftpDialing {
            task = sftpDialing
        } else {
            task = Task { try await self.connectSFTP() }
            sftpDialing = task
        }
        let link = try await awaitCancellable(task)
        try ensureOpen()
        return (link.client, SFTPLease(link.usage))
    }

    func connectSFTP() async throws -> SFTPLink {
        defer { sftpDialing = nil }
        let connection = try await factory.connect(compressed: false)
        do {
            let client = try await connection.openSFTP(callTimeout: options.sftpCallTimeout)
            guard !closed else { throw SSHError.closed }
            let link = SFTPLink(connection: connection, client: client, usage: SFTPUsage())
            sftp = link
            startReaperIfNeeded()
            return link
        } catch {
            await connection.close()
            throw error
        }
    }

    /// A call on `client` stopped answering, with its connection still up. That connection goes, whether or not it is still the
    /// current one, and whatever is queued behind the call fails with it. The next call makes a new one.
    func abandonSFTP(_ client: SFTPClient) async {
        if sftp?.client === client { sftp = nil }
        await client.connection.close()
    }

    /// Closes the SFTP session once it has died or stayed idle too long.
    func reapSFTP() async {
        guard let current = sftp, !current.client.isAlive || current.usage.isIdle(for: options.idleTimeout) else {
            return
        }
        sftp = nil
        await current.connection.close()
    }
}
