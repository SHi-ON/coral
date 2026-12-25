# Live test cases

Cases for `spec-live.md`. They need fakes for the window list (with window identities), LuLu's rules, the LuLu check, the program check (path, identity, ended process), session, pointer and focus, judge, ledger, journal, a controllable monotonic clock and notifications. No test waits for real time.

"1 press" means exactly one button press on that window. "1 record" means exactly one allow or block record.

## A. Invariants (assert after every event)

- I1 No press, and no change of a window, while locked, stopped, switched off, without permission or while another press is unconfirmed.
- I2 Never two presses on one alert, also across restarts.
- I3 An allow or block record only with a confirmed press; records match presses (at most one `closed_before_answered` per alert closed by someone else).
- I4 After faults stop, every open alert with a live verified program that is not deliberately left gets exactly 1 press.
- I5 Ended programs get Block and Once only, never Allow, never a ledger entry.
- I6 No stop file and no leftover intent unless the scenario expects a stop.
- I7 Scope of every press that saves a rule is Remote Endpoint.
- I8 Only `AXPress`, `AXCancel` and values in a verified alert window; no keys or clicks; LuLu's files never written.

## B. Regressions and states

| Id | Sequence | Expected |
|---|---|---|
| F01 | Decision made, screen locks before press for 63 s (and 3 h), unlock | 1 press, 1 record; not left |
| F02 | 4 judge calls running and 4 waiting, screen locks | all 8 answered after unlock |
| F03 | 2, 5, 20 consecutive empty reads between decision and press | 1 press; no record of an unpressed allow |
| F04 | Empty reads for under 5 s, or longer while the second window list still shows an alert window, then the window is back | the same alert continues |
| F05 | Window vanishes (owner answered) after the decision | 0 presses; one `closed_before_answered`; never "done" |
| F06 | Restart with an open alert, before and after the judge call | decided again, 1 press |
| F07 | LuLu signature check fails once or is killed, then succeeds | 1 press; failure not cached |
| F08 | Static signature check returns an incomplete result once for a signed program | not treated as unsigned; 1 press with the signer's key |
| F09 | Each single check fails once (LuLu, program, path, start time, owner rules, ledger, policy read, window read) | 1 press, 1 record |
| F10 | Wall clock jumps an hour or the time zone changes between program start and alert | 1 press |
| F11 | Start of another user's process not readable; a process that started after the window was first seen | first rule: pressed; second: left for good |
| F12 | Process identity changes after first sight | 0 presses, left for good |
| F13 | Alert, pause, resume | dropped: there is no pause (F14 covers the switch) |
| F14 | Switch off, alert, switch on | recorded what Coral would have done; pressed after on |
| F15 | Judge times out three times, then answers (`leave`) | retries after 1, 3, 30 s; 1 press; never finally left |
| F16 | Judge down 20 min | retries continue every 5 min; one notification after 10 min; status says so |
| F17 | Judge unsure, then the program ends | left, later closed with Block and Once |
| F18 | Program exits, relaunches from the same path with the old alert open | old alert closed after 75 s; the new instance's alert then answered |
| F19 | 25 ended alerts | all closed within 30 s after the 75 s proof, one at a time. If closed windows cannot be proven at once on the real system, this limit changes to what the 5 s rule allows |
| F20 | Close: `AXPress` error but the window closed | recorded `closed`, no stop |
| F21 | Close: no proof within 6 s; a live alert arrives | live one answered within 10 s; `unconfirmed`; never pressed again; no stop |
| F22 | After an unproven close a new Block rule for that path appears within 120 s | stop |
| F23 | Restart between close press and confirmation, no new rule | no stop, watch continues for the rest of 120 s, alert not pressed again |
| F24 | Window list contains the application element; a child loop; 100 000 children | read ends within 900 ms, bounded memory, window unreadable; never "gone" |
| F25 | Closed-details alert, switched on; unparseable alert | the triangle is opened once, then read, verified and decided; unparseable: 0 presses, listed in `status`, no judge call |
| F26 | Path struck through (Always and Expires disabled), live pid | no press with a disabled control; open with that reason |
| F27 | Ended check: `EPERM`, zombie, mid-exit (path lookup fails, `kill` succeeds) | counted alive; the 75 s start again |
| F28 | `doctor` with passive mode on; off | problem; ok |
| F29 | Same program connects again after a confirmed permanent allow whose rule the owner deleted | the new alert is decided and pressed |
| F30 | Lock or permission loss between events | never finishes an alert; "gone" timers restart |
| F31 | Window missing from complete reads for 5 s; element reported invalid and a complete read without it | gone; gone at once |
| F32 | Empty list with no alert-sized window in the second window list, last alert answered | gone after 5 s |
| F33 | Partial read while a window is missing | timer restarts |
| F34 | Same window, new fingerprint | old alert ends, new alert with new first-sight moment |
| F35 | LuLu process replaced | all old alerts end; new ones new; no old window pressed |
| F36 | Closed details, switched off; pointer over it; another press running; no or two triangles; disabled triangle | not opened; no judge call, no decision |
| F37 | Owner closes the details again | left closed, not reopened |
| F38 | Binding differs after opening (name or endpoint) | no press; treated as a new alert |
| F39 | Ended program with a truncated path | never closed |
| F40 | Ended program while a live alert is judged, ready or due | close waits |
| F41 | Ended alert and switch off; stop; lock | not closed |
| F42 | Alert left because of a changed identity, then no process has that id for 75 s | closed with Block and Once |
| F43 | Ended program: verifier would fail (no file, no process) | the close is pressed on `ESRCH` alone; LuLu, window, owner and session checks still apply |
| F44 | Ended close with the owner moving the pointer; with an enabled permanent allow rule covering it | held; not pressed |
| F45 | Window seen with closed details, then a process started later with that pid | left for good even though details are read afterwards |
| F46 | Each outcome with each event (table of `AlertBook`) | only the stated transitions; a stale generation or old policy fingerprint changes nothing |
| F47 | Left alert; new policy; switch on; owner decision | each reopens it; a changed process identity does not |
| F48 | Same events replayed | same effects and state |
| F49 | 35 alerts, one judge call slow, one held by the pointer, one failing | others pressed without waiting |
| F50 | Open alert at 0 to 20 s, 20 s to 10 min, after 10 min, pointer hold | tried every tick, every 5 s, every 30 s, every tick; after unlock at once |
| F51 | Only scope, duration or reverse DNS changes | same alert |
| F52 | LuLu fails its requirement or bundle check; a window owned by another process looks like an alert | no press, no change to the window |
| F53 | Endpoint `unknown` | left with a reason |
| F54 | Program file modified, or its status changed, after the process started | not verified, retried, `status` says to restart the program |
| F55 | Running code differs from the file in identifier, team, ad hoc flag, code hash or leaf certificate | not verified, no press |
| F56 | LuLu path form derived for the program differs from the shown path | not verified, no press |

