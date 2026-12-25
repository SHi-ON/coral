# Coral

Coral answers the connection alerts of the [LuLu](https://github.com/objective-see/LuLu)
firewall by itself, for the owner of the Mac. It reads a LuLu alert, checks which
program is really asking, applies your policy, asks an AI judge when the policy has
no answer, presses Allow or Block, and proves the result from the rules LuLu saves.
If a result does not match what Coral meant to do, Coral stops itself until you turn
it on again.

**Coral answers a firewall on your behalf, so read [Risks and limits](#risks-and-limits) first.**
It is young software without a release yet. It installs switched off.

Coral is written in Swift. It is a background listener with no window of its own.
For one ordinary alert that nobody is touching, it is designed to press the button
within 2 seconds when the policy decides and within 10 seconds when the judge is asked.

## Risks and limits

- A wrong Allow lets a program reach a host you would rather it could not. A wrong
  Block can break a program you need. The rules Coral's presses save stay in LuLu.
- The judge is an AI model. It can be wrong, and the names it judges are chosen by
  the program that connects.
- What the judge needs to know about a connection leaves your Mac
  ([what is sent](#what-is-sent-to-the-judge-and-what-never-leaves-the-mac)).
- Coral does not protect you from a program already running as your user
  ([SECURITY.md](SECURITY.md)).
- It is made for one setup: LuLu 4.6.0 on Apple silicon with macOS 27.3. A newer LuLu
  may change its alert window.

Coral is not a firewall and does not replace LuLu. It does not review LuLu's
passive-mode blocks, edit or replace LuLu's rules file, restart LuLu, or run as root.
There is no menu bar app or settings window, and no App Store version.

## Requirements

- An Apple silicon Mac with macOS 27.3 or later. The code builds and its tests run on macOS 27.0,
  but Coral presses buttons only on 27.3 or later, because the per-app permission it needs exists
  only there
- Xcode 27.3 (Swift tools 6.4), for building
- A code signing certificate in your keychain (a free Apple ID is enough)
- LuLu 4.6.0, running with passive mode off (LuLu shows no alerts in passive mode)
- The `omp` command, signed in to a model provider, with a model for its `judge` role

Intel Macs and macOS before 27 are not supported.

## How it works

1. Coral reads LuLu's alert windows every 500 ms. It does not use LuLu's log.
2. Before it acts, Coral checks that the window belongs to a verified LuLu,
   and that the asking program is the program that really started the connection:
   its signature, its file, and its start time and path, checked again and again
   right up to the press. A program it cannot verify is never pressed for.
3. Your policy decides first: blocks and allows in `~/.config/coral/policy.toml`,
   then Block and Allow decisions you recorded yourself. A safe policy file beats
   the judge; a block you record beats every allow.
4. If the policy has no answer, Coral asks the judge through `omp`. The judge is
   asked only about ports 53, 80 and 443, and never about its own program. If the
   judge is unsure, or cannot be reached, Coral follows your `on_undecided`
   setting (below).
5. Coral sets the rule scope to the single remote endpoint, sets the duration,
   presses one button at a time, and then reads LuLu's rules back for up to
   10 seconds to prove the press saved the rule it meant to save. A new rule that
   conflicts with the press, or no confirming rule at all, stops Coral.
6. Coral never presses twice on the same alert, not even after a restart. An alert
   it cannot answer is left open with a stated reason, never forgotten. An empty
   or unreadable window list, a locked screen, a failed check, a judge error or a
   timeout never finishes an alert.

You win over Coral. While you move the pointer over an alert or click, Coral holds
and retries. It never overwrites a control you changed. If you answer an alert
first, Coral records that the alert closed before it was answered.

Two cases are worth knowing:

- If the asking program has ended (its process no longer exists), Coral waits,
  then closes the alert with Block and Once. LuLu saves no rule for that. Because
  LuLu preselects the scope and duration of the next alert from the last answer,
  your next alert may preselect Once after Coral closes one this way. Coral's
  presses in general change what LuLu preselects for you next.
- If the details in an alert are closed, Coral opens them once, only when nothing
  else is in the way, and only then decides. If you close them again, Coral leaves
  them closed.

## What is sent to the judge, and what never leaves the Mac

Coral sends to the judge, through `omp`, only these fields:

- the program name
- the last 200 characters of the program's path, with your home folder written as `~`
- the signer (Apple, a developer name, ad hoc or unsigned)
- the host or recovered name, and the port
- your policy statement
- your policy's about text for this program, if you wrote any

Where an alert shows only an address and Coral has no name for it, the host sent is that address.
The parent process is not sent, and no address is sent beside a name.

A connection your policy or your own decision settles sends nothing. Nothing is sent for alerts the policy or you decided, for the judge's own program,
for ports the judge is not asked about, or for unsafe input. The judge's questions
are fixed; they never contain text from the alert.

These never leave the Mac as judge input: program arguments, process ids, your block
and allow lists, LuLu's rules, your history and past choices, and the environment.
The judge process runs with a clean environment and its error output is discarded,
because it can carry credentials.

One other thing leaves the Mac: when an alert shows a bare address, Coral looks up
candidate names for that address with the system resolver, so the policy can match a
name as well as the address. LuLu's rule still covers only the address.

Everything else Coral writes stays on your Mac: the policy, the ledger and records,
the press journal, and the diagnostic log listed under [Files](#files). Coral reads
LuLu's rules file but never writes it.

## Setup

Do these steps in order, in Terminal.

### 1. Xcode

Install Xcode 27.3 from the App Store or from
[Apple's developer downloads](https://developer.apple.com/download/all/), open it once, then
select it and check the version:

```sh
sudo xcode-select -s /Applications/Xcode.app
swift --version
```

Use your Xcode's path if it is not `/Applications/Xcode.app`. `swift --version` must report 6.4
or later.

### 2. A signing certificate

In Xcode, open Settings > Accounts, add your Apple ID, choose Manage Certificates and add an
Apple Development certificate. Then check that macOS sees it:

```sh
security find-identity -v -p codesigning
```

It must list at least one valid identity. Install signs the app with the first one listed.

Without a certificate, install still finishes, warns, and signs the app ad hoc. Such a build never
presses anything, and `coral doctor` reports it. Add the certificate and run install again.

### 3. Get the code

```sh
git clone https://github.com/Aureuma/coral.git
cd coral
```

Run the next two steps from this folder.

### 4. Build

```sh
swift build -c release
```

### 5. Install

```sh
.build/release/coral install
```

Install writes the starter policy if you do not have one yet (it never overwrites an existing
policy), builds and signs `~/Applications/Coral.app`, links `~/.local/bin/coral` to its binary,
and registers the background listener (`com.shi-on.coral.listener`). If macOS asks you to approve
the background job, approve it in System Settings > General > Login Items. A new installation
starts switched off. An update keeps the switch as it was.

macOS does not search `~/.local/bin` by default. Add it to your `PATH`:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
source ~/.zshrc
coral --version
```

### 6. The judge

Coral asks its judge through [omp](https://omp.sh). Install it and sign in to any model provider
it supports:

```sh
curl -fsSL https://omp.sh/install | sh
omp login
command -v omp
```

Open a new terminal if `omp` is not found right after installing. Then give omp a model for its
`judge` role. The file is `config.yml` in the folder that `omp config path` prints, normally
`~/.omp/agent/config.yml`. Add, for example:

```yaml
modelRoles:
  judge: typesafe/jev-1.14.0
```

Use a model of a provider you signed in to. `omp models --kind all` lists the models, and
[omp's model documentation](https://github.com/can1357/oh-my-pi/blob/main/docs/models.md)
describes the judge role. A provider may charge for use.

The background listener searches only `/opt/homebrew/bin`, `/usr/bin` and `/bin`. If
`command -v omp` printed another place, name it in your policy (`coral policy path`), at the end
of the file:

```toml
[judge]
omp = "~/.local/bin/omp"
```

Then make the policy yours ([docs/policy.md](docs/policy.md)) and run `coral policy check`. The
starter has `on_undecided = "leave"`: when nobody gives a clear answer, Coral leaves the alert
open for you. If you already have a policy from another Mac, run `coral policy use <file>`.

### 7. Permission, for LuLu only

Ask through the app, so that macOS asks for Coral and not for your terminal:

```sh
open -n ~/Applications/Coral.app --args permission
```

Then open System Settings > Privacy & Security > System & App Protection Override, select Coral,
choose LuLu as the app it may make requests to, and set it to At Any Time. Coral never asks for
access to all apps. Without this permission Coral does not press buttons.

### 8. Notifications

```sh
open -n ~/Applications/Coral.app --args notify on
```

Allow notifications when macOS asks. Coral notifies you when it stops itself, loses its
permission, cannot reach the judge, sees LuLu restart or cannot load your policy.

### 9. Check

```sh
coral status
coral doctor
```

If `status` or `doctor` still reports the permission as missing or unknown after you granted it,
restart the listener, wait a few seconds and check again:

```sh
launchctl kickstart -k gui/$(id -u)/com.shi-on.coral.listener
```

`doctor` checks LuLu (including that passive mode is off), the policy, the background job, the app
signature, the permission, notifications, and one live judge call. Fix every `problem:` line before
you switch Coral on.

### 10. Switch on

```sh
coral listen on
coral status
```

## Updating

```sh
cd coral
git pull
swift build -c release
.build/release/coral install
coral status
coral doctor
```

An update keeps your policy, your records and the switch as they were. If `doctor` reports the
permission as missing afterwards, grant it again (step 7).

## Switching off

```sh
coral listen off
```

There is one switch and no pause. Switched off, Coral still reads alerts and records
what it would have done, but it presses nothing and opens nothing. `coral listen check`
is read-only: it reports what Coral would do and changes nothing.

Editing the policy never turns Coral on or off. A policy that does not load never
replaces the last good one, and Coral does not press until it loads again.

## Removal

```sh
coral listen off
coral uninstall
```

Uninstall removes the background job and the `~/.local/bin/coral` link, and keeps the policy and
ledger. To remove the rest, delete `~/Applications/Coral.app`, `~/.config/coral`,
`~/Library/Application Support/Coral` and `~/Library/Logs/Coral`, and remove Coral under System &
App Protection Override. If install moved an older Coral aside, rename `~/.local/bin/coral.older`
back to `coral`.

Rules that Coral's presses saved stay in LuLu. Delete the ones you do not want in LuLu's Rules
window. From then on you answer LuLu's alerts yourself again.

## When the screen is locked

While the screen is locked or the display is off, Coral does not read alert windows
and does not press anything. Locked counts as unreadable, never as "no windows", so
no alert is finished because Coral could not see it. `status` says since when the
screen has been locked. Right after you unlock, Coral checks alerts at once.

## Policy in brief

The policy is one TOML file, yours, at `~/.config/coral/policy.toml`. **[docs/policy.md](docs/policy.md)
is the guide:** how a decision is made, every key, recipes, trying it, moving it to another Mac and
going back. `coral policy init` writes the commented [starter](policy/example.toml),
`coral policy check` says what a file does, and `coral policy use <file>` puts one in place. Unsafe
input and unverified programs are refused before anything else. Then, in order:
policy blocks that name a program or signer; a Block you recorded for exactly this
connection; priority allows; general policy blocks; other policy allows; an Allow
you recorded; your Block for a related host; saved judge scores less than 23 hours
old with the same basis; the judge; and finally `on_undecided`.

`on_undecided` is `"leave"` by default. The other value, `"allow_all"`, presses
Allow when the judge is unsure — for 23 hours — and for 1 hour when the judge fails.
That lets unknown and unsigned programs through. It is your explicit choice; see
[SECURITY.md](SECURITY.md).

Rules Coral saves are always limited to one remote endpoint. A policy allow can be
limited with `expires_hours` (1 to 23 hours). Judge-based allows last 23 hours, so
the connection is judged again each day.

## Commands

- `coral listen` — run the listener (normally started by macOS)
- `coral listen on|off|check` — the switch; `check` changes nothing
- `coral permission` — ask for access to LuLu only
- `coral notify on|status` — notifications; only `on` asks, and only from inside the app
- `coral status [--json]` — switch, open alerts, listener, permission, lock and judge state
- `coral doctor` — check the installation and report problems with fixes
- `coral log [ID] [--left] [--limit N]` — recorded decisions; `--left` lists alerts left open
- `coral allow ID…` / `coral block ID…` — record your decision for a connection;
  `allow` is refused when the policy blocks it
- `coral undo ID` — remove your recorded decision (it deletes no LuLu rule)
- `coral policy path|init|check|use` — find, start, check and replace your policy
- `coral judge … [--json]` — ask what the judge path would decide; presses nothing
- `coral rules list [FILTER] [--json]` — read LuLu's rules
- `coral install` / `coral uninstall` — install or remove the app and background job
- `coral --version`, `coral --help`

`install` also accepts `--app <path>`, `--data-dir <path>` and `--no-link`, to install
a version under test beside the one in use. The installed program knows its own app and
data folder, so its commands need neither option.

Only `Coral.app` gets the `~/.local/bin/coral` link. An older Coral program found there
is moved aside to `coral.older`; any other program is left alone and `install` stops.

## Files

| Path | Use |
|---|---|
| `~/.config/coral/policy.toml` | Your policy. Only `coral policy use` replaces it, and keeps the one before |
| `~/Library/Application Support/Coral/` | `coral.db` (ledger and switch), `listen-log.jsonl`, `listen-status.json`, `listen-stopped.json`, `press-journal.json`, `listen.lock` |
| `com.shi-on.coral.press.lock` in your temporary folder | Lets one press run at a time for you, across installations |
| `~/Library/Logs/Coral/listen.log` | Diagnostics, 5 MB, one old file kept |
| `~/Applications/Coral.app`, `~/.local/bin/coral` | The app, and a link to its binary |
| `/Library/Objective-See/LuLu/rules.plist` | LuLu's rules. Read only |

`--data-dir <path>` moves Coral's own folder and log elsewhere.

## Reporting problems and security issues

[SECURITY.md](SECURITY.md) says how to report a security problem privately. Notable open alerts and reasons
are shown by `coral status`; recorded decisions are shown by `coral log`.

## No affiliation, no warranty

Coral is an independent project. It is not affiliated with, endorsed by, or made by
Objective-See (the maker of LuLu) or Apple.

Coral is provided as is, without warranty of any kind. An automated Allow can let a
program reach a host you would rather it could not, and an automated Block can stop a
program you need. Keep `on_undecided = "leave"` if you would rather answer the unsure
cases yourself.

## License

[MIT](LICENSE), Copyright (c) 2026 SHi-ON. The packages Coral is built with are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); the installed app carries their license texts.
