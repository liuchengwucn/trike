#!/bin/bash
# Product screenshots for the README and the App Store, with fixture data only.
#
# Usage (on the Mac, from the repository root):  bash tools/screenshots.sh [lang ...]
#   lang: en, zh-Hans, zh-Hant, ja, ko (default: en zh-Hans)
#
# What it does:
# - starts tools/rex-relay.py (ws://127.0.0.1:7297) and creates a session labelled "lumen" (after
#   the fixture project; the label shows in the app) on the local Rex: windows "tests", "repo" (a
#   split) and "server", in a throwaway git repo at /tmp/trike-shots/lumen with made-up commits.
#   Every pane runs a clean `zsh -f` (no rc files, a fixed prompt, a scratch HOME) and the screen
#   and scrollback are wiped before the fixture output, so no user name, host name or path from this
#   Mac shows up;
# - per language, sets the simulators' system language and a fixed status bar (9:41), and launches
#   the DEBUG build with DEBUG launch keys (App/Trike/Debug/DebugLaunch.swift).
#   TRIKE_DEBUG_SESSIONS keeps the app to the fixture session and leaves the saved hosts out, so
#   your own sessions and hosts never show;
# - saves docs/screenshots/<lang>/<device>-<n>.png (iphone-*: 6.9", 1320 x 2868; ipad-*: 13",
#   2064 x 2752, the App Store's required sizes). The iPad's status bar shows the date next to the
#   time and the simulator does not take a fixed date (see status_bar), so the date is painted over
#   with the bar's background; the PNGs carry no date or time chunks;
# - at the end (also on failure): destroys the session after checking its label, stops the relay,
#   and puts back each simulator's language, appearance and status bar (and shuts down the ones it
#   booted).
#
# Needs a DEBUG simulator build at $TRIKE_APP (default: the build in /tmp/trike-dd):
#   cd App && xcodegen generate && xcodebuild -scheme Trike \
#     -destination "generic/platform=iOS Simulator" -derivedDataPath /tmp/trike-dd build
# and the simulators TRIKE_SHOT_IPHONE (default "iPhone 17 Pro Max") and TRIKE_SHOT_IPAD (default
# "iPad Pro 13-inch (M5)"). It opens windows of its own session only (taking its panes over is fine
# there) and never touches any other session. Look at every image before committing it.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

