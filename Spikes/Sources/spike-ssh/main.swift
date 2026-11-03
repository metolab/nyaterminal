import Darwin
import Foundation
import SpikeSSH

// Spike (a): libssh2 direct and over SOCKS5, explicit settings, key from memory, poll.
// Usage: NYA_E2E_HOST=.. NYA_E2E_USER=.. NYA_E2E_KEY_PATH=.. spike-ssh [real-proxy-host:port]

func probe(_ label: String, compress: Bool = false, hostKeys: String? = nil, dial: () throws -> Int32, target: SpikeTarget) {
    do {
        let t0 = now()
        let fd = try dial()
        let t1 = now()
        let session = try SSHSession(fd: fd, compress: compress, hostKeyPreference: hostKeys)
        try session.handshake()
        let t2 = now()
        let key = try Data(contentsOf: URL(fileURLWithPath: (target.keyPath as NSString).expandingTildeInPath))
        try session.authenticate(user: target.user, privateKey: key)
        let t3 = now()
        let channel = try session.openExec("printf nya-ok; uname -s")
        let out = try channel.readAll(timeout: 10)
        let t4 = now()
        channel.close()
        let m = session.negotiated()
        print(String(
            format: "PASS %@ dial=%.0fms handshake=%.0fms auth=%.0fms exec=%.0fms pollWaits=%d", label,
            (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, (t4 - t3) * 1000, session.wouldBlockWaits))
        print("     kex=\(m.kex) hostKey=\(m.hostKey) cipher=\(m.cipher) comp=\(m.compression) sha256=\(m.hostKeySHA256)")
        print("     exec output: \(String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
    } catch {
        print("FAIL \(label): \(error)")
    }
}

let target = try SpikeTarget.fromEnvironment()
print("libssh2", SSHSessionVersion.string)
probe("direct", dial: { try dialTCP(host: target.host, port: target.port) }, target: target)
probe("direct+zlib", compress: true, dial: { try dialTCP(host: target.host, port: target.port) }, target: target)

probe("direct+ed25519-hostkey", hostKeys: "ssh-ed25519,ecdsa-sha2-nistp256", dial: { try dialTCP(host: target.host, port: target.port) }, target: target)

// Optional second key, with passphrase, read from NYA_E2E_PASS_KEY_PATH and NYA_E2E_PASS.
let env = ProcessInfo.processInfo.environment
if let path = env["NYA_E2E_PASS_KEY_PATH"], let pass = env["NYA_E2E_PASS"] {
    do {
        let session = try SSHSession(fd: try dialTCP(host: target.host, port: target.port))
        try session.handshake()
        try session.authenticate(user: target.user, privateKey: try Data(contentsOf: URL(fileURLWithPath: path)), passphrase: pass)
        print("PASS encrypted OpenSSH key with passphrase, from memory")
    } catch { print("FAIL encrypted key: \(error)") }
    do {
        let session = try SSHSession(fd: try dialTCP(host: target.host, port: target.port))
        try session.handshake()
        try session.authenticate(user: target.user, privateKey: try Data(contentsOf: URL(fileURLWithPath: path)), passphrase: "wrong")
        print("FAIL wrong passphrase accepted")
    } catch { print("PASS wrong passphrase rejected: \(error)") }
}

let tiny = try TinySocks5Server()
probe("socks5-tiny", dial: {
    try dialSocks5(proxyHost: "127.0.0.1", proxyPort: tiny.port, host: target.host, port: target.port)
}, target: target)
print("     tiny server saw CONNECT: \(tiny.connects.map { _ in "<target>" }), count=\(tiny.connects.count)")

// Failure modes a host settings "connection test" has to distinguish.
do {
    _ = try dialSocks5(proxyHost: "127.0.0.1", proxyPort: 1, host: target.host, port: target.port)
    print("FAIL dead-proxy: unexpectedly connected")
} catch { print("PASS dead-proxy rejected: \(error)") }
do {
    let session = try SSHSession(fd: try dialTCP(host: target.host, port: target.port))
    try session.handshake()
    var garbage = "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n"
    garbage += ""
    try session.authenticate(user: target.user, privateKey: Data(garbage.utf8))
    print("FAIL bad-key: unexpectedly authenticated")
} catch { print("PASS bad-key rejected: \(error)") }

if let real = CommandLine.arguments.dropFirst().first {
    let parts = real.split(separator: ":")
    let host = String(parts[0]), port = Int(parts[1]) ?? 0
    if let probeFD = try? dialTCP(host: host, port: port) {
        close(probeFD)
        probe("socks5-real-proxy", dial: {
            try dialSocks5(proxyHost: host, proxyPort: port, host: target.host, port: target.port)
        }, target: target)
    } else {
        print("SKIP socks5-real-proxy: not listening")
    }
}
