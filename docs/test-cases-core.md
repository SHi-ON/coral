# Core test cases

Cases for `spec-core.md`. Ids are `C<section>.<n>`; section numbers below are the test suites' numbers, not the specification's. Invented data, `HOME=/home/tester`. "A" allow, "B" block, "—" no fixed answer or leave. Defaults unless stated: cutoffs 0.80/0.70/0.10/0.25/0.75/0.90 (telemetry block raised to 0.80 in these cases), program unsigned with key = path, port 443. Scores are (telemetry, forbidden, expected, known); "good" = (.05,.05,.90,.95), "unsure" = (.01,.01,.10,.99), "high" = (.97,.90,.90,.90).

Also run the fixtures in `Tests/Fixtures/`; they are the combined cases.

## 1. Policy loading

| Id | Input | Expected |
|---|---|---|
| C1.1 | empty file | ok; timeout 20 s, model `@judge`, block_telemetry .75, allow_forbidden_max .25, `on_undecided` leave |
| C1.2 | `on_undecided` `leave`, `allow_all`; `block`, `allow`, `guess` | parse; refused with a message naming `leave` and `allow_all` |
| C1.3 | `timeout_seconds` 300; 301; 86400; 0 | ok; error "at most 300"; error; error |
| C1.4 | unknown key at top, in `[judge]`, in `[cutoffs]`, in an entry, in `[[about]]` | error |
| C1.5 | `ports = [443]` (number); any key with the wrong type | error |
| C1.6 | cutoff 1.5, −0.1, nan, inf | error |
| C1.7 | entry without `reason`, or `reason = ""` | error |
| C1.8 | entry without hosts, programs and signer | error |
| C1.9 | `signer = ""` (allow or block) | error |
| C1.10 | allow host `*`, `""`, `/`, `0.0.0.0/0`, `::/0` | error |
| C1.11 | allow program `*`, `""`, `/`, `~`, `/*`, `/**`, `//`, `~//`, `/*/`, `/*/*`, `~//*`, `///` | error |
| C1.12 | block host `*` | ok, blocks every name and address |
| C1.13 | host `10.0.0.0/33`, `999.0.0.0/24`, `example.com/24` | error |
| C1.14 | host `foo*bar`, `a.*.example`, `example.*` | error |
| C1.15 | block `programs = [""]` | error |
| C1.16 | about without text; `text = ""`; without programs; `programs = [""]`; `signer = ""` | error |
| C1.17 | `shared_hosts = [""]`, `["*"]`, `["a/b"]` | error |
| C1.18 | `require_signer` without signer or without programs | error |
| C1.19 | `expires_hours` 0, 24; on a block entry | error |
| C1.20 | `ports` `"0"`, `"65536"`, `"5000-4000"`, `"https"` | error |
| C1.21 | `bundle_ids` with only hosts; `bundle_ids = ["a.b.*"]` | error |
| C1.22 | `any_host` with `hosts`; `any_host` or `over_general_blocks` without programs and signer; either on a block entry | error |
| C1.23 | broken file after a good one, while switched on | previous policy kept, nothing pressed, one notification; pressing resumes once fixed |
| C1.24 | listener starts with a broken file | runs, presses nothing, reports it |
| C1.25 | `mode`, `auto_interval_hours`, `listen_act` present and well typed; wrong types | ignored and mentioned by `doctor`; error |
| C1.26 | `listen_act = true`, switch never set | nothing is pressed |
| C1.27 | error in the third block entry | message contains `block[2]` |
| C1.28 | text fingerprint of empty input; of the same bytes twice; after one changed byte | `cbf29ce484222325`; equal; different |

## 2. Host matching

