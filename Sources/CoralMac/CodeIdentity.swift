import CoralCore
import Darwin
import Foundation
import Security
import Synchronization

/// What Security.framework reports for one piece of code, without the handles.
public struct SigningInfo: Equatable, Sendable {
    public var identifier: String?
    public var teamIdentifier: String?
    /// The code signing flags. `CS_ADHOC` is 0x2 and `CS_LINKER_SIGNED` is 0x20000.
    public var flags: UInt32
    /// Certificate names, leaf first.
    public var certificates: [String]
    /// CodeDirectory hashes: the chosen slice first, then the other slices of a fat file.
    public var codeHashes: [Data]

    public init(
        identifier: String? = nil, teamIdentifier: String? = nil, flags: UInt32 = 0,
        certificates: [String] = [], codeHashes: [Data] = []
    ) {
        self.identifier = identifier
        self.teamIdentifier = teamIdentifier
        self.flags = flags
        self.certificates = certificates
        self.codeHashes = codeHashes
    }

    public var unique: Data? { codeHashes.first }

    public var isAdHoc: Bool { flags & 0x2 != 0 || flags & 0x20000 != 0 }
}

/// The result of one signature check. An incomplete or failed check says nothing about the code:
/// it is neither signed nor unsigned, and it is never cached.
public enum SigningResult: Equatable, Sendable {
    case signed(SigningInfo)
    case unsigned
    case incomplete
    case failed(OSStatus)
}

/// Signature checks in process. A check may block and cannot be cancelled; callers run it on the
/// check threads.
public protocol SigningChecking: Sendable {
    /// The file as it is now. `strict` adds the resource rules; the asking program is checked
    /// without them, because they refuse healthy programs. `enumerateSlices` adds every fat
    /// slice's code hash, so the running slice can be found in the file.
    func staticInfo(at url: URL, strict: Bool, requirement: String?, enumerateSlices: Bool)
        -> SigningResult
    /// The running code of a pid, validated before its signing details are read.
    func guestInfo(pid: Int32, requirement: String?) -> SigningResult
}

