# Your policy

The policy is one TOML file that says what Coral may answer without asking the judge,
and what you tell the judge for everything else. It is yours: it lives outside this
repository, and only `coral policy use`, which you run, replaces it.

```sh
coral policy path          # where it is: ~/.config/coral/policy.toml
coral policy init          # write the commented starter if you have none
coral policy check [file]  # load a file without using it and say what it does
coral policy use <file>    # check a file, keep the present policy, replace it
```

`coral install` writes the same starter, so after an install you already have one.
An app installed with its own data folder, a version under test, refuses `init` and `use`.
The starter is also [policy/example.toml](../policy/example.toml). Editing the policy
never turns Coral on or off.

## How a decision is made

First, input that is not one exact host and port, or a program Coral cannot verify,
is left to you. Then the first of these that applies decides:

1. A `[[block]]` entry that names a program or signer.
2. A Block you recorded for exactly this connection (`coral block`, or a rule you made in LuLu).
3. An `[[allow]]` entry with `over_general_blocks = true`.
4. A `[[block]]` entry for every program.
5. Any other `[[allow]]` entry.
6. An Allow you recorded for exactly this connection.
7. A Block you recorded for the same program and a related host.
8. The judge's scores for this connection from the last 23 hours, if nothing they rest on changed.
9. The judge. It is asked only about ports 53, 80 and 443, and never about its own program.
10. `on_undecided`.

Within one step, the first matching entry in the file wins. The judge also never allows a
bare address, an unsigned or ad hoc program, or a host that anyone can rent a name under:
those end at `on_undecided`.

## The keys

Each example below is a whole file that loads. When you combine them, keys that are not in
a table (`statement`, `on_undecided`, `shared_hosts`) go above the first `[` line. A key that
Coral does not know is an error, so a typo never opens the firewall.

### Words for the judge

`statement` is sent with every case. `on_undecided` is `"leave"` (default) or `"allow_all"`.

```toml
statement = "Allow updates and the work a program is for. Do not allow telemetry or advertising."
on_undecided = "leave"
```

`[[about]]` tells the judge what one program is for. It needs `programs` and `text`; `signer`
is needed when the program is signed.

```toml
[[about]]
programs = ["/Applications/ExampleEditor.app"]
signer = "EXMPL12345"
text = "A code editor. It fetches extensions and updates."
```

### Entries

`[[block]]` and `[[allow]]` take the same keys. An entry needs a `reason` and at least one of
`hosts`, `programs` or `signer`. An entry without `programs` and `signer` is for every
program; one without `hosts` is for every host.

`hosts` takes names, addresses and address ranges. A name covers its subdomains, and
`*.example.com` means the same as `example.com`. `"*"` is allowed in block entries only.

```toml
[[block]]
reason = "advertising"
hosts = ["ads.example.com", "203.0.113.7", "198.51.100.0/24"]
```

`ports` takes single ports and ranges, as text. Without it, every port.

```toml
[[allow]]
reason = "git over ssh"
hosts = ["git.example.com"]
ports = ["22", "2200-2299"]
```

`programs` takes paths. A path covers everything below it, so an app's path covers the
programs inside it. `~` at the start is your home folder, and `*` stands for any part of one
folder or file name. In an allow entry, a path alone matches only programs that are unsigned
or ad hoc signed, such as ones you built yourself.

```toml
[[allow]]
reason = "my own builds may fetch packages"
programs = ["~/Projects/*/build"]
hosts = ["packages.example.com"]
```

`signer` is a developer team identifier, the full certificate name, `"Apple"` or `"ad-hoc"`.
With both `programs` and `signer`, either one is enough, unless `require_signer = true`, which
asks for both. For an allow entry, use it: without it, the entry allows everything that
developer signs.

```toml
[[allow]]
reason = "ExampleEditor extensions"
programs = ["/Applications/ExampleEditor.app"]
signer = "EXMPL12345"
require_signer = true
hosts = ["extensions.example.com"]
```

`bundle_ids` narrows an entry with `programs` or `signer` to these apps.

```toml
[[allow]]
reason = "one app of this developer"
signer = "EXMPL12345"
bundle_ids = ["com.example.editor"]
hosts = ["extensions.example.com"]
```

`expires_hours` (1 to 23, allow only) makes LuLu forget the rule, so you are asked again.

```toml
[[allow]]
reason = "a download I need today"
hosts = ["downloads.example.com"]
expires_hours = 2
```

`over_general_blocks = true` (allow only, with a program) ranks the entry above the blocks
for every program.

```toml
[[block]]
reason = "telemetry"
hosts = ["metrics.example.com"]

[[allow]]
reason = "my dashboard reads its own metrics"
signer = "EXMPL12345"
hosts = ["metrics.example.com"]
over_general_blocks = true
```

`any_host = true` (allow only, with a program, without `hosts`) covers every name and every
address for good. A block on a host name for that program does not catch the same server
reached by its address, unless Coral recovers the name.

```toml
[[allow]]
reason = "my sync tool connects to any address"
programs = ["/Applications/ExampleSync.app"]
signer = "EXMPL12345"
require_signer = true
any_host = true
```

### Judge settings

`shared_hosts` adds places where anyone can rent a name, so the judge does not allow them.

```toml
shared_hosts = ["rented.example"]
```

