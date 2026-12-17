#!/bin/bash
# Take a picture of every main screen, using the made-up library that
# Cadence shows when CADENCE_DEMO is set (see DemoMode.swift).
#
#   scripts/screenshots.sh mac   path/to/Cadence.app out-folder
#   scripts/screenshots.sh ios   path/to/Cadence.app out-folder   (a simulator build)
#   scripts/screenshots.sh print out-folder
#
# "print" writes the pictures into the output as base64 text, for reading
# them back out of a build log when the files themselves cannot be fetched.
set -uo pipefail

MODE="${1:?usage: screenshots.sh mac|ios|print ...}"

shrink() { # shrink <png> <jpg> [longest side]
  if [[ -n "${3:-}" ]]; then
    sips -s format jpeg -s formatOptions 72 -Z "$3" "$1" --out "$2" >/dev/null
  else
    sips -s format jpeg -s formatOptions 72 "$1" --out "$2" >/dev/null
  fi
  rm -f "$1"
}

mac() {
  local app="$1" out="$2" bin="$1/Contents/MacOS/Cadence"
  [[ -x "$bin" ]] || { echo "no executable at $bin" >&2; exit 1; }
  mkdir -p "$out"
  local work; work="$(mktemp -d)"

  # Finds the app's biggest window, so the picture is of Cadence alone.
  cat >"$work/winrect.swift" <<'SWIFT'
import CoreGraphics
import Foundation
let pid = Int(CommandLine.arguments[1]) ?? 0
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
var best = CGRect.zero
for window in windows {
    guard (window[kCGWindowOwnerPID as String] as? Int) == pid,
          (window[kCGWindowLayer as String] as? Int) == 0,
          let bounds = window[kCGWindowBounds as String] as? [String: Any],
          let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
    else { continue }
    if rect.width * rect.height > best.width * best.height { best = rect }
}
if best.isEmpty { exit(1) }
print("\(Int(best.minX)),\(Int(best.minY)),\(Int(best.width)),\(Int(best.height))")
SWIFT
  swiftc -O -o "$work/winrect" "$work/winrect.swift" 2>"$work/swiftc.log" || cat "$work/swiftc.log" >&2

  shot() { # shot <screen> <name> [dark]
    local screen="$1" name="$2" log="$work/$2.log"
    # The appearance is set for this launch only, as a preference argument.
    local style=()
    [[ "${3:-}" == dark ]] && style=(-AppleInterfaceStyle Dark)
    CADENCE_DEMO="$screen" "$bin" ${style[@]+"${style[@]}"} >"$log" 2>&1 &
    local pid=$!
    sleep 4
    # In front, so the window is drawn as the active one.
    osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $pid) to true" >/dev/null 2>&1 || true
    sleep 6
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "Cadence exited while showing '$screen'. Its output:" >&2
      tail -40 "$log" >&2
      return 1
    fi
    local rect=""
    [[ -x "$work/winrect" ]] && rect="$("$work/winrect" "$pid" 2>/dev/null || true)"
    if [[ -n "$rect" ]]; then
      screencapture -x -R "$rect" "$out/$name.png"
    else
      echo "window not found for '$screen'; taking the whole screen" >&2
      screencapture -x "$out/$name.png"
    fi
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    [[ -f "$out/$name.png" ]] && shrink "$out/$name.png" "$out/$name.jpg" && echo "Saved $out/$name.jpg"
  }

  local failed=0
  for screen in home songs downloads nowplaying lyrics queue equaliser; do
    shot "$screen" "mac-$screen" || failed=1
  done
  shot home mac-home-dark dark || failed=1
  shot downloads mac-downloads-dark dark || failed=1
  rm -rf "$work"
  return $failed
}

ios() {
  local built="$1" out="$2"
  [[ -d "$built" ]] || { echo "no app at $built" >&2; exit 1; }
  mkdir -p "$out"
  local work; work="$(mktemp -d)"
  # A simulator accepts a build signed "to run locally".
  local app="$work/Cadence.app"
  cp -R "$built" "$app"
  for extension in "$app"/PlugIns/*.appex; do
    [[ -d "$extension" ]] && codesign --force --sign - "$extension" >/dev/null 2>&1
  done
  codesign --force --sign - "$app" >/dev/null 2>&1

  local device
  device="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = [d for group in json.load(sys.stdin)["devices"].values() for d in group if d["name"].startswith("iPhone")]
plain = [d for d in devices if d["name"].replace("iPhone ", "").isdigit()]
pick = (plain or devices or [None])[-1]
print(pick["udid"] if pick else "")')"
  [[ -n "$device" ]] || { echo "no iPhone simulator is installed here" >&2; exit 1; }
  echo "Simulator: $device"
  xcrun simctl boot "$device" 2>/dev/null
  xcrun simctl bootstatus "$device" -b >/dev/null
  xcrun simctl install "$device" "$app" || exit 1
  local id; id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"

  shot() { # shot <screen> <name>
    SIMCTL_CHILD_CADENCE_DEMO="$1" xcrun simctl launch "$device" "$id" >/dev/null || return 1
    sleep 14
    xcrun simctl io "$device" screenshot "$out/$2.png" >/dev/null 2>&1
    xcrun simctl terminate "$device" "$id" >/dev/null 2>&1
    [[ -f "$out/$2.png" ]] && shrink "$out/$2.png" "$out/$2.jpg" 1500 && echo "Saved $out/$2.jpg"
  }

  local failed=0
  for screen in home library nowplaying lyrics queue equaliser; do
    shot "$screen" "iphone-$screen" || failed=1
  done
  xcrun simctl ui "$device" appearance dark
  shot home iphone-home-dark || failed=1
  xcrun simctl ui "$device" appearance light
  xcrun simctl shutdown "$device" 2>/dev/null
  rm -rf "$work"
  return $failed
}

print() {
  local out="$1"
  for picture in "$out"/*.jpg; do
    [[ -f "$picture" ]] || continue
    echo "=====SHOT $(basename "$picture")====="
    base64 -i "$picture" | fold -w 120
    echo "=====END====="
  done
}

case "$MODE" in
  mac) mac "${2:?path to Cadence.app}" "${3:?out folder}" ;;
  ios) ios "${2:?path to Cadence.app}" "${3:?out folder}" ;;
  print) print "${2:?folder}" ;;
  *) echo "unknown mode $MODE" >&2; exit 1 ;;
esac
