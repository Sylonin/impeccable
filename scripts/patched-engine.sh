#!/usr/bin/env bash
# Builds Impeccable's engine from an upstream release with the patches in
# patches/ applied, and publishes it as a release of this repository.
# One subcommand per workflow step, so every step also runs by hand.
#
#   plan [<version>] [--force]         print the build matrix as JSON
#   apply <version> <dir>              clone upstream into <dir>, apply the patches
#   build <dir>                        build the engine, print the binary's path
#   oracle <dir> <bin>                 run the oracle suite against the binary
#   publish <version> <n> <dir> <bin>  tag and publish a release
#   fail <version> <what> <file>       open an issue holding the tail of <file>
#
# Needs: git, gh, curl, jq, node, the Rust toolchain (rustup), and lsof for the
# oracle. The workflow installs musl-tools and lsof.
#
# Environment:
#   GITHUB_REPOSITORY or FORK_REPO  owner/name of this repository (required)
#   GH_TOKEN                        token for gh
#   DRY_RUN=1                       print every GitHub write instead of running it
#   UPSTREAM_URL, VERSION_URL       override where upstream is read from
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PATCH_DIR="$ROOT/patches"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/pbakaus/impeccable.git}"
VERSION_URL="${VERSION_URL:-https://impeccable.style/api/version}"
TARGET=x86_64-unknown-linux-musl
ASSET=impeccable-linux-x64
WORK=""

log() { printf '%s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

dry_run() { [[ -n ${DRY_RUN:-} && ${DRY_RUN:-} != 0 ]]; }

# Runs a command that writes to GitHub, or prints it under DRY_RUN.
gh_write() {
  if dry_run; then
    printf 'DRY_RUN:'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

cleanup() { [[ -z $WORK ]] || rm -rf "$WORK"; }

repo() {
  REPO="${GITHUB_REPOSITORY:-${FORK_REPO:-}}"
  [[ -n $REPO ]] || die "set FORK_REPO=<owner>/<name>"
}

valid_version() {
  [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+.][0-9A-Za-z.-]+)?$ ]] || die "not a version: $1"
}

patch_files() {
  local LC_ALL=C
  PATCHES=("$PATCH_DIR"/*.patch)
  [[ -e ${PATCHES[0]} ]] || die "no patches in $PATCH_DIR"
}

# First 12 hex digits of the sha256 of the patch ids, in file order.
patch_set_id() {
  patch_files
  cat "${PATCHES[@]}" | git patch-id --stable | cut -d' ' -f1 | sha256sum | cut -c1-12
}

# The upstream version the patches were made on. `git format-patch --base`
# writes its commit into the first patch as a base-commit line.
patch_base_version() {
  patch_files
  local base tags v
  base="$(sed -n 's/^base-commit: \([0-9a-f]\{40\}\)$/\1/p' "${PATCHES[0]}" | head -n1)"
  [[ -n $base ]] || die "${PATCHES[0]##*/} has no base-commit line; make the patches with git format-patch --base"
  tags="$(git ls-remote --tags "$UPSTREAM_URL" 'refs/tags/cli-v*')" || die "cannot list the tags of $UPSTREAM_URL"
  v="$(awk -v base="$base" '$1 == base { v = $2; sub(/^refs\/tags\/cli-v/, "", v); sub(/\^\{\}$/, "", v); print v; exit }' <<<"$tags")"
  [[ -n $v ]] || die "no upstream tag cli-v* points at the base commit $base"
  printf '%s\n' "$v"
}

# Succeeds when version $1 sorts before version $2.
version_older() {
  [[ $1 != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ]]
}

upstream_has_tag() {
  git ls-remote --exit-code --tags "$UPSTREAM_URL" "refs/tags/cli-v$1" >/dev/null 2>&1
}

# Prints the stable version, then the beta version. Beta falls back to stable.
read_versions() {
  local json stable beta
  json="$(curl -fsS --retry 3 --max-time 30 "$VERSION_URL")" || die "cannot read $VERSION_URL"
  stable="$(jq -er '.skills' <<<"$json")" || die "no skills version in $VERSION_URL"
  beta="$(jq -r '.beta // ""' <<<"$json")"
  printf '%s\n%s\n' "$stable" "${beta:-$stable}"
}