/// The offsets of the slices in a fat Mach-O, from its header bytes. Empty for a thin file, a
/// non-Mach-O file or truncated bytes.
func fatSliceOffsets(in data: Data) -> [Int] {
    let bytes = [UInt8](data)
    func word32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return bytes[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }
    func word64(at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= bytes.count else { return nil }
        return bytes[offset..<offset + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
    guard let magic = word32(at: 0), let count = word32(at: 4), count <= 32 else { return [] }
    switch magic {
    case 0xCAFE_BABE:
        return (0..<Int(count)).compactMap { index in word32(at: 8 + index * 20 + 8).map(Int.init) }
    case 0xCAFE_BABF:
        return (0..<Int(count)).compactMap { index in word64(at: 8 + index * 32 + 8).map(Int.init) }
    default:
        return []
    }
}

/// Signature checks with Security.framework.
public struct SecuritySigningChecker: SigningChecking {
    public init() {}

    public func staticInfo(at url: URL, strict: Bool, requirement: String?, enumerateSlices: Bool)
        -> SigningResult
    {
        let (needed, required) = Self.requirement(requirement)
        guard required == errSecSuccess else { return .failed(required) }
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard created == errSecSuccess, let code else { return .failed(created) }
        var flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures)
        // An asking program may have written into its own bundle; that says nothing about its code.
        if !strict { flags.insert(SecCSFlags(rawValue: kSecCSDoNotValidateResources)) }
        if strict {
            flags.insert(SecCSFlags(rawValue: kSecCSStrictValidate))
            flags.insert(SecCSFlags(rawValue: kSecCSCheckNestedCode))
        }
        let validity = SecStaticCodeCheckValidity(code, flags, needed)
        if validity == errSecCSUnsigned { return .unsigned }
        guard validity == errSecSuccess else { return .failed(validity) }
        guard var info = Self.info(of: code) else { return .incomplete }
        if info.identifier?.isEmpty ?? true { return .incomplete }
        if enumerateSlices { info.codeHashes = Self.sliceHashes(at: url, primary: info) }
        return .signed(info)
    }

    public func guestInfo(pid: Int32, requirement: String?) -> SigningResult {
        let (needed, required) = Self.requirement(requirement)
        guard required == errSecSuccess else { return .failed(required) }
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        let created = SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest)
        guard created == errSecSuccess, let guest else { return .failed(created) }
        let validity = SecCodeCheckValidity(guest, [], needed)
        if validity == errSecCSUnsigned { return .unsigned }
        guard validity == errSecSuccess else { return .failed(validity) }
        var resolved: SecStaticCode?
        let copied = SecCodeCopyStaticCode(guest, [], &resolved)
        guard copied == errSecSuccess, let resolved else { return .failed(copied) }
        guard let info = Self.info(of: resolved) else { return .incomplete }
        if info.identifier?.isEmpty ?? true { return .incomplete }
        return .signed(info)
    }

    private static func requirement(_ text: String?) -> (SecRequirement?, OSStatus) {
        guard let text else { return (nil, errSecSuccess) }
        var created: SecRequirement?
        let status = SecRequirementCreateWithString(text as CFString, [], &created)
        return (created, status)
    }

    private static func info(of code: SecStaticCode) -> SigningInfo? {
        var dictionaryRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &dictionaryRef) == errSecSuccess,
            let dictionary = dictionaryRef as? [String: Any]
        else { return nil }
        let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String
        let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        let flagsValue = (dictionary[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        var certificates: [String] = []
        if let array = dictionary[kSecCodeInfoCertificates as String] as? [Any] {
            for element in array
            where CFGetTypeID(element as CFTypeRef) == SecCertificateGetTypeID() {
                var name: CFString?
                _ = SecCertificateCopyCommonName(element as! SecCertificate, &name)
                if let name { certificates.append(name as String) }
            }
        }
        var hashes: [Data] = []
        if let unique = dictionary[kSecCodeInfoUnique as String] as? Data { hashes.append(unique) }
        if let listed = dictionary[kSecCodeInfoCdHashes as String] as? [Data] {
            for hash in listed where !hashes.contains(hash) { hashes.append(hash) }
        }
        return SigningInfo(
            identifier: identifier, teamIdentifier: team, flags: flagsValue,
            certificates: certificates, codeHashes: hashes)
    }

    private static func sliceHashes(at url: URL, primary: SigningInfo) -> [Data] {
        var hashes = primary.codeHashes
        guard let handle = try? FileHandle(forReadingFrom: url),
            let header = try? handle.read(upToCount: 8 + 32 * 32)
        else { return hashes }
        try? handle.close()
        for offset in fatSliceOffsets(in: header) {
            var slice: SecStaticCode?
            let attributes = [kSecCodeAttributeUniversalFileOffset as String: offset] as CFDictionary
            guard
                SecStaticCodeCreateWithPathAndAttributes(url as CFURL, [], attributes, &slice)
                    == errSecSuccess,
                let slice, let info = info(of: slice), let unique = info.unique,
                !hashes.contains(unique)
            else { continue }
            hashes.append(unique)
        }
        return hashes
    }
}

extension SigningInfo {
    /// Teams whose App Store apps count as Apple's.
    private static let appleAppStoreTeams: Set<String> = ["EQHXJJ472D", "JCRTNEU7GK", "59GAB85EFG"]

    /// LuLu's signer and key for this code; `pathForm` is the key of ad hoc code. Nil when the
    /// signing details are incomplete or refused: an identifier, team or certificate name with a
    /// quote, a backslash or a control proves nothing.
    func luLuIdentity(pathForm: String) -> (signer: Signer, key: String)? {
        func refused(_ text: String?) -> Bool {
            guard let text else { return false }
            return text.contains {
                $0 == "\"" || $0 == "\\"
                    || $0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            }
        }
        guard let identifier, !identifier.isEmpty, !refused(identifier),
            !refused(teamIdentifier), !refused(certificates.first)
        else { return nil }
        let leaf = certificates.first
        if let leaf, leaf.hasSuffix("Software Signing") {
            return (.apple, identifier)
        }
        if leaf == "Apple Mac OS Application Signing" {
            if let teamIdentifier, Self.appleAppStoreTeams.contains(teamIdentifier) {
                return (.apple, identifier)
            }
            return (.developer(leaf ?? ""), identifier)
        }
        if let leaf {
            return (.developer(leaf), "\(identifier):\(leaf)")
        }
        return (.adHoc, pathForm)
    }
}

/// LuLu's path form: the innermost bundle whose main executable is this file, else the file,
/// with `/private/{tmp,var,etc}` shortened.
public enum LuLuPathForm {
    public static func form(ofExecutable path: String) -> String {
        shortened(bundle(ofExecutable: path) ?? path)
    }

    /// Shortens `/private/tmp`, `/private/var` and `/private/etc`, the spellings macOS reports.
    public static func shortened(_ path: String) -> String {
        for spelling in ["tmp", "var", "etc"] {
            let prefix = "/private/\(spelling)"
            if path == prefix { return "/\(spelling)" }
            if path.hasPrefix(prefix + "/") { return String(path.dropFirst("/private".count)) }
        }
        return path
    }

    /// The comparison form: shortened, with one trailing slash removed.
    static func normalized(_ path: String) -> String {
        var result = shortened(path)
        if result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }

    static func bundle(ofExecutable path: String) -> String? {
        form(ofExecutable: path, executableNameIn: plistExecutable(inBundle:))
    }

    /// The bundle for an executable path. `executableNameIn` gives a bundle's `CFBundleExecutable`.
    static func form(ofExecutable path: String, executableNameIn: (String) -> String?) -> String? {
        func last(_ text: String) -> String { (text as NSString).lastPathComponent }
        func parent(_ text: String) -> String { (text as NSString).deletingLastPathComponent }
        let file = last(path)
        let folder = parent(path)
        if last(folder) == "MacOS", last(parent(folder)) == "Contents" {
            let bundle = parent(parent(folder))
            if executableNameIn(bundle) == file { return bundle }
        }
        if last(parent(folder)) == "Versions" {
            let bundle = parent(parent(folder))
            if executableNameIn(bundle) == file { return bundle }
        }
        var ancestor = folder
        while ancestor.count > 1 {
            let name = last(ancestor)
            if name != "Contents", name != "Versions", executableNameIn(ancestor) == file {
                return ancestor
            }
            let up = parent(ancestor)
            if up == ancestor { break }
            ancestor = up
        }
        return nil
    }

    /// Like macOS, a bundle whose `Info.plist` names no executable runs the file with the bundle's
    /// name; simulator runtimes ship XPC services like that.
    static func plistExecutable(inBundle bundle: String) -> String? {
        guard let info = plistDictionary(inBundle: bundle) else { return nil }
        if let named = info["CFBundleExecutable"] as? String { return named }
        let name = (bundle as NSString).lastPathComponent as NSString
        return name.pathExtension.isEmpty ? nil : name.deletingPathExtension
    }

    static func bundleIdentifier(of bundle: String) -> String? {
        plistDictionary(inBundle: bundle)?["CFBundleIdentifier"] as? String
    }

    private static func plistDictionary(inBundle bundle: String) -> [String: Any]? {
        var candidates = [
            "\(bundle)/Contents/Info.plist",
            "\(bundle)/Info.plist",
            "\(bundle)/Contents/Resources/Info.plist",
        ]
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: "\(bundle)/Versions") {
            for entry in entries.sorted() {
                candidates.append("\(bundle)/Versions/\(entry)/Resources/Info.plist")
                candidates.append("\(bundle)/Versions/\(entry)/Info.plist")
            }
        }
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate) {
            guard let data = try? Data(contentsOf: URL(filePath: candidate)),
                let plist = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil),
                let dictionary = plist as? [String: Any]
            else { continue }
            return dictionary
        }
        return nil
    }
}