# The fixture session's label. It must be one no real session uses: the run stops if a session
# with it exists, and destroys only the session it created (checking the label first).
LABEL=lumen
BUNDLE=com.liuchengwu.trike
PORT=7297
ENDPOINT=ws://127.0.0.1:$PORT
APP=${TRIKE_APP:-/tmp/trike-dd/Build/Products/Debug-iphonesimulator/Trike.app}
IPHONE=${TRIKE_SHOT_IPHONE:-iPhone 17 Pro Max}
IPAD=${TRIKE_SHOT_IPAD:-iPad Pro 13-inch (M5)}
HOST_NAME="Mac Studio"
# Seconds to let the app connect, load the lists and draw the terminals before a shot.
SETTLE=${TRIKE_SHOT_SETTLE:-10}
if [ $# -gt 0 ]; then LANGS=("$@"); else LANGS=(en zh-Hans); fi

[ -d "$APP" ] || { echo "error: no app at $APP; build it first (see the header)" >&2; exit 1; }
command -v magick >/dev/null || { echo "error: needs ImageMagick (brew install imagemagick)" >&2; exit 1; }

relay_pid=""
session_id=""
# Simulator state to put back. (bash 3.2: an empty array is expanded as ${a[@]+"${a[@]}"} under
# set -u.) saved: "device|appearance|languages|locale" (languages comma-separated; "-" for unset).
saved=()
booted=()
# A fixed path, since the home list shows a tab's folder; only this script uses the name.
work=/tmp/trike-shots

rex_call() { rex api call "$@"; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
sim_defaults() { xcrun simctl spawn "$1" defaults "${@:2}"; }

reboot() {  # reboot <device>: a language change takes effect after a reboot
  xcrun simctl shutdown "$1" 2>/dev/null || true
  xcrun simctl boot "$1"
  xcrun simctl bootstatus "$1" -b >/dev/null
}

set_language() {  # set_language <device> <languages, comma-separated, or -> <locale or ->
  if [ "$2" = "-" ]; then
    sim_defaults "$1" delete -g AppleLanguages 2>/dev/null || true
  else
    local langs
    IFS=, read -r -a langs <<< "$2"
    sim_defaults "$1" write -g AppleLanguages -array "${langs[@]}"
  fi
  if [ "$3" = "-" ]; then
    sim_defaults "$1" delete -g AppleLocale 2>/dev/null || true
  else
    sim_defaults "$1" write -g AppleLocale -string "$3"
  fi
}

cleanup() {
  set +e
  if [ -n "$session_id" ]; then
    # Destroy only a session that is ours: the ID must still carry our label.
    label=$(rex_call session.list | json "next((s.get('label','') for s in d['sessions'] if s['session_id']=='$session_id'), '')")
    if [ "$label" = "$LABEL" ]; then
      rex_call session.destroy "{\"session_id\":\"$session_id\"}" >/dev/null && echo "destroyed $LABEL"
    else
      echo "warning: session $session_id is no longer labelled $LABEL; left alone" >&2
    fi
  fi
  [ -n "$relay_pid" ] && kill "$relay_pid" 2>/dev/null && echo "relay stopped"
  for entry in ${saved[@]+"${saved[@]}"}; do
    IFS='|' read -r dev look langs locale <<< "$entry"
    xcrun simctl terminate "$dev" "$BUNDLE" 2>/dev/null
    xcrun simctl status_bar "$dev" clear 2>/dev/null
    xcrun simctl ui "$dev" appearance "$look" 2>/dev/null
    set_language "$dev" "$langs" "$locale"
    if [[ " ${booted[*]+"${booted[*]}"} " == *" $dev "* ]]; then
      xcrun simctl shutdown "$dev" 2>/dev/null
    else
      reboot "$dev"  # the language it had
    fi
    echo "restored $dev"
  done
  rm -rf "$work"
}
trap cleanup EXIT

# A session with this label left over from an interrupted run: stop rather than guess.
if rex_call session.list | json "any(s.get('label')=='$LABEL' for s in d['sessions'])" | grep -q True; then
  echo "error: a session labelled $LABEL already exists; destroy it first" >&2
  exit 1
fi

# --- the fixture repo ---------------------------------------------------------------------------
rm -rf "$work"
repo=$work/lumen
mkdir -p "$repo/scripts" "$repo/Sources/Lumen/Sync" "$work/home"
git -C "$repo" init -q -b main
commit() {  # commit <author> <date> <message> <file> <line>
  echo "$5" >> "$repo/$4"
  git -C "$repo" add -A
  GIT_AUTHOR_DATE="$2" GIT_COMMITTER_DATE="$2" \
    git -C "$repo" -c user.name="$1" -c user.email="dev@example.com" -c commit.gpgsign=false \
    commit -q -m "$3"
}
commit "Ada" "2026-12-06T10:12:00" "Initial notes model" Sources/Lumen/Note.swift "struct Note {}"
commit "Grace" "2026-12-07T15:40:00" "Note list with search" Sources/Lumen/NoteList.swift "struct NoteList {}"
commit "Ada" "2026-12-08T09:05:00" "Add offline queue" Sources/Lumen/Sync/Queue.swift "actor Queue {}"
commit "Linus" "2026-12-09T11:30:00" "Sync engine: merge remote edits" Sources/Lumen/Sync/SyncEngine.swift \
  "actor SyncEngine {"
commit "Grace" "2026-12-10T16:20:00" "Accent-insensitive search" Sources/Lumen/NoteList.swift "// folding"
git -C "$repo" checkout -q -b feature/offline-sync
commit "Ada" "2026-12-11T08:45:00" "Resolve title conflicts" Sources/Lumen/Sync/ConflictResolver.swift \
  "struct ConflictResolver {}"
commit "Linus" "2026-12-12T14:10:00" "Retry with backoff when offline" Sources/Lumen/Sync/Queue.swift "// backoff"
commit "Grace" "2026-12-13T09:30:00" "Tests for the conflict resolver" Tests.swift "// tests"
cat >> "$repo/Sources/Lumen/Sync/SyncEngine.swift" <<'EOF'
    func resume(after error: SyncError) async {
        guard case .tokenExpired = error else { return }
        try? await session.refresh()
        state = .syncing
    }
}
EOF

cat > "$repo/scripts/test.sh" <<'EOF'
#!/bin/sh
g='\033[32m' r='\033[31m' d='\033[2m' b='\033[1m' y='\033[33m' c='\033[36m' n='\033[0m'
printf "${g}lumen${n} ${d}(feature/offline-sync)${n} %% swift test\n"
printf "${d}Building for debugging...${n}\nBuild complete! (4.12s)\n"
printf "${c}◇${n} Test run started.\n"
for t in "Note round-trips through JSON" "Queue keeps order across restarts" "Queue retries with backoff" \
  "Sync merges remote edits" "Sync skips unchanged notes" "Conflict resolver keeps both titles" \
  "Conflict resolver prefers newer body" "Offline edits survive a crash" "Search ignores accents"; do
  printf "${g}✔${n} %s\n" "$t"
done
printf "${r}✘${n} Sync resumes after token expiry\n"
printf "  ${d}SyncEngineTests.swift:88${n}\n"
printf "  ${y}Expectation failed:${n} state == .syncing\n"
printf "${g}✔${n} Large notes stream in chunks\n"
printf "${r}✘${n} ${b}11 tests${n}, ${r}1 issue${n} ${d}(0.84 s)${n}\n"
EOF
cat > "$repo/scripts/serve.sh" <<'EOF'
#!/bin/sh
g='\033[32m' d='\033[2m' y='\033[33m' c='\033[36m' m='\033[35m' n='\033[0m'
printf "${g}lumen${n} ${d}(feature/offline-sync)${n} %% npm run dev\n\n"
printf "  ${m}VITE${n} v7.1.2  ready in ${c}412 ms${n}\n\n"
printf "  ${g}➜${n}  Local:   ${c}http://localhost:5173/${n}\n"
printf "  ${d}➜  Network: use --host to expose${n}\n\n"
for line in "10:21 GET /api/notes 200 4ms" "10:21 GET /api/notes/42 200 2ms" "10:23 PUT /api/notes/42 204 7ms" \
  "10:24 GET /api/sync 200 11ms" "10:26 POST /api/notes 201 9ms" "10:27 GET /api/search?q=café 200 6ms" \
  "10:28 GET /api/notes/7 200 2ms" "10:28 DELETE /api/notes/7 204 5ms"; do
  printf "${d}%s${n} ${g}info${n}  %s\n" "${line%% *}" "${line#* }"
done
printf "${d}10:29${n} ${y}warn${n}  slow query: updated_at (182ms)\n"
printf "${d}10:29${n} ${g}info${n}  hmr update /src/NoteList.tsx\n"
EOF
chmod +x "$repo/scripts/"*.sh

# --- the session ----------------------------------------------------------------------------------
shell() { echo "{\"block\":{\"flavor\":\"com.superlogical.terminal.shell\",\"options\":{\"cwd\":\"$repo\"}}}"; }
created=$(rex_call session.create "{\"label\":\"$LABEL\",\"initial_windows\":[
  {\"window_label\":\"tests\",\"layout\":$(shell)},
  {\"window_label\":\"repo\",\"layout\":{\"split\":{\"direction\":\"horizontal\",\"before\":$(shell),\"after\":$(shell)}}},
  {\"window_label\":\"server\",\"layout\":$(shell)}]}")
session_id=$(echo "$created" | json "d['session_id']")
window() { echo "$created" | json "d['initial_windows'][$1]['window_id']"; }
block() { echo "$created" | json "d['initial_windows'][$1]['block_ids'][$2]"; }
w_tests=$(window 0)
w_repo=$(window 1)
b_tests=$(block 0 0)
b_log=$(block 1 0)
b_diff=$(block 1 1)
b_serve=$(block 2 0)
echo "created $LABEL"

type_into() {  # type_into <block> <text>
  local args
  args=$(python3 -c 'import json,sys; print(json.dumps({"session_id":sys.argv[1],"block_id":sys.argv[2],"method":"write","args":{"data":sys.argv[3]}}))' \
    "$session_id" "$1" "$2")
  rex_call block.method "$args" >/dev/null
}
prompt='%F{green}lumen%f %F{8}(feature/offline-sync)%f %# '
clean="exec env -i HOME='$work/home' TERM=xterm-256color LANG=en_US.UTF-8 PATH=/opt/homebrew/bin:/usr/bin:/bin PS1='$prompt' zsh -f"$'\n'
# Sets the title, clears the screen and the scrollback (nothing typed before shows), and prints
# the prompt and the command as if typed.
wipe() { echo "printf '\\033]2;lumen\\007\\033[H\\033[2J\\033[3J\\033[32mlumen\\033[0m \\033[2m(feature/offline-sync)\\033[0m %% $1\\n'; "; }
sleep 2
for b in "$b_tests" "$b_log" "$b_diff" "$b_serve"; do type_into "$b" "$clean"; done
sleep 2
type_into "$b_tests" "printf '\\033]2;lumen\\007\\033[H\\033[2J\\033[3J'; scripts/test.sh"$'\n'
type_into "$b_log" "$(wipe "git log --graph")git --no-pager log --graph --oneline --decorate --color=always --all; git status -sb"$'\n'
type_into "$b_diff" "$(wipe "git diff")git --no-pager diff --color=always"$'\n'
type_into "$b_serve" "printf '\\033]2;lumen\\007\\033[H\\033[2J\\033[3J'; scripts/serve.sh"$'\n'
sleep 1

# --- the relay and the simulators -------------------------------------------------------------
python3 tools/rex-relay.py "$PORT" 2>/dev/null &
relay_pid=$!
disown "$relay_pid" 2>/dev/null || true  # no "Terminated" line when cleanup stops it
sleep 1

locale_of() {
  case $1 in
    en) echo en_US ;; zh-Hans) echo zh_CN ;; zh-Hant) echo zh_TW ;; ja) echo ja_JP ;; ko) echo ko_KR ;;
    *) echo "error: unknown language $1" >&2; exit 1 ;;
  esac
}
for lang in "${LANGS[@]}"; do locale_of "$lang" >/dev/null; done

