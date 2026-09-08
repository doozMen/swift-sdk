import class Foundation.JSONEncoder
import class Foundation.JSONSerialization
import Testing

@testable import MCP

/// A forward-only package has no negotiation to test — it has a REFUSAL to test.
///
/// The old suite here asserted that a client asking for `2024-11-05` got `2024-11-05`
/// back, and that anything unrecognised was silently answered with the server's latest.
/// That silent downgrade is precisely what this revision removes: a client would appear
/// to connect and then receive a wire format it did not ask for. So these tests assert
/// the opposite property — that exactly one revision is spoken and every other one is
/// rejected rather than accommodated.
@Suite("Forward-only version pinning")
struct VersioningTests {
    @Test("Exactly one revision is supported")
    func testSingleSupportedRevision() {
        #expect(Version.supported == ["2026-07-28"])
        #expect(Version.current == "2026-07-28")
        #expect(Version.latest == Version.current)
    }

    @Test("Every retired revision is refused, not downgraded to")
    func testRetiredRevisionsRefused() {
        for retired in ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] {
            #expect(!Version.supports(retired), "\(retired) must not be supported")
        }
    }

    @Test("Garbage, empty and future revisions are all refused")
    func testUnrecognisedRevisionsRefused() {
        for bogus in ["", "not-a-version", "2023-01-01", "2027-01-01", "2026-07-28 "] {
            #expect(!Version.supports(bogus), "\(bogus.debugDescription) must not be supported")
        }
    }

    @Test("An unsupported version reports what IS supported, so a client can retry")
    func testUnsupportedErrorCarriesSupportedList() throws {
        let error = MCPError.unsupportedProtocolVersion(
            requested: "2025-11-25", supported: Version.supported.sorted())
        #expect(error.code == -32022)

        // `data.supported` and `data.requested` are both REQUIRED for this code, so the
        // encoding is asserted rather than assumed: an error that omits them is a
        // conformance failure the type system cannot catch.
        let encoded = try JSONEncoder().encode(error)
        let decoded = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let data = decoded?["data"] as? [String: Any]
        #expect(data?["requested"] as? String == "2025-11-25")
        #expect(data?["supported"] as? [String] == ["2026-07-28"])
    }
}
