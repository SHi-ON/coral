/// What a policy says, for its owner to read.
extension Policy {
    /// The lines of `coral policy check`. Entries are numbered as in load errors. Paths under
    /// `home` are written with `~`.
    public func summary(home: String) -> [String] {
        var lines = [
            onUndecided == .leave
                ? "when nothing decides: the alert is left open for you (on_undecided = \"leave\")"
                : "when nothing decides: Allow is pressed for 23 hours, and for 1 hour when the judge "
                    + "fails (on_undecided = \"allow_all\")",
            statement.isEmpty
                ? "statement for the judge: none"
                : "statement for the judge: \"\(DisplayText.quotable(statement, limit: 200))\"",
            "judge: \(underHome(judge.omp, home)), model \(DisplayText.clean(judge.model))",
        ]
        func section(_ title: String, _ name: String, _ entries: [PolicyEntry], named: Bool) {
            lines.append("\(title):")
            let listed = entries.enumerated().filter { $0.element.isNamed == named }
            if listed.isEmpty { lines.append("  none") }
            for (number, entry) in listed {
                lines.append(
                    "  \(name)[\(number)] \(DisplayText.clean(entry.reason)): "
                        + describe(entry, allow: name == "allow", home: home))
            }
        }
        section("programs allowed", "allow", allow, named: true)
        section("programs blocked", "block", block, named: true)
        section("hosts allowed for every program", "allow", allow, named: false)
        section("hosts blocked for every program", "block", block, named: false)
        if !about.isEmpty { lines.append("about texts for the judge: \(about.count)") }
        if !oldKeys.isEmpty { lines.append("old keys without effect: \(oldKeys.joined(separator: ", "))") }
        return lines + entryWarnings.map { "warning: \($0)" }
    }

    /// What loads and is probably not what the owner meant, or is worth knowing.
    public var entryWarnings: [String] {
        var warnings: [String] = []
        if onUndecided == .allowAll {
            warnings.append(
                "on_undecided = \"allow_all\" lets unknown and unsigned programs through, also when "
                    + "the judge fails")
        }
        for (name, entries) in [("allow", allow), ("block", block)] {
            for (number, entry) in entries.enumerated()
            where entry.programs.contains(where: { $0.components == nil }) {
                warnings.append(
                    "\(name)[\(number)]: a program path never matches: it must start with / or ~/ and "
                        + "must not contain ..")
            }
        }
        for entry in allow {
            let reason = DisplayText.quotable(entry.reason)
            if !entry.programs.isEmpty, entry.signer == nil {
                warnings.append(
                    "allow entry \"\(reason)\" names a program by path without a signer: "
                        + "a signed copy at that path is not covered; add signer "
                        + "(and require_signer to pin the path)")
            }
            if entry.anyHost {
                warnings.append(
                    "allow entry \"\(reason)\" has any_host = true: it covers every host and "
                        + "address, and a program block on a host name does not catch the same "
                        + "server by bare address unless a name is recovered")
            }
        }
        return warnings
    }
}

private func describe(_ entry: PolicyEntry, allow: Bool, home: String) -> String {
    var who: [String] = []
    let paths = entry.programs.map { pattern in
        pattern.components.map { underHome("/" + $0.joined(separator: "/"), home) } ?? "(never matches)"
    }
    if !paths.isEmpty { who.append(paths.joined(separator: " or ")) }
    if let signer = entry.signer { who.append("signer \(DisplayText.clean(signer))") }
    var text = who.joined(separator: entry.requireSigner ? " and " : " or ")
    if !entry.bundleIDs.isEmpty {
        text += ", only bundle id " + entry.bundleIDs.map { DisplayText.clean($0) }.joined(separator: " or ")
    }
    let hosts =
        entry.hosts.isEmpty
        ? (allow && entry.anyHost ? "every host and address" : "every host")
        : entry.hosts.map(describe).joined(separator: ", ")
    text += text.isEmpty ? hosts : " -> \(hosts)"
    if !entry.ports.isEmpty {
        let ports = entry.ports.map {
            $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)"
        }
        text += ", ports " + ports.joined(separator: ", ")
    }
    if let hours = entry.expiresHours { text += ", for \(hours) hours at a time" }
    if entry.overGeneralBlocks { text += ", ranks above general blocks" }
    return text
}

private func describe(_ host: HostPattern) -> String {
    switch host {
    case .any: "every host"
    case .name(let name): DisplayText.clean(name)
    case .address(let address): address.description
    case .range(let bytes, let prefix): "\(IPAddress(bytes: bytes))/\(prefix)"
    }
}

private func underHome(_ path: String, _ home: String) -> String {
    let home = "/" + pathComponents(home).joined(separator: "/")
    let path = DisplayText.clean(path)
    guard home != "/", path == home || path.hasPrefix(home + "/") else { return path }
    return "~" + path.dropFirst(home.count)
}
