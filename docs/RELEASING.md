# Releasing Coral

This is the release policy and checklist. Coral uses semantic versions and a changelog written
for the people who use it. A release is a source release: nobody is sent a built program.

## Version rules

- The one version source is `Sources/CoralCore/Version.swift`, a bare `MAJOR.MINOR.PATCH`.
  Everything else is derived from it.
- Every commit raises PATCH in the same commit.
- A release raises MINOR, resets PATCH to `0` and is tagged `vX.Y.0`. Bare tags such as `0.3.0`
  and patch tags such as `v0.3.1` are never created.
- There is exactly one GitHub Release for a release tag.
- MAJOR changes are exceptional and are called out explicitly.
- A published tag is never moved, deleted or reused. A broken release is corrected by the next
  minor version, whose notes name the broken one.

## Release names

Every release has a title `vX.Y.0 - Name`, for example `v0.3.0 - Reef Lantern`.

1. Think of several short coastal names of one to three words that relate to a change in the
   release.
2. Search each one, and its abbreviation, for offensive or misleading meanings, for conflicts
   with other products and for earlier release titles here.
3. Pick one and read it once more next to the notes. Say in a sentence why it fits.

## Changelog

`CHANGELOG.md` has the newest release first:

```markdown
## [vX.Y.0] - YYYY-MM-DD

### Added
- ...
```

Use only the headings that apply among Added, Changed, Fixed, Removed and Security. Write two to
six short bullets in the past tense about what a user notices. The date is the UTC date. The entry
covers every commit since the previous release.

## Release notes

`docs/releases/vX.Y.0.md` starts with `# vX.Y.0 - Name` and has a text under it. It is written by
hand from the changelog and the commit history, not copied from them. Lead with the two to four
changes that matter most. Cover what Coral does, how to check the source, installing with
Homebrew and signing locally, a safe first setup, what leaves the Mac, the tested versions and the
known limits. Claim only what was checked.

The notes are published exactly as written. Nothing in them is run.

A sentence that waits for a result starts with `[DRAFT`. The release checks refuse the notes, and
the changelog entry of the release, while any line of them holds that marker.

## Who can release

