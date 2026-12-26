#!/bin/bash
# Plain iPhone (no hinge) screenshots: boot a regular iPhone simulator, install the app and, for each
# scene, launch it with the scene's arguments and capture the screen; scenes with video=1 also get a
# short screen recording from launch.
# Usage: ci/iphone-shots.sh build/App.app com.example.app out/ [scenes-file]
# Scenes file (from the app folder): one scene per line `name|video 0/1|launch args`; `video` may carry a
# capture delay in seconds for still shots that fade in slowly: `0:14` (default 6 s after launch).
set -uo pipefail
APP="$1"; BUNDLE="$2"; OUT="${3:-out}"; SCENES="${4:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$OUT"
# SIM_KIND: iphone (default) | small (the smallest iPhone this iOS runs on) | ipad13 | ipad11 (iPad Pro/Air 13" or 11"). Shots are named <kind>-<scene>.png.
KIND="${SIM_KIND:-iphone}"; PFX="$KIND"
log() { echo "[$(date +%T)] $*" | tee -a "$OUT/$PFX.log"; }
. "$ROOT/ci/bounded.sh"

if [ "$KIND" = small ]; then
  for t in iPhone-SE-3rd-generation iPhone-13-mini iPhone-12-mini iPhone-16e; do
    bounded 120 xcrun simctl create small-iphone "com.apple.CoreSimulator.SimDeviceType.$t" >/dev/null 2>&1 && { log "small: $t"; break; }
  done
fi

# A current regular iPhone on the newest iOS runtime (no Duo, no Plus/Max: the common size).
UDID="$(bounded 120 xcrun simctl list devices available -j | python3 -c '
import json,re,sys
d=json.load(sys.stdin)["devices"]
def ver(rt):
    m=re.search(r"iOS-(\d+)-(\d+)",rt); return (int(m.group(1)),int(m.group(2))) if m else (0,0)
kind=sys.argv[1]
def ok(n):
    if kind=="small": return n=="small-iphone"
    if kind=="iphone": return n.startswith("iPhone") and not re.search(r"Duo|Max|Plus|Air|SE|mini|Fold",n)
    return n.startswith("iPad") and (kind[4:]+"-inch") in n
c=[(ver(rt),("Pro" in x["name"]),x["name"],x["udid"]) for rt,xs in d.items() if "iOS" in rt for x in xs if ok(x["name"])]
c.sort(reverse=True)
print(c[0][3] if c else "")' "$KIND")"
[ -n "$UDID" ] || { log "no $KIND simulator on this image"; exit 2; }
NAME="$(bounded 120 xcrun simctl list devices -j | python3 -c "import json,sys;print(next(x['name'] for xs in json.load(sys.stdin)['devices'].values() for x in xs if x['udid']=='$UDID'))")"
log "$KIND simulator: $NAME"
. "$ROOT/ci/soft-keyboard.sh"; no_hw_keyboard "$UDID"
simctl boot "$UDID" 2>/dev/null; SIMCTL_LIMIT=600 simctl bootstatus "$UDID" -b >/dev/null
log "booted"
soft_keyboard_now "$UDID" 2>&1 | tee -a "$OUT/run.log"
# The keyboard's first-run "Slide to Type" sheet covers the keyboard in the commission shots: mark it seen.
for dom in com.apple.Preferences com.apple.keyboard.preferences; do
  bounded 60 xcrun simctl spawn "$UDID" defaults write "$dom" DidShowContinuousPathIntroduction -bool true >/dev/null 2>&1 || true
done
SIMCTL_LIMIT=300 simctl install "$UDID" "$APP"
# First launch after install is slow (white launch screen): warm the app up once, uncaptured.
simctl launch "$UDID" "$BUNDLE" >/dev/null; sleep 10
simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1

# Landscape scenes (`-orient landscape`): a headless simulator can't turn an app's interface (the
# Device Hub orientation event turned the display only, so the portrait window sat in the left third of
# a landscape picture; cdaf2c8). The device stays portrait, the app lays its landscape size out on a
# sideways canvas (Tiny Flips DemoLandscapeCanvas) and the capture is turned back here.
grab() {  # file
  for try in 1 2 3; do
    local rc=0
    bounded 120 xcrun simctl io "$UDID" screenshot "$1" >/dev/null 2>&1 || rc=$?
    [ "$rc" = 0 ] && [ -s "$1" ] && return 0
    # A hung capture is not retried: skip this scene and keep the run moving.
    [ "$rc" = 124 ] && { log "TIMEOUT screenshot $(basename "$1"): skipped"; rm -f "$1"; return 1; }
    log "screenshot $(basename "$1") failed (try $try)"; sleep 3
  done
}

