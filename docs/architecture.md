# Architecture

How the parts fit together. The types named here are declared in `Sources/CoralCore`, where their
documentation comments give the exact meaning.

## Targets

| Target | Content |
|---|---|
| `CoralCore` | values, pure functions, the protocols and the state machine `AlertBook` |
| `CoralMac` | everything that touches macOS: windows, signatures, database, judge process, files |
| `coral` | the commands and the listener |
| `CoralTestSupport` | a fake for every protocol and a fake clock |

## One owner of alerts

`AlertBook.handle(_ event: Event, now: Instant) -> [Effect]` is pure. `Listener` delivers events, carries
out effects in the order returned and holds everything that is not a value: windows, the press slot, the
journal. Nothing else finishes an alert or takes the press slot.

`Listener` is one actor on its own `DispatchSerialQueue`, so calls that block (accessibility, SQLite,
files) never sit on Swift's shared threads. `Press` is a helper object inside it: the compiler keeps the
window driver, ledger and journal on that one queue.

The listener goes on while a press waits for the program check or for LuLu's rules: ticks, window reads,
checks, lookups and judge answers. It pauses only while the press itself touches or checks a window. Each
window is read in a turn of its own on the queue, and a new window list does not restart a round of reads
that is still out: new windows are read first, then the rest of the round. The alert whose press is out is
not worked out again until the press has its result, and the next press starts only then. The journal is
not worked off again while a press is out. The status file is written once a tick.

Every asked operation carries a `Ticket` (alert, generation, policy fingerprint). Its result returns it,
and a result that no longer fits is dropped. Each alert has at most one unanswered effect of each kind,
and every effect with an answer gets exactly one.

An alert with closed details has an empty fingerprint. Opening the details completes the same alert.

## AlertBook

`AlertBook` owns every alert and is the only place that changes an outcome or takes and frees the one
press slot. An alert is `open`, then exactly one of `left(reason)` or `pressed`. `pressed` means confirmed,
or sent and not provable; it is never touched again. A `gone` alert leaves the book. If nothing was
recorded for it, `finishGone` writes one `closedBeforeAnswered` record; a recorded `left` or `pressed`
alert writes no second record when it goes. An allow or block record is written only for a confirmed
press, a switched-off would-press, or the `unconfirmed` and `conflict` outcomes of a press that happened.

A result is applied only when its asked record is still outstanding and its ticket still fits: same alert
number, same generation, same policy fingerprint. A stale, duplicated or unknown result changes nothing
and frees its asked record. A policy, switch or owner change, a replacement, a leave and a press all move
the generation on, so everything asked before them is stale. A judge result is matched by its shared call
and then checked per waiter the same way.

"May change a window" means: screen usable, permission held, switch on, not stopped, journal not damaged
and read, and the press slot free. Only then may the book emit `openDetails` or `press`. While locked it emits none
of `listWindows`, `readWindow`, `openDetails` or `press`, but process checks and watch checks continue,
because they touch no window. While switched off or stopped it still lists, reads, checks, verifies,
decides, looks names up and asks the judge, opens and presses nothing, and records what it would do.
Without permission it keeps
every alert open and asks for a list again on the next tick.

