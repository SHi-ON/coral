import CoralCore
import CoralTestSupport
import Darwin
import Foundation
import Testing

@testable import CoralMac

private let developerLeaf = "Developer ID Application: Example Ltd (EXAMPLE1234)"
private let developerKey = "com.example.widget:Developer ID Application: Example Ltd (EXAMPLE1234)"
private let developerInfo = SigningInfo(
    identifier: "com.example.widget", teamIdentifier: "EXAMPLE1234", flags: 0x10000,
    certificates: [developerLeaf, "Developer ID Certification Authority", "Apple Root CA"],
    codeHashes: [Data([9, 8, 7])])

private final class FakeProcessTable: ProcessTable, @unchecked Sendable {
    private let lock = NSLock()
    private var identityStorage: ProcessIdentity?
    private var abstimeStorage: UInt64?
    private var pathStorage: String?
    private var exitedStorage = false

    var identityValue: ProcessIdentity? {
        get { lock.withLock { identityStorage } }
        set { lock.withLock { identityStorage = newValue } }
    }
    var abstimeValue: UInt64? {
        get { lock.withLock { abstimeStorage } }
        set { lock.withLock { abstimeStorage = newValue } }
    }
    var pathValue: String? {
        get { lock.withLock { pathStorage } }
        set { lock.withLock { pathStorage = newValue } }
    }
    var exitedValue: Bool {
        get { lock.withLock { exitedStorage } }
        set { lock.withLock { exitedStorage = newValue } }
    }

    func identity(pid: Int32) -> ProcessIdentity? { identityValue }
    func startAbstime(pid: Int32) -> UInt64? { abstimeValue }
    func path(pid: Int32) -> String? { pathValue }
    func hasExited(pid: Int32) -> Bool { exitedValue }
}

private final class FakeSigning: SigningChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var fileQueue: [SigningResult] = []
    private var guestStorage: SigningResult = .unsigned
    private var guestHook: (@Sendable () -> Void)?
    private var fileCount = 0
    private var guestCount = 0

    var entered: DispatchSemaphore?
    var release: DispatchSemaphore?

    var fileResults: [SigningResult] {
        get { lock.withLock { fileQueue } }
        set { lock.withLock { fileQueue = newValue } }
    }
    var guestResult: SigningResult {
        get { lock.withLock { guestStorage } }
        set { lock.withLock { guestStorage = newValue } }
    }
    var onGuest: (@Sendable () -> Void)? {
        get { lock.withLock { guestHook } }
        set { lock.withLock { guestHook = newValue } }
    }
    var fileCalls: Int { lock.withLock { fileCount } }
    var guestCalls: Int { lock.withLock { guestCount } }

    func staticInfo(at _: URL, strict _: Bool, requirement _: String?, enumerateSlices _: Bool)
        -> SigningResult
    {
        let result = lock.withLock { () -> SigningResult in
            fileCount += 1
            return fileQueue.isEmpty ? .unsigned : fileQueue.removeFirst()
        }
        entered?.signal()
        if let release { _ = release.wait(timeout: .now() + 30) }
        return result
    }

    func guestInfo(pid _: Int32, requirement _: String?) -> SigningResult {
        let (result, hook) = lock.withLock {
            guestCount += 1
            return (guestStorage, guestHook)
        }
        hook?()
        return result
    }
}

/// A fake process over a real temporary file, started after every real file time.
private struct World {
    let folder: TemporaryFolder
    let table = FakeProcessTable()
    let signing = FakeSigning()
    let file: URL
    let identity = ProcessIdentity(pid: 4242, startSeconds: 4_000_000_000, startMicroseconds: 250)

    init() throws {
        folder = try TemporaryFolder()
        file = folder.url.appending(path: "tool")
        try Data("tool".utf8).write(to: file)
        table.identityValue = identity
        table.abstimeValue = 1000
        table.pathValue = file.path(percentEncoded: false)
    }

    var canonicalPath: String { file.resolvingSymlinksInPath().path(percentEncoded: false) }
    var shownPath: String { LuLuPathForm.shortened(canonicalPath) }
    var request: VerificationRequest {
        VerificationRequest(pid: identity.pid, path: shownPath, windowFirstSeen: 2000)
    }

