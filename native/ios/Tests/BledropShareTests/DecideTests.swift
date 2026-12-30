import XCTest
@testable import BledropShare

final class DecideTests: XCTestCase {
    private let studio = Pc(name: "Studio-PC", key: FakePcs.studio)
    private let studio2 = Pc(name: "Studio-PC-2", key: FakePcs.studio2)
    private let macbook = Pc(name: "Mika's MacBook Air", key: FakePcs.macbook)
    private let lastStudio = LastTarget(key: FakePcs.studio, name: "Studio-PC")

    private final class Heard: Sighting {
        let rssi: Int
        var id: String { "heard-\(rssi)" }

        init(_ rssi: Int) {
            self.rssi = rssi
        }

        func open() async throws -> any PcLink {
            fatalError("the rule never opens a link")
        }
    }

    private func nearby(_ seen: (Pc, Int)..., unread: Int = 0) -> Nearby {
        Nearby(unread: unread, pcs: seen.map { Seen(pc: $0.0, sighting: Heard($0.1)) })
    }

    private func asks(_ rows: [PcRow], _ suggested: PcKey?) -> Decision {
        .ask(Ask(rows: rows, suggested: suggested))
    }

    func testNothingIdentifiedWaits() {
        XCTAssertEqual(.wait, decide(nearby(), lastStudio))
        XCTAssertEqual(.wait, decide(nearby(unread: 2), nil))
    }

    func testTheLonePcThatWasUsedLastIsSentToWithoutAsking() {
        XCTAssertEqual(.autoSend(studio), decide(nearby((studio, -50)), lastStudio))
    }

    func testTheLastTargetWaitsWhileAnotherSightingIsUnread() {
        XCTAssertEqual(.wait, decide(nearby((studio, -50), unread: 1), lastStudio))
    }

    func testAFirstPcIsAskedAboutAndSuggested() {
        let rows = [PcRow(pc: studio, mark: nil, bars: 3)]
        XCTAssertEqual(asks(rows, FakePcs.studio), decide(nearby((studio, -50)), nil))
    }

    func testALonePcWithAnotherKeyIsAskedAboutAndNotSuggested() {
        let rows = [PcRow(pc: studio2, mark: nil, bars: 3)]
        XCTAssertEqual(asks(rows, nil), decide(nearby((studio2, -50)), lastStudio))
    }

    func testALoneUnknownPcIsAskedAboutEvenWhileAnotherSightingIsUnread() {
        let asked = decide(nearby((studio2, -50), unread: 1), lastStudio)
        XCTAssertEqual(asks([PcRow(pc: studio2, mark: nil, bars: 3)], nil), asked)
    }

    func testAPcWithTheLastNameAndAnotherKeyIsMarkedAndNeverSuggested() {
        let poser = Pc(name: "Studio-PC", key: FakePcs.studio2)
        XCTAssertEqual(
            asks([PcRow(pc: poser, mark: .differentKey, bars: 3)], nil),
            decide(nearby((poser, -50)), lastStudio)
        )
        let both = decide(nearby((poser, -40), (studio, -80)), lastStudio)
        XCTAssertEqual(
            asks([PcRow(pc: studio, mark: .lastUsed, bars: 1), PcRow(pc: poser, mark: .differentKey, bars: 3)], FakePcs.studio),
            both
        )
    }

    func testALastTargetStoredWithoutANameMarksNoRowAsADifferentKey() {
        let poser = Pc(name: "Studio-PC", key: FakePcs.studio2)
        let asked = decide(nearby((poser, -50)), LastTarget(key: FakePcs.studio, name: nil))
        XCTAssertEqual(asks([PcRow(pc: poser, mark: nil, bars: 3)], nil), asked)
    }

    func testSeveralPcsListTheLastTargetFirstThenStrongestFirst() {
        let asked = decide(nearby((macbook, -58), (studio2, -52), (studio, -80)), lastStudio)
        let rows = [
            PcRow(pc: studio, mark: .lastUsed, bars: 1),
            PcRow(pc: studio2, mark: nil, bars: 3),
            PcRow(pc: macbook, mark: nil, bars: 3),
        ]
        XCTAssertEqual(asks(rows, FakePcs.studio), asked)
    }

    func testSeveralPcsWithoutTheLastTargetSuggestNone() {
        guard case .ask(let asked) = decide(nearby((macbook, -70), (studio2, -52)), lastStudio) else {
            return XCTFail("not asked")
        }
        XCTAssertEqual([studio2, macbook], asked.rows.map(\.pc))
        XCTAssertNil(asked.suggested)
    }

    func testSignalBarsFollowStrength() {
        XCTAssertEqual([3, 3, 2, 2, 1], [-40, -60, -61, -75, -76].map(signalBars))
    }
}