| Id | Entry | Shown host | Expected |
|---|---|---|---|
| C2.1 | allow `example.com` | `example.com`, `api.example.com`, `deep.api.example.com`, `EXAMPLE.COM`, `example.com.` | A |
| C2.2 | same | `notexample.com`, `example.com.evil.net`, `example.org`, `examples.com` | — |
| C2.3 | block `203.0.113.0/24`, `198.51.100.9`, `2001:db8::/32` | `203.0.113.7`, `198.51.100.9`, `2001:db8:1::1` | B |
| C2.4 | same | `203.0.114.7`, `198.51.100.10`, `2001:db9::1`, `example.com` | — |
| C2.5 | allow `192.0.2.44` | `192.0.2.44` | A |
| C2.6 | block `2001:db8:bad::/48` | `2001:db8:bad:::` | B |
| C2.7 | block `203.0.113.0/24` | `::ffff:203.0.113.7`, `::ffff:cb00:7107` | B |
| C2.8 | allow `::ffff:192.0.2.44` | `192.0.2.44` | A |
| C2.9 | block `::ffff:203.0.113.0/120` | `203.0.113.9`, `::ffff:203.0.113.9` | B |
| C2.10 | allow `example.com`, allow `203.0.113.0/24` | `*`, `*.example.com`, `.*\.example\.com`, `203.0.113.0/25` | — |
| C2.11 | block `example.com` and allow program `/tmp/good/` | `/tmp/good/prog` to `example.com` on 53 and 443 | B with the block's reason, no scores |
| C2.12 | allow `*.cdn.example` | `cdn.example`, `a.cdn.example` | A |
| C2.13 | allow `192.0.2.1` | `192.0.2.01`, `3221225985` (not four decimal parts) | not the address |

## 3. Program and signer matching

| Id | Entry | Program | Expected |
|---|---|---|---|
| C3.1 | block `/Applications/Quillmark.app`, hosts `quillmark.example` | helper in the bundle; the bundle itself | B |
| C3.2 | same | `/Applications/Quillmark.app2/…`; other host; other program | — |
| C3.3 | block `/Applications/Scribe.app`; allow `/tmp/GoodApp/` | `/applications/scribe.app/…` | B |
| C3.4 | same | `/tmp/GoodApp/prog`; `/tmp/goodapp/prog` | A; — |
| C3.5 | allow `~/Development/builds/app-*/` | `…/builds/app-runtime/x/target/debug/y` | A |
| C3.6 | allow `/tmp/*/bin` | `/tmp/a/bin`; `/tmp/a/b/bin` | A; — |
| C3.7 | allow `~/Development/app-*/` | `…/app-runtime/../evil/target` | — |
| C3.8 | allow `~/Development/app/`, `~/Development/app-*/` | `appx/tool`, `app2/tool`, `other/app/tool` | — |
| C3.9 | allow `/tmp/folder/` | unsigned: A; signed (key `id:authority`): —; ad hoc (key = path): A | |
| C3.10 | allow hosts only | signed program | A |
| C3.11 | entry `signer = "ABC1234567"` plus hosts | developer `… (ABC1234567)` anywhere: A; other team: — | |
| C3.12 | signer team and programs (not required) | team signed at any path; unsigned at a listed path; other team at a look-alike path | match; match; no match |
| C3.13 | signer | team only inside the signing identifier (`x-TEAM:… (OTHER)`) | no match |
| C3.14 | `signer = "example"`, key `com.example.app`; signer = full key | | no match; match |
| C3.15 | block with programs and signer | copy elsewhere signed by the team; unrelated unsigned program | B; — |
| C3.16 | `require_signer`, programs `/usr/bin/xcodebuild`, `/Applications/Xcode.app`, signer `Apple` | Apple at path; developer at path; Apple at `/tmp/xcodebuild`; `/usr/bin/curl` | match; —; —; — |
| C3.17 | `bundle_ids = [x]` with a path pattern | id x at path; other id; id x elsewhere; no `Info.plist` | A; —; —; — |

## 4. Order, bare addresses, ports, expiry

