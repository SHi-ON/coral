# How it works

Coral is written in Swift. It reads LuLu's alert windows every 500 ms; it does not use LuLu's log.
For one ordinary alert that nobody is touching, it is designed to press within 2 seconds when the
policy decides and within 10 seconds when the judge is asked.

Coral is not a firewall and does not replace LuLu. It does not review LuLu's passive-mode blocks,
restart LuLu or run as root, and it reads LuLu's rules file without ever writing it.

## From alert to rule

1. Coral checks that the window belongs to a verified LuLu and that the asking program is the one
   that really started the connection: its signature, its file, and its start time and path,
   checked again and again right up to the press. A program it cannot verify is never pressed for.
2. It decides in [a fixed order](policy.md#how-a-decision-is-made): your policy and your recorded
   decisions first, then the judge through `omp`, then `on_undecided`. A block you record beats
   every allow.
3. It sets the rule to the single remote endpoint and the duration, presses one button at a time,
   and reads LuLu's rules back for up to 10 seconds to prove the press saved the rule it meant
   to. A conflicting new rule, or no confirming rule at all, stops Coral until you turn it on
   again.
4. It never presses twice on the same alert, not even after a restart. An alert it cannot answer
   is left open with a stated reason. An empty or unreadable window list, a locked screen, a
   failed check, a judge error or a timeout never finishes an alert.

[SECURITY.md](../SECURITY.md#fail-closed) lists the checks made before every press.

## You come first

While you move the pointer over an alert or click, Coral holds and retries. It never overwrites a
control you changed. If you answer an alert first, Coral records that it closed before Coral
answered it.

`coral listen off` is the one switch; there is no pause. Switched off, Coral still reads alerts
and records what it would have done, but it presses nothing and opens nothing. `coral listen check`
only reports what Coral would do.

Editing the policy never turns Coral on or off. A policy that does not load never replaces the
last good one, and Coral does not press until it loads again.

## Special cases

- If the asking program has ended (its process no longer exists), Coral waits, then closes the
  alert with Block and Once. LuLu saves no rule for that. LuLu preselects the scope and duration
  of the next alert from the last answer, so your next alert may preselect Once. Coral's presses
  in general change what LuLu preselects for you.
- If the details in an alert are closed, Coral opens them once, only when nothing else is in the
  way, and only then decides. If you close them again, Coral leaves them closed.
- While the screen is locked or the display is off, Coral reads no alert windows and presses
  nothing. Locked counts as unreadable, never as "no windows", so no alert is finished because
  Coral could not see it. `coral status` says since when the screen has been locked. Right after
  you unlock, Coral checks alerts at once.

## What is sent to the judge

Coral sends to the judge, through `omp`, only these fields:

- the program name
- the last 200 characters of the program's path, with your home folder written as `~`
- the signer (Apple, a developer name, ad hoc or unsigned)
- the host or recovered name, and the port
- your policy statement
- your policy's about text for this program, if you wrote any

Where an alert shows only an address and Coral has no name for it, the host sent is that address.
The parent process is not sent, and no address is sent beside a name. This also happens while
Coral is switched off, because it still works out what it would do.

Nothing is sent for a connection your policy or your own decision settles, for the judge's own
program, for ports the judge is not asked about (it sees only 53, 80 and 443), or for unsafe
input. The judge's questions are fixed; they never contain text from the alert.

These never leave the Mac as judge input: program arguments, process ids, your block and allow
lists, LuLu's rules, your history and past choices, and the environment. The judge process runs
with a clean environment and its error output is discarded, because it can carry credentials.

One other thing leaves the Mac: when an alert shows a bare address, Coral looks up candidate
names for it with the system resolver, so the policy can match a name as well as the address.
LuLu's rule still covers only the address.

Everything else Coral writes stays on your Mac.

## Files

| Path | Use |
|---|---|
| `~/.config/coral/policy.toml` | Your policy. Only `coral policy use` replaces it, and keeps the one before |
| `~/Library/Application Support/Coral/` | `coral.db` (ledger and switch), `listen-log.jsonl`, `listen-status.json`, `listen-stopped.json`, `press-journal.json`, `listen.lock` |
| `com.shi-on.coral.press.lock` in your temporary folder | Lets one press run at a time for you, across installations |
| `~/Library/Logs/Coral/listen.log` | Diagnostics, 5 MB, one old file kept |
| `~/Applications/Coral.app` | The app |
| `/Library/Objective-See/LuLu/rules.plist` | LuLu's rules. Read only |
