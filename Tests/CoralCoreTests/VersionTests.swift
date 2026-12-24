import CoralCore
import Testing

@Test func versionIsThreeNumbers() {
    let parts = CoralVersion.current.split(separator: ".", omittingEmptySubsequences: false)
    #expect(parts.count == 3 && parts.allSatisfy { UInt($0) != nil })
}