| Id | Setup | Case | Expected |
|---|---|---|---|
| C4.1 | allow program P (no hosts) and block P, hosts `partner.example` | P to an address (IPv4, IPv6) | not the fixed allow |
| C4.2 | same, P matched by signer | signed P to an address | — |
| C4.3 | same | P to an unblocked name | A, permanent |
| C4.4 | same | P to the blocked name | B |
| C4.5 | allow Q without hosts, no blocks for Q; general blocks exist | Q to `203.0.113.200` outside them | A for 23 h |
| C4.6 | same | Q to a name | A, permanent |
| C4.7 | entry ports `["53","49152-65535"]`, `expires_hours = 23` | port 52000; port 443 | A for 23 h; — |
| C4.8 | two entries: those ports with expiry, then the same without ports | port 49991; port 443 | 23 h; permanent |
| C4.9 | entry limited to local hosts | `192.0.2.4`, `192.168.1.5`, `10.0.0.5` | — |
| C4.10 | allow `apple.example` on 53, 80, 443 and block `xp.apple.example` | `xp.apple.example`; `www.apple.example:8443`; `evilapple.example` | B; —; — |
| C4.11 | exact name allow on port 53 | port 53; port 443 | A; — |
| C4.12 | program block and general block both match | | the program block's reason |
| C4.13 | priority allow and general block match; program block, priority allow and general block match | | A; B |
| C4.14 | general block and ordinary allow match | | B |
| C4.19 | owner's exact Block, and a priority allow or ordinary allow matches | ledger decision; permanent LuLu rule | B, source owner |
| C4.20 | owner's exact Block and a program block both match | | the program block's reason |
| C4.15 | `any_host` with and without `expires_hours` | bare address | that many hours; permanent |
| C4.16 | address allowed by an entry whose `hosts` name it | | A, permanent |
| C4.17 | `any_host` and `over_general_blocks` | bare address inside a general range block | A, permanent |
| C4.18 | `any_host` without `over_general_blocks` | name or address of a general block | B |

## 5. Owner decisions

| Id | Setup | Case | Expected |
|---|---|---|---|
| C5.1 | fixed allow `example.com`; block decision of the same program on a parent or deeper host | `api.example.com` | the fixed A wins |
| C5.14 | fixed allow and an owner Block for exactly this program, host, port | | B, source owner |
| C5.15 | owner Allow where a policy block matches; where nothing else matches | | B policy; A owner |
| C5.2 | no fixed entry; same program's block | same host | B, source owner |
| C5.3 | other program's block on the same host | good scores | dropped as an "unsure" case: blocks for other programs play no part, A |
| C5.4 | other program's block on a subdomain or parent | good scores | dropped: same reason, A |
| C5.5 | block on `other.example`; on `notexample.com` against `example.com` | good scores | A |
| C5.6 | owner allow decision | | never blocks |
| C5.7 | same program's block `*.files.example`, `.*\.files\.example`, `^.*files\.example$` against `api.files.example` | no fixed entry | B, source owner |
| C5.8 | block `.*\.other\.example` | | A |
| C5.9 | `*` host block by another program; by the same program | | no part; B |
| C5.10 | moved program (new path, same display name), fixed allow present | | A |
| C5.11 | Coral's own saved block rule; broad old allow rule (host `*`) | | neither counts as an owner decision |
| C5.12 | owner LuLu rule: user, enabled, permanent; disabled; temporary | | counts; does not; does not |
| C5.13 | owner decision in the ledger for exactly program, host, port | same; other port | that verdict; not applied |

## 6. About text

| Id | Case | Expected |
|---|---|---|
| C6.1 | two matching entries | the first |
| C6.2 | prefix `/bin/omp` against `/bin/omp2` | no match |
| C6.3 | no signer on the entry | only when key = path |
| C6.4 | signed program | the signer (team or full key) must match; an identifier containing the team does not |
| C6.5 | nothing matches | empty |

## 7. Decision from scores

