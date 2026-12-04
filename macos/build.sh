#!/usr/bin/env bash
# Builds Lookup.app into macos/build/. With --install, copies it to
# ~/Applications and tells the system about its Services entry.
set -euo pipefail
cd "$(dirname "$0")"

install=false
[[ "${1:-}" == "--install" ]] && install=true

swift build -c release --arch arm64 --arch x86_64
bin="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

app=build/Lookup.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Lookup" "$app/Contents/MacOS/Lookup"
cp Info.plist "$app/Contents/Info.plist"
cp -R Resources/*.lproj "$app/Contents/Resources/"

if [[ ! -f build/AppIcon.icns || scripts/make-icon.swift -nt build/AppIcon.icns ]]; then
  rm -rf build/AppIcon.iconset
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"

# Ad-hoc signature: enough to run locally. Accessibility permission is tied to
# the signature, so a rebuilt app may need to be allowed again.
codesign --force --sign - --options runtime "$app"
echo "built $PWD/$app"

if $install; then
  dest="$HOME/Applications/Lookup.app"
  id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Info.plist)"
  mkdir -p "$HOME/Applications"
  # The volume is usually case-insensitive, so this path can also be another
  # app (the App Store's "LookUp"). Replace only our own bundle.
  if [[ -e "$dest" ]]; then
    have="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dest/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "$have" != "$id" ]]; then
      echo "refusing to replace $dest: it is ${have:-not an app bundle}, not $id" >&2
      exit 1
    fi
  fi
  # Quit only the copy being replaced, matched by its full executable path.
  for pid in $(pgrep -x Lookup || true); do
    [[ "$(ps -o comm= -p "$pid")" == "$dest/Contents/MacOS/Lookup" ]] && kill "$pid"
  done
  rm -rf "$dest"
  ditto "$app" "$dest"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$dest"
  /System/Library/CoreServices/pbs -update
  open "$dest"
  echo "installed $dest"
fi
