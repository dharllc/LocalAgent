#!/bin/bash
# Installs the packaged app from this checkout as LocalAgent.app in /Applications (or in
# ~/Applications when /Applications is not writable) and opens it, or checks the installed
# copy against this checkout.
#
#   scripts/install.sh          install the build, relaunch it, say what is installed
#   scripts/install.sh check    is the installed app built from this checkout's code?
#
# Every build is stamped with a fingerprint of the app's inputs (../scripts/build-stamp.sh),
# which the app carries in its Info.plist as LocalAgentSourceHash.
set -euo pipefail
cd "$(dirname "$0")/.."
name="LocalAgent.app"
built="build/LocalAgent-darwin-arm64/$name"
bundle_id=com.dharllc.LocalAgent.Electron
# Until 0.23.0 this app was installed as "LocalAgent Electron.app", beside a separate SwiftUI
# edition (com.dharllc.LocalAgent) installed as LocalAgent.app. Installing replaces those two
# and nothing else: a bundle at either name with another identifier is never quit or moved.
former_name="LocalAgent Electron.app"
swiftui_id=com.dharllc.LocalAgent
# Either folder may hold a copy from an earlier install, whichever this one uses.
system_folder=/Applications
user_folder="$HOME/Applications"
destination=$system_folder
[[ -w "$destination" ]] || destination=$user_folder
installed="$destination/$name"

field() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
describe() { echo "LocalAgent $(field "$1" CFBundleShortVersionString) ($(field "$1" LocalAgentBuild))"; }

if [[ "${1:-}" == check ]]; then
  [[ -f "$installed/Contents/Info.plist" ]] || { echo "NOT INSTALLED: there is no $installed. Run: make run"; exit 1; }
  if [[ "$(field "$installed" CFBundleIdentifier)" != "$bundle_id" ]]; then
    echo "OUT OF DATE: $installed is not this app (the former SwiftUI edition, or another app). Run: make run"
    exit 1
  fi
  wanted=$(../scripts/build-stamp.sh hash)
  found=$(field "$installed" LocalAgentSourceHash)
  if [[ "$found" != "$wanted" ]]; then
    echo "OUT OF DATE: $installed is $(describe "$installed"), source ${found:-unknown};"
    echo "             this checkout is source $wanted. Run: make run"
    exit 1
  fi
  echo "UP TO DATE: $installed is $(describe "$installed"), source $found."
  exit 0
fi

[[ -d "$built" ]] || { echo "Run make build first." >&2; exit 1; }

# The copies this run replaces or removes: this app under either name in either folder, and
# the former SwiftUI edition where this app goes. Checked before anything is quit or moved.
previous=()
for folder in "$system_folder" "$user_folder"; do
  for bundle in "$folder/$name" "$folder/$former_name"; do
    [[ -d "$bundle" ]] || continue
    id=$(field "$bundle" CFBundleIdentifier)
    if [[ "$id" == "$bundle_id" || ("$bundle" == "$installed" && "$id" == "$swiftui_id") ]]; then
      previous+=("$bundle")
    elif [[ "$bundle" == "$installed" ]]; then
      echo "$installed is another app (${id:-no bundle identifier}). Move it away, then run make run again." >&2
      exit 1
    fi
  done
done

# A path as an extended regular expression that matches only itself.
literal() { printf '%s' "$1" | sed 's#[][\.*^$()+?{}|]#\\&#g'; }

# Asks a running copy to quit and waits for it, so that it finishes its shutdown (an answer in
# progress is saved, MCP servers are stopped) before its bundle is replaced. It has to be gone
# wherever it runs from: the app holds a single-instance lock on its data folder, so a copy
# left running would be brought forward in place of the one opened below.
quit() {
  local bundle=$1 running
  running="^$(literal "$bundle/Contents/MacOS/$(field "$bundle" CFBundleExecutable)")( |$)"
  /usr/bin/pgrep -f "$running" >/dev/null || return 0
  /usr/bin/osascript -e "tell application id \"$(field "$bundle" CFBundleIdentifier)\" to quit" >/dev/null || true
  for _ in {1..50}; do
    /usr/bin/pgrep -f "$running" >/dev/null || return 0
    sleep 0.2
  done
  echo "$bundle is still closing. Try again once it has quit." >&2
  exit 1
}
for bundle in ${previous[@]+"${previous[@]}"}; do quit "$bundle"; done

mkdir -p "$destination"
# Stage the complete replacement before removing the old install.
stage=$(mktemp -d "$destination/.localagent.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto "$built" "$stage/$name"
if [[ -d "$installed" ]]; then mv "$installed" "$stage/previous.app"; fi
mv "$stage/$name" "$installed" || {
  [[ ! -d "$stage/previous.app" ]] || mv "$stage/previous.app" "$installed"
  exit 1
}
# One copy of the app stays: any other, under its former name or in the other folder, goes.
removed=0
for bundle in ${previous[@]+"${previous[@]}"}; do
  [[ "$bundle" != "$installed" && -d "$bundle" ]] || continue
  removed=$((removed + 1))
  if mv "$bundle" "$stage/removed-$removed.app" 2>/dev/null; then
    echo "Removed $bundle: the app is now $installed."
  else
    echo "Could not remove $bundle, an older copy of this app. Delete it, so that only $installed is left." >&2
  fi
done
# The screenshot organizer's watcher, when it is running, is the tool inside the bundle that
# was just replaced. Start it again from the new one. A scheduled run is left to its time.
agent="gui/$(id -u)/com.dharllc.LocalAgent.screenshot-organizer"
if /bin/launchctl print "$agent" 2>/dev/null | grep -q 'state = running'; then
  /bin/launchctl kickstart -k "$agent" >/dev/null 2>&1 || true
fi
open "$installed"
echo "Installed and opened $(describe "$installed") at $installed"
