import ArgumentParser
import CoralMac

/// `coral service register|unregister|status`: how `install`, `uninstall`, `status` and `doctor`
/// reach the background job, by running the installed binary. Not for people.
struct Service: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "service", shouldDisplay: false)

    @Argument var verb: String

    func run() throws {
        guard let verb = ServiceCommand.Verb(rawValue: verb) else {
            throw ValidationError("register, unregister or status")
        }
        let answer = ServiceCommand.run(verb, app: InstalledApp.running())
        print(answer.line)
        if !answer.succeeded { throw ExitCode(1) }
    }
}
