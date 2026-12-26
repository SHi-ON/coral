# Coral live specification

How Coral reads LuLu's alerts, checks the asking program, presses a button, proves the result and keeps running. `spec-core.md` covers the policy, the judge, the ledger and the commands.

Coral answers the connection alerts of the [LuLu](https://github.com/objective-see/LuLu) firewall 4.6.0 for its owner.

Success means:

- An open alert whose program is alive and verified is always answered, or deliberately left with a stated reason. None is ever forgotten.
- Coral never presses without the checks below, and stops itself when a result does not match what it meant to do.
- For one ordinary alert that nobody is touching, the button is pressed within 2 seconds when the policy decides and within 10 seconds when the judge is asked. Many alerts at once are measured separately. A press that waits for confirmation delays no decision, and delays other presses by at most its confirmation time; an unconfirmed Allow or Block for a running program stops Coral.

Out of scope: reviewing LuLu's passive-mode blocks, editing or replacing LuLu's rules file, restarting LuLu, a root helper, a menu bar app or settings window, an App Store version, Intel Macs, macOS before 27.

## 0. Safety rules

A change that breaks one is wrong even if its tests pass.

1. Before every change to an alert window, check permission, session, switch, stop file, journal, the bound control and what the owner is doing. Before Allow or Block also check LuLu's identity, the program, the alert's content, the owner's choices, scope, duration and LuLu's rules. Something unreadable counts as "no".
2. One press at a time per user, also across installations. A press is never repeated on the same alert, not even after a restart.
3. An Allow or Block for a running program that LuLu's rules do not confirm within 10 seconds, or that produced a different rule, stops Coral until the owner turns it on again.
4. An empty or unreadable window list, a lock, a failed check, a judge error or a timeout never finishes an alert. An empty list is evidence only together with the second window list of §8.
5. A record says "allow" or "block" only after a confirmed press. macOS cannot exclude that the owner clicks in the same instant, so an ambiguous result is recorded as such and stops Coral.
6. Rules are always limited to one remote endpoint.
7. The owner wins: Coral holds while he moves the pointer over the alert or clicks, and never overwrites a control he changed.
8. Names, paths, hosts and arguments come from strangers. They are never used as commands or instructions, are cleaned before display, and a name alone never proves who a program is.
9. Coral never writes LuLu's files and never sends clicks or keys. It uses only `AXPress`, `AXCancel` and values in a verified alert window.

## 1. LuLu's behaviour that the design depends on

Source: LuLu at tag v4.6.0, linked per row.

| Behaviour | Source |
|---|---|
| Every alert is its own window, shown centred, so several stack on the same spot | [XPCUser.m](https://github.com/objective-see/LuLu/blob/v4.6.0/LuLu/App/XPCUser.m), [AlertWindowController.m](https://github.com/objective-see/LuLu/blob/v4.6.0/LuLu/App/AlertWindowController.m) |
| The window is made key, and after 2 s LuLu activates itself and raises it | XPCUser.m |
| Allow gets the focus shortly after loading, so Return presses Allow | AlertWindowController.m |
| One alert per program key at a time; further connections of that key are held and evaluated after the answer | [Alerts.m](https://github.com/objective-see/LuLu/blob/v4.6.0/LuLu/Extension/Alerts.m), [FilterDataProvider.m](https://github.com/objective-see/LuLu/blob/v4.6.0/LuLu/Extension/FilterDataProvider.m) |
| Rule scope and duration are preselected from the last answer, so Coral's presses change what the owner sees next | AlertWindowController.m |
| Details are shown only if the last answer had them shown; otherwise they are hidden from accessibility, scope is Process and duration Always | AlertWindowController.m |
| `Time stamp: HH:mm:ss` is the local time the window loaded, without date | AlertWindowController.m |
| The endpoint text is the URL's host, else the flow's host name, else the address, else `unknown` | AlertWindowController.m |
| Reverse DNS is filled in later | XPCUser.m |
| For a deleted program file the path is struck through, Always and Expires are disabled and Process lifetime is preselected | AlertWindowController.m |
| On a button press the window closes first, then the answer goes to the extension | AlertWindowController.m |
| Once saves no rule; the verdict applies to that connection, and other held connections are evaluated again | FilterDataProvider.m |
| Expiring rules are saved to disk; rules tied to a process id are not. An identical rule is not added twice | [Rule.m](https://github.com/objective-see/LuLu/blob/v4.6.0/LuLu/Shared/Rule.m), [Rules.m](https://github.com/objective-see/LuLu/blob/v4.6.0/LuLu/Extension/Rules.m) |
| The extension regularly drops held connections of ended processes, but the alert stays shown, so a new instance gets no new alert until the old one is answered | FilterDataProvider.m |
| If the LuLu app goes away, held connections are allowed | FilterDataProvider.m |
| No alerts appear in passive mode or without a connected app | FilterDataProvider.m |

## 2. The alert window

### 2.1 Reading

1. If the screen is locked or the display is off, do not read. The result is "unreadable", never "no windows".
2. Read the focused element and the window list of LuLu's application element. 0.5 s per accessibility call.
3. A window with a non-empty title other than `LuLu Alert` is not walked (LuLu's Rules window is large). Untitled windows are walked.
4. A "window" that is the application element itself or does not have the window role makes the whole read unreadable.
5. Walk limits: depth 24, 4096 elements, 512 children per element, 900 ms per window; a child that is already among its ancestors is skipped. A limit hit makes that window unreadable this round, which is not "gone". Loops and LuLu itself posing as a window are refused.
6. Per element: role; title (else description); value; placeholder; enabled; selected; whether it is the focused element.
7. A window is identified by its accessibility element, never by an index, and only for one verified LuLu process (its `WindowToken`). Identity is kept across failed or empty reads.
8. Read the window list first, then one window at a time, starting at another window each round, so presses and confirmations come in between.

### 2.2 Elements

Window role `AXWindow`, title `LuLu Alert`. Children in order (▲ only when details are shown):

| # | Role | Title or value | Use |
|---|---|---|---|
| 1 | checkbox | | none |
| 2 | disclosure triangle | value 0 or 1 | details open |
| 3 | static text | `Details & Options` | closed details |
| 4, 5 | checkbox | | none |
| 6 | static text | process name | display only |
| 7 | button | `Block` | press |
| ▲ | static text ×3 | `pid:` `args:` `path:` | labels |
| ▲ | static text | digits | pid (directly after `path:`) |
| ▲ | static text ×4 | `port/protocol:` `ip address:` `Connection:` `(reverse) dns:` | labels |
| ▲ | pop-up button | selected scope; no children while closed | scope |
| ▲ | static text ×2 | `Rule Scope:` `Rule Duration:` | |
| ▲ | radio button ×4 | `Always`, `Process lifetime`, `Once`, `Expires in:`; value 1 is selected | duration |
| ▲ | static text | `Process:` | anchor |
| ▲ | static text ×3 | arguments, IP address, `443 (TCP)` (directly after `Process:`) | arguments, address, port |
| ▲ | text field | placeholder `HH` | hours |
| ▲ | text area | program path (first text area after `HH`) | path |
| ▲ | text area | reverse DNS, may change | display only |
| ▲ | static text | `:` | |
| ▲ | text field | placeholder `mm` | minutes |
| ▲ | static text | `Time stamp: HH:mm:ss` | identity |
| | image | | none |
| | text area | `is connecting to <endpoint>` | endpoint |
| | button | `Allow` | press |

Labels are not next to their values; pair them exactly by these positions. The open scope menu holds the menu items `Process`, `Process + Kids`, `Remote Endpoint` under the pop-up button or its menu attribute.

Arguments are the program's arguments joined with spaces, or `none` or `unknown`. A truncated path (`…`) is possible: at least 8 characters before and 8 after, the tail starting at `/`.

### 2.3 Parsing: refuse, never guess

The parser takes a flat list of elements and gives one of `full`, `collapsed` (window, name, endpoint) or `unreadable` (window, reason).

- A non-empty title must equal `LuLu Alert`; other languages are refused.
- Collapsed: none of the six labels is present, and the triangle, `Details & Options` and the message are.
- Full: all six labels, each once; one `HH` field and exactly three text areas after it; exactly one `Allow` and one `Block` button; exactly one pop-up button (its children, if any, are the three scope titles and agree with its value); radio titles exactly the four, exactly one on; both time fields when `Expires in:` is on; the time stamp parses.
- pid: ASCII digits above 0. Port: 1 to 65535 from `port (protocol)`, protocol letters only. Endpoint: an IP address, or at most 253 characters of `A-Z a-z 0-9 . _ -` without empty labels. The same for the address.
- No control or format characters in name, message, arguments, path, address, port, reverse DNS or time stamp.

The **fingerprint** covers pid, path, address, port, endpoint and time stamp; not scope, duration or reverse DNS. An alert is (window, fingerprint). The same window with another fingerprint is another alert.

Every LuLu alert window Coral cannot answer is listed by `status` with its reason (`details closed`, `not readable: …`).

## 3. LuLu's log

Coral does not use LuLu's log. The only line with an alert's details is logged at debug level, cut short and not kept, so it can neither replace nor recover a window. Alerts come only from windows.

## 4. Detection, pace and order

- A tick at start, every 500 ms, right after unlocking and after each confirmation.
- The window list is read every 500 ms. Windows are read one after another, and one round may span several ticks.
- An open alert is tried on every tick for 20 s, every 5 s until 10 minutes, then every 30 s, without end. While the owner's pointer or focus holds it: every tick.
- Decided alerts press in the order of their decision time, judge requests go by age, ties by alert number.
- Each alert has at most one operation of each kind running. A slow, failing or held alert never holds up another.
- A decision not pressed after 60 s, or after a policy, switch or owner change, is made again.

Time comes from an injected monotonic clock that stands still during sleep. The wall clock is used only for rule expiry, creation times and log text.

## 5. Verifying LuLu and the asking program

### 5.1 LuLu

LuLu's running code satisfies

```
anchor apple generic and identifier "com.objective-see.lulu.app" and certificate leaf[subject.OU] = "VBG97UB4TA"
```

(the publisher's public signing identifier), its bundle passes a strict static check, and it owns the window. It is checked in process with Security.framework. Successes are cached by file stamp, failures never: a failed check says nothing about the program. A new LuLu process ends all alerts of the old one.

### 5.2 Who is asking

In order; a failure means "not verified now", it is tried again and never final:

1. Start time and path of the process, the real file behind it, its innermost bundle.
2. The file's signature: none, or valid. A failed, timed-out or incomplete check is neither. No strict resource check (it refuses healthy programs).
3. The file has not changed since the process started, by modification and status time. Else the reason says to restart the program.
4. For signed programs: identifier, team, ad hoc flag, code hash and leaf certificate of the running code equal those of the file. The running code is always validated before its signing details are read.
5. Start time, path and file stamp once more.
6. LuLu's own key and path form for this program, the path equal to the one in the alert.

Signer category, in this order: signed by Apple's anchor: Apple; App Store leaf certificate: Apple when the team is one LuLu treats as Apple, else a developer; other Apple-issued certificate: developer (Developer ID); else ad hoc. No signature: unsigned. A developer's requirement pins identifier and leaf certificate. Identifiers and names containing quotes, backslashes or controls are refused.

LuLu's path form: the innermost bundle whose main executable is this file (`Contents/MacOS`; a framework's `Versions/<v>`; a flat bundle with `Info.plist` at its root or in `Contents/Resources`; without `CFBundleExecutable` the main executable has the bundle's name without its extension), else the executable; `/private/{tmp,var,etc}` shortened. Comparison with the shown path normalizes only a trailing `/` and that spelling; no symlink or bundle substitution on the shown value.

Simulator apps are ordinary host processes, often flat bundles and ad hoc.

### 5.3 Same process

- The moment Coral first sees a window is remembered at once, also with closed details. A process that started after that moment, measured with the same uptime clock (`ri_proc_start_abstime`), is not the one that asked. macOS does not give this for other users' processes; then only the next rule applies.
- The start time of the process seen first is remembered; another one later means another process.
- In both cases the alert is left for good. A wall clock is never compared.

Accepted risk: for another user's process, a process id reused before first sight is caught only by the path.

### 5.4 Check threads

Program checks and name lookups run on a small fixed number of threads, because the calls block and cannot be cancelled: at most 4 program checks at once with a limit of 10 s each. A thread that hangs keeps its place; if all 4 hang, the watchdog restarts Coral.

## 6. One press

A press is one attempt for one alert. Only one runs at a time (the **press slot**). Switched off, stopped, locked or without permission there is none. If macOS lacks per-app accessibility trust (27.3), or it is not granted for LuLu, Coral does not press; it never asks for access to all apps.

1. **Bind.** The window, its LuLu process and its fingerprint. LuLu passes 5.1.
2. **Closed details.** There is no fingerprint yet, so the binding is the window, its LuLu process, name and endpoint. Only when switched on, nothing else is being pressed, the owner is not using the alert and there is exactly one enabled triangle: read switch, stop file, journal and session again right before, open it once, then require the same binding and a complete reading. Until then there is no judge request and no decision. If the owner closes it again, leave it closed.
3. **Program.** 5.2 and 5.3.
4. **Guard G.** Read again: window, fingerprint, controls, policy file, switch, stop file, journal, permission, lock, owner decisions, LuLu's rules, pointer and focus. Hold if the pointer moved more than 2 pixels inside the alert or a button was pressed anywhere within 1.5 s. Focus may only be absent or on Allow, where LuLu puts it. An enabled permanent rule of the owner with the opposite action for this program always wins, whatever the policy says, if it covers the shown host or address and the port, wildcards included. Every control has the value Coral expects at this point.
5. **Scope.** If it is not Remote Endpoint: open the menu, find the item within ten tries of 100 ms, press it, and see the menu closed and the value right within 2 s. To close a menu use `AXCancel` on the menu, then on its button, 150 ms each. A menu that stays open stops Coral. Then G again. Not needed for Once.
6. **Duration.** Select the enabled control by title; for a timed rule set hours and minutes. Then G again with exact read-back. A disabled control means no press: the alert stays open with that reason until a reading shows the control enabled. Any other refusal before `AXPress` (a menu item not found, a value not taken) is a failed attempt, tried again on the pace.
7. **Program and LuLu once more** on the check threads, because time has passed. The result counts only if the alert's generation is still the same. Read LuLu's rules: these rule ids are the "before".
8. **Journal, then press.** Write the intent; if that fails, do not press. Then, without any `await`: begin an immediate database transaction without waiting (busy means try later), read switch and owner decisions in it, run G once more including the start times, paths and file stamps of both processes and LuLu's rules unchanged since step 7, with session, permission and pointer last, `AXPress` (directly before it session, stop file, policy fingerprint and for a close the process id and new Allow rules are asked once more), end the transaction. If anything fails before `AXPress`, the unused intent is removed and the slot freed.
9. **Confirm** for up to 10 s, every 250 ms (§7).

The transaction holds off `listen off`, `allow` and `block` from a terminal, so none of them can finish between the last look and the press. A command that has to wait says so in one line on standard error.

An aborted attempt puts back only a value that this press set and that is still exactly Coral's, only with a usable session, only in the very same window and alert, and only if the owner is not in it. The switch, stop file and journal are not asked here, so it happens also right after `listen off`: a changed duration left to the owner would be worse. It never makes the scope wider again. It closes only a menu Coral opened.

Without a ledger that can be read and written there is no press.

## 7. Confirmation, journal, stop

### 7.1 Confirmed and conflict

Compare complete readings of LuLu's rules with the "before" ids.

**Conflicts are checked first**, only among new rules for this very program: an opposite rule that covers this endpoint and port, wildcards included, or one with the same action but a wider or different endpoint, port, scope or duration, stops Coral even if the right rule exists too. New rules for other programs mean nothing.

**Confirmed** means a new enabled rule with this key and path, exactly this endpoint and port (no pattern), action, scope 1 (endpoint) and no process id. Always: no expiry. Timed: expiry within 10 minutes of the wanted time and at most 24 hours ahead. A vanished window alone confirms nothing. If LuLu added no rule because an identical one exists, that one counts only if it was created between 2 minutes before and 10 minutes after the press and this very window is gone.

An error from `AXPress` proves nothing either way. Not confirmed after 10 s, or rules unreadable: stop.

### 7.2 Stop

Write `listen-stopped.json` (pid, reason, time) first, then log, then notify; if the write fails, keep the stop in memory. Then the intent may be removed. Only `coral listen on` clears a stop. While stopped Coral reads and reports, and presses and opens nothing.

### 7.3 Journal

`press-journal.json`, private, written to a temporary file, flushed and renamed. It holds:

- the one open intent: operation id, alert, LuLu process, program, endpoint, action, duration, time, rule ids before;
- the watches of §7.5;
- the alerts that were pressed but are not proven gone. They are never pressed twice, and an entry goes only when its window is proven gone. A window that shows another alert is not gone: the other alert is new and may be pressed, the earlier entry stays. In a window pressed in this run, "another" means another process id or LuLu time stamp; where only the shown text changed it is the pressed alert, listed open and never pressed again.

Two identical alerts can look the same after a restart. Where windows carry no mark that survives a restart and it is unclear which of them was pressed, Coral presses neither and lists them in `status` for the owner.

### 7.4 Start

The journal is worked off before the first window is read: a proven press is completed in the records, each operation id only once; an interrupted Once becomes a watch and stays marked as pressed; anything else stops Coral. An intent is removed only after its result or the stop file is safely stored. `listen on` cannot skip this: when a stop clears, the journal is worked off again before anything is pressed, and a press that cannot be proven stops Coral again. The journal is read on every tick, so damage during a run is noticed too and nothing is pressed while it lasts. Once the owner has removed a damaged file, it is worked off the same way, watches and marks still held in memory are written back, and no restart of the listener is needed. A stop on file stays. A stop file that could not be written is written again on every tick until it is, unless the owner has said `listen on` since that stop arose: then it is cleared like a stored one. A damaged journal, cut off at any byte, means stopped until the owner has looked at the alert and removed the file; `status` names the file and the alert to look at.

### 7.5 Alerts of programs that have ended

If the alert's process id does not exist (`kill(pid, 0)` gives `ESRCH`, nothing else counts) for 75 s awake without a break, and still at every guard, Coral closes the alert with **Block and Once**. The id is checked again directly before the press, and an Allow rule for the path saved since step 7 means no press. LuLu saves no rule for that and checks waiting connections of a new instance again.

- This proof replaces every check of the asking program in the nine steps, the last look in step 8 included. The checks of LuLu, window, owner and session stay.
- Also for an alert left because of a changed process identity, once no process has that id.
- Only with a complete path, only when no live alert is being judged, ready or due, one at a time, never as a decision in the ledger.
- The slot is free as soon as the window is gone or after 6 s. A window proven gone is recorded as `closed`. An unproven close is recorded as `unconfirmed`, is never pressed again and does not stop Coral.
- For 120 s, also across a restart, a new Block rule for that path stops Coral.
- An error from `AXPress` on a close that lands is not a failure.

Side effect, stated in `how-it-works.md`: the owner's next alert preselects Once.

The 75 s are longer than LuLu's own clean-up of ended connections.

## 8. The alert book

`AlertBook` is one pure state machine and owns every alert: `handle(event, now) -> effects`, without input or output, so the same events always give the same result. Only `handle` changes an outcome or takes and frees the press slot. Nothing else may finish an alert. State lives in memory: after a restart every open window is decided again, except those the journal marks as pressed.

Every result that comes back carries the alert's identity, a generation number and the policy fingerprint. A result that no longer fits is dropped without changing anything.

**Outcomes:** `open`, then exactly one of:

- `pressed`: confirmed, or sent and not provable. Never touched again.
- `left(reason, policyFingerprint)`: the policy or judge is unsure and the setting is leave; Coral is switched off; the endpoint has no name or address; a conflict with an owner rule; unsafe input. A new policy, switching on or an owner decision reopens it. A changed process identity is left for good. A left alert is still watched for a program that has ended.
- `gone`: see below. If nothing was recorded, one record `closed_before_answered`.

Everything else keeps the alert open with a next try time and a reason: a lock, an empty or unreadable list, a pointer or focus hold, a control the owner changed (decide afresh), a failed LuLu or program check, a path mismatch, an unreadable ledger, policy or rules, a judge error or timeout under `leave`, missing permission, another press running. One log line per change of reason, not per retry.

Switched off means: decide as usual, press and open nothing, and record what Coral would have done.

**Gone:** the window is missing from complete reads of a verified LuLu for 5 s, unlocked and with permission. A complete read without the window plus an element that reports itself invalid counts at once, if macOS proves to report closed windows that way. The timer starts again after a lock, a partial read or lost trust. While a press is unconfirmed this evidence is collected but does not finish the alert or free the slot. An empty list counts only if `CGWindowListCopyWindowInfo` also shows no window that could be an alert: one of LuLu's on screen, at the normal or pop-up menu level (LuLu raises an alert to the latter after 2 s), at most 1000 × 800, and named `LuLu Alert` or without a name. The same window with another fingerprint ends the old alert and starts a new one. A new LuLu process ends all old ones.

A record says "allow" or "block" only for a press Coral made and confirmed.

## 9. Situations

| Situation | Behaviour |
|---|---|
| Screen locked or display asleep | The session dictionary has `CGSSessionScreenIsLocked` only while the screen is locked, so a dictionary on the console, with a main display that is online and awake and without that key, is usable. No dictionary, off the console, a display that is offline or asleep, or an unreadable value mean locked. A real lock and a real sleeping display still have to be observed. While locked: no reads, no presses, "gone" timers reset, the watchdog tolerates it, `status` says since when. After unlocking tick at once; everything open is due |
| Empty or partial window list | Never finishes an alert by itself (§8) |
| Permission missing | Notify once per loss, keep alerts open, check again at every tick; trust is never remembered |
| Owner uses the pointer or clicks | Hold and keep the decision. Keep retrying, never give up |
| Owner answers first | The window is gone: `closed_before_answered`. A conflicting permanent rule saved while the window is open: no press |
| Owner changes scope, duration or focus | Not overwritten while focus is inside; only Coral's own changes are put back |
| Owner clicks in the same instant as Coral | At most one answer; an unprovable result is recorded as such and stops Coral |
| Identical twin alerts | Two windows are two alerts, each press bound to its window; they share one judge call; the second is confirmed by the identical rule (§7.1) |
| Program ends while the alert is open | Closed after the 75 s proof (§7.5) |
| Program updated on disk | Not verified, retried, shown in `status`; once the owner restarts the program the old alert is closed |
| LuLu restarts | Old windows end with the old process; new allow rules for any host are reported |
| Deleted program file | Always and Expires are disabled: no press that needs them, open with that reason; a close with Once still works |

## 10. Judge scheduling and names

- The gateway and its limits are in `spec-core.md` §3: at most 4 unanswered requests, oldest first. A caller waits at most 7 s from handing the request to a ready gateway, and 10 s for a start and the answer together.
- Identical alerts (path, signer, key, host, port) share one judge call.
- Failures under `leave` are retried after 1, 3 and 30 s, then every 5 minutes, while the alert is open. Failures are never saved as answers. Under `allow_all` a failure is decided at once (Allow for 1 hour). A request dropped for technical reasons is never a failure.
- A judge call or name lookup never runs on the listener's queue.
- Before an answer is used, the policy fingerprint, switch, owner decisions and alert are checked again (the generation number).
- Names for bare addresses (`spec-core.md` §5) are looked up before the judge, one round of 2 s.

## 11. Process, watchdog, service, signing, install

**Watchdog:** its own thread, every 5 s. It ends the process, with the reason saved for `status`, when the loop made no progress for 90 s awake and unlocked, all 4 check threads hang, or memory passes 1 GB. Progress is one count per tick. Ticks go on while a press waits, so ticks stop counting once one press has been out for 60 s awake: a press that never ends stops the count like a call that blocks the listener. It kills its child processes first. Sleep and lock do not count. macOS's restart throttle spaces repeated restarts; there is no delay table.

**One listener:** an exclusive lock on `listen.lock`, held for life. A second listener waits for it. If the file cannot be opened, exit.

**One press per user:** installations with their own data folders each have a listener. A second exclusive lock, `com.shi-on.coral.press.lock` in the user's temporary folder, is taken without waiting before a press changes anything and held until its result, and around opening details. Who does not get it tries again on the next tick and then makes every check as always.

**Shutdown:** `SIGTERM` ends cleanly: finish the current press or leave its intent in the journal, end the gateway.

**Background job:** `SMAppService.agent`, label `com.shi-on.coral.listener`, visible in Login Items. `RunAtLoad`, `KeepAlive`, `ThrottleInterval` 30 (no restart spin). Register from the installed app, unregister before replacing it, report when approval is missing. `--data-dir` installs give the job the same folder. `SMAppService` works only from inside the app that holds the job plist, so the installed binary does it, through the hidden `service register|unregister|status` subcommand (one line of JSON, 20 s limit). The old app unregisters itself before the swap and the new one registers after it. An old program that is missing, broken or silent does not block: its job is stopped with `launchctl bootout`, and nothing is swapped while it is still loaded. A program that reports a failed unregister keeps the old app in place.

**App:** bundle identifier `com.shi-on.coral`, no Dock icon. Signed with an Apple Development certificate, hardened runtime, and a requirement on the team and the identifier `com.shi-on.coral`. The team is read from the certificate at install and never stored in the repository. An ad hoc signature is only for development and acting is refused with it, because any program that claims the same identifier could imitate it. An update keeps the team of the installed app; the certificate may be a newer one of that team (`spec-core.md` §8.11).

**Permission:** macOS 27.3 per-app access to LuLu only (System Settings > Privacy & Security > System & App Protection Override). Only `coral permission` may prompt. Accessibility calls come from the app's binary. An update must keep the access.

**Install:** build, sign and check the new bundle beside the old one, check that it may replace it (`spec-core.md` §8.11) before the job is unregistered, then swap by rename; a break at any step leaves a working app, and the next run recovers an interrupted swap and registers its job before anything else. The switch keeps its state and a saved stop survives. A fresh installation is off and its policy leaves what it does not know. The link in `~/.local/bin` is optional and for direct builds.

**Diagnostics:** `~/Library/Logs/Coral/listen.log`, 5 MB, one old file, written by the process itself.

## 12. Status, records, notifications

**Status file** `listen-status.json`, written atomically on changes and at least every 30 s: `pid, ts, permission, permission_lost_since, screen_locked_since, judge_down_since, judge_error, last_answer_ms, slowest_answer_ms, watchdog_last_reason, watchdog_last_ts, open_alerts: [{host, program, since, reason}]`. A status older than 120 s (four missed reports) is stale and never "fine". `status` and `doctor` are in `spec-core.md` §8.4 and §8.10.

**Records** `listen-log.jsonl`, one JSON object per line with typed fields, rotated at 5 MB with one old file: `ts, time, version, verdict (allow|block|left|closed|unconfirmed|confirmation_mismatch|closed_before_answered|notice), source (policy|owner|judge|fallback|program_ended|listener), reason, program, name, host, ip, port, pid, rule_uuid, saved_rule_uuid, ledger_id, duration, expires, scores, timings {total_ms, verify_ms, decide_ms, judge_ms, press_ms}`. `saved_rule_uuid` is the LuLu rule that confirmed a press; `rule_uuid` is that rule only if the press caused it without a decision of yours, so it is absent when an identical rule was already there. Optional fields may be absent. All text from alerts is cleaned before display.

The ledger records an Allow before the press (not applied) and marks it applied, with the saved rule id, after confirmation. Unsure answers are recorded as `ask`.

Notifications are listed in `spec-core.md` §7.

## 13. Constants

| Constant | Value | Reason |
|---|---|---|
| Tick | 500 ms | Answer well within the time goals |
| Retry pace | every tick to 20 s, 5 s to 10 min, then 30 s | Passing failures clear in seconds; no check storms; never give up |
| Press time goal | 2 s policy, 10 s judge | A connection is waiting |
| Accessibility call | 0.5 s | A hung window must not stall |
| Walk limits | depth 24, 4096 elements, 512 children, 900 ms | Looped or huge trees |
| Menu item | 10 × 100 ms | Menu lag |
| Scope read-back | 2 s | Same |
| Menu cancel | 150 ms each | Same |
| Owner quiet | 2 px, 1.5 s | Do not fight the owner |
| Decision life | 60 s | Policy or owner may have moved on |
| Confirmation | 10 s, every 250 ms | LuLu saves the rule shortly after the press |
| Expiry tolerance | 10 min, at most 24 h ahead | LuLu computes the expiry at press time |
| Identical rule window | 2 min before to 10 min after | Saving lag and twins |
| Gone | 5 s | A busy window can read as missing once |
| Ended proof | 75 s | LuLu cleans up ended connections first |
| Close wait / rule watch | 6 s / 120 s | Once leaves no rule |
| Check threads / limit | 4 / 10 s | Calls block and cannot be cancelled |
| Lookup round / threads | 2 s / 8 | A connection is waiting; lookups cannot pile up |
| Judge wait / unanswered | 7 s once ready, 10 s with a start / 4 | See `spec-core.md` §3.4 |
| Judge retries | 1, 3, 30 s, then 5 min | An outage should not be hammered |
| Judge outage notice | 10 min | Short outages need no message |
| Saved scores | under 23 h | Judged again each day |
| Status heartbeat / stale | 30 s / 120 s | Four missed reports |
| Watchdog | 5 s tick, 90 s, 1 GB | A wedged or runaway process |
| Job throttle | 30 s | No restart spin |
| Log size | 5 MB, one old file | Unattended running |

## 14. Architecture

- `Listener` is one actor on its own serial queue. It alone holds the `AlertBook`, the accessibility elements, the press slot and the journal. `LuLuWindows` and `Press` are helpers inside it; `Press` suspends only for the program check and between rule readings, and the listener goes on there.
- `CoralCore` holds only value types and pure functions. No accessibility, Security or database handle leaves the place that made it.
- The judge gateway is its own actor. Program checks and lookups run on their fixed threads. App life cycle and notifications are on the main actor. The watchdog is a plain thread.
- The last part of a press has no `await`.

Types in `CoralCore`:

```swift
enum Signer { case apple, developer(String), adHoc, unsigned }
struct Program { var key, path, name: String; var signer: Signer; var bundleID: String? }
struct ProcessIdentity: Equatable { var pid: Int32; var startSeconds, startMicroseconds: UInt64 }
struct Endpoint { var shown: String; var address: String?; var port: UInt16; var transport: String }
enum Verdict { case allow, block, leave }
enum Source { case policy, owner, judge, fallback, programEnded }
enum RuleDuration { case always, hours(Int), once }
struct Decision { var verdict: Verdict; var source: Source; var reason: String
                  var duration: RuleDuration; var scores: Scores?; var basis: String? }
struct AlertID: Hashable { var window: WindowToken; var fingerprint: String }
struct AlertSnapshot { var id: AlertID; var pid: Int32; var path, args, timeStamp: String
                       var endpoint: Endpoint; var scope: RuleScope; var duration: ShownDuration }
enum WindowReading { case full(AlertSnapshot), collapsed(WindowToken, name: String, endpoint: String)
                     case unreadable(WindowToken, String) }
struct LuLuRule { /* the fields of `rules list --json` */ }
```

Protocols with fakes: `WindowDriver`, `ProgramVerifier`, `RulesSource`, `Judge`, `NameResolver`, `LedgerStore`, `Journal`, `Notifier`, `SessionState`.
