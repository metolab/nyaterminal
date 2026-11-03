import Domain
import Foundation
import Testing

@Test func machineIDRoundTripsThroughCodable() throws {
    let id = MachineID(rawValue: UUID())
    let decoded = try JSONDecoder().decode(MachineID.self, from: JSONEncoder().encode(id))
    #expect(decoded == id)
}
