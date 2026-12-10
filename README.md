# Impeccable engine, patched

## What this fork is

This fork publishes release builds of the engine of
[Impeccable](https://github.com/pbakaus/impeccable), the design CLI. The builds
are the engine as upstream publishes it, with the patches below applied until
upstream takes them.

The patches change the engine only. They do not change the skill text.

## The patches

The files are in `patches/`. They apply, in order, on top of upstream's
`cli-v<version>` tag.

### webRoot setting

Upstream issue: https://github.com/pbakaus/impeccable/issues/1938

A capture serves the project folder as the web root. A built site loads
root-absolute URLs, such as an Astro build's `/_astro/...`. Those URLs then
become undeclared dependencies, and the capture fails.

The patch adds a `webRoot` setting to `.impeccable/config.json`, for example
`site/dist`. Captures then resolve root-absolute URLs under the built site, as
`detect` already does.

### local() fonts

Upstream issue: https://github.com/pbakaus/impeccable/issues/1937

The font check of the component capture fails a face whose every source is
`local()` when the named font is not installed. Astro's fallback faces name
`local("Times New Roman")`. On a host without that font, every built page
then has one or two faces with status `error`.

The patch ignores faces whose sources are all `local()`. It counts only faces
that load a URL. A face whose `@font-face` rule cannot be found stays strict.

### fingerprintScope in the doctor

Upstream issue: https://github.com/pbakaus/impeccable/issues/1936

The engine reads `fingerprintScope`, the scope of the responsive fingerprint.
Its error message tells the agent to set it. The doctor still reports it as an
unknown key.

The patch adds `fingerprintScope` and `webRoot` to the doctor's known keys. It
also updates the oracle goldens that list them.

## Releases

Each release has the tag `patched-v<V>-<n>`.

- `<V>` is the upstream skill version, from the upstream tag `cli-v<V>`.
- `<n>` counts the builds of the same `<V>`. It starts at 1.
- The tag points at the commit of the `patches` branch whose `patches/` folder
  was applied.
- A release is never edited or deleted. A new build is a new release.

Only Linux x64 is built. The assets are:

| Asset | Content |
| --- | --- |
| `impeccable-linux-x64` | The static musl engine binary. |
| `impeccable-linux-x64.sha256` | Its hash, in `sha256sum` format. |
| `0001-*.patch` and so on | Every patch that was applied, under its file name. |

The release notes carry these lines:

```
Upstream: cli-v<V>
Engine: <engine version>
Patch set: <id>
```

The patch set id is the first 12 hex digits of the sha256 of the patch ids of
`patches/*.patch`, in file order. It changes when a patch changes.

### Check and install by hand

Download the binary and the hash file into one folder. Then check the hash:

```
sha256sum -c impeccable-linux-x64.sha256
```

Copy the binary to `<skill folder>/scripts/bin/linux-x64/impeccable` and make
it executable. The skill's launcher runs that binary when it reports the engine
version in `scripts/VERSION`. Check it with `impeccable engine-probe`. It must
print `impeccable-engine <version>`.

### With omp-impeccable

A project names this repository in `.omp/skills/impeccable/patches/fork.json`:

```json
{"repo": "Sylonin/impeccable"}
```

`/impeccable update` then installs the release that matches the skill version.

## How the workflow works

The workflow `patched-engine` runs once a day, on demand, and on every push to
`patches` that changes `patches/`, `scripts/` or the workflow. Its logic is in
`scripts/patched-engine.sh`. Each step is a subcommand, so you can run it by
hand. Set `FORK_REPO=<owner>/<name>`. With `DRY_RUN=1`, every write to GitHub
is printed instead of run.

1. **plan** reads the stable and the beta version from
   `https://impeccable.style/api/version`. It skips a version older than the
   one the patches were made on, which the `base-commit:` line of the first
   patch names. It skips a version that has a release for the current patch
   set. It also skips a version with an open failure issue (see below). A new
   patch set gets a new build of the same version, as `<n>` plus 1.
2. **apply** clones upstream, checks out `cli-v<V>` and runs `git am --3way`
   with the patches.
3. **build** builds the engine for `x86_64-unknown-linux-musl` and checks that
   `engine-probe` prints the engine version. It does not set
   `IMPECCABLE_RELEASE_BUILD`, so these builds never use the OS keychain.
4. **oracle** runs upstream's oracle suite against the binary.
5. **publish** creates the release with the binary, its hash and the patches.

To start a run by hand, use the `workflow_dispatch` form. The `version` input
builds one version. The `force` input builds again even if a release for the
patch set exists or a failure issue is open.

The workflow opens issues, so keep Issues enabled on this repository.

### When the workflow opens an issue

A failed apply, build or oracle step opens an issue titled
`cli-v<V> with patch set <id>: <what>`. The issue holds the end of the output.
The daily run skips that version with that patch set while the issue is open.
Close the issue to try again. A change to the patches starts a new patch set,
so it needs no closing.

### Updating the patches

Do this when a new upstream version breaks a patch.

1. In a clone of upstream, start a working branch at the tag:
   ```
   git switch -c patched/<V> cli-v<V>
   ```
   The name `patched/<V>` is only a local working branch. It is not pushed.
2. Apply the current patches and resolve each conflict:
   ```
   git am --3way <this repo>/patches/*.patch
   ```
   After each fix, run `git add` and `git am --continue`.
3. Build the engine with `cargo build --release -p impeccable`. Run the oracle
   with `IMPECCABLE_BIN=target/release/impeccable node tests/oracle/run.mjs`.
   The binary must be named `impeccable`. One case needs `node_modules/svelte`,
   which `bun install` provides.
4. If a case fails because of a patch, record it again and review the golden:
   ```
   node tests/oracle/record.mjs --bin=<engine> <case id prefix>
   ```
   Fold the new golden into the commit of that patch.
5. Replace the files in `patches/` of this repository:
   ```
   git format-patch --full-index --base=cli-v<V> -o <this repo>/patches cli-v<V>..patched/<V>
   ```
   Keep `--full-index`. With full object ids, `git am --3way` can fetch the old
   files from upstream's blobless clone when a patch needs a three-way merge.
   Keep `--base`. It writes a `base-commit:` line into the first patch, and
   the workflow builds only that version and later ones, because a golden that
   a patch records again fits the version it was recorded on. Delete the old
   files first. Keep the `Upstream-issue:` line at the end of each commit
   message, so that it stays in the patch.
6. Commit and push to `patches`. The push starts a build.

When upstream takes a patch, drop it from `patches/`.

## Branches

This repository keeps one branch: `patches`, the default. It holds this README,
the licence, the patches, the script and the workflow.

The source of a release is upstream's `cli-v<V>` tag plus the `patches/` folder
at the release's tag. Only the files of the `patches` branch decide what is
built.

## Licence

Like upstream, this work is under the Apache License 2.0, in `LICENSE`.
Upstream's [`NOTICE.md`](https://github.com/pbakaus/impeccable/blob/main/NOTICE.md)
lists the third-party work it includes.
