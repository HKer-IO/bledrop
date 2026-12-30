import XCTest
@testable import BledropProtocol

/// The rules that do not depend on the wire: which links open, which bulk URLs are fetched,
/// and a held file.
final class RulesTests: XCTestCase {
    func testTheTrustedSenderAllowlistOpensLocalAndPlainLinksAndNeverThisMachine() {
        func open(_ s: String) -> [Bool]? { trustedOpen(s).map { [$0.plainHTTP, $0.local] } }
        // Ordinary https opens for anyone, and also here.
        XCTAssertEqual(open("https://example.com/"), [false, false])
        // Local network and plain http, with why.
        XCTAssertEqual(open("http://192.168.1.50:8080/"), [true, true])
        XCTAssertEqual(open("https://10.0.0.2/"), [false, true])
        XCTAssertEqual(open("http://172.16.0.1/"), [true, true])
        XCTAssertEqual(open("http://100.64.0.1/"), [true, true])
        XCTAssertEqual(open("http://169.254.10.1/"), [true, true])
        XCTAssertEqual(open("http://[fd12::1]:8123/"), [true, true])
        XCTAssertEqual(open("http://[fe80::1]/"), [true, true])
        XCTAssertEqual(open("http://nas.local/"), [true, true])
        XCTAssertEqual(open("http://NAS.Local./"), [true, true])
        XCTAssertEqual(open("http://nas/"), [true, true])
        XCTAssertEqual(open("http://example.com/"), [true, false])
        XCTAssertEqual(open("http://203.0.113.5/"), [true, false])
        XCTAssertEqual(open("http://[2001:db8::1]/"), [true, false])
        // This machine, its metadata services, and what is not one address.
        for refused in [
            "http://localhost:3000/", "http://LOCALHOST./", "http://app.localhost/",
            "http://127.0.0.1/", "http://127.1.2.3/", "http://[::1]/", "http://0.0.0.0/", "http://[::]/",
            "http://169.254.169.254/latest/", "http://[fd00:ec2::254]/", "http://224.0.0.1/",
            "http://255.255.255.255/", "http://[ff02::1]/", "http://[::ffff:127.0.0.1]/",
            "http://0.1.2.3/",
            // Numbers a browser reads as an address, in forms that hide which.
            "http://2130706433/", "http://0x7f000001/", "http://0x7f.1/", "http://127.1/",
            "http://010.0.0.1/", "http://192.168.1.256/", "http://1.2.3.4.5/",
            "http://127%2E0%2E0%2E1/", "http://a:b:c/",
            "nas.local", "ftp://nas.local/",
        ] {
            XCTAssertNil(trustedOpen(refused), refused)
        }
        XCTAssertNil(trustedOpen("http://\(String(repeating: "a", count: 60)).local/"))
    }

    /// `vectors/bulk-url.json`: the URLs a receiver fetches a files body from, and the ones it refuses.
    func testBulkURLsFollowTheAddressRule() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../vectors/bulk-url.json")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let cases = root["address_cases"] as! [[String: Any]]
        XCTAssertFalse(cases.isEmpty)
        for (i, c) in cases.enumerated() {
            let url = c["url"] as! String
            XCTAssertEqual(classifyBulkHTTPURL(url).rawValue, c["decision"] as! String, "case \(i) \(url) \(c["note"] ?? "")")
        }
    }

    func testAPlainFileIsHeldByItsDescriptorAfterItsNameIsGone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.bin")
        let contents = Data((0..<70_000).map { UInt8($0 % 251) })
        try contents.write(to: url)
        let held = try OpenFile(url)
        XCTAssertEqual(held.size, 70_000)
        try FileManager.default.removeItem(at: dir)
        for _ in 0..<2 {
            var got = Data(count: Int(held.size))
            let n = try got.withUnsafeMutableBytes { try held.read(at: 0, into: $0) }
            XCTAssertEqual(n, contents.count)
            XCTAssertEqual(got, contents)
        }
        held.close()
        XCTAssertThrowsError(try OpenFile(FileManager.default.temporaryDirectory))
    }
}