| Event | Open alert | Left alert | Pressed alert, and the slot | Reason |
|---|---|---|---|---|
| `tick` | Ask for a list; clear due retries; ask for due work (verify, decide, look up, judge, open details, press) on the pace below | List and reads continue; only a process check is asked. A left alert whose program has ended may move to the ended close below | No work is asked; due watches are asked | A tick never finishes an alert |
| `session(.locked)` | Reading stops at once; the asked read and list are answered into a locked book and dropped; "gone" timers restart; no window change is asked | Same; a left alert stays left | A press already out stays out until its report | A lock never finishes an alert |
| `session(.usable)` | List at once; every retry is due at once | Stays left, except that the reopening events below still apply | No work | After unlocking everything open is tried at once |
| `switchChanged(on)` | Worked out again from verification; a ready decision is dropped | Reopened and worked out again, except `processChanged` and `unclearTwin`, which never reopen | Untouched | Switching on reopens switched-off alerts; the would-press record stays |
| `switchChanged(off)` | Worked out again from verification; nothing is opened or pressed | Stays left | A press already out is reported normally | Switched off means decide and record, never act |
| `stopChanged(reason)` | Asking continues; opening and pressing stop while a reason is set; clearing it resumes | Same | Same | Only `listen on` clears a stop, and it arrives as this event |
| `policyChanged` | Nothing is asked for a press while the file does not load; the last good fingerprint stays in force for tickets | Stays left, except below | Untouched | One notification when loading starts to fail |
| `policyChanged` with a new fingerprint | Generation moves on; worked out again from verification; ready decisions and judge waits are dropped | Reopened and worked out again, except `processChanged` and `unclearTwin` | Untouched | A new policy reopens left alerts |
| `ownerDecisionsChanged` with a new revision | Generation moves on; worked out again from verification | Reopened as above | Untouched | An owner decision reopens left alerts |
| `journalLoaded` | Pressed marks are taken over and watches not yet held are added; an intent adds its mark. Nothing is read before this event, or a damage event | Same | Same | The journal is worked off before the first window |
| `journalRecovered` | The journal was read again: damage is over, watches not yet known are added | Same | Same | Recovery writes back what was held |
| `journalDamaged` | Lists and reads for status continue if usable; nothing is opened or pressed until a later `journalLoaded` | Same | Same | Stopped until the owner removes the file |
| `storageFailed` | Stops the book once (stop effect and notification), unless already stopped. Nothing is finished | Same | Same; its intent is not retired, because the listener skips that after a failed store | A result that cannot be stored leaves nothing to rely on |
| `windowsListed` failure | Kept open; "gone" timers restart. `noPermission` also clears permission and notifies once per loss | Kept left | Kept | No list, empty or not, finishes an alert by itself |
| `windowsListed` success | Permission held again. A new LuLu process ends every old alert at once (gone rules below) and asks for the restart report. Missing from a complete list starts or continues its gone timer; present clears it and any invalid mark | Same gone timers; a left alert that goes writes no new record | Same; a window that is gone frees the marks of the alerts pressed in it | An empty list counts only when no alert-sized window is on screen |
| `windowRead` full, same fingerprint | Snapshot stored. The first full reading completes a collapsed alert; a journal or in-run pressed mark makes it `pressed` never to be pressed again; an unclear twin mark makes it `left(.unclearTwin)` | Snapshot stored; standing unchanged | Snapshot stored; standing unchanged | Scope, duration and reverse DNS alone do not replace an alert |
| `windowRead` full, other fingerprint | The old alert is no longer considered: it ends as gone at once (one `closedBeforeAnswered` if unrecorded) and a new alert starts for the window with a new first-sight moment. If its press is out, the old entry stays, marked vanished, until the report. In a window pressed in this run with the same process id and LuLu time stamp, the new entry is the pressed alert under another text: it stays open with that reason and is never worked on or recorded | Same replacement | Same replacement | The same window with another fingerprint is another alert |
| `windowRead` collapsed | Name and endpoint stored; details count as closed. A different name or endpoint replaces the alert as above. Details once open are never opened again | Same | Same | A collapsed window has no fingerprint and is never judged or decided |
| `windowRead` unreadable | Kept open with a reason; retries continue on the pace | Kept left | Kept | Unreadable says nothing about whether the alert is still open |
| `windowRead` invalid | Invalid mark set. With a complete latest list that lacks the window, the alert is gone at once, unless its press is out | Same | Same, but a press out keeps the entry until its report | Invalid plus a complete list without the window is proof at once |
| `detailsOpened` done | That alert is never opened again; the next read must complete it | Stale tickets are dropped; a done result still counts for its alert number if it remains | No effect | Opened once; if the owner closes them again they stay closed |
| `detailsOpened` held | Retried on the next tick (`you are using the alert`) | Dropped if stale | No effect | The owner wins; the alert stays open |
| `detailsOpened` refused | Retried on the pace (`details cannot be opened`) | Dropped if stale | No effect | No triangle or a disabled one means wait, not a decision |
| `detailsOpened` menuStuck | The book stops | Stops the book too if the ticket was asked | No effect | A menu that stays open stops Coral |
| `processChecked` alive | The ended clock is cleared | The ended clock is cleared | Pressed alerts are not checked | Only `ESRCH` counts as ended; anything else is alive |
| `processChecked` ended | The ended clock starts if unset; the alert is no longer due for live work | The ended clock starts too: ended programs are watched under a left alert | Not checked | 75 s awake without an alive answer is the proof |
| `verified` verified | Program and process remembered; deciding follows. A first process identity is remembered | Stale: a left alert asks for no verification | No effect | Verified once per incarnation: one ask outstanding, re-asked only after a restart of the work or a failed answer |
| `verified` unverified | Kept open and retried on the pace. If it carries a process different from the first seen one, the alert is `left(.processChanged)` for good | Dropped if stale | No effect | A failed check says nothing final, except a changed identity |
| `verified` startedAfterAlert | `left(.processChanged)` for good | Dropped if stale | No effect | Another process than the one that asked |
| `decided` needsNames | The lookup is asked next | Dropped if stale | No effect | Names are collected before deciding an address |
| `decided` needsJudge | The judge is asked next, shared with identical alerts | Dropped if stale | No effect | Identical alerts share one judge call |
| `decided` retry judgeFailed | Kept open; retried after 1 s, 3 s, 30 s, then every 5 minutes; the outage start is remembered | Dropped if stale | No effect | A judge failure is never a final leave; one notification after 10 minutes down |
| `decided` retry dropped or unavailable | Kept open; retried on the pace | Dropped if stale | No effect | A dropped request is never a failure |
| `decided` leave | `left(.decided(reason))` with its record | Dropped if stale | No effect | The policy or judge is unsure and the setting is leave |
| `decided` allow or block, switch on | Decision ready for the press slot | Dropped if stale | No effect | The decision lives 60 s (below) |
| `decided` allow or block, switch off | A `wouldPress` record is written and the alert is `left(.switchedOff)`; reopened by switching on | Dropped if stale | No effect | Record what Coral would have done |
| `namesResolved` | Stored; deciding is asked again with it | Dropped if stale | No effect | An uncertain lookup stays uncertain in the decision |
| `judged` | Stored per waiter whose generation and policy still fit; deciding is asked again. Any scores answer clears the outage | Waiter dropped if stale | No effect | Answers for replaced or re-decided alerts change nothing |
| `pressFinished` notPressed held or busy | Slot freed; the decision is kept and retried on the next tick | Cannot be the slot holder | Slot freed | The owner or a busy database is a passing hindrance |
| `pressFinished` notPressed changed, unavailable or windowGone | Slot freed; worked out again from verification | Cannot be the slot holder | Slot freed | The basis changed; decide afresh |
| `pressFinished` notPressed refused | Slot freed; a failed attempt: worked out again and tried on the pace, at once when a reading shows other controls disabled | Cannot be the slot holder | Slot freed | Nothing was pressed, so nothing is decided about the alert |
| `pressFinished` notPressed ownerRule | Slot freed; `left(.ownerRule)`; an ended close is never tried again for that alert | Cannot be the slot holder | Slot freed | The owner wins over a press in flight |
| `pressFinished` confirmed | `pressed` record with the saved rule; pressed mark kept until gone; intent retired after the record | Cannot be the slot holder | Slot freed; next decision or ended close may go at once | Only a confirmed press records allow or block |
| `pressFinished` closed | `closedEnded` record; pressed mark kept until gone; intent retired | Cannot be the slot holder | Slot freed | An ended program's window is gone |
| `pressFinished` closeUnproven | `unconfirmed` record, no stop; a watch is added and the alert is `pressed` never to be pressed again | Cannot be the slot holder | Slot freed | The close is not proven; watch the path |
| `pressFinished` unconfirmed or conflict | Stopped (stop stored first, then the record, then the intent retired, then the notification); the alert is `pressed` | Cannot be the slot holder | Slot freed, but the book is stopped | A press that does not match what it meant stops Coral |
| `pressFinished` menuStuck | Stopped as above; no record; intent retired after the stop | Cannot be the slot holder | Slot freed | A menu that stays open stops Coral |
| `pressFinished` for a ticket that is not the slot's | Nothing changes | Nothing changes | Nothing changes | Stale and duplicated reports are dropped |
| `watchChecked` clear or unreadable | Asked again after 5 s | Same | Same | The watch runs its 120 s in the listener |
| `watchChecked` expired | Watch removed and ended | Same | Same | The watch is over |
| `watchChecked` ruleAppeared | The book stops; the watch is consumed and ended | Same | Same | A new Block rule for a watched path stops Coral |

