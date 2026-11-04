import Domain
import Foundation
import Testing

@Suite struct SortKeyTests {
    private func key(_ text: String) throws -> SortKey { try #require(SortKey(rawValue: text)) }

    @Test func keysMadeOneAfterAnotherGoUp() throws {
        var previous: SortKey?
        for _ in 0..<500 {
            let next = try #require(SortKey.between(previous, nil))
            if let previous { #expect(previous < next) }
            #expect(SortKey(rawValue: next.rawValue) == next, "a key it makes is one it reads")
            previous = next
        }
        #expect(try #require(previous).rawValue.count < 120, "and grows slowly")
    }

    @Test func thereIsAlwaysRoomBetweenTwoKeysAndBeforeTheFirst() throws {
        var (lower, upper) = (try key("V"), try key("W"))
        for step in 0..<300 {
            let middle = try #require(SortKey.between(lower, upper))
            #expect(lower < middle && middle < upper)
            // Into the same gap from alternate sides, as moves back and forth between two machines would.
            if step.isMultiple(of: 2) { lower = middle } else { upper = middle }
        }
        var first = try key("1")
        for _ in 0..<100 {
            let before = try #require(SortKey.between(nil, first))
            #expect(before < first)
            first = before
        }
    }

    @Test func aRunIsInOrderInsideItsBounds() throws {
        let (lower, upper) = (try key("a"), try key("b"))
        let run = SortKey.run(5, after: lower, before: upper)
        #expect(run.count == 5)
        #expect(([lower] + run + [upper]) == ([lower] + run + [upper]).sorted())
    }

    @Test func aLongRunStaysShort() throws {
        let run = SortKey.run(500, after: nil, before: nil)
        #expect(run.count == 500)
        #expect(run == run.sorted() && Set(run).count == 500)
        #expect(run.allSatisfy { $0.rawValue.count <= 3 })
    }

    @Test func aListMoveSaysWhatMovesAndWhatItGoesBefore() {
        let ids = ["a", "b", "c", "d"]
        #expect(ListMove.resolve(IndexSet(integer: 3), toOffset: 1, in: ids) == (["d"], "b"))
        #expect(ListMove.resolve(IndexSet(integer: 0), toOffset: 4, in: ids) == (["a"], nil))
        #expect(ListMove.resolve(IndexSet([1, 2]), toOffset: 1, in: ids) == (["b", "c"], "d"))
    }

    @Test func boundsOutOfOrderHaveNoRoom() throws {
        #expect(SortKey.between(try key("V"), try key("V")) == nil)
        #expect(SortKey.between(try key("W"), try key("V")) == nil)
        #expect(SortKey.run(2, after: try key("V"), before: try key("V")).isEmpty)
    }

    @Test func onlyKeysAreRead() {
        for text in ["", "V0", "a b", "é", "V-"] { #expect(SortKey(rawValue: text) == nil, "\(text)") }
        #expect(SortKey(rawValue: "0V") != nil)
    }

    @Test func aHostKeepsItsPositionAndOneThatIsNotAKeyIsNone() throws {
        var host = Domain.Host(name: "a", address: "b", user: "c", auth: .password(secretID: "pw"))
        host.position = try key("Vk")
        let data = try JSONEncoder().encode(host)
        #expect(try JSONDecoder().decode(Domain.Host.self, from: data) == host)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["position"] = "not a key!"
        let damaged = try JSONDecoder().decode(Domain.Host.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(damaged.position == nil)
        #expect(damaged.name == "a")
    }

    @Test func hostsWithTheSameKeySortByID() throws {
        var one = Domain.Host(name: "a", address: "b", user: "c", auth: .password(secretID: "pw"))
        var two = Domain.Host(name: "d", address: "e", user: "f", auth: .password(secretID: "pw"))
        one.position = try key("V")
        two.position = try key("V")
        #expect(one.sortsBefore(two) != two.sortsBefore(one))
        two.position = try key("W")
        #expect(one.sortsBefore(two))
        two.position = nil
        #expect(one.sortsBefore(two), "a host with no position yet goes after")
    }
}
