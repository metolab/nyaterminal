import Foundation
import HostLink
import Testing

@Suite struct RemotePathTests {
    private let home = RemotePath("/home/me")

    @Test(arguments: [
        ("~", "/home/me"),
        ("~/x/y", "/home/me/x/y"),
        ("x/y", "/home/me/x/y"),
        ("/abs/x", "/abs/x"),
        ("~other/x", "~other/x"),
    ])
    func resolvesAgainstHome(input: String, expected: String) {
        #expect(RemotePath(input).resolved(home: home).value == expected)
    }

    @Test func appending() {
        #expect(RemotePath("/a").appending("b").value == "/a/b")
        #expect(RemotePath("/a/").appending("b").value == "/a/b")
        #expect(RemotePath("").appending("b").value == "b")
    }

    @Test(arguments: [("/a/b", "b"), ("/a/b/", "b"), ("/", "/"), ("name", "name")])
    func lastComponent(path: String, expected: String) {
        #expect(RemotePath(path).lastComponent == expected)
    }

    @Test func absoluteness() {
        #expect(RemotePath("/a").isAbsolute)
        #expect(!RemotePath("a").isAbsolute)
        #expect(!RemotePath("~/a").isAbsolute)
    }
}

@Suite struct RemotePathBytesTests {
    private let latin: [UInt8] = [0x2F, 0x61, 0x2F, 0x63, 0xE9]

    @Test func aPathThatIsNotTextKeepsItsBytes() {
        let path = RemotePath(bytes: latin)
        #expect(!path.isValidText)
        #expect(path.bytes == latin)
        #expect(path.value == "/a/c\u{FFFD}")
        #expect(path.lastComponent == "c\u{FFFD}")
        #expect(path.parent == RemotePath("/a"))
        #expect(path.components.map(\.bytes) == [[0x61], [0x63, 0xE9]])
    }

    @Test func twoNamesThatReadTheSameStayTwoPaths() {
        let (one, other) = (RemotePath(bytes: [0x2F, 0xE9]), RemotePath(bytes: [0x2F, 0xE8]))
        #expect(one.value == other.value)
        #expect(one != other)
        #expect(one.identity != other.identity)
    }

    @Test func aChildOfANameFromAListingIsExact() {
        let entry = RemoteDirectoryEntry(rawName: [0xFF, 0x41], attributes: RemoteFileAttributes(type: .directory))
        #expect(entry.name == "\u{FFFD}A")
        let directory = RemotePath("/root").appending(entry)
        #expect(directory.bytes == Array("/root/".utf8) + [0xFF, 0x41])
        #expect(directory.appending("child").bytes == Array("/root/".utf8) + [0xFF, 0x41] + Array("/child".utf8))
    }

    @Test func storedAsItAlwaysWasUnlessItCannotBe() throws {
        let text = try JSONEncoder().encode(RemotePath("/a"))
        #expect(String(decoding: text, as: UTF8.self) == #"{"value":"\/a"}"#)
        #expect(try JSONDecoder().decode(RemotePath.self, from: text) == RemotePath("/a"))
        let bytes = try JSONEncoder().encode(RemotePath(bytes: latin))
        #expect(try JSONDecoder().decode(RemotePath.self, from: bytes) == RemotePath(bytes: latin))
    }

    @Test(arguments: [("/a/b", "/a"), ("/a/b/", "/a"), ("/a", "/"), ("/", "/"), ("x", ".")])
    func parents(path: String, parent: String) {
        #expect(RemotePath(path).parent.value == parent)
    }
}

@Suite struct RemoteCommandTests {
    @Test(arguments: [
        ("plain", "'plain'"),
        ("two words", "'two words'"),
        ("it's", "'it'\\''s'"),
        ("$(rm -rf /)", "'$(rm -rf /)'"),
        ("", "''"),
        // fish reads `\\` inside single quotes as one backslash, so a backslash goes outside them, where every shell agrees.
        ("a\\b", "'a'\\\\'b'"),
    ])
    func quoting(input: String, expected: String) {
        #expect(RemoteCommand.quoted(input) == expected)
    }

    @Test func argumentsAreEachOneWord() {
        let command = RemoteCommand(arguments: ["herdr", "--session", "a b", "terminal"])
        #expect(command.commandLine == "'herdr' '--session' 'a b' 'terminal'")
    }
}
