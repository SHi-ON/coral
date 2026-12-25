// Release checks and packaging for Coral. Run from the repository root:
//
//   swift Tools/Release.swift audit BASE HEAD   every new commit raises the version
//   swift Tools/Release.swift preview           source archive and checksum in .build/dist
//   swift Tools/Release.swift self-test         these checks against made-up repositories
//
// Release text is only ever read and written as data.
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Processes

@discardableResult
func run(_ arguments: [String], in directory: String, input: String? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    let output = Pipe()
    let source = Pipe()
    process.standardOutput = output
    process.standardInput = source
    try process.run()
    if let input { try source.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
    try source.fileHandleForWriting.close()
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw Failure("\(arguments.joined(separator: " ")) failed with \(process.terminationStatus)")
    }
    return String(decoding: data, as: UTF8.self)
}

struct Repository {
    let path: String

    func git(_ arguments: [String], input: String? = nil) throws -> String {
        try run(["git"] + arguments, in: path, input: input)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The commit a revision names, or nil when there is none.
    func commit(_ revision: String) -> String? {
        try? git(["rev-parse", "--verify", "--quiet", "\(revision)^{commit}"])
    }

    func file(_ name: String, at revision: String) throws -> String {
        try run(["git", "cat-file", "blob", "\(revision):\(name)"], in: path)
    }

    func has(_ name: String, at revision: String) -> Bool {
        (try? git(["rev-parse", "--verify", "--quiet", "\(revision):\(name)"])) != nil
    }
}

// MARK: - Versions

struct Version: Equatable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    var description: String { "\(major).\(minor).\(patch)" }

    /// Three numbers without leading zeroes, and nothing else.
    init?(_ text: some StringProtocol) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part -> Int? in
            guard let number = Int(part), number >= 0, String(number) == part else { return nil }
            return number
        }
        guard parts.count == 3, numbers.count == 3 else { return nil }
        (major, minor, patch) = (numbers[0], numbers[1], numbers[2])
    }
}

let versionFile = "Sources/CoralCore/Version.swift"