# Prints one line per release: <tag><TAB><patch set id from the notes>.
release_rows() {
  gh api --paginate "repos/$REPO/releases?per_page=100" | jq -r '
    .[] | [.tag_name,
           ((.body // "") | [capture("(?m)^Patch set: (?<id>[0-9a-f]+)").id][0] // "")]
    | @tsv'
}

issues_enabled() {
  [[ "$(gh api "repos/$REPO" --jq '.has_issues')" == true ]]
}

# Succeeds when an open issue has a title starting with <prefix>.
open_issue_starts_with() {
  local titles title
  titles="$(gh issue list --repo "$REPO" --state open --limit 200 --json title --jq '.[].title')"
  while IFS= read -r title; do
    [[ $title == "$1"* ]] && return 0
  done <<<"$titles"
  return 1
}

cmd_plan() {
  local version="" force=0 arg
  for arg in "$@"; do
    case "$arg" in
      --force) force=1 ;;
      -*) die "unknown option: $arg" ;;
      *) [[ -z $version ]] || die "plan takes one version"; version="$arg" ;;
    esac
  done
  repo
  local id base targets=() explicit=0
  id="$(patch_set_id)"
  base="$(patch_base_version)"
  log "patch set $id, made on cli-v$base"
  if [[ -n $version ]]; then
    targets=("$version")
    explicit=1
  else
    local versions
    versions="$(read_versions)"
    mapfile -t targets < <(awk '!seen[$0]++' <<<"$versions")
  fi

  local rows issues=1
  rows="$(release_rows)"
  if ! issues_enabled; then
    issues=0
    log "warning: issues are disabled in $REPO, so known failures cannot be skipped"
  fi

  local matrix="[]" v tag sid n max built
  for v in "${targets[@]}"; do
    valid_version "$v"
    if version_older "$v" "$base"; then
      [[ $explicit == 0 ]] || die "cli-v$v is older than cli-v$base, the version the patches were made on"
      log "skip $v: older than cli-v$base, the version the patches were made on"
      continue
    fi
    if ! upstream_has_tag "$v"; then
      [[ $explicit == 0 ]] || die "upstream has no tag cli-v$v"
      log "skip $v: upstream has no tag cli-v$v yet"
      continue
    fi
    max=0
    built=""
    while IFS=$'\t' read -r tag sid; do
      [[ $tag =~ ^patched-v(.+)-([0-9]+)$ && ${BASH_REMATCH[1]} == "$v" ]] || continue
      n="${BASH_REMATCH[2]}"
      if ((n > max)); then max=$n; fi
      if [[ $sid == "$id" ]]; then built="$tag"; fi
    done <<<"$rows"
    if [[ $force == 0 ]]; then
      if [[ -n $built ]]; then
        log "skip $v: $built already has patch set $id"
        continue
      fi
      if [[ $issues == 1 ]] && open_issue_starts_with "cli-v$v with patch set $id:"; then
        log "skip $v: an open issue reports a failure with patch set $id"
        continue
      fi
    fi
    log "build $v: patched-v$v-$((max + 1)) with patch set $id"
    matrix="$(jq -c --arg v "$v" --argjson n "$((max + 1))" '. + [{version: $v, n: $n}]' <<<"$matrix")"
  done
  printf '%s\n' "$matrix"
}

# Reports a failed step through an issue and exits non-zero.
failed() {
  cmd_fail "$1" "$2" "$3" || true
  exit 1
}