    func verifier(timeout: Duration = .seconds(10), threadLimit: Int = 4) -> SystemProgramVerifier {
        SystemProgramVerifier(
            processTable: table, signing: signing, threadLimit: threadLimit, timeout: timeout)
    }
}

private func spawn(_ path: String, _ arguments: [String]) throws -> Process {
    let child = Process()
    child.executableURL = URL(filePath: path)
    child.arguments = arguments
    try child.run()
    return child
}

/// Spawns `sleep` for an hour and returns once the kernel reports this executable's path for
/// its pid: exec has finished and the start time exists, so a window taken afterwards cannot
/// precede the start. A sleeping process needs no CPU to stay alive and each test terminates
/// it in a defer, so the hour costs nothing; it only has to outlive verification whatever the
/// load. The verifiers in the running tests allow 60 seconds, a sixtieth of the lifetime, and
/// straight-line code separates spawn from verification, so load would have to starve the
/// test thread for the better part of an hour to break the rendezvous.
private func spawnRunning(_ path: String) throws -> Process {
    let child = try spawn(path, ["3600"])
    let canonical = URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
    let spellings = Set([path, canonical].map(LuLuPathForm.normalized))
    let table = SystemProcessTable()
    // Synchronous on purpose: no suspension between spawning and this rendezvous.
    while child.isRunning,
        !spellings.contains(
            LuLuPathForm.normalized(table.path(pid: child.processIdentifier) ?? ""))
    {
        Thread.sleep(forTimeInterval: 0.01)
    }
    return child
}

/// Terminates a spawned child and waits for it by polling, not waitUntilExit: resuming after
/// `await verify` may land on another thread than the spawning one, and waitUntilExit pumps
/// the current thread's runloop, not the spawning thread's.
private func stop(_ child: Process) {
    child.terminate()
    while child.isRunning {
        Thread.sleep(forTimeInterval: 0.01)
    }
}

private struct Copied {
    let folder: TemporaryFolder
    let url: URL
    var canonical: String { url.resolvingSymlinksInPath().path(percentEncoded: false) }
    var shown: String { LuLuPathForm.shortened(canonical) }
}

private func copiedBinary(codesignArguments: [String]) throws -> Copied {
    let folder = try TemporaryFolder()
    let url = folder.url.appending(path: "sleep-copy")
    try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: url)
    if !codesignArguments.isEmpty {
        let signer = Process()
        signer.executableURL = URL(filePath: "/usr/bin/codesign")
        signer.arguments = codesignArguments + [url.path(percentEncoded: false)]
        try signer.run()
        signer.waitUntilExit()
        #expect(signer.terminationStatus == 0)
    }
    return Copied(folder: folder, url: url)
}

/// An unsigned copy that stays running. The kernel kills unsigned arm64 code right after exec, so a
/// verification would have to win a race against it; the x86_64 slice runs under Rosetta.
private func runnableUnsignedCopy() throws -> Copied {
    let copy = try copiedBinary(codesignArguments: [])
    let thin = copy.folder.url.appending(path: "thin")
    let lipo = Process()
    lipo.executableURL = URL(filePath: "/usr/bin/lipo")
    lipo.arguments = [
        copy.url.path(percentEncoded: false), "-thin", "x86_64", "-output", thin.path(percentEncoded: false),
    ]
    try lipo.run()
    lipo.waitUntilExit()
    #expect(lipo.terminationStatus == 0)
    _ = try FileManager.default.replaceItemAt(copy.url, withItemAt: thin)
    let signer = Process()
    signer.executableURL = URL(filePath: "/usr/bin/codesign")
    signer.arguments = ["--remove-signature", copy.url.path(percentEncoded: false)]
    try signer.run()
    signer.waitUntilExit()
    #expect(signer.terminationStatus == 0)
    return copy
}