func version(at revision: String, in repository: Repository) throws -> Version {
    let source = try repository.file(versionFile, at: revision)
    let found = source.matches(of: #/static let current = "([^"]*)"/#)
    guard found.count == 1, let version = Version(found[0].1) else {
        throw Failure("\(versionFile) at \(revision) does not hold exactly one version")
    }
    return version
}

// MARK: - Changelog and notes

struct Notes: Equatable {
    let title: String
    let body: String
}

func isCalendarDate(_ text: Substring) -> Bool {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd"
    guard let date = formatter.date(from: String(text)) else { return false }
    return formatter.string(from: date) == text
}

/// The changelog's first entry and the notes of the release `tag` at `revision`.
func notes(for tag: String, at revision: String, in repository: Repository) throws -> Notes {
    guard repository.has("CHANGELOG.md", at: revision) else { throw Failure("CHANGELOG.md is missing") }
    let entries = try repository.file("CHANGELOG.md", at: revision)
        .split(separator: "\n").filter { $0.hasPrefix("## ") }
    guard let top = entries.first, top.hasPrefix("## [\(tag)] - ") else {
        throw Failure("the first changelog entry is not ## [\(tag)] - YYYY-MM-DD")
    }
    guard isCalendarDate(top.dropFirst("## [\(tag)] - ".count)) else {
        throw Failure("the changelog date of \(tag) is not a date written YYYY-MM-DD")
    }
    guard entries.filter({ $0.hasPrefix("## [\(tag)]") }).count == 1 else {
        throw Failure("the changelog has more than one entry for \(tag)")
    }

    let name = "docs/releases/\(tag).md"
    guard repository.has(name, at: revision) else { throw Failure("\(name) is missing") }
    let lines = try repository.file(name, at: revision)
        .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    let heading = "# \(tag) - "
    guard let first = lines.first, first.hasPrefix(heading),
        !first.dropFirst(heading.count).trimmingCharacters(in: .whitespaces).isEmpty
    else { throw Failure("\(name) does not start with \(heading)Name") }
    let body = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    guard !body.isEmpty else { throw Failure("\(name) has no text under its heading") }
    return Notes(title: String(first.dropFirst(2)), body: body + "\n")
}

// MARK: - Audit

/// Every nonmerge commit in `base..head` raises PATCH by one, or starts the next
/// MINOR with its changelog entry and notes. An all-zero `base`, as GitHub sends
/// for a new branch, means the first parent of `head`.
func audit(base: String, head: String, in repository: Repository) throws -> Int {
    if try repository.git(["rev-parse", "--is-shallow-repository"]) != "false" {
        throw Failure("the clone is shallow; fetch the full history (fetch-depth: 0) and run again")
    }
    guard let headCommit = repository.commit(head) else { throw Failure("no commit \(head)") }
    let range: String
    if !base.isEmpty, base.allSatisfy({ $0 == "0" }) {
        range = "\(headCommit)^..\(headCommit)"
        guard repository.commit("\(headCommit)^") != nil else {
            throw Failure("\(head) has no parent to check it against")
        }
    } else {
        guard let baseCommit = repository.commit(base) else {
            throw Failure("base \(base) is not in this clone; fetch it and run again")
        }
        range = "\(baseCommit)..\(headCommit)"
    }
    let commits = try repository.git(["rev-list", "--no-merges", "--reverse", range])
        .split(separator: "\n").map(String.init)
    for commit in commits {
        let old = try version(at: "\(commit)^", in: repository)
        let new = try version(at: commit, in: repository)
        if new.major == old.major, new.minor == old.minor, new.patch == old.patch + 1 { continue }
        guard new.major == old.major, new.minor == old.minor + 1, new.patch == 0 else {
            throw Failure("commit \(commit) goes from \(old) to \(new)")
        }
        _ = try notes(for: "v\(new)", at: commit, in: repository)
    }
    return commits.count
}

// MARK: - Source archive

let requiredFiles = [
    "Package.swift", "Package.resolved", versionFile, "Sources/coral/Coral.swift",
    "Sources/CoralMac/Licenses.txt", "LICENSE", "THIRD_PARTY_NOTICES.md", "policy/example.toml",
    "SKILL.md",
]

/// Refuses an archive with entries outside `root`, local state or missing files.
func checkArchive(_ entries: [String], root: String) throws {
    var files = Set<String>()
    for entry in entries {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first.map(String.init) == root, !parts.contains(".."), !parts.contains(".")
        else { throw Failure("the archive has an entry outside \(root)/: \(entry)") }
        let local = parts.dropFirst().contains { part in
            [".git", ".build", ".swiftpm", "DerivedData", "plans", ".DS_Store", ".env"].contains(part)
                || part.hasSuffix(".db") || part.hasSuffix(".xcodeproj")
        }
        guard !local else { throw Failure("the archive has local state: \(entry)") }
        if !entry.hasSuffix("/") { files.insert(String(entry.dropFirst(root.count + 1))) }
    }
    var missing = requiredFiles.filter { !files.contains($0) }
    if !files.contains(where: { $0.hasPrefix("Tests/") }) { missing.append("Tests/") }
    guard missing.isEmpty else {
        throw Failure("the archive is missing \(missing.joined(separator: ", "))")
    }
}

let distribution = ".build/dist"

func builtVersion(in repository: Repository) throws -> String {
    let binary = ".build/release/coral"
    guard FileManager.default.isExecutableFile(atPath: "\(repository.path)/\(binary)") else {
        throw Failure("\(binary) is missing; run swift build -c release first")
    }
    let output = try run([binary, "--version"], in: repository.path)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard output.hasPrefix("coral ") else { throw Failure("\(binary) --version printed \(output)") }
    return String(output.dropFirst("coral ".count))
}

func preview(in repository: Repository) throws {
    let number = try version(at: "HEAD", in: repository).description
    let built = try builtVersion(in: repository)
    guard built == number else { throw Failure("the built coral says \(built), the source \(number)") }

    let directory = "\(repository.path)/\(distribution)"
    if FileManager.default.fileExists(atPath: directory) {
        try FileManager.default.removeItem(atPath: directory)
    }
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let root = "coral-\(number)"
    let tar = "\(root)-source.tar"
    let archive = "\(tar).gz"
    _ = try repository.git([
        "archive", "--format=tar", "--prefix=\(root)/", "--output=\(distribution)/\(tar)", "HEAD",
    ])
    try run(["gzip", "-n", tar], in: directory)
    let listing = try run(["tar", "-tzf", archive], in: directory)
    try checkArchive(listing.split(separator: "\n").map(String.init), root: root)
    let checksums = try run(["shasum", "-a", "256", archive], in: directory)
    try Data(checksums.utf8).write(to: URL(fileURLWithPath: "\(directory)/checksums.txt"))
    print("\(distribution)/\(archive)\n\(checksums)", terminator: "")
}

// MARK: - Self-test

/// A made-up repository built from raw objects, so that no hook runs and no
/// identity is configured.
struct Scratch {
    let repository: Repository

    init(at path: String) throws {
        repository = Repository(path: path)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        _ = try repository.git(["init", "--quiet", "--template="])
    }

    let person = "Example <example@example.com> 1700000000 +0000"

    func commit(_ version: String, parent: String?, files: [String: String] = [:]) throws -> String {
        var files = files
        files[versionFile] = "public static let current = \"\(version)\"\n"
        _ = try repository.git(["read-tree", "--empty"])
        for (name, text) in files {
            let blob = try repository.git(["hash-object", "-w", "--stdin"], input: text)
            _ = try repository.git(["update-index", "--add", "--cacheinfo", "100644,\(blob),\(name)"])
        }
        let tree = try repository.git(["write-tree"])
        let parentLine = parent.map { "parent \($0)\n" } ?? ""
        return try repository.git(
            ["hash-object", "-t", "commit", "-w", "--stdin"],
            input: "tree \(tree)\n\(parentLine)author \(person)\ncommitter \(person)\n\n\(version)\n")
    }

}

func expect(_ what: String, fails reason: String, _ body: () throws -> Void) throws {
    do {
        try body()
    } catch let failure as Failure {
        guard failure.description.contains(reason) else {
            throw Failure("self-test \(what): failed for another reason: \(failure)")
        }
        return
    }
    throw Failure("self-test \(what): passed, expected a failure about \(reason)")
}

func selfTest() throws {
    let path = NSTemporaryDirectory() + "coral-release-self-test-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: path) }
    let scratch = try Scratch(at: path)
    let repository = scratch.repository

    let changelog = "# Changelog\n\n## [v0.3.0] - 2026-01-31\n\n- Added a made-up thing.\n"
    let text = "# v0.3.0 - Example Name\n\nWhat it does, with $(quotes) and `marks`.\n"
    let files = ["CHANGELOG.md": changelog, "docs/releases/v0.3.0.md": text]
    let parent = try scratch.commit("0.2.7", parent: nil)
    let next = try scratch.commit("0.2.8", parent: parent)
    let release = try scratch.commit("0.3.0", parent: next, files: files)
    let zero = String(repeating: "0", count: 40)
    guard try audit(base: parent, head: release, in: repository) == 2,
        try audit(base: zero, head: release, in: repository) == 1
    else { throw Failure("self-test: audit checked the wrong commits") }
    let skipped = try scratch.commit("0.2.9", parent: parent)
    try expect("skipped patch", fails: "goes from") {
        _ = try audit(base: parent, head: skipped, in: repository)
    }
    let kept = try scratch.commit("0.2.7", parent: parent, files: ["new": "file"])
    try expect("no bump", fails: "goes from") { _ = try audit(base: zero, head: kept, in: repository) }
    let bare = try scratch.commit("0.3.0", parent: parent)
    try expect("minor without notes", fails: "CHANGELOG.md is missing") {
        _ = try audit(base: parent, head: bare, in: repository)
    }
    try expect("missing base", fails: "is not in this clone") {
        _ = try audit(base: String(repeating: "1", count: 40), head: next, in: repository)
    }
    try Data((parent + "\n").utf8).write(to: URL(fileURLWithPath: "\(path)/.git/shallow"))
    try expect("shallow", fails: "shallow") { _ = try audit(base: parent, head: next, in: repository) }

    let whole = requiredFiles.map { "coral-0.3.0/\($0)" } + ["coral-0.3.0/Tests/A.swift"]
    try checkArchive(whole + ["coral-0.3.0/Tests/"], root: "coral-0.3.0")
    try expect("missing file", fails: "missing LICENSE") {
        try checkArchive(whole.filter { $0 != "coral-0.3.0/LICENSE" }, root: "coral-0.3.0")
    }
    try expect("second root", fails: "outside") { try checkArchive(whole + ["other/x"], root: "coral-0.3.0") }
    try expect("climbing path", fails: "outside") {
        try checkArchive(whole + ["coral-0.3.0/../x"], root: "coral-0.3.0")
    }
    try expect("local state", fails: "local state") {
        try checkArchive(whole + ["coral-0.3.0/.build/x"], root: "coral-0.3.0")
    }
    print("self-test passed")
}

// MARK: - Command line

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let repository = Repository(path: FileManager.default.currentDirectoryPath)
    switch (arguments.first, arguments.count) {
    case ("audit", 3):
        let count = try audit(base: arguments[1], head: arguments[2], in: repository)
        print("audit passed: \(count) commits")
    case ("preview", 1):
        try preview(in: repository)
    case ("self-test", 1):
        try selfTest()
    default:
        throw Failure("usage: Release.swift audit BASE HEAD | preview | self-test")
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
