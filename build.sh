#!/bin/sh
# Builds Roost.app into ./build (Command Line Tools only, no Xcode needed).
# ./build.sh          build + selftest
# ./build.sh install  build, then copy to /Applications (do this before turning on "Launch at Login")
set -eu
cd "$(dirname "$0")"
APP=build/Roost.app
BIN="$APP/Contents/MacOS/Roost"

rm -rf "$APP" build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
FLAGS=""
STALE=/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
# shortcut: an old CLT left a module.modulemap that duplicates bridging.modulemap -> hide it with a VFS overlay; drop once that file is `sudo rm`-ed
if [ -f "$STALE" ] && [ -f "${STALE%/*}/bridging.modulemap" ]; then
  : > build/empty.modulemap
  printf '{"version":0,"case-sensitive":"false","roots":[{"type":"directory","name":"%s","contents":[{"type":"file","name":"module.modulemap","external-contents":"%s/build/empty.modulemap"}]}]}' \
    "${STALE%/*}" "$PWD" > build/overlay.yaml
  FLAGS="-vfsoverlay build/overlay.yaml -Xcc -ivfsoverlay -Xcc build/overlay.yaml"
fi
swiftc -O $FLAGS -o "$BIN" main.swift
"$BIN" --selftest
"$BIN" --make-iconset build/AppIcon.iconset
iconutil -c icns -o "$APP/Contents/Resources/AppIcon.icns" build/AppIcon.iconset
cp Info.plist "$APP/Contents/Info.plist"
# Ad-hoc signing defaults to a cdhash requirement, which changes every build and voids the Accessibility grant.
# shortcut: an identifier-only requirement keeps the grant across rebuilds, but any app signed with this identifier would match; use a real Developer ID before distributing
codesign --force -s - -r='designated => identifier "local.Roost"' "$APP"
echo "Built: $APP"

if [ "${1:-}" = "install" ]; then
  rm -rf /Applications/Roost.app
  cp -R "$APP" /Applications/Roost.app
  echo "Installed: /Applications/Roost.app"
fi