private func toolchainSwiftc() -> String {
    let lookup = Process()
    lookup.executableURL = URL(filePath: "/usr/bin/xcrun")
    lookup.arguments = ["--find", "swiftc"]
    let pipe = Pipe()
    lookup.standardOutput = pipe
    guard (try? lookup.run()) != nil else { return "/usr/bin/swiftc" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    lookup.waitUntilExit()
    let found =
        String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return found.isEmpty ? "/usr/bin/swiftc" : found
}

@Test func signerDerivation() {
    let platform = SigningInfo(
        identifier: "com.example.tool",
        certificates: [
            "macOS Software Signing", "Apple Code Signing Certification Authority", "Apple Root CA",
        ],
        codeHashes: [Data([1])])
    #expect(platform.luLuIdentity(pathForm: "/x/tool")?.signer == .apple)
    #expect(platform.luLuIdentity(pathForm: "/x/tool")?.key == "com.example.tool")

    #expect(developerInfo.luLuIdentity(pathForm: "/x/widget")?.signer == .developer(developerLeaf))
    #expect(developerInfo.luLuIdentity(pathForm: "/x/widget")?.key == developerKey)

    let storeLeaf = "Apple Mac OS Application Signing"
    let storeCerts = [
        storeLeaf, "Apple Worldwide Developer Relations Certification Authority", "Apple Root CA",
    ]
    let storeOtherTeam = SigningInfo(
        identifier: "com.example.store", teamIdentifier: "EXAMPLE1234", certificates: storeCerts)
    #expect(storeOtherTeam.luLuIdentity(pathForm: "/x/store")?.signer == .developer(storeLeaf))
    #expect(storeOtherTeam.luLuIdentity(pathForm: "/x/store")?.key == "com.example.store")
    let storeAppleTeam = SigningInfo(
        identifier: "com.example.store", teamIdentifier: "JCRTNEU7GK", certificates: storeCerts)
    #expect(storeAppleTeam.luLuIdentity(pathForm: "/x/store")?.signer == .apple)
    #expect(storeAppleTeam.luLuIdentity(pathForm: "/x/store")?.key == "com.example.store")

    let adhoc = SigningInfo(identifier: "tool-abc123", flags: 0x20002)
    #expect(adhoc.luLuIdentity(pathForm: "/x/tool")?.signer == .adHoc)
    #expect(adhoc.luLuIdentity(pathForm: "/x/tool")?.key == "/x/tool")

    let quoted = SigningInfo(identifier: "com.example.\"tool", certificates: [developerLeaf])
    #expect(quoted.luLuIdentity(pathForm: "/x/tool") == nil)
    let backslashLeaf = SigningInfo(
        identifier: "com.example.tool",
        certificates: ["Developer ID Application: Bad\\Name (EXAMPLE1234)"])
    #expect(backslashLeaf.luLuIdentity(pathForm: "/x/tool") == nil)
    #expect(SigningInfo().luLuIdentity(pathForm: "/x/tool") == nil)
}

@Test func fatSliceOffsetsAreReadFromTheHeader() {
    func word(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
        ]
    }
    var fat: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE] + word(2)
    for offset in [UInt32(4096), 8192] {
        fat += word(0x0100_000C) + word(0) + word(offset) + word(100) + word(0)
    }
    #expect(fatSliceOffsets(in: Data(fat)) == [4096, 8192])
    #expect(fatSliceOffsets(in: Data([0xFE, 0xED, 0xFA, 0xCF, 0, 0, 0, 0])) == [])
    #expect(fatSliceOffsets(in: Data([0xCA, 0xFE])) == [])
    #expect(fatSliceOffsets(in: Data()) == [])
}

@Test func shortenedSpellings() {
    #expect(LuLuPathForm.shortened("/private/tmp/a/b") == "/tmp/a/b")
    #expect(LuLuPathForm.shortened("/private/var/folders/x") == "/var/folders/x")
    #expect(LuLuPathForm.shortened("/private/etc/hosts") == "/etc/hosts")
    #expect(LuLuPathForm.shortened("/private/other") == "/private/other")
    #expect(LuLuPathForm.shortened("/tmp/a") == "/tmp/a")
    #expect(LuLuPathForm.shortened("/bin/ls") == "/bin/ls")
}

@Test func bundleFormPicksTheInnermostBundle() {
    func form(_ path: String, _ executables: [String: String]) -> String? {
        LuLuPathForm.form(ofExecutable: path, executableNameIn: { executables[$0] })
    }
    let inner = "/x/Outer.app/Contents/Frameworks/Inner.framework"
    #expect(
        form(
            "\(inner)/Versions/A/Inner", ["/x/Outer.app": "Outer", inner: "Inner"])
            == inner)
    #expect(form("/x/Foo.app/Contents/MacOS/Helper", ["/x/Foo.app": "Foo"]) == nil)
    #expect(form("/x/Foo.app/Contents/MacOS/Foo", ["/x/Foo.app": "Foo"]) == "/x/Foo.app")
    #expect(form("/x/Flat.app/Flat", ["/x/Flat.app": "Flat"]) == "/x/Flat.app")
    #expect(form("/x/bin/tool", [:]) == nil)
}