/// The stamp of a file: device, inode, size and the modification and status times in nanoseconds
/// since 1970. Nil when the file cannot be read.
func fileStamp(at path: String) -> FileStamp? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    func nanoseconds(sec: Int, nsec: Int) -> Int64 {
        Int64(sec) * 1_000_000_000 + Int64(nsec)
    }
    return FileStamp(
        device: UInt64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
        modified: nanoseconds(sec: info.st_mtimespec.tv_sec, nsec: info.st_mtimespec.tv_nsec),
        changed: nanoseconds(sec: info.st_ctimespec.tv_sec, nsec: info.st_ctimespec.tv_nsec))
}

/// Why a check on the check threads did not run to its end.
enum CheckStop: Error, Equatable {
    case busy
    case timedOut
}

/// Runs blocking checks on at most `limit` threads. A check that passes its limit returns
/// `timedOut` to its caller but keeps its thread until it finishes; the counts say how many
/// threads are busy and how many of those are abandoned, for the watchdog.
final class CheckThreads: Sendable {
    private struct Counts {
        var busy = 0
        var abandoned = 0
    }

    private let counts = Mutex(Counts())
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    var busyThreads: Int { counts.withLock { $0.busy } }

    var abandonedThreads: Int { counts.withLock { $0.abandoned } }