An open alert whose next press needs a control that the present reading shows disabled is not pressed;
its reason names the control. Its decision is kept, however long that takes, and made again only when
something it rests on changes (policy, switch, owner decision, the alert or the program), so the judge is
not asked again meanwhile. It is pressed as soon as a reading shows the control enabled. No other
refusal of a control holds or leaves an alert, except this: after 3 refusals in a row before the button
(a press or opening the details), the alert stays open with that reason and its controls rest until a
reading of the window shows something else, the policy, switch or an owner decision changes, or 5 minutes
have passed.

Switched off: decide as usual (including judge and name lookups), press and open nothing, and record what
Coral would have done (`wouldPress`, or a `left` record for a leave verdict). Switching on reopens such
alerts and works them out again; the would-press record stays in the log.

Gone: a window missing from complete lists of a verified LuLu for 5 s, unlocked and with permission, is
gone; a complete list without it plus an invalid element counts at once. The timer restarts after a lock, a
partial list or a failed list. While a press is out, the evidence is collected but the alert stays until the
report, and the slot is not freed by it. A new LuLu process ends all old alerts at once, recorded or not as
above. The same window with another fingerprint is handled in the table: the old alert is finished as gone
and is no longer considered; only the new alert, with its own first-sight moment, can be worked on. The
exception is a window pressed in this run where process id and LuLu time stamp are unchanged: that is still
the pressed alert, and it is never pressed again.