| Id | Scores | Program or host | Expected |
|---|---|---|---|
| C7.1 | (.80,0,1,1) | Apple | B "telemetry" |
| C7.2 | (0,.70,1,1) | Apple | B "forbids" |
| C7.3 | (.79,.69,1,1) | Apple | not B |
| C7.4 | (.10,.25,.75,.90) | Apple, developer | A "meets the allow rules" |
| C7.5 | (0,0,.32,1) | Apple | unsure "not clearly needed by this program (0.32)" |
| C7.6 | (0,.26,1,1) | Apple | unsure "the owner's policy may forbid this (0.26)" |
| C7.7 | (.854,0,1,1) | | "looks like telemetry or tracking (0.85)" |
| C7.8 | (.11,.05,.74,.89) | unsigned | unsure with the unsigned question only, no score reasons |
| C7.9 | good | ad hoc | unsure |
| C7.10 | good | developer with a blank authority | unsure "names no authority" |
| C7.11 | good | `s3.amazonaws.com`, `cloudfront.net`, `azurewebsites.net`, `storage.googleapis.com`, `workers.dev`, `pages.dev`, `vercel.app`, `trycloudflare.com`, `ngrok-free.app`, `github.io`, `webhook.site`, `on.aws`, `r2.cloudflarestorage.com`, `firebaseio.com`, `hooks.slack.com`, `api.discord.com`, `api.telegram.org`, `203.0.113.10`, `2001:db8::1` | unsure |
| C7.12 | good | `www.apple.com`, `notamazonaws.com` | A |
| C7.13 | good, `shared_hosts = ["internal.example"]` | `app.internal.example` | unsure |
| C7.14 | fixed allow for a shared host | | fixed A |
| C7.15 | missing `known`; telemetry NaN, inf, −0.01, 1.01 | | failure naming the score |
| C7.16 | cutoffs `block_telemetry` .60, `allow_expected_min` .50 | (.60,0,1,1); (0,0,.50,1) | B; A |
| C7.17 | high | unsigned, ad hoc, blank authority, shared host, bare address | B for every setting |
| C7.18 | good | bare address | unsure; A under `allow_all` |
| C7.19 | | basis: changes with statement, model, any cutoff, `on_undecided`; same file same basis; fixed decisions have none | |

## 8. `on_undecided` (fake judge)

| Id | Setting | Input | Expected |
|---|---|---|---|
| C8.1 | leave | unsure | leave, scores kept |
| C8.2 | `block`, `allow` | unsure | dropped: these settings are refused (C1.2) |
| C8.3 | `block`, `allow` | judge error | dropped: same reason |
| C8.4 | leave | judge's own program; port 8443 | leave, 0 calls, source fallback |
| C8.5 | `allow` | telemetry or forbidden .50 | dropped: same reason |
| C8.6 | `allow` | protective cases | dropped: same reason |
| C8.7 | allow_all | unsigned good; unsigned high; bare address high; bare address good | A; B; B; A |
| C8.8 | allow_all | judge error | A for 1 h, source fallback, reason names `allow_all` |
| C8.9 | allow_all | fixed-blocked host | B policy, 0 calls |
| C8.10 | allow_all | name on 8443 | judge asked; unsure: A; high: B |
| C8.11 | allow_all | address on 8443 | A for 23 h, 0 calls |
| C8.12 | allow_all | judge's own program | A, 0 calls |
| C8.13 | any | the judge binary or its bundle, not listed | not judged |
| C8.14 | any | judge binary, fixed-allowed host | fixed A, 0 calls |
| C8.15 | allow_all, 1, 5, 12 candidate names | all unsure: A 23 h in one judge call; one high: B; one failed: A 1 h | |
| C8.16 | any | saved scores: high for an unsigned program: B at every setting; good for ad hoc: `allow_all` A, `leave` leave; unsure for a signed program: `allow_all` A, `leave` leave; empty scores: none | |
| C8.17 | leave | judge error | the alert stays open and is retried; no decision |
| C8.18 | leave; allow_all | several names, all fixed-blocked | B, permanent, 0 calls |
| C8.19 | leave; allow_all | several names, one blocked | leave |
| C8.20 | leave | several names, none blocked | leave |
| C8.21 | allow_all | more than 12 names | leave |
| C8.22 | any | own program path at `/` or `/opt` that merely contains the judge | judged as usual |