@Test func bundleFormsFromRealPlists() throws {
    let folder = try TemporaryFolder()
    let base = folder.url.path(percentEncoded: false)
    func plist(_ path: String, _ dictionary: [String: Any]) throws {
        let url = URL(filePath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
            .write(to: url)
    }
    func touch(_ path: String) throws {
        let url = URL(filePath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
    }

    try plist(
        "\(base)/Widget.app/Contents/Info.plist",
        ["CFBundleExecutable": "Widget", "CFBundleIdentifier": "com.example.widget"])
    try touch("\(base)/Widget.app/Contents/MacOS/Widget")
    #expect(
        LuLuPathForm.form(ofExecutable: "\(base)/Widget.app/Contents/MacOS/Widget") == "\(base)/Widget.app")
    #expect(LuLuPathForm.bundleIdentifier(of: "\(base)/Widget.app") == "com.example.widget")

    try touch("\(base)/Widget.app/Contents/MacOS/Helper")
    #expect(
        LuLuPathForm.form(ofExecutable: "\(base)/Widget.app/Contents/MacOS/Helper")
            == "\(base)/Widget.app/Contents/MacOS/Helper")

    try plist("\(base)/Flat.app/Info.plist", ["CFBundleExecutable": "Flat"])
    try touch("\(base)/Flat.app/Flat")
    #expect(LuLuPathForm.form(ofExecutable: "\(base)/Flat.app/Flat") == "\(base)/Flat.app")

    try plist(
        "\(base)/Foo.framework/Versions/A/Resources/Info.plist", ["CFBundleExecutable": "Foo"])
    try touch("\(base)/Foo.framework/Versions/A/Foo")
    #expect(
        LuLuPathForm.form(ofExecutable: "\(base)/Foo.framework/Versions/A/Foo")
            == "\(base)/Foo.framework")

    try plist("\(base)/Quiet.xpc/Info.plist", ["CFBundleIdentifier": "com.example.quiet"])
    try touch("\(base)/Quiet.xpc/Quiet")
    #expect(LuLuPathForm.form(ofExecutable: "\(base)/Quiet.xpc/Quiet") == "\(base)/Quiet.xpc")

    try touch("\(base)/bin/tool")
    #expect(LuLuPathForm.form(ofExecutable: "\(base)/bin/tool") == "\(base)/bin/tool")
}

@Test func fileStampChangesWhenTheFileChanges() throws {
    let folder = try TemporaryFolder()
    let url = folder.url.appending(path: "data.bin")
    let path = url.path(percentEncoded: false)
    try Data("abc".utf8).write(to: url)
    let first = fileStamp(at: path)
    #expect(first?.size == 3)
    #expect((first?.inode ?? 0) > 0)
    #expect((first?.modified ?? 0) > 0)

    try Data("abcd".utf8).write(to: url)
    let grown = fileStamp(at: path)
    #expect(grown?.size == 4)
    #expect(grown != first)

    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: path)
    #expect(fileStamp(at: path)?.modified == 1_800_000_000_000_000_000)
    #expect(fileStamp(at: path + ".missing") == nil)
}

@Test func systemBinariesGiveExpectedSigners() throws {
    let checker = SecuritySigningChecker()
    func signedInfo(_ path: String) -> SigningInfo? {
        guard
            case .signed(let info) = checker.staticInfo(
                at: URL(filePath: path), strict: false, requirement: nil, enumerateSlices: true)
        else { return nil }
        return info
    }

    let ls = signedInfo("/bin/ls")
    #expect(ls?.identifier == "com.apple.ls")
    #expect((ls?.codeHashes.count ?? 0) >= 2)
    #expect(ls?.luLuIdentity(pathForm: "/bin/ls")?.signer == .apple)
    #expect(ls?.luLuIdentity(pathForm: "/bin/ls")?.key == "com.apple.ls")

    let swiftc = toolchainSwiftc()
    let tool = signedInfo(swiftc)
    #expect(tool?.luLuIdentity(pathForm: swiftc)?.signer == .apple)
    #expect(tool?.luLuIdentity(pathForm: swiftc)?.key.hasPrefix("com.apple.") == true)

    if FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") {
        let calculator = signedInfo("/System/Applications/Calculator.app")
        #expect(calculator?.identifier == "com.apple.calculator")
        #expect(calculator?.luLuIdentity(pathForm: "x")?.signer == .apple)
        #expect(calculator?.luLuIdentity(pathForm: "x")?.key == "com.apple.calculator")
        #expect(
            LuLuPathForm.form(ofExecutable: "/System/Applications/Calculator.app/Contents/MacOS/Calculator")
                == "/System/Applications/Calculator.app")
    }
}

