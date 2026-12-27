import CoreGraphics
import XCTest
@testable import Midframe

final class AutoStartWindowTests: XCTestCase {
    private func window(_ pid: NSNumber, _ name: String? = nil, layer: NSNumber = 0,
                        width: CGFloat = 100, height: CGFloat = 100) -> NSDictionary {
        let bounds = CGRect(x: -120, y: 10, width: width, height: height)
        let info: NSMutableDictionary = [
            kCGWindowOwnerPID: pid, kCGWindowLayer: layer, kCGWindowBounds: bounds.dictionaryRepresentation
        ]
        if let name { info.setObject(name, forKey: kCGWindowOwnerName as NSString) }
        return info
    }

    func testFirstEligibleWindowPerProcess() {
        var tracker = AutoStartPIDTracker()
        tracker.record(100001)
        let rows: NSArray = [
            window(0), window(-1), window(NSNumber(value: getpid())), window(100001),
            window(100002, "small", width: 99), window(100002, "short", height: 99),
            window(100002, "background", layer: -1), window(100002, "Game", layer: 26),
            window(100002, "later"), window(100003), window(100003, "also later")
        ]
        XCTAssertEqual(tracker.eligibleWindowOwners(in: rows), [100002: "Game", 100003: ""])
    }

    func testInvalidWindowInfoDoesNotProduceCandidates() {
        let tracker = AutoStartPIDTracker()
        XCTAssertEqual(tracker.eligibleWindowOwners(in: nil), [:])
        let rows: NSArray = [
            NSDictionary(), window(4295067298), window(100001.5), window(100002, layer: 0.5),
            [kCGWindowOwnerPID: 100003, kCGWindowLayer: 0],
            [kCGWindowOwnerPID: 100004, kCGWindowLayer: 1, kCGWindowBounds: "bad"]
        ]
        XCTAssertEqual(tracker.eligibleWindowOwners(in: rows), [:])
    }

    func testPollingRechecksOwnersAndEligibilityAcrossSnapshots() {
        var tracker = AutoStartPIDTracker()
        let first: NSArray = (0..<2048).map { window(NSNumber(value: 100000 + $0 % 32), "Owner \($0)") } as NSArray
        let expected = Dictionary(uniqueKeysWithValues: (0..<32).map { (pid_t(100000 + $0), "Owner \($0)") })
        XCTAssertEqual(tracker.eligibleWindowOwners(in: first), expected)
        XCTAssertEqual(tracker.eligibleWindowOwners(in: first), expected)

        tracker.record(100000)
        let next: NSArray = [window(100000, "handled"), window(100001, "renamed"), window(100032, "new")]
        XCTAssertEqual(tracker.eligibleWindowOwners(in: next), [100001: "renamed", 100032: "new"])
        tracker.remove(100000)
        XCTAssertEqual(tracker.eligibleWindowOwners(in: [window(100000, "reused")] as NSArray), [100000: "reused"])
        XCTAssertEqual(tracker.eligibleWindowOwners(in: NSArray()), [:])
    }
}
