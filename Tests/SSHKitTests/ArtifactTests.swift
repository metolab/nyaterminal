import SSHKit
import Testing

@Test func libssh2ArtifactIsThePinnedVersion() {
    #expect(SSHKitBuildInfo.libraryVersion == "1.11.1")
}
