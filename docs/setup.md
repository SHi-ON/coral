# Setup

The [README](../README.md) has the short version. Coral is a background listener with no window of
its own. There is no menu bar app, settings window or App Store version, and Intel Macs and macOS
before 27 are not supported.

## Signing certificate

Coral is signed on your Mac with your own certificate, so that macOS can tell it apart from
other programs and keep its permission across updates.

Install Xcode 27.3 (Swift tools 6.4) from the App Store or from
[Apple's developer downloads](https://developer.apple.com/download/all/), open it once, select it
and check the version:

```sh
sudo xcode-select -s /Applications/Xcode.app
swift --version
```

Use your Xcode's path if it is elsewhere. Then, in Xcode, open Settings > Accounts, add your
Apple ID, choose Manage Certificates and add an Apple Development certificate. A free Personal
Team works for local use. macOS must list at least one valid `Apple Development:` identity, with
its private key in your keychain:

```sh
security find-identity -v -p codesigning
```

## Install

```sh
brew install aureuma/coral/coral
coral install
```

The full name `aureuma/coral/coral` tells Homebrew to trust this one formula from
[the tap](https://github.com/Aureuma/homebrew-coral). Homebrew builds the command line tool from
source. It does not install, authorize or start the app that answers alerts.

`coral install`, run as the logged-in user, writes the starter policy if you have none (it never
overwrites a policy), puts `/Applications/Coral.app` together, signs it with your certificate and
registers the background listener (`com.shi-on.coral.listener`). If macOS asks you to approve the
background job, approve it in System Settings > General > Login Items. A new installation is
switched off and has no permission. The install ends by naming the next commands.

`/Applications` must be writable for your user, as it is for an administrator. If it is not,
`coral install` stops without changing anything. It never uses `sudo`. Install from an
administrator account, or choose a folder you own with `coral install --app <path>/Coral.app`, and
give the same `--app` on later installs run from Homebrew.

## The judge

Coral asks its judge through [omp](https://omp.sh). Install it and sign in to any model provider
it supports:

```sh
curl -fsSL https://omp.sh/install | sh
omp login
command -v omp
```

Open a new terminal if `omp` is not found right after installing. Then give omp a model for its
`judge` role. The file is `config.yml` in the folder that `omp config path` prints, normally
`~/.omp/agent/config.yml`. Add, for example:

```yaml
modelRoles:
  judge: typesafe/jev-1.14.0
```

Use a model of a provider you signed in to. `omp models --kind all` lists the models, and
[omp's model documentation](https://github.com/can1357/oh-my-pi/blob/main/docs/models.md)
describes the judge role. A provider may charge for use.

The background listener searches only `/opt/homebrew/bin`, `/usr/bin` and `/bin`. If
`command -v omp` printed another place, name it at the end of your policy
(`coral policy path`):

```toml
[judge]
omp = "~/.local/bin/omp"
```

Then make the [policy](policy.md) yours and run `coral policy check`. The starter has
`on_undecided = "leave"`, so an alert that nobody can clearly answer stays open. If you already
have a policy from another Mac, run `coral policy use <file>`.

## Permission, for LuLu only

```sh
coral permission
```

This starts the installed app, so that macOS asks for Coral and not for your terminal. Unless the
permission is already granted, it also opens System Settings > Privacy & Security > System & App
Protection Override. There:

1. Turn on Coral. If it is not listed, click + and choose `/Applications/Coral.app`.
2. Click Choose Apps and select only LuLu.
3. Choose At Any Time, then Done.

Coral never asks for access to all apps. Without this permission it does not press buttons.

## Notifications

```sh
coral notify on
coral notify status
```

Allow notifications when macOS asks. Coral notifies you when it stops itself, loses its
permission, cannot reach the judge, sees LuLu restart or cannot load your policy.

## Check and switch on

```sh
coral status
coral doctor
```

`doctor` checks LuLu (including that passive mode is off, because LuLu shows no alerts in it), the
policy, the background job, the app signature, the permission, notifications, and one live judge
call, which sends a test question to your model provider. It also reports an installed app whose
version differs from the command's. Fix every `problem:` line, then:

```sh
coral listen on
coral status
```

## Updating

`brew upgrade` alone leaves the old app running; `coral install` replaces it:

```sh
brew update
brew upgrade coral
coral install
```

If the app and the command differ in version, `coral status` and `coral doctor` say so. An update
keeps the policy, the records, the switch and a saved stop. Keep the same signing team.

To update with a way back, first note whether Coral is on and whether it has stopped itself, then
switch it off:

```sh
coral status --json
coral listen off
coral status --json
```

Continue when `switch_on` is `false` and `journal.intent` is `false`. An outstanding press or a
damaged journal has to be settled first. Back up the app, the policy and Coral's records to a
private folder:

```sh
data="$HOME/Library/Application Support/Coral"
backup="$(mktemp -d "$HOME/coral-backup.XXXXXX")"
ditto /Applications/Coral.app "$backup/Coral.app"
ditto "$HOME/.config/coral" "$backup/config"
ditto "$data" "$backup/data"
ditto "$HOME/Library/Logs/Coral" "$backup/logs"
sqlite3 "$data/coral.db" ".backup '$backup/coral.db'"
sqlite3 "$backup/coral.db" 'PRAGMA integrity_check'
```

The last command must print `ok`. To restore the database, use the `coral.db` made by `sqlite3`,
not the copy inside `data`, and never put old records back over newer decisions.

Update as above, then check before you switch on again:

```sh
codesign --verify --strict --deep /Applications/Coral.app
coral status
coral policy check
coral doctor
```

The versions must match, the listener must be running and the policy must load. If `doctor`
reports the permission as missing, [grant it again](#permission-for-lulu-only). Switch Coral on
again only if it was on before and everything checks out. If it had stopped itself, find out why
first; never clear a stop just to finish an update.

## Moving from `~/Applications`

Earlier versions put the app in `~/Applications`. The next `coral install` moves it:

```sh
"$(brew --prefix)/bin/coral" install
hash -r
coral status
coral doctor
```

Name Homebrew's command in full the first time: a `~/.local/bin/coral` link left by an earlier
install may come first on `PATH` and run the old app. The install removes that link.

The new app is built and compared with the old one's signature first. A different signing team is
refused. Then the background job is unregistered, the new app is put in place and its job
registered, and only then is the old app removed. If a step before that fails, the old app stays in
use; run `coral install` again. Your policy, records, switch and saved stop do not move and do not
change.

The access to LuLu is tied to the app's signature, which stays the same. If `coral doctor` reports
it missing all the same, remove the old Coral entry under System & App Protection Override and
[grant it again](#permission-for-lulu-only). Check Login Items too if macOS asks about the
background job.

## Removal

```sh
coral listen off
coral status --json
coral uninstall
launchctl print "gui/$(id -u)/com.shi-on.coral.listener"
brew uninstall coral
```

Check that `switch_on` and `journal.intent` are both `false` before you uninstall. The
`launchctl` command should say that it could not find the service. Remove any Coral entry left in
System Settings > General > Login Items. `brew untap aureuma/coral` removes the tap. If you
removed the Homebrew package first, run `/Applications/Coral.app/Contents/MacOS/coral uninstall`.

`coral uninstall` removes the background job and a `~/.local/bin/coral` link to Coral. It leaves
other files alone and keeps the app, the policy and the records. Delete
`/Applications/Coral.app` and remove Coral under System & App Protection Override. Delete
`~/.config/coral`, `~/Library/Application Support/Coral` and `~/Library/Logs/Coral` only if you no
longer want your policy and history. If an install moved an older program aside, you can rename
`~/.local/bin/coral.older` back to `coral`.

Rules that Coral's presses saved stay in LuLu. Delete the ones you do not want in LuLu's Rules
window. From then on you answer LuLu's alerts yourself again.

## Build from source

Use this if you do not use Homebrew. You need the same [certificate](#signing-certificate).

```sh
git clone https://github.com/Aureuma/coral.git
cd coral
swift build -c release --only-use-versions-from-resolved-file
.build/release/coral install
```

This links `~/.local/bin/coral` to the installed program. macOS does not search `~/.local/bin` by
default, so add it to your `PATH`. The code builds and its tests run on macOS 27.0, but Coral
presses buttons only on 27.3 or later, because the per-app permission it needs exists only there.
To update, run `git pull`, build and install again.

The Homebrew copy's `coral install` makes no such link, and removes one that points into
Coral.app, so that `coral` is the Homebrew command; anything else at that path stays, and
`install` says so. An install from source moves an older Coral program found there aside to
`coral.older`, and stops at any other program, which it leaves alone. Only `Coral.app` ever gets
the link.

`install` also accepts `--signing-identity <fingerprint>`, and `--app <path>`, `--data-dir <path>`
and `--no-link` to install a version under test beside the one in use. `--data-dir` moves Coral's
records and log, not the policy: every installation reads the same one.

## Problems

- **Install lists several certificates.** You have certificates of more than one team. Choose one
  by its 40-character fingerprint: `coral install --signing-identity <fingerprint>`. Later
  installs keep the team of the installed app.
- **Install says this `coral` is the installed app.** The app cannot update itself. Run the
  command it names, the Homebrew `coral install`.
- **Install warns that it signed the app ad hoc.** Stop the setup: such a build never presses
  anything. Fix the certificate and install again.
- **The certificate expired.** Create a new one in the same team and install again.
- **Install refuses to replace the app.** It will not replace a signed app with one of another
  team or with an ad hoc one, and leaves the old app and its background job in place. To replace
  it anyway, back it up, run `coral uninstall`, move the app away and install again.
- **The permission still shows as missing or unknown.** Restart the listener, wait a few seconds
  and check again:
  `launchctl kickstart -k gui/$(id -u)/com.shi-on.coral.listener`
- **Coral stopped itself or left alerts open.** `coral status` shows notable open alerts and
  reasons, and `coral log` the recorded decisions. Look at the alert and LuLu's rules before you
  run `coral listen on`.
- **A security problem.** Report it privately, as [SECURITY.md](../SECURITY.md) says.