    private func acquire() -> Bool {
        counts.withLock { state in
            guard state.busy < limit else { return false }
            state.busy += 1
            return true
        }
    }

    func run<T: Sendable>(timeout: Duration, _ work: @escaping @Sendable () -> T)
        async -> Result<T, CheckStop>
    {
        guard acquire() else { return .failure(.busy) }
        let finished = Mutex(false)
        let claim: @Sendable () -> Bool = {
            finished.withLock { flag in
                defer { flag = true }
                return !flag
            }
        }
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let result = work()
                if claim() {
                    self.counts.withLock { $0.busy -= 1 }
                    continuation.resume(returning: .success(result))
                } else {
                    self.counts.withLock {
                        $0.busy -= 1
                        $0.abandoned -= 1
                    }
                }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if claim() {
                    self.counts.withLock { $0.abandoned += 1 }
                    continuation.resume(returning: .failure(.timedOut))
                }
            }
        }
    }

    func runSync<T: Sendable>(timeout: Duration, _ work: @escaping @Sendable () -> T)
        -> Result<T, CheckStop>
    {
        guard busyThreads < limit else { return .failure(.busy) }
        let semaphore = DispatchSemaphore(value: 0)
        let storage = Mutex<Result<T, CheckStop>?>(nil)
        Task {
            let result = await run(timeout: timeout, work)
            storage.withLock { $0 = result }
            semaphore.signal()
        }
        let interval =
            TimeInterval(timeout.components.seconds)
            + TimeInterval(timeout.components.attoseconds) / 1_000_000_000_000_000_000
        _ = semaphore.wait(timeout: .now() + interval + 10)
        return storage.withLock { $0 } ?? .failure(.timedOut)
    }
}

/// What the signature of a program file says, without a running process.
public enum FileInspection: Equatable, Sendable {
    /// As the verifier would see the program running from this file.
    case program(Program)
    /// The listener would not verify a program running from this file.
    case refused(String)
    /// There is no program file there.
    case notAProgram
}

/// Verifies who is asking, in process. Successful file checks are cached by file stamp; failures,
/// timeouts and incomplete checks are never cached.
public final class SystemProgramVerifier: ProgramVerifier {
    /// LuLu's fixed requirement: its public signing identity.
    public static let luluRequirement =
        "anchor apple generic and identifier \"com.objective-see.lulu.app\" "
        + "and certificate leaf[subject.OU] = \"VBG97UB4TA\""

    private let processTable: any ProcessTable
    private let signing: any SigningChecking
    private let threads: CheckThreads
    private let timeout: Duration
    private let fileCache = Mutex<[FileStamp: SigningResult]>([:])
    private let luluCache = Mutex<Set<FileStamp>>([])
    private let knownFiles = Mutex<[ProcessIdentity: String]>([:])

    public init(
        processTable: any ProcessTable = SystemProcessTable(),
        signing: any SigningChecking = SecuritySigningChecker(),
        threadLimit: Int = 4,
        timeout: Duration = .seconds(10)
    ) {
        self.processTable = processTable
        self.signing = signing
        threads = CheckThreads(limit: threadLimit)
        self.timeout = timeout
    }

    /// Check threads in use, abandoned ones included.
    public var busyThreads: Int { threads.busyThreads }

    /// Check threads whose caller already gave up; they keep their place until the check returns.
    public var abandonedThreads: Int { threads.abandonedThreads }

    public func verify(_ request: VerificationRequest) async -> VerificationOutcome {
        switch await threads.run(timeout: timeout, { self.performVerify(request) }) {
        case .success(let outcome):
            return outcome
        case .failure(.busy):
            return .unverified("all check threads are busy", process: nil)
        case .failure(.timedOut):
            return .unverified("check timed out", process: nil)
        }
    }

    /// The file form of the check, for a trial: `path` is a program file or the bundle around it.
    public func inspect(path: String) async -> FileInspection {
        switch await threads.run(timeout: timeout, { self.performInspect(path) }) {
        case .success(let inspection): inspection
        case .failure(.busy): .refused("all check threads are busy")
        case .failure(.timedOut): .refused("check timed out")
        }
    }