prepare() {  # prepare <device>: boots it, records what to put back, installs the app
  local state langs locale
  state=$(xcrun simctl list devices | grep -F "    $1 (" | head -1 || true)
  [ -n "$state" ] || { echo "error: no simulator named \"$1\" (see the header)" >&2; exit 1; }
  if ! echo "$state" | grep -q Booted; then
    booted+=("$1")
    xcrun simctl boot "$1"
  fi
  xcrun simctl bootstatus "$1" -b >/dev/null
  langs=$(sim_defaults "$1" read -g AppleLanguages 2>/dev/null | python3 -c '
import sys
items = [l.strip().strip(",").strip("\"") for l in sys.stdin.read().strip().strip("()").splitlines()]
print(",".join(i for i in items if i) or "-")') || langs=-
  locale=$(sim_defaults "$1" read -g AppleLocale 2>/dev/null) || locale=-
  saved+=("$1|$(xcrun simctl ui "$1" appearance)|$langs|$locale")
  xcrun simctl install "$1" "$APP"
}

# A full ISO date is meant to fix the date too, but simctl takes it only with fractional seconds and
# an offset (the time shows in the Mac's time zone, hence the Mac's offset), and the iOS 26.3
# simulator still shows the real date on the iPad: hide_date paints that over.
status_bar() {
  local tz
  tz=$(date +%z)
  xcrun simctl status_bar "$1" override --time "2027-01-09T09:41:00.000${tz:0:3}:${tz:3:2}" \
    --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState charged --batteryLevel 100
}

# hide_date <png>: paints the iPad status bar's date (the words after the time, past the widest gap
# in the bar's top-left) over with the bar's background, and drops the PNG date and time chunks.
hide_date() {
  local box x0 x1 color
  box=$(magick "$1" -crop 1000x52+0+6 +repage -colorspace gray -depth 8 gray:- | python3 -c '
import sys
w, h = 1000, 52
px = sys.stdin.buffer.read()
bg = max(range(256), key=px.count)
ink = [any(abs(px[y * w + x] - bg) > 48 for y in range(h)) for x in range(w)]
cols = [x for x in range(w) if ink[x]]
gaps = [(b - a, a, b) for a, b in zip(cols, cols[1:]) if b - a > 1]
if gaps:
    _, _, start = max(gaps)
    print(start - 6, cols[-1] + 6)')
  if [ -z "$box" ]; then
    echo "warning: no date found in the status bar of $1" >&2
    return
  fi
  read -r x0 x1 <<< "$box"
  color=$(magick "$1" -format "%[pixel:p{$((x1 + 24)),32}]" info:)
  magick "$1" -fill "$color" -draw "rectangle $x0,6 $x1,57" \
    -define png:exclude-chunks=date,time,tEXt,zTXt,bKGD "$1"
}

dress() {  # dress <device> <lang>: the system language (after a reboot), dark, a clean status bar
  set_language "$1" "$2" "$(locale_of "$2")"
  reboot "$1"
  xcrun simctl ui "$1" appearance dark
  status_bar "$1"
}

# CoreSimulator sometimes shuts a device down while another one reboots: boot it again (its
# language and appearance are kept; the status bar override is not).
ensure_booted() {
  if ! xcrun simctl list devices | grep -F "    $1 (" | grep -q Booted; then
    echo "  ($1 was shut down; booting it again)"
    xcrun simctl bootstatus "$1" -b >/dev/null
    status_bar "$1"
  fi
}

voice_text() {
  case $1 in
    zh-Hans) echo "再跑一遍测试，修好那个失败的用例" ;;
    zh-Hant) echo "再跑一次測試，修好那個失敗的案例" ;;
    ja) echo "テストをもう一度実行して、失敗したケースを直して" ;;
    ko) echo "테스트를 다시 실행하고 실패한 케이스를 고쳐 줘" ;;
    *) echo "Run the tests again and fix the failing case" ;;
  esac
}

