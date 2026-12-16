// Offline on macOS. Compile with -D PAIRING_FORM_TESTS, Shared/CompanionLink.swift
// and iOS/MacPairingView.swift. No camera, connections or Keychain operations.
import Foundation
import Network

@main
struct PairingFormTests {
    static func main() {
        let valid = [
            "  192.168.1.23\n": "192.168.1.23",
            "100.100.12.7": "100.100.12.7",
            "172.16.0.10": "172.16.0.10",
            "10.8.0.2": "10.8.0.2",
            "fd7a:115c:a1e0:0000:0000:0000:0000:00AB": "fd7a:115c:a1e0::ab",
            "[2001:DB8::5]": "2001:db8::5",
            "::ffff:192.168.0.42": "192.168.0.42",
            "::FFFF:c0a8:2a": "192.168.0.42",
            "10.1.0.2%lo0": "10.1.0.2%lo0",
            "[FE80::A%lo0]": "fe80::a%lo0"
        ]
        for (input, expected) in valid {
            precondition(CompanionKey.viewerAddress(input) == expected, input)
            let endpoint = String(describing: NWEndpoint.Host(expected))
            precondition(CompanionKey.viewerAccount(address: input) == CompanionKey.viewerAccount(address: endpoint))
        }

        let invalid = [
            "", " ", "mac.local", "https://example.org", "abcd", "10.0.0.1:9000",
            "[fd00::1]:9000", "[10.0.0.1]", "10.0.0.1/24", "10.0.0.1\u{0}.2",
            "127.0.0.1", "127.255.1.2", "127.1", "2130706433", "0.0.0.0", "0.1.2.3",
            "192.168.001.1", "10.0.0.256", "255.255.255.255", "224.0.0.1", "239.255.255.255",
            "::", "::1", "0:0:0:0:0:0:0:1", "ff02::1%lo0", "FF05::42", "::127.0.0.1",
            "::ffff:127.0.0.1", "::ffff:0.0.0.0", "::ffff:ffff:ffff", "::ffff:224.0.0.1",
            "::ffff:192.168.01.2", "fd00::1%", "fe80::1%lo0%lo0", "fd00::10%unknown999",
            "fd00::1/64", "fe80::1%lo0:9000", "1.2.3.4 5.6.7.8"
        ]
        for input in invalid {
            precondition(CompanionKey.viewerAddress(input) == nil, input)
        }

        let account = CompanionKey.viewerAccount(address:)
        precondition(account("192.168.0.42") == account("::ffff:c0a8:2a"))
        precondition(account("100.64.0.1") == account("100.64.0.1%lo0"))
        precondition(account("fd00::f") == account("[FD00::F%lo0]"))
        precondition(account("fd00::1") != account("fd00::2"))
        precondition(account("fe80::1%lo0") != account("fe80::1"))
        let index = if_nametoindex("lo0")
        precondition(index > 0 && account("fe80::1%\(index)") == account("fe80::1%lo0"))

        let synthetic = CompanionKey(Data(repeating: 42, count: CompanionKey.byteCount))!
        for address in ["", "10.0.0.5", "127.0.0.1"] {
            let parsed = CompanionKey.parse(synthetic.code(address: address))
            precondition(parsed?.key == synthetic && parsed?.address == address)
        }
        precondition(CompanionKey.parse("https://example.org") == nil)
        precondition(CompanionKey.parse("FP1||invalid") == nil)
        print("Pairing form passed: \(valid.count) valid and \(invalid.count) invalid addresses, account and code checks.")
    }
}