## 9. Unsafe input

| Id | Input | Expected |
|---|---|---|
| C9.1 | name of 65 characters; host of 254 | leave, the stated reason, 0 calls |
| C9.2 | name with U+202E or newline; tab in path; CR in host; BEL in path; U+2066 in signer | leave |
| C9.3 | statement or about with newline and tab | allowed |
| C9.4 | statement with a format character | leave |
| C9.5 | path longer than 200 characters | only the last 200 are sent |
| C9.6 | unsafe input that a fixed entry would match | leave |
| C9.7 | home folder in the path | sent as `~` |

## 10. Judge gateway and messages (fake gateway written in Swift)

| Id | Behaviour | Expected |
|---|---|---|
| C10.1 | answers in reverse order | each caller gets its own |
| C10.2 | one request answered `404` with a 500-character message | that one fails (status and at most 200 characters), others fine |
| C10.3 | answer lacks a question | that one fails, naming it |
| C10.4 | score 1.5 or −0.25 | that one fails |
| C10.5 | status missing, null, `"200"`, 200.5, 200.0, true | failure; integer 200 ok |
| C10.6 | one answered, then silence | first kept, rest time out, no process left |
| C10.7 | a child of the gateway holds the pipes, or the gateway exits leaving a child | returns on time, whole process group dead |
| C10.8 | caller gives up | quick return; the request still counts among the 4 |
| C10.9 | second request | same process; after the program file changes, a new one and the old one dead |
| C10.10 | a doubled line of an earlier request | not matched (unique ids) |
| C10.11 | 2 MiB line on output, 2 MiB on error output | the long line discarded, later answers read |
| C10.12 | junk lines, unknown id, later duplicate with other scores | ignored; first answer wins |
| C10.13 | missing binary | `failed to start judge` |
| C10.14 | exits before answering | failure |
| C10.15 | no request | no process |
| C10.16 | environment and folder | folder `/`; only `PATH` (fixed), `HOME`, `USER`, `TMPDIR` |
| C10.17 | 20 hanging requests | at most 4 unanswered; callers return within 7 s; once all 4 are overdue the process ends within 5 s and waiting requests go to a new one |
| C10.18 | killed listener | no child left |
| C10.19 | 10 minutes without requests (controlled clock) | process ended |
| C10.20 | instruction hidden in program name, path, signer, host | sent only as data; the instructions are unchanged |
| C10.21 | request body | exactly program, path, signer, host, port, policy, about, and the four questions: no owner choices, arguments or pid |
| C10.22 | request resent after a replaced gateway | never reported as a failure |
| C10.23 | `timeout_seconds = 20` and `= 3` | caller waits 7 s; 3 s |

## 11. Ledger and switch

