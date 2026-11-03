import Testing
import Vault

@Test func openSSLArtifactIsVersion3() {
    #expect(VaultBuildInfo.cryptoVersion.hasPrefix("OpenSSL 3."))
}