@Test func verifiesRunningAppleBinary() async throws {
    let child = try spawnRunning("/bin/sleep")
    defer { stop(child) }
    let verifier = SystemProgramVerifier(timeout: .seconds(60))
    let outcome = await verifier.verify(
        VerificationRequest(
            pid: child.processIdentifier, path: "/bin/sleep",
            windowFirstSeen: mach_absolute_time()))
    guard case .verified(let verified) = outcome else {
        Issue.record("expected verified, got \(outcome)")
        return
    }
    #expect(verified.program.signer == .apple)
    #expect(verified.program.key == "com.apple.sleep")
    #expect(verified.program.path == "/bin/sleep")
    #expect(verified.program.bundleID == nil)
    #expect(verified.program.name == "sleep")
    #expect(verified.process.pid == child.processIdentifier)
    #expect(verifier.isUnchanged(verified))
    #expect(!verifier.hasExited(pid: child.processIdentifier))
}

@Test func unsignedCopyIsUnsignedAsAFile() throws {
    let copy = try copiedBinary(codesignArguments: ["--remove-signature"])
    let result = SecuritySigningChecker().staticInfo(
        at: copy.url, strict: false, requirement: nil, enumerateSlices: true)
    #expect(result == .unsigned)
}

@Test func adhocCopyGivesAdHocKey() throws {
    let copy = try copiedBinary(codesignArguments: ["-s", "-", "-f"])
    guard
        case .signed(let info) = SecuritySigningChecker().staticInfo(
            at: copy.url, strict: false, requirement: nil, enumerateSlices: true)
    else {
        Issue.record("expected a signed ad hoc copy")
        return
    }
    #expect(info.certificates.isEmpty)
    #expect(info.luLuIdentity(pathForm: copy.shown)?.signer == .adHoc)
    #expect(info.luLuIdentity(pathForm: copy.shown)?.key == copy.shown)
}

@Test func verifiesRunningUnsignedCopy() async throws {
    let copy = try runnableUnsignedCopy()
    let child = try spawnRunning(copy.url.path(percentEncoded: false))
    defer { stop(child) }
    // The checker's bound for this test, still a bound: a genuinely hung Security check fails
    // at 60 seconds. The production 10 seconds left load-starved checks no margin, and the
    // child's hour in spawnRunning stays sixty times beyond it, so neither limit can fire
    // first merely because the machine is busy.
    let verifier = SystemProgramVerifier(timeout: .seconds(60))
    let outcome = await verifier.verify(
        VerificationRequest(
            pid: child.processIdentifier, path: copy.shown,
            windowFirstSeen: mach_absolute_time()))
    guard case .verified(let verified) = outcome else {
        Issue.record("expected verified unsigned, got \(outcome)")
        return
    }
    #expect(verified.program.signer == .unsigned)
    #expect(verified.program.key == copy.shown)
    #expect(verified.program.path == copy.shown)
}

@Test func verifiesRunningAdhocCopy() async throws {
    let copy = try copiedBinary(codesignArguments: ["-s", "-", "-f"])
    let child = try spawnRunning(copy.url.path(percentEncoded: false))
    defer { stop(child) }
    let verifier = SystemProgramVerifier(timeout: .seconds(60))
    let outcome = await verifier.verify(
        VerificationRequest(
            pid: child.processIdentifier, path: copy.shown,
            windowFirstSeen: mach_absolute_time()))
    guard case .verified(let verified) = outcome else {
        Issue.record("expected verified ad hoc, got \(outcome)")
        return
    }
    #expect(verified.program.signer == .adHoc)
    #expect(verified.program.key == copy.shown)
}

