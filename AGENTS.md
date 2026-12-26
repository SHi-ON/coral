# Working on Coral

This file is for changing Coral's source. Operating an installed Coral is described in
[SKILL.md](SKILL.md).

Read `docs/spec-core.md` and `docs/spec-live.md`, and the matching cases in
`docs/test-cases-core.md` and `docs/test-cases-live.md`, before changing behavior.
The specs are the source for what Coral does. If code and spec disagree, fix the
spec first, then the code.

## Build and test

Checks for every change:

```sh
swift format lint --strict -r Sources Tests Tools Package.swift
swift build -c release --only-use-versions-from-resolved-file
swift test --filter <suite>
swift Tools/Release.swift audit origin/main HEAD
```

The suite is named after the file under test. Run the focused suites while you work, and the whole
set one test at a time before a change lands, as CI does:

```sh
swift test --no-parallel --only-use-versions-from-resolved-file
```

Timed tests can fail on a small or busy machine when tests run side by side. For changes to
packaging or release checks, also run `swift Tools/Release.swift self-test` and, after a release
build, `swift Tools/Release.swift preview`.

CI (`.github/workflows/ci.yml`) runs on pull requests, on `main`, by hand and as the first step of
a release, on the `xcode-27` runner with Xcode 27.3 and a read-only token. A newer push cancels
the older run of a pull request or branch.

Build and test need macOS 27.0. Pressing buttons needs macOS 27.3.

CI has no LuLu, no permissions and no signing identity. A green run says nothing about macOS
permissions, the background job or real alerts. Those need the live cases in
`docs/test-cases-live.md`, run by the owner of a Mac. Do not mark them done from a test run.

## Layout

| Path | Content |
|---|---|
| `Sources/CoralCore/` | Pure logic: value types and pure functions. No accessibility, Security or database handle |
| `Sources/CoralMac/` | Everything that touches macOS |
| `Sources/coral/` | Commands and the listener, one binary |
| `Sources/CoralTestSupport/` | Fakes for the protocols in CoralCore |
| `Tests/CoralCoreTests/`, `Tests/CoralMacTests/` | Tests |
| `Tests/Fixtures/` | Invented fixtures: policy files, LuLu rules, gateway |
| `Tools/Release.swift` | Version audit, source archive and release checks |
| `SKILL.md` | How an agent operates an installed Coral |
| `docs/` | `setup.md`, `how-it-works.md`, `policy.md` (the owner's guide; its `toml` examples are tested), `spec-core.md`, `spec-live.md`, `test-cases-core.md`, `test-cases-live.md` |
| `policy/example.toml` | Commented starter policy with neutral, made-up programs; the same text as `StarterPolicy.swift` |
| `Package.swift`, `Package.resolved`, `.swift-format`, `.github/workflows/` | Package, pins, format, CI and release |

Protocols with fakes: `WindowDriver`, `ProgramVerifier`, `RulesSource`, `Judge`,
`NameResolver`, `LedgerStore`, `Journal`, `Notifier`, `SessionState`. Time in
logic comes from an injected monotonic clock; the wall clock is only for rule
expiry, creation times and log text.

One pure state machine, `AlertBook`, owns every alert and is the only thing that
may finish one. The listener is one actor on its own serial queue and holds the
book, the window driver, the press and the journal there. It goes on while a press
waits for the program check or for LuLu's rules.

## Safety rules

A change that breaks one of these is wrong even if its tests pass.

1. Before every change to an alert window, check permission, session, switch,
   stop file, journal, the bound control and what the owner is doing. Before
   Allow or Block also check LuLu's identity, the program, the alert's content,
   the owner's choices, scope, duration and LuLu's rules. Something unreadable
   counts as "no".
2. One press at a time per user, also across installations. A press is never
   repeated on the same alert, not even after a restart.
3. An Allow or Block for a running program that LuLu's rules do not confirm
   within 10 seconds, or that produced a different rule, stops Coral until the
   owner turns it on again.
4. An empty or unreadable window list on its own, a lock, a failed check, a
   judge error or a timeout never finishes an alert.
5. A record says "allow" or "block" only after a confirmed press. An ambiguous
   result (the owner may have clicked in the same instant) is recorded as such
   and stops Coral.
6. Rules are always limited to one remote endpoint.
7. The owner wins: Coral holds while he moves the pointer over the alert or
   clicks, and never overwrites a control he changed.
8. Names, paths, hosts and arguments come from strangers. They are never used
   as commands or instructions, are cleaned before display, and a name alone
   never proves who a program is.
9. Coral never writes LuLu's files and never sends clicks or keys. It uses only
   `AXPress`, `AXCancel` and values in a verified alert window.

## Rules for every change

- One language: Swift 6 language mode everywhere, tools and tests included.
  No shell scripts, no other language, no Xcode project. Swift Package Manager
  only.
- The version lives only in `Sources/CoralCore/Version.swift`. Every commit raises
  PATCH in the same commit. A release raises MINOR, resets PATCH to 0 and adds its
  changelog entry and notes. CI checks every new commit. Do not copy the version
  anywhere else.
- Releases are `vMAJOR.MINOR.0` tags only. A published tag is never moved or
  deleted; a repository rule for `v*` tags limits who can create them and refuses
  updates and deletion.
  [docs/RELEASING.md](docs/RELEASING.md) has the process.
- A change to a pin (`Package.resolved`, an action's commit SHA, the runner or the
  Xcode version) is reviewed as a change of its own. Try a newer toolchain on a
  branch before changing the runner or the documented minimum.
- CI installs a preview through the Homebrew tap, pinned to a full tap commit.
  Refresh that pin here whenever the tap's formula template or `scripts/smoke.rb`
  changes.
- `Package.swift`, `Package.resolved`, `Version.swift`, the shared types in
  CoralCore, and the command list are changed only while integrating, one item
  after the other. One commit per item.
- No test waits for real time, uses the network, needs LuLu, or asks for a
  permission. Use the fakes in `CoralTestSupport` and injected clocks.
- Only `coral policy use` replaces the owner's policy file, keeping the one before. Install
  and `coral policy init` write the starter only if the file is missing.
- Coral reads LuLu's rules file; it never writes it.
- Keep the repository public-safe: no real names, hosts, home paths, ids, private
  products, or local folders in code, tests, fixtures or docs. Use invented
  programs and example hosts.
- Keep `CoralCore` free of macOS frameworks that touch accessibility, Security
  or SQLite. Handles stay where they are made.
- Dependencies stay few and pinned in the committed `Package.resolved`:
  swift-argument-parser, swift-subprocess (which brings swift-system),
  TOMLDecoder. SQLite is the system's.