Left alerts whose program ends: `left` alerts (except pressed and unclear twins) are still asked
`checkProcess`. After 75 s awake with no alive answer, and still at every guard when the press is taken,
the alert is closed with Block and Once like any other ended alert: never Allow, never a ledger decision,
only with a complete path, and only when no live alert is being judged, ready or due. A changed-identity
alert is therefore closed once no process has its pid. Collapsed alerts have no snapshot and are never
closed this way.

Identical twins: two windows are two alerts and are pressed separately, bound to their window; they share
one judge call when their queries are identical. Pressed marks carry only the LuLu process and the
fingerprint, never the window, so after a restart two identical alerts match one mark equally: if it is
unclear which of them was pressed, both are `left(.unclearTwin)`, listed for the owner, and neither is
pressed. A mark belongs to a window and a fingerprint and is forgotten only when that window is proven
gone, not when it shows another alert, which is a new alert and may be pressed: a window going frees one
mark for every alert pressed in it, and one for an unclear twin only when fewer unclear twins remain than
marks. In a window this run pressed, only another process id or LuLu time stamp makes a new alert: an
alert that changed in nothing but its shown text stays open with that reason and is never worked on. After
a restart the journal's marks go by fingerprint. An alert whose exact window and fingerprint this run already pressed is `pressed` at its first full
reading and is never pressed
again. No alert is pressed twice, also across restarts, and no decision is verified again and again: one
verification is outstanding per alert, a verified program is not re-verified until the work restarts, and
failed verifications are retried on the pace below, never finishing the alert.

Pace: an open alert is tried on every tick for 20 s, every 5 s until 10 minutes, then every 30 s, without
end; held by the owner's pointer or focus, every tick. Judge failures: after 1, 3 and 30 seconds, then
every 5 minutes. Judge outage notification once after 10 minutes down, cleared by any scores answer.

Queues: press takes the ready decision with the oldest decision time, ties by alert number, its sequence
number (lower is older). Judge effects go out by the time the alert first needed the judge, ties by alert
number. A decision not pressed within 60 s is dropped and made again, unless it waits for a disabled control; so is a decision after a policy,
switch or owner change.
One alert has at most one unanswered effect of each kind. One slow, failing or held alert never holds up
another, except the one press slot and the ended-program close, which wait while a live alert is judged,
ready or due.

## Events

| Event | Sent by | Meaning |
|---|---|---|
| `tick` | listener timer | at the start and every 500 ms |
| `session` | `SessionState` | screen usable or locked |
| `switchChanged` | ledger | the switch is on or off |
| `stopChanged` | journal | stopped with a reason, or no longer |
| `policyChanged` | policy file | fingerprint of the last good policy, and why the file does not load |
| `ownerDecisionsChanged` | ledger | a command recorded a decision |
| `journalLoaded` | journal | state after the restart recovery, before the first window is read |
| `journalDamaged` | journal | stopped until the owner removed the file |
| `journalRecovered` | journal | a stop was cleared and the journal worked off again; only new watches are taken over |
| `storageFailed` | listener | a record, stop or journal change could not be stored |
| `windowsListed` | `WindowDriver.list` | the alert windows, or why there is no list |
| `windowRead` | `WindowDriver.read` | one window, or its element is invalid |
| `detailsOpened` | `WindowDriver.openDetails` | the result of opening closed details |
| `processChecked` | `ProgramVerifier.hasExited` | whether the process id no longer exists |
| `verified` | `ProgramVerifier.verify` | the program, not verified now, or started after the alert |
| `decided` | decision step | a decision, a need for names or the judge, or retry |
| `namesResolved` | `NameResolver` | no certain name, one, or several |
| `judged` | `Judge` | scores, failure or dropped, per query |
| `pressFinished` | press | what became of one press order |
| `watchChecked` | rules | whether a watched Block rule appeared |

