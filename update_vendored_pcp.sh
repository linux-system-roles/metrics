#!/usr/bin/env bash

# Assisted by goose

# Update the vendored ansible-pcp tree in
# vendor/github.com/performancecopilot/ansible-pcp with the latest
# ansible-pcp code, so that the metrics role can be developed and tested
# with it, including with an ansible-pcp pull request which has not been
# merged upstream yet.
#
# The default mode only updates the working tree - it does not create any
# git commits - so that the changes can be reviewed, tested, and reverted
# with plain git commands.  The --create-pr mode creates the branch, the
# commits, and the pull request of the .github/workflows/subtree.yml sync
# workflow.

set -euo pipefail

VENDOR=vendor/github.com/performancecopilot/ansible-pcp
DEFAULT_REPO=https://github.com/performancecopilot/ansible-pcp.git

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Update the vendored ansible-pcp tree in $VENDOR with the latest
ansible-pcp code, and merge the vendored ansible-test sanity ignores
into the .sanity-ansible-ignore-*.txt files in the repository root.

The default mode only updates the working tree - review the changes
with git diff, test the role, and revert them with plain git commands.

Options:
  -r, --ref REF      use the ansible-pcp git ref REF (default: HEAD)
  -p, --pr PR        use the ansible-pcp pull request PR
  -s, --source REPO  use the git repository REPO - a URL or a local
                     path - instead of $DEFAULT_REPO
  -c, --create-pr    create a branch, commit the changes, push the
                     branch, and create the pull request, like the
                     subtree sync workflow does - requires a clean
                     tree checked out on the main branch
  -h, --help         show this help

Examples:
  $0                         update with ansible-pcp main
  $0 --pr 106                update with ansible-pcp pull request 106
  $0 --source ~/ansible-pcp  update with a local ansible-pcp checkout
  $0 --create-pr             create the subtree sync pull request
EOF
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

REF=""
PR=""
REPO=""
CREATE_PR=false

while [ $# -gt 0 ]; do
    case "$1" in
        -r|--ref)
            [ $# -ge 2 ] || die "$1 requires a value"
            REF="$2"
            shift 2
            ;;
        -p|--pr)
            [ $# -ge 2 ] || die "$1 requires a value"
            PR="$2"
            shift 2
            ;;
        -s|--source)
            [ $# -ge 2 ] || die "$1 requires a value"
            REPO="$2"
            shift 2
            ;;
        -c|--create-pr)
            CREATE_PR=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "unknown argument: $1"
            ;;
    esac
done

[ -z "$PR" ] || [ -z "$REF" ] || die "use only one of --pr and --ref"
if [ -n "$PR" ]; then
    [ "$PR" = "${PR//[!0-9]/}" ] || die "--pr requires a pull request number: $PR"
    REF="refs/pull/${PR}/head"
fi
[ -n "$REF" ] || REF=HEAD
[ -n "$REPO" ] || REPO="$DEFAULT_REPO"

# run from the repository root
ROLE_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$ROLE_ROOT"

[ -d "$VENDOR" ] || die "$VENDOR does not exist - run from the repository root"

merged_files=()

# Local roles are loaded by basename, not by their collection FQCN.
fix_local_role_names() {
    find "$VENDOR/roles" \
        -path '*/tasks/*.yml' -type f \
        -exec sed -i -E 's/^([[:space:]]*(name|role):[[:space:]]*)performancecopilot[.]metrics[.]/\1/' {} +
}