`[judge]`: `omp` is the judge program (default `omp`, searched in `/opt/homebrew/bin`,
`/usr/bin` and `/bin`; `~/` is your home folder), `model` its model (default `@judge`, omp's
judge role), and `timeout_seconds` from 1 to 300 (default 20).

```toml
[judge]
omp = "~/.local/bin/omp"
model = "@judge"
timeout_seconds = 20
```

`[cutoffs]` sets the scores, from 0 to 1, at which the judge's answer blocks or allows.
These are the defaults; a higher `..._min` or lower `..._max` is stricter.

```toml
[cutoffs]
block_telemetry = 0.75
block_forbidden = 0.70
allow_telemetry_max = 0.10
allow_forbidden_max = 0.25
allow_expected_min = 0.75
allow_known_min = 0.90
```

### Finding a program's path and signer

```sh
codesign -dvv /Applications/ExampleEditor.app
```

`TeamIdentifier=` is the value for `signer`, and `Identifier=` of an app is usually its
bundle id. `coral log` shows the path of each program Coral has seen.

## Recipes

### Allow my own project folder

Programs you build yourself are unsigned or ad hoc signed, so the path is enough. List hosts:
without them, any program in that folder may reach any host.

```toml
[[allow]]
reason = "my project's tools"
programs = ["~/Projects/my-tool"]
hosts = ["api.example.com", "packages.example.com"]
```

### Block one program's telemetry

```toml
[[block]]
reason = "ExampleEditor telemetry"
programs = ["/Applications/ExampleEditor.app"]
hosts = ["telemetry.example.com"]
```

### Block one program everywhere

```toml
[[block]]
reason = "ExampleUpdater stays offline"
programs = ["/Applications/ExampleUpdater.app"]
```

A block of a program beats every allow.

### Allow a browser

Name it by path and signer. Your blocks for every program still apply to it.

```toml
[[allow]]
reason = "my browser"
programs = ["/Applications/ExampleBrowser.app"]
signer = "EXMPL12345"
require_signer = true
ports = ["53", "80", "443"]
```

A connection to a bare address is then allowed for 23 hours at a time.

### Allow a private network

This is for every program on your Mac, so keep it to the networks you trust. It also
matches the same ranges on a public network you join, such as a café's.

```toml
[[allow]]
reason = "home network"
hosts = ["192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12", "fd00::/8", "fe80::/10", "local"]
```

### Unknown programs

Keep `on_undecided = "leave"`. The judge looks at them, and what it is unsure about, and
every unsigned program, stays open for you. Answer it in LuLu, or add an entry.

```toml
on_undecided = "leave"
statement = "Allow what a program needs. Do not allow telemetry."
```

### `leave` or `allow_all`

With `allow_all`, whatever nothing decides is allowed: for 23 hours when the judge is unsure,
for 1 hour when the judge fails or cannot be reached. **That means an unknown or unsigned
program, including malware, gets through, and it keeps getting through while the judge is
down.** You are not asked. Blocks still apply, but only the ones you wrote or recorded and
the ones the judge is sure of. Choose it only if a stopped program costs you more than an
unwanted connection.

```toml
on_undecided = "allow_all"
```

## Try it before you use it

`coral judge` answers for one connection, presses nothing and records nothing.

```sh
coral policy check ~/private/coral-policy.toml
coral judge --policy ~/private/coral-policy.toml \
  --path /Applications/ExampleEditor.app \
  --host extensions.example.com --port 443
```

When `--path` names a program that exists (the program file, or the app around it), the trial
reads its signature as Coral does for a real alert, and matches with its signer and bundle id.
The line shows what was found (`identity=file signer="…" bundle_id=…`). If Coral would not
accept the program, for example because its signature is broken, the line says so
(`identity=refused`).

If nothing is at that path, or you give `--signer`, the program is only assumed
(`identity=assumed`): it is matched by its path and that signer, without a bundle id, and a
real alert may be decided differently.

A trial also leaves out your recorded `coral allow` and `coral block` decisions, names looked
up for bare addresses, and the checks of the running process. Without a matching entry it asks
the judge, and so sends what
[how it works](how-it-works.md#what-is-sent-to-the-judge) lists.

## Keep it private, and take it to another Mac

The file names your programs and the places they reach. Keep it in a private place, never in
a public repository. To use the same policy on another Mac, copy the file there and run:

```sh
coral policy use ~/Downloads/coral-policy.toml
```

It works unchanged if you write paths below your home folder with `~`, name installed apps by
`signer` (or `bundle_ids` with it), and write the judge's path with `~` too. `use` copies the
file, so keeping the original elsewhere changes nothing until you run it again. Your recorded
`coral allow` and `coral block` decisions are not part of the policy and stay on their Mac.

If you would rather link `policy.toml` to a file in your private place, Coral reads through
the link. `use` then refuses to replace it: edit the file and run `coral policy check`.

## Change and undo

Edit the file and run `coral policy check`, or edit a copy and run `coral policy use` on it.
While the file does not load, Coral presses nothing and tells you once.

`use` keeps the policy it replaces as `policy.toml.backup-1`, `-2` and so on beside it, and
prints the command that brings it back:

```sh
coral policy use ~/.config/coral/policy.toml.backup-1
```

A change of policy takes effect on alerts that are still open. Rules that LuLu already saved
stay; delete the ones you no longer want in LuLu's Rules window.