@Test func fileChangedSinceStartIsUnverified() async throws {
    let world = try World()
    world.table.identityValue = ProcessIdentity(
        pid: world.identity.pid, startSeconds: 1_600_000_000, startMicroseconds: 0)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
        ofItemAtPath: world.file.path(percentEncoded: false))
    let outcome = await world.verifier().verify(world.request)
    guard case .unverified(let why, let process) = outcome else {
        Issue.record("expected unverified, got \(outcome)")
        return
    }
    #expect(why.contains("changed since the process started"))
    #expect(process == world.table.identityValue)
}

@Test func processStartedAfterTheWindowIsNotTheAsker() async throws {
    let world = try World()
    world.table.abstimeValue = 3000
    let outcome = await world.verifier().verify(world.request)
    guard case .startedAfterAlert(let process) = outcome else {
        Issue.record("expected startedAfterAlert, got \(outcome)")
        return
    }
    #expect(process == world.identity)
}

@Test func unreadableAbstimeStillVerifies() async throws {
    let world = try World()
    world.table.abstimeValue = nil
    let outcome = await world.verifier().verify(world.request)
    guard case .verified(let verified) = outcome else {
        Issue.record("expected verified, got \(outcome)")
        return
    }
    #expect(verified.program.signer == .unsigned)
    #expect(verified.program.key == world.shownPath)
    #expect(verified.program.path == world.shownPath)
    #expect(verified.program.bundleID == nil)
}

@Test func incompleteFileCheckIsNotUnsignedAndIsNotCached() async throws {
    let world = try World()
    world.signing.fileResults = [.incomplete, .signed(developerInfo)]
    world.signing.guestResult = .signed(developerInfo)
    let verifier = world.verifier()

    let first = await verifier.verify(world.request)
    guard case .unverified(_, let process) = first else {
        Issue.record("expected unverified, got \(first)")
        return
    }
    #expect(process == world.identity)

    let second = await verifier.verify(world.request)
    guard case .verified(let verified) = second else {
        Issue.record("expected verified, got \(second)")
        return
    }
    #expect(verified.program.signer == .developer(developerLeaf))
    #expect(verified.program.key == developerKey)

    let third = await verifier.verify(world.request)
    guard case .verified = third else {
        Issue.record("expected verified from cache, got \(third)")
        return
    }
    #expect(world.signing.fileCalls == 2)
}

@Test func runningCodeDifferentFromTheFileIsUnverified() async throws {
    let world = try World()
    world.signing.fileResults = [.signed(developerInfo)]
    world.signing.guestResult = .signed(
        SigningInfo(
            identifier: "com.example.other", teamIdentifier: developerInfo.teamIdentifier,
            flags: developerInfo.flags, certificates: developerInfo.certificates,
            codeHashes: developerInfo.codeHashes))
    let outcome = await world.verifier().verify(world.request)
    guard case .unverified(let why, _) = outcome else {
        Issue.record("expected unverified, got \(outcome)")
        return
    }
    #expect(why.contains("differs from the file"))
}

@Test func identityChangeDuringTheCheckIsReported() async throws {
    let world = try World()
    let changed = ProcessIdentity(
        pid: world.identity.pid, startSeconds: 4_000_000_100, startMicroseconds: 250)
    world.signing.onGuest = { world.table.identityValue = changed }
    let outcome = await world.verifier().verify(world.request)
    guard case .unverified(_, let process) = outcome, let process else {
        Issue.record("expected unverified with the new identity, got \(outcome)")
        return
    }
    #expect(process == changed)
}

@Test("A file replaced during the check is not verified")
func fileReplacedDuringTheCheckIsUnverified() async throws {
    let world = try World()
    let replacement = world.folder.url.appending(path: "replacement")
    try Data("another tool".utf8).write(to: replacement)
    let target = world.file
    // After the file's signature was read, before the file is looked at again.
    world.signing.onGuest = { _ = rename(replacement.path, target.path) }
    let outcome = await world.verifier().verify(world.request)
    guard case .unverified(let why, _) = outcome else {
        Issue.record("expected unverified, got \(outcome)")
        return
    }
    #expect(why.contains("changed during the check"))
}

