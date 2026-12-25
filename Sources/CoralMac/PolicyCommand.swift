import CoralCore
import Darwin
import Foundation

/// `coral policy …`: where the policy is, a starter, a check, and a safe replacement. None of them
/// presses anything or touches the switch.
public enum PolicyCommand {
    public static func path(_ paths: CoralPaths) -> CommandOutput {
        CommandOutput(lines: [paths.policy.path(percentEncoded: false)])
    }

    public static func initialize(
        _ paths: CoralPaths, installed: InstalledApp? = .running()
    ) throws -> CommandOutput {
        try refuseInTestVersion(installed)
        let shown = shown(paths.policy)
        if let target = linkTarget(paths.policy),
            !FileManager.default.fileExists(atPath: paths.policy.path(percentEncoded: false))
        {
            throw CommandError("\(shown) is a link to \(target), which does not exist; nothing was written")
        }
        let written = try StarterPolicy.writeIfMissing(at: paths.policy)
        guard written.created else {
            return CommandOutput(lines: ["a policy already exists at \(shown); left unchanged"])
        }
        return CommandOutput(lines: [
            "wrote the starter policy at \(shown)", "edit it, then run: coral policy check",
        ])
    }

    /// Loads `file`, or the policy in use, without using it.
    public static func check(_ paths: CoralPaths, file: URL?, home: String) throws -> CommandOutput {
        let url = file ?? paths.policy
        let hint = file == nil ? ": run \"coral policy init\"" : ""
        let loaded = try load(url, home: home, hint: hint)
        var output = CommandOutput(lines: ["\(shown(url)) loads"] + loaded.policy.summary(home: home))
        if let mode = openMode(url) {
            output.notes.append(
                "warning: \(shown(url)) is open to other users (mode \(mode)); "
                    + "keep it private with: chmod 600")
        }
        return output
    }

    /// Puts a copy of `file` in place of the policy, in one step, and keeps the one before beside
    /// it. A file that does not load changes nothing.
    public static func use(
        _ paths: CoralPaths, file: URL, home: String, installed: InstalledApp? = .running()
    ) throws -> CommandOutput {
        try refuseInTestVersion(installed)
        let target = paths.policy
        let loaded = try load(file, home: home, hint: "")
        if let destination = linkTarget(target) {
            throw CommandError(
                "\(shown(target)) is a link to \(destination); nothing was changed. Edit that file and "
                    + "run \"coral policy check\", or remove the link and run this again")
        }
        let present: Data?
        do {
            present = try PrivateFile.readPolicy(target)
        } catch {
            throw CommandError("\(shown(target)): \(DisplayText.clean("\(error)")); nothing was changed")
        }
        if present == loaded.data && openMode(target) == nil {
            return CommandOutput(lines: ["\(shown(target)) already holds this policy; left unchanged"])
        }
        var lines: [String] = []
        do {
            try PrivateFile.makeFolder(for: target)
            let backup = try present.map { try keep($0, beside: target) }
            try PrivateFile.write(loaded.data, to: target)
            lines.append("\(shown(target)) is now a copy of \(shown(file))")
            if let backup {
                lines.append("the policy before is kept; to go back: coral policy use '\(shown(backup))'")
            }
        } catch {
            throw CommandError("replacing \(shown(target)) failed: \(error.localizedDescription)")
        }
        lines.append("a running listener takes it over by itself")
        return CommandOutput(lines: lines + loaded.policy.summary(home: home))
    }

    /// An installed Coral with its own data folder is a version under test: it reads the owner's
    /// policy, which the version in use reads too, and never writes it.
    private static func refuseInTestVersion(_ installed: InstalledApp?) throws {
        guard installed?.dataDirectory == nil else {
            throw CommandError(
                "this Coral is a version under test, installed with its own data folder: it reads your "
                    + "policy and does not write it. \"coral policy check <file>\" works here")
        }
    }

    private static func load(_ url: URL, home: String, hint: String) throws -> (data: Data, policy: Policy) {
        let found: Data?
        do {
            found = try PrivateFile.readPolicy(url)
        } catch {
            throw CommandError("\(shown(url)): \(DisplayText.clean("\(error)"))")
        }
        guard let data = found else { throw CommandError("no policy file at \(shown(url))\(hint)") }
        do {
            return (data, try Policy(data: data, home: home))
        } catch {
            throw CommandError("\(shown(url)) does not load: \(DisplayText.clean(error.description))")
        }
    }

    /// The first free `name.backup-N`, so no earlier one is lost.
    private static func keep(_ data: Data, beside url: URL) throws -> URL {
        var number = 1
        while true {
            let backup = url.deletingLastPathComponent()
                .appending(path: "\(url.lastPathComponent).backup-\(number)")
            if try PrivateFile.create(data, at: backup) { return backup }
            number += 1
        }
    }

    private static func shown(_ url: URL) -> String {
        DisplayText.clean(url.path(percentEncoded: false))
    }

    /// Where a symbolic link points; nil if `url` is no link.
    private static func linkTarget(_ url: URL) -> String? {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false)))
            .map { DisplayText.clean($0) }
    }

    /// The mode, in octal, of a file that other users can read or write.
    private static func openMode(_ url: URL) -> String? {
        var status = stat()
        guard stat(url.path(percentEncoded: false), &status) == 0, status.st_mode & 0o077 != 0 else {
            return nil
        }
        return "0" + String(status.st_mode & 0o777, radix: 8)
    }
}