shot() {  # shot <device> <lang> <file> KEY=value ...   (keys without the TRIKE_ prefix)
  local dev=$1 lang=$2 file=$3
  shift 3
  local env=(SIMCTL_CHILD_TRIKE_ENDPOINT="$ENDPOINT" SIMCTL_CHILD_TRIKE_DEBUG_SESSIONS="$LABEL"
    SIMCTL_CHILD_TRIKE_DEBUG_HOST_NAME="$HOST_NAME")
  for kv in "$@"; do env+=("SIMCTL_CHILD_TRIKE_$kv"); done
  ensure_booted "$dev"
  env "${env[@]}" xcrun simctl launch --terminate-running-process "$dev" "$BUNDLE" \
    -AppleLanguages "($lang)" -AppleLocale "$(locale_of "$lang")" >/dev/null
  sleep "$SETTLE"
  mkdir -p "$(dirname "$file")"
  xcrun simctl io "$dev" screenshot --type=png "$file" >/dev/null 2>&1
  [ "$dev" = "$IPAD" ] && hide_date "$file"
  echo "  $file"
}

prepare "$IPHONE"
prepare "$IPAD"
open="OPEN_SESSION=$session_id"
for lang in "${LANGS[@]}"; do
  out=$ROOT/docs/screenshots/$lang
  echo "$lang:"
  dress "$IPHONE" "$lang"
  dress "$IPAD" "$lang"
  # iPhone 6.9": home, the key bar, hold to talk, a diff, discovery
  shot "$IPHONE" "$lang" "$out/iphone-1.png" DEBUG_SCREEN=home
  shot "$IPHONE" "$lang" "$out/iphone-2.png" "$open" OPEN_WINDOW="$w_tests" DEBUG_KEYBOARD=1 \
    DEBUG_KEYBAR=sticky
  shot "$IPHONE" "$lang" "$out/iphone-3.png" "$open" OPEN_WINDOW="$w_tests" DEBUG_KEYBOARD=none \
    DEBUG_VOICE=listening DEBUG_VOICE_TEXT="$(voice_text "$lang")"
  shot "$IPHONE" "$lang" "$out/iphone-4.png" DEBUG_SCREEN=diff DEBUG_CHANGES=staged,file=1
  shot "$IPHONE" "$lang" "$out/iphone-5.png" DEBUG_SCREEN=onboarding-4 DEBUG_DISCOVERY=many
  # iPad 13": a whole split window, the home beside the last tab (restored), changes, the tab grid
  shot "$IPAD" "$lang" "$out/ipad-1.png" "$open" OPEN_WINDOW="$w_repo" DEBUG_KEYBOARD=none
  shot "$IPAD" "$lang" "$out/ipad-2.png" DEBUG_KEYBOARD=none  # no screen key: the last tab reopens
  # The sidebar collapsed, so the sheet sits over the terminal alone (nothing peeks out beside it)
  shot "$IPAD" "$lang" "$out/ipad-3.png" DEBUG_SCREEN=changes DEBUG_SIDEBAR=hidden
  shot "$IPAD" "$lang" "$out/ipad-4.png" "$open" OPEN_WINDOW="$w_repo" DEBUG_SCREEN=tabgrid \
    DEBUG_KEYBOARD=none
done
