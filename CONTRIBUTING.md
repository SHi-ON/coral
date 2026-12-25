# Contributing

Bug reports and small, focused pull requests are welcome. For a security problem,
open an issue that only asks for a private contact, as [SECURITY.md](SECURITY.md)
describes, and keep every detail of the problem out of public issues.

Before changing behavior, read [AGENTS.md](AGENTS.md): it has the build and test
commands, the layout, and the safety rules every change has to keep. Behavior is
described in `docs/`, so change the description together with the code.

[AGENTS.md](AGENTS.md) is about changing Coral. [SKILL.md](SKILL.md) is about
using an installed one.

## Pull requests

- Raise PATCH in `Sources/CoralCore/Version.swift` in every commit. CI refuses a
  commit that does not. If `main` moved on, rebase and renumber your commits.
- Run the checks in [AGENTS.md](AGENTS.md#build-and-test) before you push.
- Say in the description which behavior changed and how you checked it. A change
  to what Coral presses, to permissions or to installing needs a live check on a
  Mac, because CI cannot do one. Say so if you could not run it.
- Keep changes to pinned dependencies, actions or the toolchain separate, and say
  why they are needed.

Keep real names, hosts, home paths and your own policy out of code, tests,
issues and pull requests. Use invented programs and example domains.

Contributions are accepted under the [MIT License](LICENSE).
