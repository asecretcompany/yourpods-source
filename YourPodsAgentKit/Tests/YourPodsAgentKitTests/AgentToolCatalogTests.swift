import Foundation
import Testing
@testable import YourPodsAgentKit

@Suite struct AgentToolCatalogTests {
    @Test func resultUsesPlainWireJSONAndPreservesBooleansAndNumbers() throws {
        let json = Data(#"{"items":[true,1,0.75,"title",null]}"#.utf8)
        let expected: AgentJSONValue = .object(["items": .array([.bool(true), .int(1), .double(0.75), .string("title"), .null])])
        #expect((try? JSONDecoder().decode(AgentJSONValue.self, from: json)) == expected)
        let encoded = try JSONEncoder().encode(expected)
        #expect((try JSONSerialization.jsonObject(with: encoded) as? NSDictionary) ==
                (try JSONSerialization.jsonObject(with: json) as? NSDictionary))
    }
}
