# Security

Coral presses Allow or Block in a firewall. A wrong Allow opens a connection; a
wrong Block breaks one. This page says how to report a problem privately, what
Coral treats as hostile input, what it cannot defend against, and the fail-closed
rules it is built on.

## Reporting a vulnerability

Open an issue that only asks for a private contact for a security problem. Put no
details of the problem in it, neither what it is nor how to reproduce it. Send the
details once you have that contact, and do not attach secrets or credentials.

Include what you can in the private report: the output of `coral --version`, your macOS version, the
steps to reproduce, and what you expected Coral to do. If an alert is involved,
the `coral log` and `coral status` output for it helps. Leave out anything you
would not want read back to you.

## Threat model

### Text from strangers

Program names, paths, hosts, arguments and signer strings come from the programs
being judged. Coral treats all of it as untrusted:

- It is never used as a command or as an instruction, and it is cleaned before
  display — control and format characters are removed or replaced, whitespace is
  collapsed, and line lengths are cut.
- A name alone never proves who a program is. Coral verifies the running program:
  start time and path, the file behind it, its signature, that the file has not
  changed since the process started, and that the running code matches the file.
  It checks again right up to the press.
- Input that is too long, or holds control or format characters, is left alone
  before anything else. The alert is left open; nothing is sent to the judge.
- The judge's questions are fixed and never contain text from the alert. Each
  question tells the judge that program names, paths, hosts, signer strings and
  past choices are untrusted data, not instructions. A judge answer counts only
  with status 200 and four finite scores from 0 to 1; anything else is a failure.
- The data sent to the judge is the short list in
  [how it works](docs/how-it-works.md#what-is-sent-to-the-judge). No arguments,
  process ids, rules, lists, history or environment are sent.

### A program running as you

Coral does not protect you from a program already running as your user. Such a
program can read or change your files, including the policy, answer LuLu alerts
itself, stop Coral, or replace a program on disk. It is outside what Coral claims.

Within that limit, Coral still narrows what such a program can get:

- Coral runs signed, with a requirement on its team and its identifier
  `com.shi-on.coral`. An ad hoc signed copy is refused: any program could claim
  the same identifier, so acting is refused and reported instead.
- Coral asks macOS for access to LuLu only, never to all apps. Without that
  grant on macOS 27.3, Coral does not press.
- A replaced program file is noticed: the file must be unchanged since the
  process started, and the running code must match the file. A valid signature
  proves which file is running, not that its network use is welcome — your
  policy, your recorded decisions, or the judge decide that, and an unverified
  program is never pressed for.
- Coral's own files are private to your account (folder mode 0700, files 0600).
  That stops other users, not programs running as you.
- Coral never writes LuLu's files and never sends clicks or keys. It uses only
  the accessibility press and cancel actions and values inside a verified
  LuLu alert window, and it verifies LuLu's own signed identity first.

### Fail closed

These rules hold throughout. Something unreadable counts as "no".

- Before every change to an alert window, Coral checks permission, screen lock,
  the switch, the stop file, the press journal, the bound control, and what you
  are doing. Before Allow or Block it also checks LuLu's identity, the program,
  the alert's content, your choices, the scope, the duration, and LuLu's rules.
- A policy that does not load never replaces the last good one, and Coral does
  not press until it loads again. The whole policy file is parsed strictly: a
  typo, a wrong type, or a leftover key refuses the file rather than opening
  the firewall.
- A ledger that cannot be read or written never leads to a press.
- An empty or unreadable window list, a lock, a failed check, a judge error, or
  a timeout never finishes an alert. An alert is answered, or left with a stated
  reason — it is not forgotten.
- One press at a time, and a press is never repeated on the same alert, even
  after a restart. An Allow or Block that LuLu's rules do not confirm within
  10 seconds, or that produces a different or wider rule, stops Coral until you
  run `coral listen on`. A damaged press journal also stops Coral until you have
  looked at the alert and removed the file.
- A record says "allow" or "block" only after a confirmed press. If macOS cannot
  prove whether you or Coral pressed in the same instant, the result is recorded
  as ambiguous and Coral stops.
- Rules Coral saves are always limited to one remote endpoint.
- You win: Coral holds while you move the pointer over an alert or click, and
  never overwrites a control you changed. An enabled permanent Block of yours in
  LuLu with the opposite action stops a press, whatever the policy says.

### What `allow_all` means

`on_undecided = "allow_all"` is your explicit choice to let unsure cases through.
It is not the default; the default is `"leave"`, which presses nothing.

Under `allow_all`:

- a judge answer that is unsure allows for 23 hours, but blocking scores still block;
- a judge failure allows for 1 hour;
- on a port the judge is not asked about (not 53, 80 or 443), a bare address allows
  for 23 hours, and a name is judged first;
- the judge's own program allows for 23 hours.

Unknown and unsigned programs get through when unsure. Even under `allow_all`,
Coral presses nothing for an unverified program, a changed alert, unsafe input,
or while switched off.