## Effects

| Effect | Answer | Meaning |
|---|---|---|
| `listWindows` | `windowsListed` | list LuLu's alert windows |
| `readWindow` | `windowRead` | read one window |
| `openDetails` | `detailsOpened` | open closed details once |
| `checkProcess` | `processChecked` | has the program ended |
| `verify` | `verified` | who is asking |
| `decide` | `decided` | apply policy, owner decisions, saved scores and `on_undecided` |
| `lookUp` | `namesResolved` | look up the candidate names of a bare address |
| `judge` | `judged` | ask the judge |
| `press` | `pressFinished` | the nine steps of one press; takes the slot |
| `record` | | write the decision log and ledger |
| `stop` | | stop acting until the owner turns it on again |
| `retireIntent` | | remove the journal intent once its result is stored |
| `forgetPressed` | | the pressed window is gone |
| `addWatch` | | watch a path after an unproven close |
| `checkWatch` | `watchChecked` | look for the watched rule |
| `endWatch` | | drop a watch |
| `notify` | | post a notification |
| `reportLuLuRestart` | | report new Allow rules for any host |
| `note` | | one diagnostic line when an alert's reason changes. An open alert's reason is worked out from its state after every event, so it says why it is open now; the cause of a failed attempt stays until that step succeeds or the work starts over |

## The decision step

`decide` is repeated with what has been collected. The first call has only the snapshot and the verified
program. The answer is a `Decision`, or `needsNames`, or `needsJudge`; the book then asks for the lookup or
the judge and calls `decide` again with the result. `retry` leaves the alert open. The policy itself never
enters the book.

## One press

One press runs at a time per user: a lock in the user's temporary folder is held from before the first
change until the result, and a second installation tries again on its next tick. Opening closed details
changes a window too, so it takes the same lock.

The press code writes the journal intent and the pressed mark, records an Allow in the ledger before
pressing, and removes intent and mark again if nothing was pressed. After a press it reports one result
and leaves the intent; the book has it removed with `retireIntent` after `record` or `stop` succeeded.

The listener reads the journal on every tick, so damage found during a run stops pressing like damage at
start. Once the owner has removed the file, the journal is worked off again without a restart, and watches
and marks still held in memory are written back.

## Coral's own rules

A rule that a press caused without an owner decision is Coral's, not the owner's. The ledger keeps its id
for good in the table `coral_rules`, so it never counts as an owner decision; the rule saved for the
owner's own `allow` or `block` stays the owner's. `spec-core.md` §4 gives the exact rules.

## Waits

| Wait | Limit |
|---|---|
| Judge answer, from handing the request to a ready gateway | 7 s |
| Gateway start and answer together | 10 s |
| Program check | 10 s on at most 4 threads |
| Confirmation of a press in LuLu's rules | 10 s, read every 250 ms |
| Proof that the window of an ended program's alert closed | 6 s |

## Protocols

| Protocol | What it hides | Real implementation in |
|---|---|---|
| `WindowDriver` | LuLu's windows and controls | `CoralMac` |
| `ProgramVerifier` | process and signature checks | `CoralMac` |
| `RulesSource` | LuLu's rules, read only | `CoralMac` |
| `Judge` | the judge process | `CoralMac` |
| `NameResolver` | system lookups | `CoralMac` |
| `LedgerStore` | the database and the switch | `CoralMac` |
| `Journal` | press journal and stop file | `CoralMac` |
| `Notifier` | notifications | `CoralMac` |
| `SessionState` | lock and display | `CoralMac` |
| `MonotonicClock`, `WallClock` | time | `CoralMac` |

All waiting and pacing uses the monotonic clock, which stands still while the Mac sleeps. The wall clock
is used only for rule expiry, creation times and log text.

## Fakes

Each fake has `faults` and `state`. `faults.set(_:on:)` makes one method fail, hang until `release`, or
answer late on the `FakeClock`.