## C. Press and owner

| Id | Sequence | Expected |
|---|---|---|
| P01 | Scope already Remote Endpoint | menu never opened |
| P02 | Scope menu cannot be closed with either `AXCancel` | stop; 0 presses |
| P03 | Scope or duration reads back wrong | 0 presses; Coral's own values restored, scope not widened; retried |
| P04 | Window content changes between read and press | 0 presses on the new content; it is a new alert |
| P05 | Pointer moves over the alert, then leaves | held; pressed after 1.5 s quiet |
| P06 | Pointer rests motionless over the alert | pressed |
| P07 | Clicks anywhere every second for 5 min, then none | held; then 1 press; never left |
| P08 | Owner clicks Allow or Block in the same instant, between the last look and the press | at most one answer; no matching new rule within 10 s: stop, recorded as ambiguous (no allow or block record). Window already gone at the last look: `closed_before_answered`, no stop |
| P09 | Owner focuses a radio and waits | Coral neither changes nor presses; focus on Allow or none is fine |
| P10 | Owner picks a duration while Coral's menu is open | his choice not overwritten |
| P11 | Owner saves a conflicting permanent rule, or runs `block` (also against a policy allow), while queued | 0 presses; his answer wins |
| P12 | Press returns an error, rule saved | confirmed |
| P13 | Press returns an error, no rule, window open | stop |
| P14 | LuLu saves host `*`, another scope, port or duration for this program | stop, one notification |
| P15 | An opposite rule appears together with the intended one | stop |
| P16 | Identical twin windows | 2 presses, 2 records, 1 judge call; second confirmed by the identical rule, once its window is gone |
| P17 | Ledger not writable | nothing pressed, Allow or Block; retried |
| P18 | Journal cannot be written | no press |
| P19 | Listener killed between intent and press, or between press and confirmation, rule saved | restart completes the record once, continues |
| P20 | Same, no rule | restart stops, notifies once, no press until `listen on`, never a second press on that alert |
| P21 | Timed 23 h confirmed by expiry press+23 h ±10 min; expiry 1 h; more than 24 h ahead | confirmed; stop; stop |
| P22 | A rule for this program saved days ago | never a confirmation |
| P23 | Damaged journal (cut off at every byte); `listen on` | stopped; stays stopped until the file is removed; `status` names the file and the alert |
| P24 | Rules unreadable during confirmation for 10 s | stop |
| P25 | New rules for other programs during confirmation, also wider and opposite | ignored |
| P26 | Opposite new rule for this program with a wildcard covering the endpoint, plus the right rule | stop |
| P27 | Change injected before each of steps 1 to 8 (switch, stop file, policy, owner decision, rules, program file, process, lock, permission, pointer, focus, control value) | no press |
| P28 | Program or rule replaced while the scope menu is open | noticed; no press |
| P29 | `listen off` or an owner decision from a second connection during the final part | it waits until the press ends, or the press is prevented; never between last look and press |
| P30 | Database busy at step 8 | try later; intent removed; slot free |
| P31 | Owner `permanent` rule with opposite action and host `*`, port `*`, or covering range, policy says allow or block | no press; left |
| P32 | Failure between intent and `AXPress` | intent removed, slot freed |
| P33 | Process killed at every step | recovery as stated; no double press |
| P34 | Restart with two identical alerts, one of them already pressed, no lasting window mark | neither pressed; both listed in `status` |
| P35 | Crash between the presses of two identical alerts | the pressed one never pressed again; if unclear which, neither |
| P36 | Pressed alert still shown after restart (recognizable) | not pressed again; entry removed once proven gone |
| P37 | Restart during an ended close (intent for Once) | becomes a watch, stays marked pressed, no stop |
| P38 | Start with a journal | worked off before the first window is read; each operation id completed once |
| P39 | Confirmation press: window vanishes, no rule | not confirmed; stop |
| P40 | Switched off | 0 presses, 0 openings, record of what Coral would have done |
| P41 | Permission only for all apps, or macOS below 27.3 | no press; no broader prompt |
| P42 | A second press wants the slot while one is unconfirmed | waits |
| P43 | Stop file cannot be written | stop kept in memory; intent kept |
| P44 | Once close | scope untouched, duration Once, button Block |
| P45 | Policy edited between decision and press; decision older than 60 s | decided again |
| P46 | Menu item not found in ten tries; menu or value not right within 2 s | no press |
| P47 | New rule with a process id, a pattern host or scope other than endpoint | not a confirmation; stop |
| P48 | Identical rule already there: created 3 min before the press, 1 min before with the window gone, 1 min before with the window still there | not confirmed; confirmed; not confirmed |
| P49 | Journal write | private file, temporary file flushed, then renamed; contains the intent fields of `spec-live.md` §7.3 |