# The vendored ansible-test sanity ignores are merged into the metrics role
# root sanity ignore files, so that `tox -e collection` ships them with the
# local collection - prepare-local-collection.sh copies
# .sanity-ansible-ignore-*.txt from the role root into the collection
# tests/sanity/ directory.
merge_sanity_ignores() {
    for ignore in "$VENDOR"/tests/sanity/ignore-*.txt; do
        [ -e "$ignore" ] || continue
        version=$(basename "$ignore" .txt)
        version=${version#ignore-}
        sanity=".sanity-ansible-ignore-${version}.txt"
        # create the metrics file for versions which do not have one yet,
        # then merge with the vendored entries - drop blank lines and
        # sort -u to deduplicate
        touch "$sanity"
        cat "$sanity" "$ignore" | sed '/^[[:space:]]*$/d' | LC_ALL=C sort -u > "${sanity}.tmp"
        mv "${sanity}.tmp" "$sanity"
        merged_files+=("$sanity")
    done
}

commit_staged_changes() {
    if ! git diff --cached --quiet; then
        git commit -m "$1"
    fi
}

if [ "$CREATE_PR" = true ]; then
    git diff --quiet \
        || die "the working tree has uncommitted changes - commit or revert them first"
    git diff --cached --quiet \
        || die "the index has staged changes - commit or unstage them first"
    [ "$(git branch --show-current)" = main ] \
        || die "checkout the main branch first - the sync branch and its pull request are based on it"
    git config user.name >/dev/null \
        || die "git user.name is not configured - git needs it to commit"
    git config user.email >/dev/null \
        || die "git user.email is not configured - git needs it to commit"

    BRANCH_NAME="sync-ansible-pcp-subtree-$(date +%Y%m%d-%H%M%S)"
    if git show-ref --verify --quiet "refs/heads/$BRANCH_NAME"; then
        die "branch $BRANCH_NAME already exists - either another run of this
script created it, or two runs happened in the same second - delete the
branch, or wait a second and run it again"
    fi
    git checkout -b "$BRANCH_NAME"
    BEFORE_COMMIT=$(git rev-parse HEAD)

    git subtree pull --prefix "$VENDOR" "$REPO" "$REF" --squash
    # rebase the subtree changes onto main using the ort strategy with the
    # subtree option - didn't have to do this before, but now we do
    git rebase main -s ort -X subtree="$VENDOR"

    fix_local_role_names
    git add -- "$VENDOR/roles"
    commit_staged_changes "fix: use local role names in synced tasks"

    merge_sanity_ignores
    if [ "${#merged_files[@]}" -gt 0 ]; then
        git add -- "${merged_files[@]}"
    fi
    commit_staged_changes "fix: merge ansible-test sanity ignores from ansible-pcp"

    if git diff --quiet "$BEFORE_COMMIT" HEAD; then
        echo "No changes detected, skipping PR creation"
        git checkout main
        git branch -D "$BRANCH_NAME"
        exit 0
    fi

    git push origin "$BRANCH_NAME"
    gh pr create \
        --title "refactor: sync latest changes from ansible-pcp" \
        --body "Automated sync of ansible-pcp git subtree from upstream repository. This PR contains the latest changes from https://github.com/performancecopilot/ansible-pcp.git"
    exit 0
fi

# The default mode - copy the ansible-pcp tree into the vendor directory
# without any git commits, so that the changes can be reviewed, tested,
# and reverted with plain git commands.
[ -z "$(git status --porcelain -- "$VENDOR")" ] \
    || die "$VENDOR has uncommitted changes - commit or revert them first"

git fetch "$REPO" "$REF"
UPSTREAM_COMMIT=$(git rev-parse FETCH_HEAD)

# mirror the fetched ansible-pcp tree - remove the files which no longer
# exist in it, then extract the tree in place
find "$VENDOR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
git archive "$UPSTREAM_COMMIT" | tar -x -C "$VENDOR"

fix_local_role_names
merge_sanity_ignores

echo
echo "Updated $VENDOR with $REPO $REF ($(git rev-parse --short "$UPSTREAM_COMMIT"))."
if [ -n "$(git status --porcelain -- "$VENDOR")" ]; then
    echo "Changed files:"
    git status --short -- "$VENDOR"
else
    echo "The vendored tree is unchanged - it is already up to date."
fi
if [ "${#merged_files[@]}" -gt 0 ]; then
    echo "Merged the vendored sanity ignores into:"
    printf '  %s\n' "${merged_files[@]}"
fi
echo "Review the changes with git diff.  To revert them:"
echo "  git checkout -- $VENDOR .sanity-ansible-ignore-*.txt"
echo "  git clean -fd -- $VENDOR"
echo "  git clean -f -- .sanity-ansible-ignore-*.txt"