cmd_apply() {
  (($# == 2)) || die "usage: apply <version> <dir>"
  local v="$1" dir="$2" out
  valid_version "$v"
  patch_files
  if [[ -d $dir/.git ]]; then
    git -C "$dir" am --abort >/dev/null 2>&1 || true
    git -C "$dir" fetch -q origin "+refs/tags/cli-v$v:refs/tags/cli-v$v"
    git -C "$dir" clean -fdq
  else
    git clone -q --filter=blob:none --no-checkout "$UPSTREAM_URL" "$dir"
  fi
  git -C "$dir" checkout -q --force --detach "cli-v$v"
  out="$WORK/apply.log"
  # A fixed identity and no signing keep git am independent of the host's git config.
  if ! git -C "$dir" -c user.name=patched-engine -c user.email=patched-engine@users.noreply.github.com \
      -c commit.gpgsign=false am --3way "${PATCHES[@]}" >"$out" 2>&1; then
    {
      printf '\nConflicted files:\n'
      git -C "$dir" diff --name-only --diff-filter=U
    } >>"$out" 2>&1 || true
    git -C "$dir" am --abort >/dev/null 2>&1 || true
    cat "$out" >&2
    failed "$v" "git am failed" "$out"
  fi
  cat "$out" >&2
  log "applied ${#PATCHES[@]} patches to cli-v$v"
}

# The steps of build, run with their output logged. Each step returns on failure
# explicitly because set -e does not reach into a tested pipeline.
build_steps() {
  local dir="$1" want got
  cd "$dir" || return 1
  # Official builds use the OS keychain; this one never sets the flag.
  unset IMPECCABLE_RELEASE_BUILD
  rustup show || return 1
  rustup target add "$TARGET" || return 1
  cargo build --release -p impeccable --target "$TARGET" || return 1
  want="impeccable-engine $(tr -d '[:space:]' <ENGINE_VERSION)"
  got="$("target/$TARGET/release/impeccable" engine-probe)" || return 1
  [[ $got == "$want" ]] || { echo "engine-probe printed '$got', want '$want'"; return 1; }
  echo "engine-probe printed '$got'"
}

cmd_build() {
  (($# == 1)) || die "usage: build <dir>"
  local dir bin out="$WORK/build.log"
  dir="$(cd "$1" && pwd)"
  if ! build_steps "$dir" 2>&1 | tee "$out" >&2; then
    failed "$(version_of "$dir")" "build failed" "$out"
  fi
  bin="$dir/target/$TARGET/release/impeccable"
  printf '%s\n' "$bin"
}

# The upstream version of a prepared source tree, from its tag.
version_of() {
  local tag
  tag="$(git -C "$1" describe --tags --abbrev=0 --match 'cli-v*' HEAD)"
  printf '%s\n' "${tag#cli-v}"
}

# One oracle case compiles Svelte, which the engine resolves from the source
# tree's node_modules. Install the version upstream's lockfile pins, and
# nothing else: the rest of upstream's dev tools are not used by the oracle.
install_svelte() {
  local dir="$1" version
  [[ ! -e $dir/node_modules/svelte ]] || return 0
  version="$(sed -n 's/^ *"svelte": \["svelte@\([^"]*\)".*/\1/p' "$dir/bun.lock" | head -n 1)"
  log "installing svelte@${version:-5}"
  npm install --prefix "$WORK/deps" --no-package-lock --ignore-scripts --no-audit --no-fund \
    "svelte@${version:-5}" >&2
  mkdir -p "$dir/node_modules"
  cp -a "$WORK/deps/node_modules/." "$dir/node_modules/"
}

cmd_oracle() {
  (($# == 2)) || die "usage: oracle <dir> <bin>"
  local dir bin out="$WORK/oracle.log"
  dir="$(cd "$1" && pwd)"
  bin="$(realpath "$2")"
  [[ -x $bin ]] || die "not an executable: $bin"
  # The goldens mask the hook command only when the binary is named impeccable.
  if [[ "$(basename "$bin")" != impeccable ]]; then
    mkdir -p "$WORK/bin"
    cp "$bin" "$WORK/bin/impeccable"
    bin="$WORK/bin/impeccable"
  fi
  install_svelte "$dir"
  if ! (cd "$dir" && CI=true IMPECCABLE_BIN="$bin" node tests/oracle/run.mjs) 2>&1 | tee "$out" >&2; then
    failed "$(version_of "$dir")" "oracle failed" "$out"
  fi
}

# Prints one release-notes line per patch: its subject and upstream issue.
patch_list() {
  local f subject issue
  for f in "${PATCHES[@]}"; do
    subject="$(git mailinfo "$WORK/msg" "$WORK/diff" <"$f" | sed -n 's/^Subject: //p')"
    issue="$(git interpret-trailers --parse <"$WORK/msg" | sed -n 's/^Upstream-issue: //p')"
    printf -- '- %s%s\n' "$subject" "${issue:+ ($issue)}"
  done
}

cmd_publish() {
  (($# == 4)) || die "usage: publish <version> <n> <dir> <bin>"
  local v="$1" n="$2" dir bin tag id engine commit out notes
  valid_version "$v"
  [[ $n =~ ^[1-9][0-9]*$ ]] || die "not a build number: $n"
  dir="$(cd "$3" && pwd)"
  bin="$(realpath "$4")"
  [[ -x $bin ]] || die "not an executable: $bin"
  repo
  patch_files
  tag="patched-v$v-$n"
  id="$(patch_set_id)"
  engine="$(tr -d '[:space:]' <"$dir/ENGINE_VERSION")"

  # The release must name the commit whose patches/ folder was applied.
  commit="$(git -C "$ROOT" rev-parse --verify -q HEAD || true)"
  if [[ -z $commit || -n "$(git -C "$ROOT" status --porcelain -- patches)" ]]; then
    dry_run || die "patches/ is not committed; the tag could not name the applied patches"
    log "warning: patches/ is not committed; a real run would stop here"
    commit="${commit:-<no commit yet>}"
  fi
  if gh api "repos/$REPO/git/ref/tags/$tag" >/dev/null 2>&1; then
    die "tag $tag already exists"
  fi

  out="$WORK/out"
  notes="$WORK/notes.md"
  mkdir -p "$out"
  cp "$bin" "$out/$ASSET"
  chmod +x "$out/$ASSET"
  (cd "$out" && sha256sum "$ASSET" >"$ASSET.sha256")
  {
    printf 'Impeccable engine for upstream cli-v%s, built with the patches in this repository.\n\n' "$v"
    printf 'Upstream: cli-v%s\n' "$v"
    printf 'Engine: %s\n' "$engine"
    printf 'Patch set: %s\n\n' "$id"
    printf 'Patches:\n'
    patch_list
    printf "\nCheck the download with \`sha256sum -c %s.sha256\`.\n" "$ASSET"
  } >"$notes"

  if dry_run; then
    printf -- '--- release notes ---\n'
    cat "$notes"
    printf -- '--- %s.sha256 ---\n' "$ASSET"
    cat "$out/$ASSET.sha256"
  fi
  # gh creates the tag at the commit when it publishes; with assets it uploads
  # them to a draft first, so a release is never public without them.
  gh_write gh release create "$tag" --repo "$REPO" --target "$commit" \
    --title "Engine $engine for cli-v$v (build $n)" --notes-file "$notes" \
    "$out/$ASSET" "$out/$ASSET.sha256" "${PATCHES[@]}"
}

cmd_fail() {
  (($# == 3)) || die "usage: fail <version> <what> <file>"
  local v="$1" what="$2" file="$3" id title body
  valid_version "$v"
  repo
  id="$(patch_set_id)"
  title="cli-v$v with patch set $id: $what"
  if ! issues_enabled; then
    log "warning: issues are disabled in $REPO; not opening: $title"
    return 0
  fi
  if open_issue_starts_with "$title"; then
    log "an open issue already reports: $title"
    return 0
  fi
  body="$WORK/issue.md"
  {
    printf "Building the engine for upstream \`cli-v%s\` with patch set \`%s\` failed: %s.\n\n" "$v" "$id" "$what"
    if [[ -n ${GITHUB_RUN_ID:-} ]]; then
      printf 'Run: %s/%s/actions/runs/%s\n\n' "${GITHUB_SERVER_URL:-https://github.com}" "$REPO" "$GITHUB_RUN_ID"
    fi
    printf 'Last lines of the output:\n\n~~~~\n'
    tail -n 120 "$file" | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' | tail -c 50000
    printf '~~~~\n\n'
    printf 'The daily run skips this version with this patch set while this issue is open.\n'
    printf 'Update the patches as the README describes, or close the issue to try again.\n'
  } >"$body"
  if dry_run; then
    printf -- '--- issue body ---\n'
    cat "$body"
  fi
  gh_write gh issue create --repo "$REPO" --title "$title" --body-file "$body"
}

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2
  exit "${1:-2}"
}

main() {
  [[ $# -ge 1 ]] || usage
  local sub="$1"
  shift
  WORK="$(mktemp -d)"
  trap cleanup EXIT
  case "$sub" in
    plan) cmd_plan "$@" ;;
    apply) cmd_apply "$@" ;;
    build) cmd_build "$@" ;;
    oracle) cmd_oracle "$@" ;;
    publish) cmd_publish "$@" ;;
    fail) cmd_fail "$@" ;;
    -h | --help | help) usage 0 ;;
    *) log "unknown subcommand: $sub"; usage ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