## D. Loads, listener, service

| Id | Sequence | Expected |
|---|---|---|
| L01 | Unlock with 35 alerts, 10 live, 25 ended, 8 visible, more appear as others close | live ones pressed first; 25 closed after proof; memory bounded |
| L02 | 20 judge calls that hang | 4 at a time, each gets a turn; policy alerts pressed meanwhile within 1 s |
| L03 | Slow judge (6.9 s), then a fixed-allow alert | the fixed one pressed first |
| L04 | 35 alerts failing verification for 10 s, then succeeding | all pressed; bounded checks per alert |
| L05 | No progress for 90 s awake and unlocked; all 4 check threads hanging; memory above 1 GB | process ends, reason in status, children killed; not while locked or asleep |
| L06 | Machine sleeps an hour | no watchdog end; the ended-program clock does not count sleep |
| L07 | Second listener started | waits on the lock, takes over when the first exits |
| L08 | Update while switched on with an alert open | no press lost or doubled; switch kept; a saved stop survives |
| L09 | Permission revoked, alerts arrive, permission restored | one notification; alerts answered afterwards |
| L10 | `SIGTERM` during a press | press finished or its intent left; gateway ended; no child |
| L11 | Lock file cannot be opened | exit |
| L12 | LuLu restarted | new allow rules for any host reported once |
| L13 | One ordinary alert, nobody touching, policy decides; judge asked (fakes, controlled clock) | pressed within 2 s; within 10 s |
| L14 | Status writes | on changes and at least every 30 s, atomic |
| L15 | Session state unreadable | treated as locked |
| L16 | One alert per program operation | at most one of each kind running per alert |
| L17 | Check threads: 4 hanging calls, a fifth alert | waits; no new threads |

## E. Random simulation

200 fixed seeds, 16 to 35 alerts, 8 visible, 240 half-second ticks with faults and up to 1600 quiet ticks. Faults: lock, empty reads, failed and hanging checks, slow and failing judge, owner clicks and answers, policy changes, switch, dying and restarting programs, press errors, twins, listener and LuLu restarts. Section A holds after every event and every verified live alert that is not deliberately left is answered after the faults end. Each deliberate mistake makes the simulation fail: skip the last guard, reuse an old identity, take an empty list as gone, free an unconfirmed slot, accept an old rule, press twice.

## F. Live trials

A real trial raises a real alert and usually saves a real LuLu rule. Run only with the owner's consent, with no other Coral acting. A program LuLu already has a rule for raises no alert. For every trial write down the expected button, scope and duration first.

Trial programs cover: allowed by policy, blocked, judged, unknown, bare IPv4 and IPv6, UDP, name then address, twins, a long path, the same file name in two places, an app bundle, a simulator app, an unsigned program, a replaced file, an ended program, closed details, the pointer over the alert, 35 alerts at once, and 16 alerts raised while the screen is locked for 10 minutes (live ones answered within 30 s after unlocking, ended ones closed after their waiting time, with nobody clicking).

Also settled only on a real Mac: access to LuLu alone is enough and survives update, log out and 24 hours; whether a closed window's element is invalid at once; whether a window has a number that survives a restart.
