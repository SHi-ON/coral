// Release checks and packaging for Coral. Run from the repository root:
//
//   swift Tools/Release.swift audit BASE HEAD   every new commit raises the version
//   swift Tools/Release.swift preview           source archive and checksum in .build/dist
//   swift Tools/Release.swift validate TAG      an annotated release tag and its notes
//   swift Tools/Release.swift rehearse          the same checks before the tag exists
//   swift Tools/Release.swift rehearse --candidate   also for the next commit of main, not yet on it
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

/// Release text that still holds a sentence nobody has confirmed is never used.
/// `lines` is a slice of the whole file, so its indices give the line numbers.
func refuseDrafts(_ lines: ArraySlice<Substring>, of name: String) throws {
    guard let index = lines.firstIndex(where: { $0.contains("[DRAFT") }) else { return }
    throw Failure("\(name) line \(index + 1) still has a draft marker [DRAFT")
}

/// The changelog's first entry and the notes of the release `tag` at `revision`.
func notes(for tag: String, at revision: String, in repository: Repository) throws -> Notes {
    guard repository.has("CHANGELOG.md", at: revision) else { throw Failure("CHANGELOG.md is missing") }
    let changelog = try repository.file("CHANGELOG.md", at: revision)
        .split(separator: "\n", omittingEmptySubsequences: false)
    let entries = changelog.filter { $0.hasPrefix("## ") }
    guard let top = entries.first, top.hasPrefix("## [\(tag)] - ") else {
        throw Failure("the first changelog entry is not ## [\(tag)] - YYYY-MM-DD")
    }
    guard isCalendarDate(top.dropFirst("## [\(tag)] - ".count)) else {
        throw Failure("the changelog date of \(tag) is not a date written YYYY-MM-DD")
    }
    guard entries.filter({ $0.hasPrefix("## [\(tag)]") }).count == 1 else {
        throw Failure("the changelog has more than one entry for \(tag)")
    }
    let start = changelog.firstIndex { $0.hasPrefix("## ") } ?? changelog.startIndex
    let end = changelog[(start + 1)...].firstIndex { $0.hasPrefix("## ") } ?? changelog.endIndex
    try refuseDrafts(changelog[start..<end], of: "CHANGELOG.md")

    let name = "docs/releases/\(tag).md"
    guard repository.has(name, at: revision) else { throw Failure("\(name) is missing") }
    let text = try repository.file(name, at: revision)
    try refuseDrafts(text.split(separator: "\n", omittingEmptySubsequences: false)[...], of: name)
    let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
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

// MARK: - Release tag

/// Checks `commit` as the release `tag`. `tagged` requires the annotated tag to
/// exist; a rehearsal runs before it does. A rehearsal of a `candidate` also
/// takes a commit that is not on main yet, if its one parent is origin/main.
/// `refProtected` is GitHub's answer on a run: anything but "true" means no
/// ruleset guards the pushed tag.
func validate(
    tag: String, commit: String, cliVersion: String, tagged: Bool,
    candidate: Bool = false, refProtected: String? = nil, in repository: Repository
) throws -> Notes {
    guard tag.hasPrefix("v"), let wanted = Version(tag.dropFirst()), wanted.patch == 0 else {
        throw Failure("\(tag) is not a release tag of the form vMAJOR.MINOR.0")
    }
    if tagged {
        let reference = "refs/tags/\(tag)"
        guard repository.commit(reference) != nil else { throw Failure("there is no tag \(tag)") }
        let kind = try repository.git(["cat-file", "-t", reference])
        guard kind == "tag" else { throw Failure("\(tag) is not an annotated tag") }
        guard repository.commit(reference) == commit else {
            throw Failure("\(tag) does not point at the checked commit \(commit)")
        }
        if let refProtected, refProtected != "true" {
            throw Failure("\(tag) is not protected: add the tag ruleset for v*, then rerun the run")
        }
    }
    if (try? repository.git(["merge-base", "--is-ancestor", commit, "refs/remotes/origin/main"])) == nil {
        guard candidate, !tagged else { throw Failure("commit \(commit) is not on main") }
        let parents = try repository.git(["rev-list", "--parents", "-n", "1", commit])
            .split(separator: " ").dropFirst().map(String.init)
        guard let main = repository.commit("refs/remotes/origin/main"), parents == [main] else {
            throw Failure(
                "commit \(commit) is not a direct child of origin/main; "
                    + "rebase it on origin/main and rehearse again")
        }
    }

    let others = try repository.git(["tag", "--points-at", commit])
        .split(separator: "\n").map(String.init)
        .filter { $0 != tag && Version($0.hasPrefix("v") ? $0.dropFirst() : $0[...]) != nil }
    guard others.isEmpty else {
        throw Failure("commit \(commit) also has the version tag \(others.joined(separator: ", "))")
    }
    let bare = String(tag.dropFirst())
    guard repository.commit("refs/tags/\(bare)") == nil else {
        throw Failure("a second tag \(bare) exists for this version")
    }

    let source = try version(at: commit, in: repository)
    guard source == wanted else { throw Failure("the source says \(source), not \(bare)") }
    guard cliVersion == bare else { throw Failure("the built coral says \(cliVersion), not \(bare)") }
    let parent = try version(at: "\(commit)^", in: repository)
    guard parent.major == wanted.major, parent.minor + 1 == wanted.minor else {
        throw Failure("\(tag) is not the next minor version after \(parent)")
    }
    return try notes(for: tag, at: commit, in: repository)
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

/// Leaves the title and the text of the release for the publishing job.
func write(_ notes: Notes, in repository: Repository) throws {
    let directory = "\(repository.path)/\(distribution)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    try Data((notes.title + "\n").utf8).write(to: URL(fileURLWithPath: "\(directory)/title.txt"))
    try Data(notes.body.utf8).write(to: URL(fileURLWithPath: "\(directory)/notes.md"))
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

    func annotatedTag(_ name: String, at commit: String) throws {
        let object = try repository.git(
            ["hash-object", "-t", "tag", "-w", "--stdin"],
            input: "object \(commit)\ntype commit\ntag \(name)\ntagger \(person)\n\n\(name)\n")
        try reference("refs/tags/\(name)", object)
    }

    func reference(_ name: String, _ object: String) throws {
        _ = try repository.git(["update-ref", name, object])
    }

    func delete(_ name: String) throws {
        _ = try repository.git(["update-ref", "-d", name])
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
    let good = try scratch.commit("0.3.0", parent: parent, files: files)
    try scratch.reference("refs/remotes/origin/main", good)
    try scratch.annotatedTag("v0.3.0", at: good)

    func check(
        _ commit: String, tag: String = "v0.3.0", cli: String = "0.3.0", tagged: Bool = true
    ) throws -> Notes {
        try validate(tag: tag, commit: commit, cliVersion: cli, tagged: tagged, in: repository)
    }

    let expected = Notes(
        title: "v0.3.0 - Example Name", body: "What it does, with $(quotes) and `marks`.\n")
    guard try check(good) == expected else { throw Failure("self-test: title or text differ") }
    try expect("unprotected tag", fails: "not protected") {
        _ = try validate(
            tag: "v0.3.0", commit: good, cliVersion: "0.3.0", tagged: true, refProtected: "false",
            in: repository)
    }
    try expect("wrong commit", fails: "does not point at") { _ = try check(parent) }
    try expect("mismatched program", fails: "built coral says") { _ = try check(good, cli: "0.2.7") }
    try expect("patch tag", fails: "not a release tag") { _ = try check(good, tag: "v0.3.1") }
    try expect("bare name", fails: "not a release tag") { _ = try check(good, tag: "0.3.0") }
    try expect("leading zero", fails: "not a release tag") { _ = try check(good, tag: "v0.03.0") }

    try scratch.reference("refs/tags/0.3.0", good)
    try expect("duplicate tag", fails: "also has the version tag") { _ = try check(good) }
    try scratch.delete("refs/tags/0.3.0")

    try scratch.reference("refs/tags/v0.3.0", good)
    try expect("lightweight", fails: "not an annotated tag") { _ = try check(good) }
    try scratch.delete("refs/tags/v0.3.0")
    try expect("no tag", fails: "there is no tag") { _ = try check(good) }
    guard try check(good, tagged: false) == expected else { throw Failure("self-test: rehearsal differs") }

    try scratch.reference("refs/remotes/origin/main", parent)
    try expect("off main", fails: "is not on main") { _ = try check(good, tagged: false) }
    func rehearse(_ commit: String) throws -> Notes {
        try validate(
            tag: "v0.3.0", commit: commit, cliVersion: "0.3.0", tagged: false, candidate: true,
            in: repository)
    }
    guard try rehearse(good) == expected else { throw Failure("self-test: candidate differs") }
    try scratch.annotatedTag("v0.3.0", at: good)
    try expect("tag run on a candidate", fails: "is not on main") {
        _ = try validate(
            tag: "v0.3.0", commit: good, cliVersion: "0.3.0", tagged: true, candidate: true,
            in: repository)
    }
    try scratch.delete("refs/tags/v0.3.0")
    let between = try scratch.commit("0.2.8", parent: parent)
    let ahead = try scratch.commit("0.3.0", parent: between, files: files)
    try expect("two commits ahead", fails: "not a direct child") { _ = try rehearse(ahead) }
    let moved = try scratch.commit("0.2.8", parent: parent, files: ["new": "file"])
    try scratch.reference("refs/remotes/origin/main", moved)
    try expect("main moved", fails: "not a direct child") { _ = try rehearse(good) }

    let broken: [(String, String, [String: String])] = [
        ("missing notes", "is missing", ["CHANGELOG.md": changelog]),
        (
            "bad date", "is not a date",
            files.merging(["CHANGELOG.md": "## [v0.3.0] - 2026-02-30\n"]) { $1 }
        ),
        (
            "duplicate entry", "more than one entry",
            files.merging(["CHANGELOG.md": changelog + changelog]) { $1 }
        ),
        (
            "older entry on top", "first changelog entry",
            files.merging(["CHANGELOG.md": "## [v0.2.0] - 2026-01-01\n"]) { $1 }
        ),
        (
            "empty notes", "no text",
            files.merging(["docs/releases/v0.3.0.md": "# v0.3.0 - Example\n\n"]) { $1 }
        ),
        (
            "unnamed notes", "does not start",
            files.merging(["docs/releases/v0.3.0.md": "# v0.3.0\n\nText.\n"]) { $1 }
        ),
        (
            "draft notes", "docs/releases/v0.3.0.md line 4 still has a draft marker",
            files.merging(["docs/releases/v0.3.0.md": text + "Ran: [DRAFT] it worked.\n"]) { $1 }
        ),
        (
            "draft changelog", "CHANGELOG.md line 6 still has a draft marker",
            files.merging(["CHANGELOG.md": changelog + "- [DRAFT, NOT YET RUN] Added.\n"]) { $1 }
        ),
    ]
    for (what, reason, contents) in broken {
        let commit = try scratch.commit("0.3.0", parent: parent, files: contents)
        try scratch.reference("refs/remotes/origin/main", commit)
        try expect(what, fails: reason) { _ = try check(commit, tagged: false) }
    }
    for (what, reason, before) in [
        ("skipped minor", "next minor", "0.1.4"), ("second release", "next minor", "0.3.0"),
    ] {
        let commit = try scratch.commit(
            "0.3.0", parent: try scratch.commit(before, parent: nil), files: files)
        try scratch.reference("refs/remotes/origin/main", commit)
        try expect(what, fails: reason) { _ = try check(commit, tagged: false) }
    }
    let stale = try scratch.commit("0.2.9", parent: parent, files: files)
    try scratch.reference("refs/remotes/origin/main", stale)
    try expect("mismatched source", fails: "the source says") { _ = try check(stale, tagged: false) }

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
    case ("validate", 2), ("rehearse", 1), ("rehearse", 2):
        guard let head = repository.commit("HEAD") else { throw Failure("no commit is checked out") }
        let tagged = arguments[0] == "validate"
        let candidate = !tagged && arguments.count == 2
        if candidate, arguments[1] != "--candidate" { throw Failure("rehearse takes only --candidate") }
        let tag = try tagged ? arguments[1] : "v\(version(at: head, in: repository))"
        let cli = try ProcessInfo.processInfo.environment["CORAL_CLI_VERSION"] ?? builtVersion(in: repository)
        let found = try validate(
            tag: tag, commit: head, cliVersion: cli, tagged: tagged, candidate: candidate,
            refProtected: ProcessInfo.processInfo.environment["GITHUB_REF_PROTECTED"], in: repository)
        try write(found, in: repository)
        print("\(tagged ? "valid" : "rehearsal passed"): \(found.title)")
    case ("self-test", 1):
        try selfTest()
    default:
        throw Failure(
            "usage: Release.swift audit BASE HEAD | preview | validate TAG | "
                + "rehearse [--candidate] | self-test")
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
