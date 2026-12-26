# Coral

Coral answers the connection alerts of the [LuLu](https://github.com/objective-see/LuLu) firewall
for you. It is for Mac users who run LuLu and are tired of clicking Allow or Block: your policy
decides what it can, an AI judge takes the rest, and what neither can settle stays open for you.

Coral presses Allow and Block in LuLu for you, so a wrong decision can let a connection through or
break a program you need. Read [what can go wrong](#what-can-go-wrong) before you turn it on.

```sh
brew install aureuma/coral/coral
coral install
coral permission
coral listen on
```

The Homebrew command works from the first release on; until then, [build from source](docs/setup.md#build-from-source). <!-- remove-at-first-release -->

Homebrew builds the command, and `coral install` puts the app together in `/Applications` and
signs it with your certificate. `coral permission` opens System Settings and says what to click. Coral is off, and you
stay in charge of LuLu's alerts, until you run `coral listen on`.

## What you need first

- An Apple silicon Mac with macOS 27.3 or later
- Xcode 27.3 and an [Apple Development certificate](docs/setup.md#signing-certificate) (a free Personal Team works)
- [LuLu](https://objective-see.org/products/lulu.html) 4.6.0 with passive mode off
- [`omp`](https://omp.sh), signed in to a model provider, with a [judge model](docs/setup.md#the-judge)

## What happens with an alert

Say LuLu reports that an editor wants to reach `metrics.example.com` on port 443, and your policy
blocks that host. Coral checks that the program asking is the one that started the connection,
presses Block for that one host and port, and reads LuLu's saved rules to confirm the result. If
the rule does not match, Coral stops itself until you run `coral listen on`. `coral log` shows
what it decided and why.

## Your policy

The policy is one file, `~/.config/coral/policy.toml`. `coral install` writes a starter. For example:

```toml
statement = "Allow what a program needs. Do not allow telemetry."

[[block]]
reason = "telemetry"
hosts = ["metrics.example.com"]
```

Run `coral policy check` after editing. [The policy guide](docs/policy.md) has every key.

## Daily commands

| Command | What it does |
|---|---|
| `coral status` | Shows whether Coral is on, what is open and what is wrong |
| `coral listen off` | Stops Coral from pressing anything |
| `coral log` | Shows decisions; `--left` lists alerts left to you |
| `coral allow ID` / `coral block ID` | Records your decision; `allow` is refused if the policy blocks it |
| `coral undo ID` | Removes that decision (LuLu's saved rule stays) |
| `coral doctor` | Checks the installation and suggests fixes |
| `coral notify on` | Turns on notifications when Coral needs you |

## What can go wrong

- A wrong Allow lets a program reach a host you would rather it could not. A wrong Block can break
  a program you need. Rules that Coral's presses save stay in LuLu.
- The judge is an AI model and can be wrong. The names it judges are chosen by the programs that
  connect.
- Coral does not protect you from a program already running as your user ([security](SECURITY.md)).
- It is young software, made for LuLu 4.6.0 on macOS 27.3. A newer LuLu may change its alert window.

## What leaves your Mac

When your policy has no answer, the judge's model provider gets the program's name, the end of its
path, its signer, the host and port, and your policy's words for the judge. This happens even while
Coral is off. To put a name to a bare address, Coral also asks your DNS resolver.
[The full list](docs/how-it-works.md#what-is-sent-to-the-judge).

## Update and removal

Update with `brew upgrade coral`, then `coral install`, which updates the app
([more care, with a backup](docs/setup.md#updating)).

Remove with `coral uninstall`, then `brew uninstall coral`. Your policy, records and the app stay
until you [delete them](docs/setup.md#removal).

## More

- [Setup and problems](docs/setup.md)
- [How it works](docs/how-it-works.md)
- [Policy guide](docs/policy.md)
- [Security](SECURITY.md)
- [Instructions for AI agents](SKILL.md)
- [Contributing](CONTRIBUTING.md) and [releases](docs/RELEASING.md)

## License

[MIT](LICENSE), Copyright (c) 2026 SHi-ON ([third-party notices](THIRD_PARTY_NOTICES.md)). Coral
comes with no warranty and is not affiliated with or endorsed by Objective-See or Apple.
