import Darwin
import Foundation

/// The policy a new owner starts from, and `policy/example.toml`: compiled in, so the installed app
/// has it without a clone.
public enum StarterPolicy {
    public static let text = #"""
        # Coral policy.
        #
        # Your own copy is ~/.config/coral/policy.toml. `coral policy init` writes this
        # starter there if you have none. Only `coral policy use` replaces your file. Edit it,
        # then run `coral policy check`; the running listener reads it by itself. Every
        # key is explained in docs/policy.md.
        #
        # There is no switch in this file: `coral listen on` and `coral listen off` turn
        # Coral on and off. A new installation starts off.

        # Your plain words for the judge, sent with every case it is asked about. Write
        # what you want allowed and what you want blocked.
        statement = "Allow what a program needs. Do not allow telemetry."

        # What to do when neither this policy nor the judge gives a clear answer:
        #   "leave"      press nothing and leave the alert open for you (the default)
        #   "allow_all"  press Allow for a limited time instead. Unknown and unsigned
        #                programs get through, also when the judge fails.
        on_undecided = "leave"

        # Block entry: telemetry hosts, for every program, because the entry names none.
        # A name also covers its subdomains.
        [[block]]
        reason = "telemetry"
        hosts = ["metrics.example.com", "telemetry.example.com"]

        # Allow entry: one made-up program may reach one host on one port. It is named
        # by path and by signer (its developer team), and require_signer = true holds
        # both to be true. Replace them with your own program's values, or delete the
        # entry. A path alone does not allow a signed program that lies at that path.
        # `~` at the start of a path is your home folder.
        [[allow]]
        reason = "ExampleApp may reach its files host"
        programs = ["/Applications/ExampleApp.app"]
        signer = "EXMPL12345"
        require_signer = true
        hosts = ["files.example.com"]
        ports = ["443"]

        # The judge program. Remove the "#" if `omp` is not in /opt/homebrew/bin,
        # /usr/bin or /bin, and give the path `command -v omp` prints.
        # [judge]
        # omp = "~/.local/bin/omp"

        """#

    /// What a write did: whether the file is new, and whether its folder is open to everyone.
    struct Written {
        var created: Bool
        var folderIsWorldReadable: Bool
    }

    /// The starter, created with mode 0600 and never overwritten. A folder Coral creates is
    /// restricted to 0700; a folder that was already there keeps its permissions.
    static func writeIfMissing(at url: URL) throws -> Written {
        let folder = url.deletingLastPathComponent()
        let folderPath = folder.path(percentEncoded: false)
        let existed = FileManager.default.fileExists(atPath: folderPath)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw CommandError("creating \(folderPath) failed: \(error.localizedDescription)")
        }
        var open = false
        if existed {
            let mode =
                (try? FileManager.default.attributesOfItem(atPath: folderPath))?[.posixPermissions]
                as? Int
            open = mode.map { $0 & 0o004 != 0 } ?? false
        } else {
            do {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o700], ofItemAtPath: folderPath)
            } catch {
                throw CommandError("making \(folderPath) private failed: \(error.localizedDescription)")
            }
        }
        do {
            return Written(
                created: try PrivateFile.create(Data(text.utf8), at: url), folderIsWorldReadable: open)
        } catch {
            throw CommandError(
                "writing the default policy at \(url.path(percentEncoded: false)) failed: "
                    + error.localizedDescription)
        }
    }
}
