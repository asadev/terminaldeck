import Foundation
import XCTest
@testable import TerminalDeckPeer

/// 1 Jan 2027: a phone reaches this Mac before its own address has come over the relay. The link was named "internet" on the
/// same network, and one that may only stay local was ended for it (35 times in one Mac's log). Two real links on this Mac.
final class LinkLateAddressTests: XCTestCase, @unchecked Sendable {
    private final class Side: @unchecked Sendable {
        private let lock = NSLock()
        private var held: PeerLink?, name: String?
        var link: PeerLink? { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
        var opened: String? { get { lock.withLock { name } } set { lock.withLock { name = newValue } } }
    }
    /// The answering side's addresses reach the offering one after `late` ms (nil: never). What the offering side opened as.
    private func open(late: Int?) async throws -> (name: String?, later: String) {
        let mac = Side(), phone = Side()
        func events(_ me: Side, to other: Side, after: Int?) -> PeerLink.Events {
            .init(candidate: { sdp, mid, index in
                guard let after else { return }
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(after)) { other.link?.add(candidate: sdp, mid: mid, index: index) }
            }, open: { me.opened = $0 }, closed: { _ in }, message: { _, _ in })
        }
        let offering = try PeerLink(role: .offerer, servers: [], events: events(mac, to: phone, after: 0))
        let answering = try PeerLink(role: .answerer, servers: [], events: events(phone, to: mac, after: late))
        defer { offering.close(); answering.close() }
        mac.link = offering; phone.link = answering
        let answer = try await answering.answer(offer: offering.makeOffer())
        try await offering.accept(answer: answer)
        for _ in 0..<800 where mac.opened == nil { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        return (mac.opened, offering.path)
    }

    func testAnAddressThatComesLateDoesNotMakeALocalLinkAnInternetOne() async throws {
        for late in [0, 40, 150] {
            for _ in 0..<3 {
                let got = try await open(late: late)
                XCTAssertEqual(got.name, "host", "\(late) ms late")
                XCTAssertEqual(got.later, "host", "\(late) ms late")
            }
        }
    }
    /// An address that is never told is never called local; the link opens all the same.
    func testAnAddressThatNeverComesStaysInternet() async throws {
        let got = try await open(late: nil)
        XCTAssertEqual(got.name, "internet")
    }
    func testOnlyARealAddressOfTheSameNetworkIsCalledLocal() {
        let mine = "candidate:1 1 udp 2122260223 192.168.1.2 5000 typ host", learned = "candidate:1 1 udp 1853824767 redacted-ip.invalid 6000 typ prflx"
        XCTAssertTrue(PeerLink.hidesAddress(learned))
        XCTAssertFalse(PeerLink.hidesAddress("candidate:1 1 udp 1853824767 192.168.1.9 6000 typ prflx"))
        XCTAssertFalse(PeerLink.hidesAddress("candidate:1 1 udp 1853824767 fe80::1 6000 typ prflx"))
        XCTAssertFalse(PeerLink.hidesAddress("candidate:1 1 udp 1 5.6.7.8 6000 typ srflx"))
        func figures(_ type: String, _ address: String?) -> [String: (type: String, values: [String: NSObject])] {
            var remote: [String: NSObject] = ["candidateType": type as NSString, "port": 6000 as NSNumber]
            if let address { remote["address"] = address as NSString }
            return ["T": ("transport", ["selectedCandidatePairId": "P" as NSString]), "P": ("candidate-pair", ["remoteCandidateId": "R" as NSString]),
                    "X": ("remote-candidate", ["candidateType": "host" as NSString, "address": "192.168.1.9" as NSString]), "R": ("remote-candidate", remote)]
        }
        func name(_ type: String, _ address: String?) -> String? { PeerLink.selectedRemote(figures(type, address)).map { PeerLink.pathName(local: mine, remote: $0) } }
        XCTAssertEqual(name("host", "192.168.1.9"), "host")
        XCTAssertEqual(name("srflx", "5.6.7.8"), "internet")
        XCTAssertEqual(name("prflx", "5.6.7.8"), "internet")
        XCTAssertEqual(name("relay", "192.168.1.9"), "turn")
        XCTAssertNil(name("prflx", nil)); XCTAssertNil(name("prflx", "")); XCTAssertNil(PeerLink.selectedRemote([:]))
    }
}
