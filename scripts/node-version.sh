# Keep in sync with engines.node in electron/package.json. The renderer tests
# set the minimums for 22 and 24. Node 26 needs the fix for CVE-2026-143945.
NODE_VERSIONS="22.22.2 or a later 22, 24.15.0 or a later 24, or a stable release from 26.15.1 onward"
node_supported() {
  case $1 in '' | *[!0-9.]* | *..* | .* | *.) return 1 ;; esac
  IFS=. read -r major minor patch <<NODE
$1
NODE
  [ -n "$major" ] && [ -n "$minor" ] && [ -n "$patch" ] || return 1
  case $major in
    22) [ "$minor" -gt 22 ] || { [ "$minor" -eq 22 ] && [ "$patch" -ge 2 ]; } ;;
    24) [ "$minor" -ge 15 ] ;;
    26) [ "$minor" -gt 15 ] || { [ "$minor" -eq 15 ] && [ "$patch" -ge 1 ]; } ;;
    *) [ "$major" -gt 26 ] ;;
  esac
}