| Id | Steps | Expected |
|---|---|---|
| C11.1 | record host `Example.COM.` then `example.com` | same id, new decision |
| C11.2 | another port | new id |
| C11.3 | owner allow, then judge block with a renamed rule | stays owner allow; rule name updated; history 1 |
| C11.4 | then owner block | changes; history 2 |
| C11.5 | record, set applied, record with a new uuid | applied false; history 3 |
| C11.6 | identical record three times; set applied to the current value | history unchanged |
| C11.7 | decision changes, same uuid, applied | stays applied |
| C11.8 | list | newest `decided` first; verdict filter; limit; limit 0 empty |
| C11.9 | pause, reopen, resume | dropped: there is no pause (C11.19, C11.20) |
| C11.10 | quotes, newlines, `'); DROP TABLE` in every text | stored as is, tables intact |
| C11.11 | two connections write 40 each plus one shared identity | 81 rows, shared id equal |
| C11.12 | new nested path | folder 0700, database 0600 |
| C11.13 | `user_version` 999; negative | refused; error |
| C11.14 | same key, host, port with other path or signer | separate entries; an owner allow does not carry over |
| C11.15 | identical retry; owner entry against a judge retry | `decided` unchanged, `last_tried` advances |
| C11.16 | settings set, overwrite, empty value | round trip |
| C11.17 | set saved uuid; on a missing id; set applied on a missing id | replaces; error; error |
| C11.18 | old version 1 database with old rows (no `scores`, `basis`, `pattern`, source `failure`) | opens unchanged, rows decode |
| C11.19 | no `acting` setting; `paused = "1"` with `acting = "1"` | off; off |
| C11.20 | `listen on` on a paused database | acting on, `paused` removed |
| C11.21 | read-only, damaged or newer database, Allow and Block due | nothing pressed, alerts stay open |
| C11.22 | Allow about to be pressed; then confirmed | entry applied 0; then applied 1 with the saved rule id |
| C11.23 | remove owner decision | the connection is decided afresh, not `ask` for ever |
| C11.24 | lookup by key, host, port | uses the extra index |

## 12. Names (fake resolver, address 198.51.100.44)

| Id | Candidates and answers | Expected |
|---|---|---|
| C12.1 | a resolves to it, b elsewhere | recovered a |
| C12.2 | same-process a matches; b slower than the round or fails | bare |
| C12.3 | all fail; answer lacks the address | bare |
| C12.4 | two names match | several, both kept with all sources |
| C12.5 | name LuLu showed for the process 600 s ago, 601 s; other process or program | used; not used |
| C12.6 | excluded addresses (10/8, 172.16/12, 192.168/16, 127.0.0.1, ::1, link-local, 100.64.0.1, multicast, unique local, listed resolvers, 0.0.0.0) | bare, no lookup |
| C12.7 | `[2001:db8::1]` spellings; `::ffff:198.51.100.44` | match the lookup |
| C12.8 | same lookup twice within 60 s | one query |
| C12.9 | resolver slower than 2 s | returns on time, failed |
| C12.10 | program arguments naming a host that resolves to the address | dropped: arguments are not a source, so the name is never a candidate |
| C12.11 | one name from all three sources | one candidate, three sources |
| C12.12 | saved answer | reused up to 23 h less 1 s, not at 23 h; not for another port |
| C12.13 | invalid names (`localhost`, `x.local`, `-a.example`, an address, `*`) | never looked up |
| C12.14 | address blocked, recovered name allowed | B |
| C12.15 | address allowed, recovered name blocked | B, unless the address's allow ranks higher than the name's block |
| C12.18 | address allowed by a priority allow, name in a general block | A |
| C12.16 | no address entry, name allowed by policy | A, rule covers only the address, reason says so |
| C12.17 | hanging lookups | caller not delayed, at most 8 threads |

## 13. LuLu archive reader

| Id | Archive | Expected |
|---|---|---|
| C13.1 | full passive rule, date 700000000.5 | all fields; created 1678307200 |
| C13.2 | types 0, 1, 2, 3, 4, 99 | default, apple, baseline, user, passive, other(99) |
| C13.3 | inline action 1, `isDisabled` 1 | allow, disabled |
| C13.4 | `isDisabled` nil, 0, 1; pid set; expiration set; creation int; inline date | false, false, true; temporary; temporary; offset added; taken as Unix |
| C13.5 | signer 0 to 4 with status 0; status −1 or 7; no authorities; `csInfo` nil or missing | unsigned, apple, developer(leaf), developer(leaf), ad hoc; unsigned; developer(""); unsigned |
| C13.6 | unreachable `Rule` object | not listed |
| C13.7 | missing uuid or path; action 7; dangling reference | error naming rule and field, value or index |
| C13.8 | root not a dictionary; root reference out of range; not a plist; empty | error |
| C13.9 | field reference to itself; `NS.number` pointing at its own dictionary | error, no hang |
| C13.10 | reachable dictionary referencing itself | walk finishes |
| C13.11 | number as `{NS.number: 1}` | decodes |
| C13.12 | name int, bool, array, dictionary, data, nil, missing; `""` | last path component (`/opt/tool/` gives `tool`); `""` kept |
| C13.13 | `isEndpointAddrRegex` 0, 1, 2, absent, string, bool true | exact, regex, range, derived, regex, regex |
| C13.14 | legacy bool true; inline 0 with `*.x`; inline 0 with `10.9.0.0/24` | regex; glob; range |
| C13.15 | wrong header, truncated file, bad offset or length | the whole read fails |
| C13.16 | torn read, then whole | retried, succeeds |
| C13.17 | fixture `rules.plist` | equals `rules-list.json` and `rules-list.txt` |
| C13.18 | empty archive; filter matching nothing | empty list in both forms |

