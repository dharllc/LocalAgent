#!/bin/bash
# Copies this release into a clone of the public repository, as one commit with a tag.
#
#   make publish TO=<root of a full clone of the public repository>
#
# The two repositories share no history: the commit holds the files of this checkout and
# nothing of how they came about. Nothing is pushed. Look at the commit, then push it.
#
# Set the public clone's user.name to your GitHub handle and user.email to your GitHub
# noreply address. The snapshot omits export-ignore paths and includes the complete
# VERSION and CHANGELOG.md so the public build needs no development history.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "$1" >&2; exit 1; }

[[ -n "${1:-}" ]] || fail "Usage: make publish TO=<clone of the public repository>"
target=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || fail "$1 is not a git repository."
[[ "$1" -ef "$target" ]] || fail "TO must be the root of the public clone. $1 is inside $target."

# A shallow clone could be missing the very commit that identifies our history.
shallow=$(git -C "$target" rev-parse --is-shallow-repository)
[[ "$shallow" == false ]] || fail "$target is shallow. Publish to a full clone."
head=$(git rev-parse --verify HEAD)
roots=$(git rev-list --max-parents=0 "$head")
for root in $roots; do
  if git -C "$target" cat-file -e "$root" 2>/dev/null; then
    fail "$target holds this repository's history. Publish to a repository that was started empty."
  fi
done

require_clean() {
  local changes
  changes=$(git -C "$1" status --porcelain --untracked-files=all)
  [[ -z "$changes" ]] || fail "$2"
}
require_clean . "Commit your changes first."
require_clean "$target" "$target has uncommitted changes."

# Only first parents count for versioning. A merged branch can lack other changes in its release.
git rev-list --first-parent refs/remotes/origin/main | grep -Fx "$head" >/dev/null ||
  fail "HEAD is not on origin/main's first-parent history, so its version is only a preview."

bundle=$(scripts/version.sh bundle)
version=$(node -p 'JSON.parse(process.argv[1]).version' "$bundle")
if git -C "$target" rev-parse -q --verify "refs/tags/v$version" >/dev/null; then
  fail "$version is already published in $target."
fi

# Check both effective identities before touching the clone. Environment variables
# can override its Git configuration, and a fresh commit publishes both identities.
public_identity='^([a-zA-Z0-9-]+) <([0-9]+\+)?([a-zA-Z0-9-]+)@users\.noreply\.github\.com> '
for role in GIT_AUTHOR_IDENT GIT_COMMITTER_IDENT; do
  identity=$(git -C "$target" var "$role" 2>/dev/null) || fail "Cannot read $role in the public clone."
  if ! [[ "$identity" =~ $public_identity ]] || [[ "${BASH_REMATCH[1]}" != "${BASH_REMATCH[3]}" ]]; then
    fail "Use your GitHub handle and matching GitHub noreply email in the public clone. Check $role."
  fi
done

# A compiled file or a log can hold the path of the Mac it was made on.
personal=(-e "$HOME")
email=$(git config user.email || true)
[[ -z "$email" ]] || personal+=(-e "$email")
if found=$(git grep -lF "${personal[@]}" "$head"); then
  fail "These files hold your home folder's path or your email address:
$found"
else
  [[ $? -eq 1 ]] || fail "Could not check the release files for personal information."
fi

git -C "$target" rm -rqf --ignore-unmatch .
git archive "$head" | tar -x -C "$target"
(cd "$target" && node -e '
  const { writeFileSync } = require("node:fs");
  const { version, changelog } = JSON.parse(process.argv[1]);
  writeFileSync("VERSION", version + "\n");
  writeFileSync("CHANGELOG.md", changelog.trimEnd() + "\n");
' "$bundle")
# Exactly the files of the archive: not what a build left in the clone, and also a file
# that .gitignore covers but this repository tracks.
git archive "$head" | tar -t | grep -v '/$' | git -C "$target" add -f --pathspec-from-file=-
git -C "$target" commit -qm "LocalAgent $version"
git -C "$target" tag "v$version"
git -C "$target" log -1 --format="Committed LocalAgent $version as %h, by %an <%ae>."
echo "To publish it: git -C \"$target\" push origin HEAD v$version"
