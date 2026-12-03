#!/bin/zsh
# Replaces the installed Mac agent with a new build, checks it, and rolls back if anything fails
# (M4-DESIGN §13 R1). Meant for updating the agent while the owner is away from the Mac.
#
#   scripts/deploy-agent.sh                 build Debug from this checkout and deploy it
#   scripts/deploy-agent.sh --app PATH      deploy an already built MacAgent.app
#   scripts/deploy-agent.sh --rollback      put MacAgent-previous.app back and relaunch it
#   RD_DEPLOY_FORCE_FAIL=1 scripts/...      deploy, then fail the checks on purpose (tests the rollback)
#
# Checks after launch (all within RD_DEPLOY_TIMEOUT seconds, default 30):
#   - the process is running
#   - connections.log has a "listening" event written after launch (proves the Keychain identity loads
#     and the listener bound a Tailscale address); skipped when Listening was off before the deploy
#   - selftest.log has a RESULT line with frames > 0 written after launch (proves Screen Recording
#     still works; the agent is launched with -rd.selfTest, which runs over loopback port 7302)
# It refuses to deploy while a viewer is connected, and never deploys a build signed differently.

set -euo pipefail

INSTALL="$HOME/Applications/MacAgent.app"
PREVIOUS="$HOME/Applications/MacAgent-previous.app"
FAILED="$HOME/Applications/MacAgent-failed.app"
BUNDLE_ID="com.malcomjones.remotedesktop.agent"
SUPPORT="$HOME/Library/Application Support/RemoteDesktopAgent"
CONNECTIONS="$SUPPORT/connections.log"
SELFTEST="$SUPPORT/selftest.log"
TIMEOUT="${RD_DEPLOY_TIMEOUT:-30}"
ROOT="${0:A:h:h}"

say() { print -r -- "deploy-agent: $*"; }
die() { say "$*"; exit 1; }

agent_pid() { pgrep -f "$INSTALL/Contents/MacOS/MacAgent" | head -1 || true; }

stop_agent() {
    local pid
    pid=$(agent_pid)
    [[ -z "$pid" ]] && return 0
    kill -TERM "$pid" 2>/dev/null || true
    for _ in {1..50}; do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.1
    done
    kill -KILL "$pid" 2>/dev/null || true
    sleep 0.5
}

# Prints "yes" if the connection log's last session has started and not ended.
viewer_connected() {
    [[ -f "$CONNECTIONS" ]] || { print no; return; }
    python3 -I - "$CONNECTIONS" <<'EOF'
import json, sys
open_sessions = 0
for line in open(sys.argv[1]):
    try:
        event = json.loads(line)["event"]
    except Exception:
        continue
    if "sessionStarted" in event: open_sessions += 1
    elif "sessionEnded" in event: open_sessions = max(0, open_sessions - 1)
    elif "listening" in event: open_sessions = 0
print("yes" if open_sessions > 0 else "no")
EOF
}

was_listening() { [[ "$(defaults read "$BUNDLE_ID" rd.listening 2>/dev/null || print 0)" == "1" ]]; }

designated_requirement() { codesign -dr - "$1" 2>&1 | sed -n 's/^designated => //p'; }

# Byte size of `file` now (0 if missing); `lines_since` prints only what was appended after it.
mark() { [[ -f "$1" ]] && stat -f %z "$1" || print 0; }
lines_since() {
    local file=$1 offset=$2
    [[ -f "$file" ]] || return 0
    tail -c +$(( offset + 1 )) "$file"
}

launch() { open -n "$INSTALL" --args -rd.selfTest YES; }

