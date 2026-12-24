# Coral

Coral answers the connection alerts of the [LuLu](https://github.com/objective-see/LuLu)
firewall by itself, for the owner of the Mac. It reads a LuLu alert, checks which
program is really asking, applies your policy, asks an AI judge when the policy has
no answer, presses Allow or Block, and proves the result from the rules LuLu saves.
If a result does not match what Coral meant to do, Coral stops itself until you turn
it on again.

Coral is written in Swift. It is a background listener with no window of its own.
For one ordinary alert that nobody is touching, it is designed to press the button
within 2 seconds when the policy decides and within 10 seconds when the judge is asked.

## Requirements

- macOS 27.0 to build and test; macOS 27.3 to press buttons, because the
  per-app permission Coral needs exists only there
- Apple silicon
- LuLu 4.6.0, running with passive mode off (LuLu shows no alerts in passive mode)
- The `omp` command, for the judge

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

Nothing is sent for alerts the policy or you decided, for the judge's own program,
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

Do these steps in order.

### 1. Build

You need macOS 27.0 or later and an Apple Development certificate in your keychain;
installing signs the app with it.

```sh
swift build -c release
```

### 2. Install

```sh
.build/release/coral install
```

Install writes a default policy if you do not have one yet (it never overwrites an
existing policy), builds and signs `~/Applications/Coral.app`, links
`~/.local/bin/coral` to its binary, and registers the background listener
(`com.shi-on.coral.listener`, visible in Login Items). If macOS is waiting for your
approval of the background job, approve it there.
A new installation starts switched off. An update keeps the switch as it was.

To try a policy before you rely on it, copy [policy/example.toml](policy/example.toml)
to `~/.config/coral/policy.toml` and edit it. The example has `on_undecided = "leave"`:
when nobody gives a clear answer, Coral leaves the alert open for you.

### 3. Grant permission for LuLu only

```sh
coral permission
```

This is the only command that may ask. Grant access to LuLu only, in System
Settings > Privacy & Security > System & App Protection Override, the place the
command names. Coral never asks for access to all apps. Without this permission on
macOS 27.3, Coral does not press buttons.

### 4. Turn on

```sh
coral listen on
coral doctor
coral status
```

`doctor` checks LuLu (including that passive mode is off), the policy, the
background job, the app signature, the permission, notifications, and one live
judge call. Fix anything it reports as a `problem:` before you rely on Coral.
`status` shows the switch, open alerts with their reasons, and the listener state.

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
coral uninstall
```

Uninstall removes the background job and the `~/.local/bin/coral` link, and prints
that the policy and ledger are kept. The app bundle stays: delete
`~/Applications/Coral.app` yourself if you want it gone, along with the policy and
data files below if you want those gone too.

## When the screen is locked

While the screen is locked or the display is off, Coral does not read alert windows
and does not press anything. Locked counts as unreadable, never as "no windows", so
no alert is finished because Coral could not see it. `status` says since when the
screen has been locked. Right after you unlock, Coral checks alerts at once.

## Policy in brief

The policy is TOML at `~/.config/coral/policy.toml`; see
[policy/example.toml](policy/example.toml) for a commented starting point. Unsafe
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
- `coral judge … [--json]` — ask what the judge path would decide; presses nothing
- `coral rules list [FILTER] [--json]` — read LuLu's rules
- `coral install` / `coral uninstall` — install or remove the app and background job
- `coral --version`, `coral --help`

`install` also accepts `--app <path>`, `--data-dir <path>` and `--no-link`, to install
a version under test beside the one in use.

## Files

| Path | Use |
|---|---|
| `~/.config/coral/policy.toml` | Your policy. Coral never overwrites it |
| `~/Library/Application Support/Coral/` | `coral.db` (ledger and switch), `listen-log.jsonl`, `listen-status.json`, `listen-stopped.json`, `press-journal.json`, `listen.lock` |
| `~/Library/Logs/Coral/listen.log` | Diagnostics, 5 MB, one old file kept |
| `~/Applications/Coral.app`, `~/.local/bin/coral` | The app, and a link to its binary |
| `/Library/Objective-See/LuLu/rules.plist` | LuLu's rules. Read only |

`--data-dir <path>` moves Coral's own folder and log elsewhere.

## Out of scope

Coral does not review LuLu's passive-mode blocks, edit or replace LuLu's rules file,
restart LuLu, or run as root. There is no menu bar app or settings window, and no
App Store version.

## Reporting problems and security issues

See [SECURITY.md](SECURITY.md) for private reporting. Notable open alerts and reasons
are shown by `coral status`; recorded decisions are shown by `coral log`.

## No affiliation, no warranty

Coral is an independent project. It is not affiliated with, endorsed by, or made by
Objective-See (the maker of LuLu) or Apple.

Coral is provided as is, without warranty of any kind. An automated Allow can let a
program reach a host you would rather it could not, and an automated Block can stop a
program you need. Keep `on_undecided = "leave"` if you would rather answer the unsure
cases yourself.
