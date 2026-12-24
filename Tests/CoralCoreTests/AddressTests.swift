import CoralCore
import Testing

@Suite struct AddressTests {
    @Test(arguments: [
        ("192.0.2.44", "192.0.2.44"),
        ("::ffff:192.0.2.44", "192.0.2.44"),
        ("::ffff:cb00:7107", "203.0.113.7"),
        ("2001:DB8::1", "2001:db8::1"),
        ("2001:db8:4240:200:::", "2001:db8:4240:200::"),
        ("2001:db8::1:", "2001:db8::1"),
        ("::", "::"),
    ])
    func accepted(text: String, canonical: String) {
        #expect(IPAddress(text)?.description == canonical)
    }

    @Test(arguments: [
        "", "10.1", "1", "0x7f.0.0.1", "010.0.0.1", "192.0.2.256", "192.0.2.+1", "192.0.2.1.", "192.0.2.1:",
        " 192.0.2.1", "::ffff:010.0.0.1", "fe80::1%en0", "2001:db8::1\0", "2001:db8::::", "example.com",
        ":::", "::::",
    ])
    func refused(text: String) {
        #expect(IPAddress(text) == nil)
    }

    @Test func hostsCompareInOneForm() {
        #expect(normalizedHost("API.Example.COM.") == "api.example.com")
        #expect(normalizedHost("::FFFF:192.0.2.44") == "192.0.2.44")
    }
}
