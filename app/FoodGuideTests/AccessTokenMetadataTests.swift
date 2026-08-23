import CustomDump
import Foundation
import Testing
@testable import FoodGuide

struct AccessTokenMetadataTests {
    @Test
    func decodesOnlySchedulingAndLogoutMetadata() throws {
        let metadata = try AccessTokenMetadata.decode(
            "eyJhbGciOiJub25lIn0.eyJleHAiOjE4MDAwMDAxMjAsInNpZCI6InNlc3Npb25fdGVzdCJ9.signature"
        )

        expectNoDifference(
            metadata,
            AccessTokenMetadata(
                expiration: Date(timeIntervalSince1970: 1_800_000_120),
                sessionID: "session_test"
            )
        )
    }
}
