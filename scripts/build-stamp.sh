#!/bin/sh
# Identifies the source a build is made from, so an installed app can be checked against
# the checkout it should match.
#
#   scripts/build-stamp.sh hash    a fingerprint of everything that goes into the app
#   scripts/build-stamp.sh label   the same state for people: commit, branch, time
#
# The fingerprint covers the app's inputs, committed or not: the Swift package's sources,
# manifest and lock file, the Electron bridge, the command-line tool's entry point, the main
# process and renderer, what builds them
# (Vite and TypeScript settings, the dependency lock, the build and packaging scripts), the
# icon, the version and the bundled changelog. The built files in electron/build are
# git-ignored, so they are never part of it.
set -eu
cd "$(dirname "$0")/.."
inputs="core/Sources core/Package.swift core/Package.resolved VERSION CHANGELOG.md release-notes scripts/release.mjs scripts/version.sh electron/Bridge electron/CLI electron/main electron/phone electron/renderer electron/assets electron/vite.config.mts electron/tsconfig.json electron/project.yml electron/package.json electron/package-lock.json electron/scripts/build.sh electron/scripts/package.mjs scripts/build-stamp.sh"

# A checkout has its own .git directory or worktree file. An archive may sit inside another repo.
in_git() { [ -e .git ]; }

fingerprint() {
  # Identical files can have a different release order in two histories.
  bundle=$(scripts/version.sh bundle)
  {
    printf '%s\n' "$bundle"
    if ! in_git; then
      # shellcheck disable=SC2086
      find $inputs -type f -exec shasum -a 256 {} + 2>/dev/null | sort
      exit
    fi
    for path in $inputs; do git rev-parse "HEAD:$path" 2>/dev/null || echo "absent $path"; done
    # shellcheck disable=SC2086
    git diff HEAD -- $inputs
    # shellcheck disable=SC2086
    git ls-files --others --exclude-standard -- $inputs | sort | while IFS= read -r file; do
      echo "untracked $file"
      cat "$file"
    done
  } | shasum -a 256 | cut -c1-12
}

changed() {
  # shellcheck disable=SC2086
  [ -n "$(git status --porcelain -- $inputs)" ]
}

case "${1:-}" in
  hash) fingerprint ;;
  label)
    if ! in_git; then
      echo "source archive, $(date '+%Y-%m-%d %H:%M')"
      exit
    fi
    commit=$(git rev-parse --short HEAD)
    if changed; then commit="$commit+changes"; fi
    echo "$commit, $(git rev-parse --abbrev-ref HEAD), $(date '+%Y-%m-%d %H:%M')"
    ;;
  *) echo "usage: scripts/build-stamp.sh hash|label" >&2; exit 2 ;;
esac
