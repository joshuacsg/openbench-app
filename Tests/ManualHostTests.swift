import Foundation

@main
enum ManualHostTests {
    static func main() {
        for (input, expected) in [
            "  studio.local\n": "studio.local",
            "studio.example.net.": "studio.example.net.",
            "desk-3": "desk-3",
            "192.0.2.45": "192.0.2.45",
            "[2001:db8::9]": "2001:db8::9",
            "::ffff:192.0.2.4": "::ffff:192.0.2.4",
            "fe80::1%lo0": "fe80::1%lo0"
        ] {
            let entry = ManualHostAddress(input, pixel: "9000", pen: "9001")
            precondition(entry?.address == expected && entry?.pixel == 9000 && entry?.pen == 9001, input)
        }
        let invalid = ["", "    ", "studio local", "studio.local:9000", "http://studio.local",
                       "192.0.2", "192.0.2.300", "[127.0.0.1]", "127.1", "test.invalid/",
                       "mac..local", ":abc", "［a］", "a#", "user@my.local", "bad.local:",
                       "a\0b", "::12%missing1234", "FP1|invalid", String(repeating: "b", count: 64)]
        for text in invalid {
            precondition(ManualHostAddress(text, pixel: "9000", pen: "9001") == nil, text)
        }
        for value in ["", "+1", "0", "65536", "1.5", "-1", "9001", "９"] {
            precondition(ManualHostAddress("studio", pixel: value, pen: "9001") == nil, value)
            precondition(ManualHostAddress("studio", pixel: "9001", pen: value) == nil, value)
        }
        precondition(ManualHostAddress("studio", pixel: "1", pen: "65535") != nil)
        print("Manual host checks passed for DNS, IP addresses, pasted URLs and ports")
    }
}