You need permission to push to `main`, to create `v*` tags and to run workflows in
[Aureuma/coral](https://github.com/Aureuma/coral) and
[Aureuma/homebrew-coral](https://github.com/Aureuma/homebrew-coral). The workflows use only their
own repository's token. There is no stored secret, personal token or signing key.

## Steps

### 0. Check the state

```sh
git status -sb
git fetch origin --tags
git switch main
git pull --ff-only
git tag -l
gh release list -R Aureuma/coral
gh run list -R Aureuma/coral -w ci.yml -b main -L 3
gh api repos/Aureuma/coral/rulesets
gh workflow list -R Aureuma/homebrew-coral --all
```

- The working tree is clean and `main` matches `origin`.
- CI is green on the commit you are about to release.
- There are no patch or bare tags or releases, and no leftover draft.
- A rule for `v*` tags is active: only maintainers create them, and nobody updates or deletes
  them. Read the rule itself (`gh api repos/Aureuma/coral/rulesets/<id>`), not only its name.
- The tap's `sync` workflow is enabled. GitHub disables a scheduled workflow after 60 days
  without activity.
- macOS, Xcode and Swift are current stable releases and match the pins in the workflows,
  the README and [setup.md](setup.md).
- The tap commit pinned in CI includes the latest change to the tap's formula template and
  `scripts/smoke.rb`.
- The live cases in [test-cases-live.md](test-cases-live.md) that the release relies on have
  passed on this build on a real Mac. CI cannot prove permissions or live presses.

### 1. Choose the version and the name

The version is the next minor. Follow [Release names](#release-names). To read what changed:

```sh
git log --oneline "$(git describe --tags --abbrev=0)..HEAD"
```

For the first release there is no earlier tag; read the whole history.

### 2. Prepare the release commit

In one commit of its own, set the version to `X.Y.0`, add the changelog entry and add
`docs/releases/vX.Y.0.md`.

```sh
git add Sources/CoralCore/Version.swift CHANGELOG.md docs/releases/vX.Y.0.md
git commit -m "release: vX.Y.0"
```

### 3. Verify and rehearse

The release commit stays off `main` until it has been rehearsed. Run the live cases on a build of
this commit. After that only `docs/releases/vX.Y.0.md`, `CHANGELOG.md` and `README.md` may be
amended: `git diff --stat <tested> HEAD` must list nothing else. Note the tested commit in the
release's issue. Replace or remove every `[DRAFT` sentence before the push, because `audit` reads
the notes too and CI fails on a marker.

```sh
git fetch origin
swift format lint --strict -r Sources Tests Tools Package.swift
swift build -c release --only-use-versions-from-resolved-file
swift test --no-parallel --only-use-versions-from-resolved-file
swift Tools/Release.swift audit origin/main HEAD
swift Tools/Release.swift self-test
swift Tools/Release.swift preview
swift Tools/Release.swift rehearse --candidate
```

`preview` writes `coral-X.Y.0-source.tar.gz` and `checksums.txt` to `.build/dist`, from the
committed files only. `rehearse` runs the tag checks without a tag. With `--candidate` it also
takes a commit that is not on `main` yet, if that commit is a direct child of `origin/main`.

Push the commit to a release branch and rehearse the release workflow there. A manual run does
everything except publishing:

```sh
git push origin HEAD:refs/heads/release/vX.Y.0
gh workflow run release.yml -R Aureuma/coral --ref release/vX.Y.0
gh run list -R Aureuma/coral -w release.yml -L 1
gh run watch <run-id> -R Aureuma/coral --exit-status
```

Read the `coral-source` and `coral-notes` files of that run. Also check from a fresh clone of the
branch that `.build/release/coral --version` prints `coral X.Y.0`.

A failed rehearsal costs no version number. Repair the release commit and push the branch again.
A fault elsewhere is fixed on `main` first; then rebase the release commit onto it. Both checks
fail when `main` has moved. A change to anything but the three files above needs the live cases
again.

When the rehearsal passed, fast-forward `main` to exactly that commit and wait for CI. Never push
a trial tag.

```sh
git push origin HEAD:main
git push origin --delete release/vX.Y.0
gh run list -R Aureuma/coral -w ci.yml -b main -L 1
```

From here on a new commit raises PATCH, and only the commit that sets `X.Y.0` can be tagged. A
fault in it that is found now needs a new release commit for the next minor version.

### 4. Tag and publish

```sh
git tag -a vX.Y.0 -m "vX.Y.0 - Name"
git cat-file -t refs/tags/vX.Y.0     # must print: tag
git push origin refs/tags/vX.Y.0
gh run list -R Aureuma/coral -w release.yml --commit "$(git rev-parse HEAD)" --event push
gh run watch <run-id> -R Aureuma/coral --exit-status
```

The `release` workflow runs CI again, checks the tag and notes, creates a draft, attaches the two
files, downloads them to compare and then publishes. Do not create the release by hand.

The publish job runs only for a protected tag. Without the `v*` rule it is skipped rather than
failed, so a green run alone does not mean the release exists.

### 5. Verify the release

```sh
gh release view vX.Y.0 -R Aureuma/coral --json tagName,name,body,assets,isDraft,isPrerelease
mkdir /tmp/coral-vX.Y.0 && cd /tmp/coral-vX.Y.0
gh release download vX.Y.0 -R Aureuma/coral
shasum -a 256 -c checksums.txt
```

The release is a stable one, not a draft, with the agreed title and text and exactly the two
files. From a fresh clone of the tag, run the locked build, the serial tests and
`.build/release/coral --version`.

### 6. Update the tap

The tap looks for a new release at minute 17 of each hour, and GitHub can start a scheduled run
late. To run it now:

```sh
gh workflow run sync.yml -R Aureuma/homebrew-coral --ref main
gh run list -R Aureuma/homebrew-coral -w sync.yml -L 3
```

The run installs the new formula on a clean Mac before it commits `Formula/coral.rb` and
`VERSION`. Check the URL, the digest and the commit.

### 7. Verify the install

The release is done only when the public tap installs this exact version. On a supported Mac
without the tap or a cached package:

```sh
brew install aureuma/coral/coral
brew test aureuma/coral/coral
coral --version
```

`brew` gives you the command line program. The app that answers alerts is a separate copy, made
by `coral install`; when you test an upgrade, `coral status` must not report different versions.

In the release commit of the first release, delete the README line marked
`remove-at-first-release`. After it, remove the "does not work yet" note from the tap's README.

### 8. Move existing installations

Follow [Updating](setup.md#updating) in the setup guide, including its backup. Keep the app path,
the signing team and the data folder. Then compare the signature, the policy, earlier decisions
(`log ID`), a saved stop, the background job and the permission. If something differs, leave Coral
switched off and roll back: restore the saved app to the same path, and never put an older ledger
or journal over newer decisions. The owner of the Mac decides when to switch on again.

### 9. Clean up

Remove only what this release created: test installs and their background jobs, scratch taps,
temporary build products and test rules in LuLu's Rules window. Keep the backup for at least a
week. Check `git status`, `git worktree list` and the open pull requests in both repositories.

## When something fails

Before the release commit is on `main`, repair it as [step 3](#3-verify-and-rehearse) says.

- The release run failed before creating a draft: fix the cause. If the fix needs a new commit,
  it goes into the next minor version, because the pushed tag stays where it is. Otherwise rerun
  with `gh run rerun <run-id> -R Aureuma/coral --failed`.
- A draft is left behind: the run refuses to reuse it. Delete only the draft release,
  `gh release delete vX.Y.0 -R Aureuma/coral --yes` without `--cleanup-tag`, then rerun.
- The release is already published and matches: a rerun only verifies it. If it does not match,
  the run fails and changes nothing.
- The tap did not pick the release up: check that `sync` is enabled
  (`gh workflow enable sync.yml -R Aureuma/homebrew-coral`) and run it by hand.
- The tap refused the write, for example because `main` moved or a branch rule blocked it: run
  `sync` again. If a rule needs changing, decide that first; do not force a push.
- The formula or a tap script is wrong: repair it in the tap through a reviewed pull request and
  run `sync` again. Never edit the formula's version or digest by hand.
- The public install fails: treat the release as unfinished and say so in its notes' known limits
  or in an issue. Fix the tap if the fault is there.
- The published version is defective: tell users in the README, keep the tag and its files, and
  release the next minor version with notes that name the broken one. For a security problem,
  follow [SECURITY.md](../SECURITY.md) and keep details out of public places until it is fixed.