@Test func hangingCheckKeepsItsThread() async throws {
    let world = try World()
    let release = DispatchSemaphore(value: 0)
    world.signing.release = release
    world.signing.fileResults = [.unsigned]
    let verifier = world.verifier(timeout: .milliseconds(200), threadLimit: 1)

    let outcome = await verifier.verify(world.request)
    guard case .unverified(let why, _) = outcome else {
        Issue.record("expected unverified, got \(outcome)")
        release.signal()
        return
    }
    #expect(why.contains("timed out"))
    #expect(verifier.abandonedThreads == 1)
    #expect(verifier.busyThreads == 1)

    let second = await verifier.verify(world.request)
    guard case .unverified(let secondWhy, _) = second else {
        Issue.record("expected unverified busy, got \(second)")
        release.signal()
        return
    }
    #expect(secondWhy.contains("busy"))

    release.signal()
    for _ in 0..<100 where verifier.busyThreads > 0 {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(verifier.busyThreads == 0)
    #expect(verifier.abandonedThreads == 0)
}

@Test func luluRequirementIsTheFixedOne() {
    #expect(
        SystemProgramVerifier.luluRequirement
            == "anchor apple generic and identifier \"com.objective-see.lulu.app\" and certificate leaf[subject.OU] = \"VBG97UB4TA\""
    )
}

@Test func luLuBundlePassesTheStrictCheckWhenPresent() throws {
    guard FileManager.default.fileExists(atPath: "/Applications/LuLu.app") else { return }
    let result = SecuritySigningChecker().staticInfo(
        at: URL(filePath: "/Applications/LuLu.app"), strict: true,
        requirement: SystemProgramVerifier.luluRequirement, enumerateSlices: false)
    guard case .signed(let info) = result else {
        Issue.record("expected LuLu bundle signed, got \(result)")
        return
    }
    #expect(info.identifier == "com.objective-see.lulu.app")
    #expect(info.certificates.first?.hasPrefix("Developer ID Application:") == true)
}

@Test func luLuCheckCachesSuccessButNotFailure() throws {
    guard
        FileManager.default.fileExists(
            atPath: "/System/Applications/Calculator.app/Contents/MacOS/Calculator")
    else { return }
    let world = try World()
    world.table.identityValue = ProcessIdentity(pid: 777, startSeconds: 4_000_000_000, startMicroseconds: 0)
    world.table.pathValue = "/System/Applications/Calculator.app/Contents/MacOS/Calculator"
    world.signing.guestResult = .signed(developerInfo)
    world.signing.fileResults = [.signed(developerInfo), .signed(developerInfo)]
    let verifier = world.verifier()

    #expect(verifier.isVerifiedLuLu(pid: 777))
    #expect(verifier.isVerifiedLuLu(pid: 777))
    #expect(world.signing.guestCalls == 1)
    #expect(world.signing.fileCalls == 1)

    let failing = FakeSigning()
    failing.guestResult = .failed(-67050)
    let failingVerifier = SystemProgramVerifier(processTable: world.table, signing: failing)
    #expect(!failingVerifier.isVerifiedLuLu(pid: 777))
    failing.guestResult = .signed(developerInfo)
    failing.fileResults = [.signed(developerInfo)]
    #expect(failingVerifier.isVerifiedLuLu(pid: 777))
    #expect(failing.guestCalls == 2)
}

@Test("An asking program is checked without its resources, a strict check still covers them")
func askerResourcesAreNotValidated() throws {
    let folder = try TemporaryFolder()
    let app = folder.url.appending(path: "Asker.app")
    let macOS = app.appending(path: "Contents/MacOS")
    let resource = app.appending(path: "Contents/Resources/data.txt")
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
        at: resource.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: macOS.appending(path: "asker"))
    try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": "com.example.asker", "CFBundleExecutable": "asker"],
        format: .xml, options: 0
    ).write(to: app.appending(path: "Contents/Info.plist"))
    try Data("sealed".utf8).write(to: resource)
    try CodesignSigner(identity: .adHoc).sign(bundle: app)
    try Data("changed".utf8).write(to: resource)
    let checker = SecuritySigningChecker()

    let asker = checker.staticInfo(at: app, strict: false, requirement: nil, enumerateSlices: false)
    let strict = checker.staticInfo(at: app, strict: true, requirement: nil, enumerateSlices: false)

    guard case .signed = asker else {
        Issue.record("asker check gave \(asker)")
        return
    }
    guard case .failed = strict else {
        Issue.record("strict check gave \(strict)")
        return
    }
}