    private func performInspect(_ path: String) -> FileInspection {
        var file = Self.canonical(path)
        var isFolder = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: file, isDirectory: &isFolder) else {
            return .notAProgram
        }
        if isFolder.boolValue {
            while file.count > 1, file.hasSuffix("/") { file.removeLast() }
            guard let name = LuLuPathForm.plistExecutable(inBundle: file),
                let executable = ["\(file)/Contents/MacOS/\(name)", "\(file)/\(name)"]
                    .first(where: { FileManager.default.fileExists(atPath: $0) })
            else { return .notAProgram }
            file = Self.canonical(executable)
        }
        guard let stamp = fileStamp(at: file) else { return .refused("program file unreadable") }
        let pathForm = LuLuPathForm.form(ofExecutable: file)
        switch checkedFile(file, stamp: stamp) {
        case .failed(let status): return .refused("file signature check failed (\(status))")
        case .incomplete: return .refused("file signature check incomplete")
        case .unsigned:
            return .program(Self.program(file: file, pathForm: pathForm, signer: .unsigned, key: pathForm))
        case .signed(let info):
            guard let derived = info.luLuIdentity(pathForm: pathForm) else {
                return .refused("the signature names nothing that can be trusted")
            }
            return .program(
                Self.program(file: file, pathForm: pathForm, signer: derived.signer, key: derived.key))
        }
    }

    /// The signature of a file, cached by its stamp when the check ran to its end.
    private func checkedFile(_ file: String, stamp: FileStamp) -> SigningResult {
        if let cached = fileCache.withLock({ $0[stamp] }) { return cached }
        let result = signing.staticInfo(
            at: URL(filePath: file), strict: false, requirement: nil, enumerateSlices: true)
        switch result {
        case .signed, .unsigned:
            fileCache.withLock { _ = $0.updateValue(result, forKey: stamp) }
        case .incomplete, .failed:
            break
        }
        return result
    }

    private static func program(file: String, pathForm: String, signer: Signer, key: String) -> Program {
        let bundleID = LuLuPathForm.bundle(ofExecutable: file).flatMap {
            LuLuPathForm.bundleIdentifier(of: $0)
        }
        return Program(
            key: key, path: pathForm, name: (file as NSString).lastPathComponent, signer: signer,
            bundleID: bundleID)
    }

    public func isUnchanged(_ program: VerifiedProgram) -> Bool {
        let pid = program.process.pid
        guard processTable.identity(pid: pid) == program.process,
            let shown = processTable.path(pid: pid),
            LuLuPathForm.normalized(LuLuPathForm.form(ofExecutable: Self.canonical(shown)))
                == LuLuPathForm.normalized(program.program.path),
            let file = knownFiles.withLock({ $0[program.process] }) ?? Self.file(of: program),
            fileStamp(at: file) == program.file
        else { return false }
        return true
    }

    public func hasExited(pid: Int32) -> Bool {
        processTable.hasExited(pid: pid)
    }

    /// Whether this pid is LuLu: its running code satisfies the fixed requirement and its bundle
    /// passes a strict check. A success is cached by the main executable's stamp.
    public func isVerifiedLuLu(pid: Int32) -> Bool {
        guard processTable.identity(pid: pid) != nil,
            let shown = processTable.path(pid: pid)
        else { return false }
        let file = Self.canonical(shown)
        guard let bundle = LuLuPathForm.bundle(ofExecutable: file),
            let stamp = fileStamp(at: file)
        else { return false }
        if luluCache.withLock({ $0.contains(stamp) }) { return true }
        let bundleURL = URL(filePath: bundle)
        let requirement = Self.luluRequirement
        let signing = signing
        let checked = threads.runSync(timeout: timeout) {
            guard case .signed = signing.guestInfo(pid: pid, requirement: requirement) else {
                return false
            }
            guard
                case .signed = signing.staticInfo(
                    at: bundleURL, strict: true, requirement: requirement, enumerateSlices: false)
            else { return false }
            return true
        }
        guard case .success(true) = checked else { return false }
        if fileStamp(at: file) == stamp { luluCache.withLock { _ = $0.insert(stamp) } }
        return true
    }

    private func performVerify(_ request: VerificationRequest) -> VerificationOutcome {
        let pid = request.pid
        guard pid > 0 else { return .unverified("bad pid", process: nil) }
        let identity = processTable.identity(pid: pid)
        let abstime = processTable.startAbstime(pid: pid)
        if request.windowFirstSeen > 0, let abstime, abstime > request.windowFirstSeen {
            return .startedAfterAlert(
                identity ?? ProcessIdentity(pid: pid, startSeconds: 0, startMicroseconds: 0))
        }
        guard let identity else { return .unverified("process not found", process: nil) }
        guard let shown = processTable.path(pid: pid) else {
            return .unverified("process path unreadable", process: identity)
        }
        let file = Self.canonical(shown)
        guard let stamp = fileStamp(at: file) else {
            return .unverified("program file unreadable", process: identity)
        }
        let startNanoseconds =
            Int64(identity.startSeconds) * 1_000_000_000
            + Int64(identity.startMicroseconds) * 1_000
        if stamp.modified > startNanoseconds || stamp.changed > startNanoseconds {
            return .unverified(
                "file changed since the process started; restart the program", process: identity)
        }
        let fileResult = checkedFile(file, stamp: stamp)
        if case .failed(let status) = fileResult {
            return .unverified("file signature check failed (\(status))", process: identity)
        }
        if case .incomplete = fileResult {
            return .unverified("file signature check incomplete", process: identity)
        }
        let guestResult = signing.guestInfo(pid: pid, requirement: nil)
        if case .failed(let status) = guestResult {
            return .unverified("running code check failed (\(status))", process: identity)
        }
        if case .incomplete = guestResult {
            return .unverified("running code check incomplete", process: identity)
        }
        let pathForm = LuLuPathForm.form(ofExecutable: file)
        let signer: Signer
        let key: String
        switch (fileResult, guestResult) {
        case (.unsigned, .unsigned):
            signer = .unsigned
            key = pathForm
        case (.signed(let fileInfo), .signed(let guestInfo)):
            guard fileInfo.identifier == guestInfo.identifier,
                fileInfo.teamIdentifier == guestInfo.teamIdentifier,
                fileInfo.isAdHoc == guestInfo.isAdHoc,
                fileInfo.certificates.first == guestInfo.certificates.first,
                let running = guestInfo.unique, fileInfo.codeHashes.contains(running),
                let derived = fileInfo.luLuIdentity(pathForm: pathForm)
            else {
                return .unverified("running code differs from the file", process: identity)
            }
            signer = derived.signer
            key = derived.key
        default:
            return .unverified("running code and file differ in signature", process: identity)
        }
        guard LuLuPathForm.normalized(pathForm) == LuLuPathForm.normalized(request.path) else {
            return .unverified("program path differs from the alert", process: identity)
        }
        let againIdentity = processTable.identity(pid: pid)
        let againAbstime = processTable.startAbstime(pid: pid)
        let againFile = processTable.path(pid: pid).map(Self.canonical)
        if let againAbstime, request.windowFirstSeen > 0, againAbstime > request.windowFirstSeen {
            return .startedAfterAlert(againIdentity ?? identity)
        }
        guard againIdentity == identity, againFile == file, fileStamp(at: file) == stamp,
            abstime == nil || againAbstime == nil || againAbstime == abstime
        else {
            return .unverified(
                "process changed during the check", process: againIdentity ?? identity)
        }
        let program = Self.program(file: file, pathForm: pathForm, signer: signer, key: key)
        knownFiles.withLock { _ = $0.updateValue(file, forKey: identity) }
        return .verified(VerifiedProgram(program: program, process: identity, file: stamp))
    }

    private static func canonical(_ path: String) -> String {
        URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false)
    }

    /// The executable behind a verified program whose file this verifier no longer remembers.
    private static func file(of program: VerifiedProgram) -> String? {
        let base = program.program.path
        let name = program.program.name
        let manager = FileManager.default
        func isFile(_ path: String) -> Bool {
            var isDirectory = ObjCBool(false)
            return manager.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        if isFile(base) { return base }
        for candidate in ["\(base)/Contents/MacOS/\(name)", "\(base)/\(name)"]
        where isFile(candidate) { return candidate }
        let versions = "\(base)/Versions"
        if let entries = try? manager.contentsOfDirectory(atPath: versions) {
            for entry in entries.sorted() {
                let candidate = "\(versions)/\(entry)/\(name)"
                if isFile(candidate) { return candidate }
            }
        }
        return nil
    }
}
