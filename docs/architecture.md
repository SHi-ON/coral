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

Every asked operation carries a `Ticket` (alert, generation, policy fingerprint). Its result returns it,
and a result that no longer fits is dropped. Each alert has at most one unanswered effect of each kind,
and every effect with an answer gets exactly one.

An alert with closed details has an empty fingerprint. Opening the details completes the same alert.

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
| `note` | | one diagnostic line when an alert's reason changes |

## The decision step

`decide` is repeated with what has been collected. The first call has only the snapshot and the verified
program. The answer is a `Decision`, or `needsNames`, or `needsJudge`; the book then asks for the lookup or
the judge and calls `decide` again with the result. `retry` leaves the alert open. The policy itself never
enters the book.

## One press

The press code writes the journal intent and the pressed mark, records an Allow in the ledger before
pressing, and removes intent and mark again if nothing was pressed. After a press it reports one result
and leaves the intent; the book has it removed with `retireIntent` after `record` or `stop` succeeded.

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
