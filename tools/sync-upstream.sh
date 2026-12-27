#!/usr/bin/env bash
# Check for new Koimsurai/Arke releases and merge them into this fork while keeping the fork's
# own commits (status overlays, sidebar tree toggle, This PC options, ...).
#
# The merge is a regular git merge: fork commits stay in history, upstream commits are brought in,
# and any conflicting files are left for a human to resolve. A backup branch is created before
# every merge.
#
# Usage:
#   tools/sync-upstream.sh                 # check, then merge the latest release after confirmation
#   tools/sync-upstream.sh --check         # only list available upstream releases
#   tools/sync-upstream.sh --to v0.15.1    # merge a specific release
#   tools/sync-upstream.sh --yes --push    # merge without prompt, then push main to origin
#
# Options:
#   -c, --check              Only check; do not merge
#   -t, --to TAG             Release tag to merge (default: newest available)
#   -y, --yes                Do not ask for confirmation
#       --pre                Include pre-releases (rc/nightly) in the list
#       --push               Push main to origin after a successful merge
#   -h, --help               Show this help
#
# Environment overrides:
#   UPSTREAM_REMOTE=upstream   git remote name for Koimsurai/Arke
#   UPSTREAM_URL=https://github.com/Koimsurai/Arke.git
#   FORK_REMOTE=origin         git remote name for your fork
#   MAIN_BRANCH=main           branch to merge into

set -euo pipefail

UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/Koimsurai/Arke.git}"
FORK_REMOTE="${FORK_REMOTE:-origin}"
MAIN_BRANCH="${MAIN_BRANCH:-main}"

check_only=0
include_pre=0
auto_yes=0
push_after=0
target=""

usage() {
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -c|--check) check_only=1 ;;
        -t|--to)
            [ "$#" -ge 2 ] || fail "--to needs a tag"
            shift
            target="$1"
            ;;
        -y|--yes) auto_yes=1 ;;
        --pre) include_pre=1 ;;
        --push) push_after=1 ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*) fail "unknown option: $1 (see --help)" ;;
        *)
            [ -z "$target" ] || fail "unexpected argument: $1"
            target="$1"
            ;;
    esac
    shift
done

root="$(git rev-parse --show-toplevel 2>/dev/null)" || fail "not inside a git repository"
cd "$root"

if ! git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
    git remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
fi

printf 'Fetching %s (%s)...\n' "$UPSTREAM_REMOTE" "$(git remote get-url "$UPSTREAM_REMOTE")"
git fetch "$UPSTREAM_REMOTE" --tags --prune --quiet

branch="$(git symbolic-ref --short -q HEAD || true)"
upstream_tags="$(git ls-remote --tags --refs "$UPSTREAM_REMOTE" 'refs/tags/v*' | sed 's#.*refs/tags/##' | sort -V -r)"

is_release_tag() {
    local tag="$1"
    if [ "$include_pre" -eq 0 ]; then
        [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    else
        [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || return 1
    fi
    git rev-parse -q --verify "refs/tags/${tag}^{commit}" >/dev/null 2>&1
}

current=""
new_releases=""
while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    is_release_tag "$tag" || continue
    if git merge-base --is-ancestor "$tag" HEAD 2>/dev/null; then
        if [ -z "$current" ]; then
            current="$tag"
        fi
    else
        new_releases="${new_releases}${tag}"$'\n'
    fi
done <<< "$upstream_tags"

printf 'Branch: %s\n' "${branch:-detached HEAD}"
printf 'Upstream release currently merged: %s\n' "${current:-none}"

if [ -z "$new_releases" ]; then
    printf 'No new upstream release. Fork is up to date.\n'
    exit 0
fi

printf 'New upstream releases:\n'
while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    printf '  %s  https://github.com/Koimsurai/Arke/releases/tag/%s\n' "$tag" "$tag"
done <<< "$new_releases"

latest="$(printf '%s' "$new_releases" | head -n 1)"
if [ -z "$target" ]; then
    target="$latest"
else
    case "$target" in
        v*) ;;
        *) target="v$target" ;;
    esac
fi

if ! grep -qxF "$target" <<< "$upstream_tags"; then
    fail "$target is not a release tag of $UPSTREAM_REMOTE"
fi
if ! git rev-parse -q --verify "refs/tags/${target}^{commit}" >/dev/null 2>&1; then
    fail "$target is not available locally after fetching $UPSTREAM_REMOTE"
fi
if git merge-base --is-ancestor "$target" HEAD 2>/dev/null; then
    printf '%s is already merged into %s.\n' "$target" "${branch:-HEAD}"
    exit 0
fi

if [ "$check_only" -eq 1 ]; then
    printf 'Run without --check (or with --to %s) to merge it.\n' "${new_releases%%$'\n'*}"
    exit 0
fi

if [ "$branch" != "$MAIN_BRANCH" ]; then
    fail "merge into $MAIN_BRANCH: switch to that branch first (currently ${branch:-detached HEAD})"
fi
if [ -n "$(git status --porcelain)" ]; then
    fail "working tree is not clean: commit, stash or remove local changes before merging"
fi

if [ "$auto_yes" -eq 0 ]; then
    if [ ! -t 0 ]; then
        fail "not interactive: rerun with --yes to merge $target"
    fi
    printf 'Merge %s into %s? [y/N] ' "$target" "$MAIN_BRANCH"
    read -r answer
    case "$answer" in
        y|Y|yes|YES) ;;
        *) printf 'Aborted.\n'; exit 0 ;;
    esac
fi

backup="backup/${MAIN_BRANCH}-before-${target}-$(date +%Y%m%d-%H%M%S)"
git branch "$backup" HEAD
printf 'Backup branch: %s\n' "$backup"
printf 'Merging %s into %s...\n' "$target" "$MAIN_BRANCH"

if ! git merge --no-edit -m "Merge upstream $target into $MAIN_BRANCH" "$target"; then
    printf '\nMerge stopped on conflicts. Conflicted files:\n' >&2
    git diff --name-only --diff-filter=U | sed 's/^/  /' >&2
    printf 'Fork commits are kept; backup branch: %s\n' "$backup" >&2
    printf 'Resolve the conflicts, then run: git add <files> && git commit\n' >&2
    printf 'To cancel the merge: git merge --abort\n' >&2
    exit 1
fi

printf 'Merged %s into %s (HEAD %s).\n' "$target" "$MAIN_BRANCH" "$(git rev-parse --short HEAD)"
if [ "$push_after" -eq 1 ]; then
    printf 'Pushing %s to %s...\n' "$MAIN_BRANCH" "$FORK_REMOTE"
    git push "$FORK_REMOTE" "$MAIN_BRANCH"
fi
