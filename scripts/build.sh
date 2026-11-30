#!/bin/zsh
# Builds the Logitech tools, ad-hoc signed, into build/.
#   scripts/build.sh [mxd|mxkd|brio|all] [--install]
# --install copies the helpers to ~/.config/hammerspoon2/bin/ (Hammerspoon starts them from there) and Brio Manager to /Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
what=all; install=0
for arg in "$@"; do
  case $arg in
    --install) install=1 ;;
    mxd|mxkd|brio|all) what=$arg ;;
    *) echo "usage: scripts/build.sh [mxd|mxkd|brio|all] [--install]" >&2; exit 2 ;;
  esac
done

# A helper embeds its Info.plist in the binary (it has no bundle) so macOS can name it and tie its Input Monitoring permission to it.
helper() {
  local name=$1
  echo "→ Compiling $name"
  swift build -c release --arch arm64 --product $name -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$ROOT/Resources/$name/Info.plist"
  mkdir -p build
  cp "$(swift build -c release --arch arm64 --show-bin-path)/$name" build/$name
  codesign --force --sign - --identifier com.auriteq.$name build/$name 2>/dev/null
  echo "✓ Built $ROOT/build/$name"
  if (( install )); then mkdir -p ~/.config/hammerspoon2/bin; cp build/$name ~/.config/hammerspoon2/bin/$name; echo "✓ Installed ~/.config/hammerspoon2/bin/$name"; fi
}

brio() {
  echo "→ Compiling BrioManager"
  swift build -c release --product BrioManager
  local app="build/Brio Manager.app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS"
  cp "$(swift build -c release --show-bin-path)/BrioManager" "$app/Contents/MacOS/BrioManager"
  cp Resources/BrioManager/Info.plist "$app/Contents/Info.plist"
  codesign --force --sign - --identifier net.lupion.briomanager "$app"
  echo "✓ Built $ROOT/$app"
  if (( install )); then rm -rf "/Applications/Brio Manager.app"; cp -R "$app" /Applications/; echo "✓ Installed /Applications/Brio Manager.app"; fi
}

[[ $what == all || $what == mxd ]] && helper mxd
[[ $what == all || $what == mxkd ]] && helper mxkd
[[ $what == all || $what == brio ]] && brio
true