## 14. Text, records, notifications, commands

| Id | Input | Expected |
|---|---|---|
| C14.1 | message with `"`, newlines, shell text | quotes to `'`, controls to space; nothing executed |
| C14.2 | direction and zero-width characters | removed |
| C14.3 | long body or title | 240 or 60 characters with `…` |
| C14.4 | outside the app, or not authorized | no delivery, no prompt; outside the app the notifier refuses to ask, so `notify` asks the app (C14.48) |
| C14.5 | program name or path with ANSI escapes, U+202E, U+200B, U+2066, U+FEFF | stripped from all output |
| C14.6 | command needing the policy, `judge` included, none there | exit 1, names `coral install` |
| C14.7 | `listen on`, `listen off` | prints the state; only the database switch changes; `on` removes the stop file |
| C14.8 | `allow` of a policy-blocked entry | exit 1 "refused", ledger unchanged |
| C14.9 | `allow`, `block` of a left entry | recorded, source owner; left alert reopens |
| C14.10 | `pending` with many entries | dropped: command removed; `log --left` lists left entries |
| C14.11 | `undo` with the LuLu rule present, gone, rules unreadable | "delete or disable it in LuLu", "nothing to delete", "could not be read" |
| C14.12 | `rules list example --json` | only matches, `match_type` values |
| C14.13 | `rules show` unknown uuid | dropped: command removed |
| C14.14 | status health notes | none when healthy and off; stop, permission, judge outage of 10 min, dead listener, LuLu passive mode |
| C14.15 | status report 120 s old; 121 s | current; stale, never "fine" |
| C14.16 | answer timing with one answer | slowest equals last |
| C14.17 | install restore of the acting state after update | dropped: the switch is in the database and never changed by an update (C14.28) |
| C14.18 | `doctor` with a block rule on the judge program: exact path, folder, `folder/*`, same key, host `*` or `*.example.com`; other host, allow rule, sibling folder, other identity | reported; not reported |
| C14.19 | `judge` button and duration | judge: 23 h; policy: Always; `expires_hours = 5`: "Expires in 5 hours"; leave: "none (leave alert)" |
| C14.20 | service registration (fake) | label `com.shi-on.coral.listener`, `RunAtLoad`, `KeepAlive`, `ThrottleInterval` 30, data folder passed; unregistered before replacing; missing approval reported |
| C14.21 | `log --left` with no left entries; `log ID` unknown | `nothing left`; exit 1 |
| C14.22 | `status --json` in every state (running, not running, stale, stopped, no policy, no ledger) | valid JSON, nothing else on standard output |
| C14.23 | `judge --json` under `allow_all` | warning only on standard error |
| C14.24 | `listen check` with open alerts | nothing changed, nothing pressed or opened, no prompt |
| C14.25 | `permission` on a macOS without per-app trust | refuses, asks for nothing broader |
| C14.26 | install into a temporary folder twice; two certificates of one team, renewed included, in any order; `--signing-identity` | same signing requirement; the team comes from the certificate; the one that expires last, then the smallest fingerprint; the named one. Refused, nothing changed: several teams on a first install without the option; an unknown fingerprint; another team than the installed app's; no certificate of its team (expired, say) |
| C14.27 | install interrupted at each step, then run again, also with no usable identity; a new app that would not keep the old one's access: ad hoc over signed, another team, unmet designated requirement either way, unreadable or unrelated old app | a working app remains; next run recovers and registers its job before it chooses an identity. Refused before unregistering: old app, job and link stay |
| C14.28 | install over a switched-on and a switched-off installation; fresh install | switch, stop, history and journal kept; fresh: off, and the policy has `on_undecided = "leave"` |
| C14.29 | install with `--app`, `--data-dir`, `--no-link` | the installation in use is untouched and no link is made; the policy file is shared |
| C14.30 | ad hoc signature, switched on; ad hoc copy replaced by a signed one; install with no identity and no signed app | acting refused and reported; replaced; ad hoc with a warning |
| C14.31 | one notification per occurrence: permission lost, stopped, judge outage, LuLu restart, policy refused | exactly one each |
| C14.32 | record lines | typed fields; rotation at 5 MB keeps one old file |
| C14.33 | `uninstall` | job and link removed, policy and ledger kept |
| C14.34 | `--version` | `coral ` and the version in `Version.swift` |
| C14.35 | `block` of a connection a policy allow covers | recorded; the next decision blocks |
| C14.36 | removed commands (`pending`, `review`, `rules recent`, `rules show`, `pause`, `resume`, `listen permission`) | usage error, exit 64 |
| C14.37 | data folder files | only the names of `spec-core.md` §9, private modes |
| C14.38 | package from a fresh clone | Swift 6 mode, macOS 27.0, the four targets; pinned dependencies and committed `Package.resolved`; no other language, shell script or Xcode project; lint, release build and tests pass |
| C14.39 | CI on a pull request and on `main`; a newer run | `xcode-27` runner, Xcode 27.3, read-only token, lint, release build, tests; older run canceled |
| C14.40 | `CoralCore` sources | import no accessibility, Security or database framework |
| C14.41 | repository documents | the README, example policy and other files of `spec-core.md` §10 exist and cover what it lists; the example policy loads |
| C14.42 | `status` run from a terminal that has its own accessibility permission | permission, lock and judge state still come from the listener's status file |
| C14.43 | diagnostic log passes 5 MB | one old file kept |
| C14.44 | install from a Homebrew keg, through the `opt` link or the keg, over Coral's own link; switch off, then on | no link, Coral's own removed; next steps say `coral` |
| C14.45 | install from a keg with a foreign file at `~/.local/bin/coral` | it stays, with a note |
| C14.46 | Homebrew copy under a custom prefix, on `PATH` or by `HOMEBREW_PREFIX`; a binary outside a keg | found, run by its `opt` link, version without the keg revision; not one |
| C14.47 | `install` run by the installed app, with and without a Homebrew copy | refused, names the copy's command; goes on and says so |
| C14.48 | `permission`, `notify` from a terminal (fake launcher): answer, failure reported by the app, silence, no installed app | the app is started with the same arguments and its answer printed; exit 1; exit 1 at the time limit; says `coral install`, nothing started; no reply folder left |
| C14.49 | `permission` from a terminal, granted and not | one line, naming `coral listen on` while the switch is off; the settings page opened and the three clicks |
| C14.50 | `status`, `doctor` with an installed app of another version; the same; none | one line naming `coral install`; nothing |
| C14.51 | install over a Coral in `~/Applications`, switched on | new app in `/Applications`, old one gone, one job, same policy and switch, no old link |
| C14.52 | the same, but the folder is not writable | stops before any change, names `--app` |
| C14.53 | a move refused for another team, a registration that fails, or a run broken off at any swap step | the old app stays or the next install finishes the move |
| C14.54 | the installed bundle | `Coral.icns` at every size, named by `CFBundleIconFile` |
