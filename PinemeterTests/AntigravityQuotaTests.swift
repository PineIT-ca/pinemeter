import Foundation
import XCTest
@testable import Pinemeter

final class AntigravityQuotaTests: XCTestCase {
    private let sampledAt = Date(timeIntervalSince1970: 1_800_000_000)

    func test_nativeEnvelopePreservesProviderLabelsAndFractions() throws {
        let snapshot = try decode("""
        [
          {"name":"Gemini Models","buckets":[
            {"id":"synthetic-weekly","window":"weekly","remaining_fraction":0,"reset_time":"2027-01-16T10:00:00Z"},
            {"id":"synthetic-short","window":"5h","remaining_fraction":0.625,"reset_time":"2027-01-15T10:00:00.125Z"}
          ]},
          {"name":"Claude and GPT models","buckets":[
            {"window":"weekly","remaining_fraction":1,"reset_time":"2027-01-16T10:00:00Z"}
          ]}
        ]
        """)
        XCTAssertEqual(snapshot.groups.map(\.name), ["Gemini Models", "Claude and GPT models"])
        XCTAssertEqual(snapshot.groups[0].windows[.weekly]?.remainingFraction, 0)
        XCTAssertEqual(snapshot.groups[0].windows[.fiveHour]?.remainingFraction, 0.625)
        XCTAssertNil(snapshot.groups[1].windows[.fiveHour])
        XCTAssertEqual(snapshot.groups[0].windows[.fiveHour]?.resetAt.timeIntervalSince1970 ?? 0,
                       1_800_007_200.125, accuracy: 0.001)
    }

    func test_untrustedGroupLabelsAndMalformedWindowsAreNeverPublished() throws {
        let snapshot = try decode("""
        [
          {"name":"Private account information","buckets":[]},
          {"name":"Gemini Models","buckets":[
            {"window":"weekly","remaining_fraction":1.1,"reset_time":"2027-01-16T10:00:00Z"},
            {"window":"5h","remaining_fraction":0.5,"reset_time":"not a timestamp"}
          ]}
        ]
        """)
        XCTAssertEqual(snapshot.groups.map(\.name), ["Gemini Models"])
        XCTAssertTrue(snapshot.groups[0].windows.isEmpty)
    }

    func test_duplicateWindowsFailClosedAndUnsupportedWindowsAreIgnored() throws {
        let snapshot = try decode("""
        [{"name":"Gemini Models","buckets":[
          {"window":"weekly","remaining_fraction":0.4,"reset_time":"2027-01-16T10:00:00Z"},
          {"window":"weekly","remaining_fraction":0.8,"reset_time":"2027-01-16T10:00:00Z"},
          {"window":"daily","remaining_fraction":1,"reset_time":"2027-01-16T10:00:00Z"}
        ]}]
        """)
        XCTAssertTrue(snapshot.groups[0].windows.isEmpty)
    }

    func test_failedEnvelopeAndUnrecognizedGroupsAreUnavailable() {
        XCTAssertThrowsError(try decode("[]"))
        XCTAssertThrowsError(try decode(#"[{"name":"Unrecognized models","buckets":[]}]"#))
        XCTAssertThrowsError(try AntigravityQuotaSnapshot.decode(
            Data("""
            {"status":"ERROR","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
              {"window":"weekly","remaining_fraction":0.6,"reset_time":"2027-01-16T10:00:00Z"}
            ]}]}}}
            """.utf8), sampledAt: sampledAt
        ))
    }

    func test_ambiguousJSONKeysAreRejectedBeforeProjection() {
        for flags in [
            #""disabled":false,"disabled":true"#,
            #""disabled":true,"disabled":false"#,
            #""disabled":false,"\u0064isabled":true"#
        ] {
            let groups = """
            [{"name":"Gemini Models","buckets":[
              {"window":"weekly","remaining_fraction":1,"reset_time":"2027-01-16T10:00:00Z",\(flags)}
            ]}]
            """
            XCTAssertThrowsError(try decode(groups))
        }
    }

    func test_invalidCalendarDatesAndTrailingCharactersAreUnavailable() throws {
        let snapshot = try decode("""
        [{"name":"Gemini Models","buckets":[
          {"window":"weekly","remaining_fraction":0.6,"reset_time":"2027-02-30T10:00:00Z"},
          {"window":"5h","remaining_fraction":0.5,"reset_time":"2027-01-15T10:00:00Z extra"}
        ]}]
        """)
        XCTAssertTrue(snapshot.groups[0].windows.isEmpty)
    }

    func test_observationExpiresAtStaleBoundaryOrProviderReset() throws {
        let snapshot = try decode("""
        [{"name":"Gemini Models","buckets":[
          {"window":"weekly","remaining_fraction":0.6,"reset_time":"2027-01-16T10:00:00Z"},
          {"window":"5h","remaining_fraction":0.5,"reset_time":"2027-01-15T08:01:00Z"}
        ]}]
        """)
        let group = snapshot.groups[0]
        XCTAssertEqual(snapshot.displayUpdateDates, [
            sampledAt, sampledAt.addingTimeInterval(60), sampledAt.addingTimeInterval(20 * 60)
        ])
        XCTAssertNotNil(snapshot.currentBucket(.fiveHour, in: group, now: sampledAt))
        XCTAssertNil(snapshot.currentBucket(.fiveHour, in: group, now: sampledAt.addingTimeInterval(60)))
        XCTAssertNil(snapshot.currentBucket(.weekly, in: group, now: sampledAt.addingTimeInterval(20 * 60)))
        XCTAssertNil(snapshot.currentBucket(.weekly, in: group, now: sampledAt.addingTimeInterval(-1)))
    }

    private func decode(_ groups: String) throws -> AntigravityQuotaSnapshot {
        try AntigravityQuotaSnapshot.decode(
            Data("""
            {"status":"SUCCESS","response":"ignored","command":{"name":"usage","data":{"groups":\(groups)}}}
            """.utf8),
            sampledAt: sampledAt
        )
    }
}