scene() {  # name video args...
  local name="$1" video="${2%%:*}" wait=6
  case "$2" in *:*) wait="${2#*:}";; esac
  shift 2
  log "scene $name: $*"
  simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1
  local wide=0
  case " $* " in *" -orient landscape "*) wide=1;; esac
  # store shots (`-day YYYY-MM-DD`): status bar 9:41 on that day, full battery and signal (Apple's marketing look)
  local day; day="$(printf ' %s ' "$*" | sed -n 's/.* -day \([0-9-]*\) .*/\1/p')"
  if [ -n "$day" ]; then
    local sb=(--dataNetwork wifi --wifiMode active --wifiBars 3 --batteryState charged --batteryLevel 100) err
    err="$(bounded 60 xcrun simctl status_bar "$UDID" override --time "${day}T09:41:00Z" "${sb[@]}" 2>&1 >/dev/null)" || {
      log "status_bar ISO time failed ($name): $(printf %s "$err" | tail -n 2 | tr '\n' ' ' | cut -c1-200)"
      err="$(bounded 60 xcrun simctl status_bar "$UDID" override --time 9:41 2>&1 >/dev/null)" ||
        log "status_bar override failed ($name): $(printf %s "$err" | tail -n 2 | tr '\n' ' ' | cut -c1-200)"
    }
  fi
  local rec=""
  if [ "$video" = 1 ]; then
    xcrun simctl io "$UDID" recordVideo --codec h264 --force "$OUT/$PFX-$name.mp4" >/dev/null 2>&1 &
    rec=$!; sleep 2
  fi
  simctl launch "$UDID" "$BUNDLE" "$@" >/dev/null || log "launch failed: $name"
  if [ -n "$rec" ]; then
    sleep 10; stop_recorder "$rec"
  else
    sleep "$wait"
  fi
  grab "$OUT/$PFX-$name.png"
  [ "$wide" = 1 ] && [ -s "$OUT/$PFX-$name.png" ] && sips -r 270 "$OUT/$PFX-$name.png" >/dev/null
  # `-shot.home 1`: quit the app and shoot the home screen (the app icon)
  case " $* " in *" -shot.home 1 "*)
    simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1; sleep 4
    grab "$OUT/$PFX-$name-home.png";;
  esac
  return 0
}

# SHOT_LANGS (e.g. "en ru es de"): each scene once per language (-AppleLanguages/-AppleLocale); non-English shots
# are named iphone-<lang>-<scene>. SHOT_ONLY (comma list of scene names) limits the scenes; empty = all.
if [ -n "$SCENES" ] && [ -f "$SCENES" ]; then
  for lang in ${SHOT_LANGS:-en}; do
    case "$lang" in en) pre=""; extra="";; *) pre="$lang-"; region=$(echo "$lang" | tr a-z A-Z); [ "$lang" = en ] || extra="-AppleLanguages ($lang) -AppleLocale ${lang}_$region";; esac
    while IFS='|' read -r name video args; do
      case "$name" in ''|'#'*) continue;; esac
      if [ -n "${SHOT_ONLY:-}" ]; then case ",$SHOT_ONLY," in *",$name,"*) ;; *) continue;; esac; fi
      # shellcheck disable=SC2086
      scene "$pre$name" "$video" $args $extra < /dev/null
    done < "$SCENES"
  done
else
  scene app 0
fi
ls -la "$OUT" | grep "$PFX" | tee -a "$OUT/$PFX.log"
# The app's own errors (Logger subsystem = the executable name, AppIDs.logSubsystem) for scenes that render wrong on CI.
# Our own lines first and kept whole (system errors from AVFoundation/CoreVideo used to push them out of the cap).
bounded 120 xcrun simctl spawn "$UDID" log show --last 60m --style compact \
  --predicate "subsystem == \"$(basename "$APP" .app)\"" 2>/dev/null | tail -n 1500 > "$OUT/$PFX-app-log.txt" || true
echo "---- system errors in the $(basename "$APP" .app) process (last 300)" >> "$OUT/$PFX-app-log.txt"
bounded 120 xcrun simctl spawn "$UDID" log show --last 60m --style compact \
  --predicate "process == \"$(basename "$APP" .app)\" AND messageType == error AND subsystem != \"$(basename "$APP" .app)\"" 2>/dev/null \
  | tail -n 300 >> "$OUT/$PFX-app-log.txt" || true
simctl shutdown "$UDID" || true
