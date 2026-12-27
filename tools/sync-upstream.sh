#!/usr/bin/env bash
# Sync this fork with Koimsurai/Arke:
#   check latest release -> ask confirmation -> fetch it -> merge while keeping fork commits ->
#   push main to the fork -> build arke.exe (release) and update portable copies.
#
# The merge is a regular git merge: fork commits stay in history, upstream commits are brought in,
# and conflicting files are left for a human to resolve. A backup branch is created every time.
#
# Usage:
#   tools/sync-upstream.sh                 # check, confirm, merge, push and build
#   tools/sync-upstream.sh --check         # only list available upstream releases
#   tools/sync-upstream.sh --to v0.15.1    # pick a specific release
#   tools/sync-upstream.sh --yes           # do not ask for confirmation
#   tools/sync-upstream.sh --no-push       # merge and build, but do not push
#   tools/sync-upstream.sh --no-build      # do not build arke.exe
#   tools/sync-upstream.sh --pre           # include pre-releases (rc/nightly)
#
# Options:
#   -c, --check              Only check; changes nothing
#   -t, --to TAG             Release tag to merge (default: newest available)
#   -y, --yes                Do not ask for confirmation
#       --pre                Include pre-releases (rc/nightly)
#       --push               Push after merge (default)
#       --no-push            Skip pushing to the fork remote
#       --no-build           Skip building the executable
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
do_push=1
do_build=1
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
        --push) do_push=1 ;;
        --no-push) do_push=0 ;;
        --no-build) do_build=0 ;;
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

branch="$(git symbolic-ref --short -q HEAD || true)"

is_allowed_tag() {
    local tag="$1"
    if [ "$include_pre" -eq 0 ]; then
        [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    else
        [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || return 1
    fi
}

# Whether $1 is a strictly newer version than $2 (version sort).
version_gt() {
    [ "$1" != "$2" ] || return 1
    [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -n 1)" = "$1" ]
}

printf 'Checking %s for releases...\n' "$(git remote get-url "$UPSTREAM_REMOTE")"
remote_tags="$(git ls-remote --tags --refs "$UPSTREAM_REMOTE" 'refs/tags/v*' | sed 's#.*refs/tags/##' | sort -V -r)"
[ -n "$remote_tags" ] || fail "no v* tags found on $UPSTREAM_REMOTE"

# Latest upstream release already in this branch's history (local tags).
current=""
local_tags="$(git tag -l 'v*' --sort=-v:refname)"
while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    is_allowed_tag "$tag" || continue
    if git merge-base --is-ancestor "$tag" HEAD 2>/dev/null; then
        current="$tag"
        break
    fi
done <<< "$local_tags"

new_releases=""
while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    is_allowed_tag "$tag" || continue
    if [ -z "$current" ] || version_gt "$tag" "$current"; then
        new_releases="${new_releases}${tag}"$'\n'
    fi
done <<< "$remote_tags"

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

if ! grep -qxF "$target" <<< "$remote_tags"; then
    fail "$target is not a release tag of $UPSTREAM_REMOTE"
fi
if [ -n "$current" ] && ! version_gt "$target" "$current"; then
    printf '%s is not newer than %s (already merged or older).\n' "$target" "$current"
    exit 0
fi

if [ "$check_only" -eq 1 ]; then
    printf 'Run without --check (or with --to %s) to sync it.\n' "$target"
    exit 0
fi

if [ "$branch" != "$MAIN_BRANCH" ]; then
    fail "merge into $MAIN_BRANCH: switch to that branch first (currently ${branch:-detached HEAD})"
fi
if [ -n "$(git status --porcelain)" ]; then
    fail "working tree is not clean: commit, stash or remove local changes before syncing"
fi

if [ "$auto_yes" -eq 0 ]; then
    if [ ! -t 0 ]; then
        fail "not interactive: rerun with --yes to sync $target"
    fi
    printf '\nDownload and merge %s into %s' "$target" "$MAIN_BRANCH"
    if [ "$do_push" -eq 1 ]; then
        printf ', push to %s' "$FORK_REMOTE"
    fi
    if [ "$do_build" -eq 1 ]; then
        printf ', then build arke.exe'
    fi
    printf '? [y/N] '
    read -r answer
    case "$answer" in
        y|Y|yes|YES) ;;
        *) printf 'Aborted.\n'; exit 0 ;;
    esac
fi

printf '\nFetching %s from %s...\n' "$target" "$UPSTREAM_REMOTE"
git fetch "$UPSTREAM_REMOTE" --tags --prune --quiet
git rev-parse -q --verify "refs/tags/${target}^{commit}" >/dev/null 2>&1 \
    || fail "$target was not found after fetching $UPSTREAM_REMOTE"
if git merge-base --is-ancestor "$target" HEAD 2>/dev/null; then
    printf '%s is already merged into %s.\n' "$target" "${branch:-HEAD}"
    exit 0
fi

backup="backup/${MAIN_BRANCH}-before-${target}-$(date +%Y%m%d-%H%M%S)"
git branch "$backup" HEAD
printf 'Backup branch: %s\n' "$backup"
printf 'Merging %s into %s...\n' "$target" "$MAIN_BRANCH"

merge_subject="Merge upstream $target into $MAIN_BRANCH"
if ! git merge --no-ff -m "$merge_subject" "$target"; then
    printf '\nMerge stopped on conflicts. Conflicted files:\n' >&2
    git diff --name-only --diff-filter=U | sed 's/^/  /' >&2
    printf 'Fork commits are kept; backup branch: %s\n' "$backup" >&2
    printf 'Resolve the conflicts, then run: git add <files> && git commit\n' >&2
    printf 'To cancel the merge: git merge --abort\n' >&2
    exit 1
fi
printf 'Merged and committed: HEAD %s\n' "$(git rev-parse --short HEAD)"

status=0
if [ "$do_push" -eq 1 ]; then
    printf '\nPushing %s to %s...\n' "$MAIN_BRANCH" "$FORK_REMOTE"
    if ! git push "$FORK_REMOTE" "$MAIN_BRANCH"; then
        printf 'warning: push failed (the merge commit is kept locally)\n' >&2
        status=1
    fi
else
    printf '\nPush skipped (--no-push).\n'
fi

if [ "$do_build" -eq 1 ]; then
    printf '\nBuilding arke.exe (release profile)...\n'
    if ! cargo build --release --bin arke; then
        printf 'error: cargo build failed\n' >&2
        status=1
    else
        exe="target/release/arke.exe"
        if [ ! -f "$exe" ]; then
            printf 'error: %s was not produced\n' "$exe" >&2
            status=1
        else
            printf 'Executable: %s\n' "$exe"
            shopt -s nullglob
            portable_dirs=(dist/*-portable)
            shopt -u nullglob
            updated=0
            for dir in "${portable_dirs[@]}"; do
                if [ -d "$dir" ] && { [ -e "$dir/portable" ] || [ -d "$dir/data" ]; }; then
                    cp "$exe" "$dir/arke.exe"
                    printf 'Portable executable updated: %s/arke.exe\n' "$dir"
                    updated=1
                fi
            done
            if [ "$updated" -eq 0 ]; then
                printf 'No dist/*-portable folder found; only %s was updated.\n' "$exe"
            fi
        fi
    fi
else
    printf '\nBuild skipped (--no-build).\n'
fi

if [ "$status" -eq 0 ]; then
    printf '\nSync complete: %s is merged, pushed and built.\n' "$target"
fi
exit "$status"
