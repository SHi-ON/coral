# Fixtures

Invented data only: names, team ids, paths and UUIDs are made up, addresses are from documentation or private ranges, and domains are example domains. The one real suffix, `s3.amazonaws.com`, tests the built-in shared-hosting list (`docs/spec-core.md` §1.9). The home folder in the policy fixtures is `/Users/ada`, the judge program `/opt/tools/bin/omp`.

| File | Content |
|---|---|
| `policy.toml` | Policy for `policy-decisions.json`. Its `mode` and `listen_act` are keys of old files that must load and have no effect |
| `policy-decisions.json` | Decisions with a fake judge |
| `policy-new.toml` | Policy with `over_general_blocks` and `any_host` |
| `policy-new-decisions.json` | Fixed decisions for it |
| `rules.plist` | A LuLu rules archive (`NSKeyedArchiver`, binary) with six rules of three programs |
| `rules-list.json` | What `coral rules list --json` prints for `rules.plist` with `TZ=UTC` |
| `rules-list.txt` | What `coral rules list` prints for it with `TZ=UTC` |

## `policy-decisions.json`

Each case: `id`, `on_undecided` (replaces the value in `policy.toml`), `program` (`name`, `path`, `key`, `signer`), `host`, `port`, `owner_choices` (`key`, `program`, `host`, `port`, `action`), `judge_scores` (`null`: the judge fails) and `expect`.

`expect` holds `verdict` (`allow`, `block`, `leave`), `source` (`policy`, `owner`, `judge`, `fallback`), `reason`, `expires_hours` (`null`: the usual duration for the source, `docs/spec-core.md` §2.6), `judge_calls`, `decided_without_judge` (the answer came from the fixed entries or the owner) and `about` (the about text used).

Two special forms of `expect`:

- `{"load_refused": true}`: the case uses a removed `on_undecided` value, so the policy must not load.
- `{"dropped": "..."}`: the case is not run; the text says why.

## `policy-new-decisions.json`

Each case: `id`, `program`, `host`, `port`, `expect` with `fixed_verdict` (`null`: no fixed answer), `reason` and `expires_hours` (`null`: permanent).
