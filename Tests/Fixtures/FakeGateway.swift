import Darwin
import Foundation

// A fake `omp auth-gateway stdio` for JudgeGatewayTests. Compiled by the tests
// with swiftc; not part of any target. Behaviour comes from $HOME/fake-mode.txt,
// read at startup for exit modes and again for every request otherwise.
// Arguments "hold", "hang" and "listener" select helper roles used by the tests.

let arguments = CommandLine.arguments
let home = ProcessInfo.processInfo.environment["HOME"] ?? "/tmp"

func homeFile(_ name: String) -> String {
    (home as NSString).appendingPathComponent(name)
}

func appendLine(_ path: String, _ line: String) {
    let data = Data((line + "\n").utf8)
    if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        try? data.write(to: URL(filePath: path))
    }
}

func writeText(_ path: String, _ text: String) {
    try? Data(text.utf8).write(to: URL(filePath: path))
}

func currentMode() -> String {
    let text = try? String(contentsOf: URL(filePath: homeFile("fake-mode.txt")), encoding: .utf8)
    return text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "answer"
}

func ownPath() -> String {
    let arg = arguments.first ?? "fake-gateway"
    if arg.hasPrefix("/") { return arg }
    return (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(arg)
}

func sleepForever() -> Never {
    while true { Thread.sleep(forTimeInterval: 60) }
}

func spawnInherited(_ args: [String]) {
    // posix_spawn keeps our process group, unlike Process which starts a new one;
    // the holder must die with the group the gateway stands in.
    var pid: pid_t = 0
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    var argv: [UnsafeMutablePointer<CChar>?] = ([ownPath()] + args).map { strdup($0) }
    argv.append(nil)
    let path = strdup(ownPath())
    defer {
        for pointer in argv {
            if let pointer { free(pointer) }
        }
        free(path)
    }
    _ = posix_spawn(&pid, path, &actions, nil, &argv, environ)
}

func spawnSelf(_ args: [String], stdin: Any?, stdout: Any?) -> Process {
    let child = Process()
    child.executableURL = URL(filePath: ownPath())
    child.arguments = args
    child.standardInput = stdin as? FileHandle ?? stdin as? Pipe
    child.standardOutput = stdout as? FileHandle ?? stdout as? Pipe
    child.standardError = FileHandle.nullDevice
    try? child.run()
    return child
}

func writeLine(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func answerObject(
    id: String, telemetry: Double = 0.05, status: Any = 200, message: String? = nil,
    omitKnown: Bool = false
) -> String {
    var body: [String: Any] = [:]
    if let message {
        body = ["error": ["message": message, "type": "not_found"]]
    } else {
        func entry(_ value: Double) -> [String: Any] { ["type": "noul", "noul": value] }
        var answers: [String: Any] = [
            "telemetry": entry(telemetry),
            "forbidden": entry(0.06),
            "expected": entry(0.91),
        ]
        if !omitKnown { answers["known"] = entry(0.95) }
        body = ["answers": answers]
    }
    let object: [String: Any] = ["id": id, "status": status, "body": body]
    let data = try! JSONSerialization.data(withJSONObject: object)
    return String(decoding: data, as: UTF8.self)
}

func writeAnswer(id: String, telemetry: Double = 0.05) {
    writeLine(answerObject(id: id, telemetry: telemetry))
}

if arguments.contains("hold") {
    let index = arguments.firstIndex(of: "hold")!
    appendLine(arguments[index + 1], "\(getpid())")
    sleepForever()
}

if arguments.contains("listener") {
    let input = Pipe()
    let output = Pipe()
    let child = spawnSelf(["hang"], stdin: input, stdout: output)
    writeText(homeFile("listener-child.pid"), "\(child.processIdentifier)")
    _ = input
    _ = child
    sleepForever()
}

if arguments.contains("hang") {
    appendLine(homeFile("pids.txt"), "\(getpid())")
    while let line = readLine(strippingNewline: false) {
        appendLine(homeFile("requests.txt"), line.trimmingCharacters(in: .newlines))
    }
    appendLine(homeFile("exited.txt"), "\(getpid())")
    exit(0)
}

// Gateway mode: omp auth-gateway stdio
appendLine(homeFile("pids.txt"), "\(getpid())")
let envText =
    ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }.sorted()
    .joined(separator: "\n")
writeText(homeFile("environment.txt"), envText)
writeText(homeFile("cwd.txt"), FileManager.default.currentDirectoryPath)

switch currentMode() {
case "exitAtStart":
    exit(3)
case "exitWithChild":
    spawnInherited(["hold", homeFile("holders.txt")])
    for _ in 0..<400 {
        if let text = try? String(
            contentsOf: URL(filePath: homeFile("holders.txt")), encoding: .utf8),
            !text.isEmpty
        {
            break
        }
        Thread.sleep(forTimeInterval: 0.005)
    }
    exit(0)
default:
    break
}

// The banner of a gateway that is ready. A test holds it back to make the start slow.
while FileManager.default.fileExists(atPath: homeFile("hold-banner")) {
    Thread.sleep(forTimeInterval: 0.005)
}
writeLine(#"{"ready":true,"version":"0.0.0"}"#)

var count = 0
var firstID: String?
var buffered: [(id: String, host: String)] = []

while let raw = readLine(strippingNewline: false) {
    let line = raw.trimmingCharacters(in: .newlines)
    appendLine(homeFile("requests.txt"), line)
    count += 1
    var id = ""
    var host = ""
    if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
        id = object["id"] as? String ?? "\(object["id"] ?? "")"
        let state = (object["body"] as? [String: Any])?["state"] as? [String: Any]
        host = state?["host"] as? String ?? ""
    }
    if host.hasPrefix("badpath") {
        writeLine(answerObject(id: id, status: 404, message: "unknown path"))
        continue
    }
    switch currentMode() {
    case "hang":
        break
    case "reverse":
        buffered.append((id, host))
        if buffered.count == 4 {
            for (index, item) in buffered.enumerated().reversed() {
                writeAnswer(id: item.id, telemetry: Double(index) * 0.11)
            }
            buffered.removeAll()
        }
    case "answerFirst":
        if count == 1 { writeAnswer(id: id) }
    case "junk":
        writeLine("this is not json")
        writeLine("{}")
        writeAnswer(id: "unknown-999", telemetry: 0.5)
        writeAnswer(id: id, telemetry: 0.11)
        writeAnswer(id: id, telemetry: 0.99)
    case "replay":
        if let firstID { writeAnswer(id: firstID, telemetry: 0.99) }
        if firstID == nil {
            firstID = id
            writeAnswer(id: id, telemetry: 0.22)
        } else {
            writeAnswer(id: id, telemetry: 0.33)
        }
    case "oversize":
        writeLine(String(repeating: "a", count: 2_000_000))
        writeAnswer(id: id)
    case "stderrFlood":
        FileHandle.standardError.write(Data(repeating: UInt8(ascii: "e"), count: 2_000_000))
        writeAnswer(id: id)
    case "error404":
        writeLine(answerObject(id: id, status: 404, message: String(repeating: "x", count: 500)))
    case "badstatus":
        writeLine(answerObject(id: id, status: "200"))
    case "missingAnswer":
        writeLine(answerObject(id: id, omitKnown: true))
    case "badscore":
        writeAnswer(id: id, telemetry: 1.5)
    default:
        writeAnswer(id: id)
    }
}

appendLine(homeFile("exited.txt"), "\(getpid())")
exit(0)
