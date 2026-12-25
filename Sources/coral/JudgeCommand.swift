import ArgumentParser
import CoralMac
import Foundation

/// `coral judge … [--json]` (§8.9): reads only the policy and the program file, presses and records
/// nothing.
struct Judge: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "judge",
        abstract: "Ask what Coral would decide for one connection, without pressing.")

    @Option(help: "Program path to judge. Required without --file.")
    var path: String?

    @Option(help: "Host name or address to judge. Required without --file.")
    var host: String?

    @Option(help: "Port, 1 to 65535. Required without --file.")
    var port: Int?

    @Option(help: "Program name. Default: the file name of --path.")
    var program: String?

    @Option(name: .customLong("protocol"), help: "tcp or udp. Informational. Default tcp.")
    var protocolName: String?

    @Option(
        help: "apple, ad-hoc, unsigned, or a developer authority, instead of reading the program file.")
    var signer: String?

    @Option(help: "A JSON-lines file of cases instead of the single-case options.")
    var file: String?

    @Option(help: "Read the policy from this file instead of the default policy.")
    var policy: String?

    @Option(name: .customLong("data-dir"), help: "Accepted for uniformity; judge reads no data folder.")
    var dataDir: String?

    @Flag(help: "One JSON object per case.")
    var json = false

    func run() async throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        let policyURL = policy.map { URL(filePath: $0) } ?? paths.policy
        let loaded = try CommandSupport.loadPolicy(
            at: policyURL, home: CoralCommandSupport.homePath(home))
        let cases: [JudgeCommandCase]
        if let file {
            cases = try CoralMac.JudgeCommand.cases(from: Data(contentsOf: URL(filePath: file)))
        } else {
            guard let path, let host, let port else {
                throw CommandError("judge needs --path, --host and --port, or --file")
            }
            cases = [
                JudgeCommandCase(
                    program: program, path: path, host: host, port: port,
                    protocolName: protocolName, signer: signer)
            ]
        }
        let gateway = JudgeGateway(settings: loaded.judge)
        do {
            let output = try await CoralMac.JudgeCommand.run(
                cases: cases, policy: loaded, judge: gateway, json: json, now: Date(),
                home: CoralCommandSupport.homePath(home))
            await gateway.shutdown()
            try CoralCommandSupport.emit(output)
        } catch {
            await gateway.shutdown()
            throw error
        }
    }
}