# Waits for the checks. Returns 0 when all pass.
verify() {
    local conn_mark=$1 test_mark=$2 expect_listening=$3 force_fail=${4:-0} deadline=$(( SECONDS + TIMEOUT ))
    local running=0 listening=0 selftest=0
    while (( SECONDS < deadline )); do
        [[ -n "$(agent_pid)" ]] && running=1 || running=0
        if (( expect_listening )) && lines_since "$CONNECTIONS" "$conn_mark" | grep -q '"listening"'; then listening=1; fi
        if lines_since "$SELFTEST" "$test_mark" | grep -Eq 'RESULT frames=[1-9]'; then selftest=1; fi
        if (( running && (listening || !expect_listening) && selftest )); then break; fi
        if lines_since "$SELFTEST" "$test_mark" | grep -q 'RESULT frames=0\|RESULT fail'; then break; fi
        sleep 1
    done
    say "checks: running=$running listening=$([[ $expect_listening == 1 ]] && print $listening || print skipped) selftest=$selftest"
    lines_since "$SELFTEST" "$test_mark" | grep RESULT | tail -1 | sed 's/^/deploy-agent:   /' || true
    if (( force_fail )); then say "RD_DEPLOY_FORCE_FAIL set: failing on purpose"; return 1; fi
    (( running && (listening || !expect_listening) && selftest ))
}

rollback() {
    [[ -d "$PREVIOUS" ]] || die "no $PREVIOUS to roll back to; the agent is NOT running a known-good build"
    say "rolling back to the previous build"
    stop_agent
    rm -rf "$FAILED"
    [[ -d "$INSTALL" ]] && mv "$INSTALL" "$FAILED"
    ditto "$PREVIOUS" "$INSTALL"
    local conn_mark test_mark
    conn_mark=$(mark "$CONNECTIONS"); test_mark=$(mark "$SELFTEST")
    launch
    if verify "$conn_mark" "$test_mark" "$1"; then
        say "rolled back; the previous build is running (the failed one is at $FAILED)"
    else
        die "ROLLBACK CHECKS FAILED too; the agent needs the owner at the Mac"
    fi
}

app=""
case "${1:-}" in
    --rollback)
        expect=0; was_listening && expect=1
        rollback $expect; exit 0 ;;
    --app) app=${2:?--app needs a path} ;;
    "") ;;
    *) die "unknown argument $1" ;;
esac

[[ "$(viewer_connected)" == "no" ]] || die "a viewer is connected; not deploying during a session"

if [[ -z "$app" ]]; then
    say "building MacAgent (Debug)"
    derived="$ROOT/build/deploy-agent"
    xcodebuild -quiet -project "$ROOT/Apps/MacAgent/MacAgent.xcodeproj" -scheme MacAgent \
        -configuration Debug -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" build >/dev/null 2>&1 \
        || die "the build failed; run xcodebuild yourself to see why"
    app="$derived/Build/Products/Debug/MacAgent.app"
fi
[[ -d "$app" ]] || die "no app at $app"

codesign --verify --deep --strict "$app" || die "the new build's signature doesn't verify"
new_req=$(designated_requirement "$app")
old_req=$(designated_requirement "$INSTALL")
[[ "$new_req" == "$old_req" ]] || die "the new build is signed differently (Screen Recording and Keychain access would break):
  installed: $old_req
  new:       $new_req"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == "$BUNDLE_ID" ]] \
    || die "the new build has a different bundle ID"

expect=0; was_listening && expect=1
[[ "$(viewer_connected)" == "no" ]] || die "a viewer connected while building; not deploying"

say "keeping the running build as $PREVIOUS"
rm -rf "$PREVIOUS"
ditto "$INSTALL" "$PREVIOUS"

stop_agent
rm -rf "$INSTALL"
ditto "$app" "$INSTALL"
conn_mark=$(mark "$CONNECTIONS"); test_mark=$(mark "$SELFTEST")
launch
say "launched the new build; checking (up to ${TIMEOUT}s)"
if verify "$conn_mark" "$test_mark" "$expect" "$([[ -n "${RD_DEPLOY_FORCE_FAIL:-}" ]] && print 1 || print 0)"; then
    say "deployed"
else
    rollback "$expect"
    exit 1
fi
