#!/bin/bash
# Simulator smoke test for CI: launch the app, install Kali with the app's own
# installer, boot it and run commands in its terminal. Drives the app through
# its simulator-only LR_SIM_SCRIPT workflow (see SimulatorWorkflow in
# app/LinuxRunner/ManagerView.swift), so no touches are synthesized.
#
#   tests/ci/sim-kali-smoke.sh <LinuxRunner.app built for iphonesimulator> [output dir]
#
# Evidence (screenshots, the app's trace log, command output read back from the
# guest filesystem) is written to the output directory. A simulator run is not
# a physical-device test: it shows that the build launches and that Kali's
# userland installs and executes under the interpreter.
set -uo pipefail

app=${1:?path to LinuxRunner.app built for the iOS Simulator}
out=${2:-build/sim-test}
install_timeout=${KALI_INSTALL_TIMEOUT:-1500}
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist") || exit 2
mkdir -p "$out"
summary="$out/summary.txt"
: > "$summary"
fails=0
note() { echo "$*" | tee -a "$summary"; }
pass() { note "PASS  $*"; }
fail() { note "FAIL  $*"; fails=$((fails + 1)); }

# Newest available iPhone simulator.
udid=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if ".iOS-" not in runtime:
        continue
    version = tuple(int(p) for p in runtime.rsplit("iOS-", 1)[1].split("-") if p.isdigit())
    for d in devices:
        if d.get("isAvailable") and d["name"].startswith("iPhone"):
            key = (version, "Pro" in d["name"], d["name"])
            if best is None or key > best[0]:
                best = (key, d["udid"], d["name"], runtime)
if best:
    sys.stderr.write("simulator: %s (%s)\n" % (best[2], best[3]))
    print(best[1])
' 2> "$out/simulator.txt")
cat "$out/simulator.txt" | tee -a "$summary"
if [ -z "$udid" ]; then
    fail "no available iPhone simulator"
    xcrun simctl list devices available > "$out/simctl-devices.txt" 2>&1
    exit 2
fi

xcrun simctl bootstatus "$udid" -b > "$out/boot.txt" 2>&1 || { fail "simulator did not boot"; exit 2; }
xcrun simctl install "$udid" "$app" || { fail "simctl install"; exit 2; }
pass "app installed in the simulator ($bundle)"

shot() { xcrun simctl io "$udid" screenshot "$out/$1.png" > /dev/null 2>&1 || note "note  screenshot $1 failed"; }
alive() { xcrun simctl spawn "$udid" launchctl list 2> /dev/null | grep -q "UIKitApplication:$bundle"; }
stop() { xcrun simctl terminate "$udid" "$bundle" > /dev/null 2>&1; sleep 3; }
# launch <LR_SIM_SCRIPT or ""> <LR_SIM_NO_SETUP: 1 or "">
launch() {
    (
        [ -n "$1" ] && export SIMCTL_CHILD_LR_SIM_SCRIPT="$1"
        [ -n "$2" ] && export SIMCTL_CHILD_LR_SIM_NO_SETUP="$2"
        xcrun simctl launch "$udid" "$bundle"
    ) >> "$out/launch.txt" 2>&1
}
trace_file() {
    local data
    data=$(xcrun simctl get_app_container "$udid" "$bundle" data 2> /dev/null) || return 1
    echo "$data/Documents/Diagnostics/open-desktop-trace.log"
}
trace_lines() { local f; f=$(trace_file) && [ -f "$f" ] && wc -l < "$f" | tr -d ' ' || echo 0; }
trace_since() { local f; f=$(trace_file) && [ -f "$f" ] && tail -n +$(($1 + 1)) "$f"; }

# 1. First launch: the first-run setup screen.
launch "" "" || fail "first launch"
sleep 25
shot 01-first-launch
if alive; then pass "app is running 25 s after its first launch"; else fail "app is not running 25 s after its first launch"; fi

# 2. Home screen without the setup sheet.
stop
launch "wait:8;report" 1 || fail "second launch"
sleep 20
shot 02-home
if alive; then pass "app is running on its home screen"; else fail "app is not running on its home screen"; fi

# 3. Kali: download, verify and import with the app's own installer.
stop
start=$(trace_lines)
launch "wait:6;install-kali" 1 || fail "launch for the Kali install"
waited=0
installed=""
while [ "$waited" -lt "$install_timeout" ]; do
    if trace_since "$start" | grep -q 'kali installed root='; then installed=yes; break; fi
    if ! alive; then note "note  app exited during the Kali install"; break; fi
    sleep 10
    waited=$((waited + 10))
    [ "$waited" = 60 ] && shot 03-kali-installing
done
shot 04-kali-installed
if [ -n "$installed" ]; then
    pass "Kali root filesystem downloaded, verified and imported (${waited}s)"
else
    fail "Kali install did not complete (${waited}s)"
fi

# 4. Boot Kali and run commands in its terminal. The output is redirected to a
#    file in the guest, then read back from the simulator's storage on the host.
if [ -n "$installed" ]; then
    stop
    launch "wait:45;terminal;wait:30;type:cat /etc/os-release > /var/tmp/kali-smoke.txt && uname -m >> /var/tmp/kali-smoke.txt && id >> /var/tmp/kali-smoke.txt && dpkg --print-architecture >> /var/tmp/kali-smoke.txt && apt-get --version >> /var/tmp/kali-smoke.txt && echo KALI_SMOKE_DONE >> /var/tmp/kali-smoke.txt;wait:20;type:cat /var/tmp/kali-smoke.txt;wait:10;report" 1 || fail "launch into Kali"
    devices="$HOME/Library/Developer/CoreSimulator/Devices/$udid/data/Containers"
    smoke=""
    waited=0
    while [ "$waited" -lt 300 ]; do
        sleep 10
        waited=$((waited + 10))
        [ "$waited" = 60 ] && shot 05-kali-booting
        smoke=$(find "$devices" -name kali-smoke.txt -path '*var/tmp*' 2> /dev/null | head -n 1)
        if [ -n "$smoke" ] && grep -q '^KALI_SMOKE_DONE$' "$smoke" 2> /dev/null; then break; fi
        if ! alive; then note "note  app exited while booting Kali"; break; fi
    done
    sleep 25
    shot 06-kali-terminal
    if alive; then pass "app is running with Kali booted"; else fail "app is not running after booting Kali"; fi
    if [ -n "$smoke" ]; then
        cp "$smoke" "$out/kali-smoke.txt"
        if grep -q '^ID=kali' "$out/kali-smoke.txt"; then pass "guest reports ID=kali in /etc/os-release"; else fail "guest /etc/os-release does not report ID=kali"; fi
        if grep -q '^aarch64$' "$out/kali-smoke.txt"; then pass "guest uname -m is aarch64"; else fail "guest uname -m is not aarch64"; fi
        if grep -q '^arm64$' "$out/kali-smoke.txt"; then pass "dpkg architecture is arm64"; else fail "dpkg architecture is not arm64"; fi
        if grep -q '^KALI_SMOKE_DONE$' "$out/kali-smoke.txt"; then pass "all terminal commands completed"; else fail "terminal commands did not all complete"; fi
    else
        fail "terminal command output not found in the guest filesystem"
    fi
fi

# Evidence.
stop
data=$(xcrun simctl get_app_container "$udid" "$bundle" data 2> /dev/null)
if [ -n "$data" ] && [ -d "$data/Documents/Diagnostics" ]; then
    mkdir -p "$out/diagnostics"
    cp -R "$data/Documents/Diagnostics/." "$out/diagnostics/" 2> /dev/null
fi
# Bounded: reading the simulator's log store can be slow.
perl -e 'alarm shift; exec @ARGV' 240 xcrun simctl spawn "$udid" log show --last 40m --style compact --predicate 'process == "LinuxRunner"' 2> /dev/null | tail -n 3000 > "$out/app-log-tail.txt"
crashes=$(ls "$HOME/Library/Logs/DiagnosticReports" 2> /dev/null | grep -i '^LinuxRunner' || true)
if [ -n "$crashes" ]; then
    mkdir -p "$out/crash-reports"
    for report in $crashes; do cp "$HOME/Library/Logs/DiagnosticReports/$report" "$out/crash-reports/" 2> /dev/null; done
    fail "crash report(s) written: $(echo "$crashes" | tr '\n' ' ')"
else
    pass "no crash reports"
fi

note "SIM_KALI_SMOKE $([ "$fails" = 0 ] && echo PASS || echo FAIL) failures=$fails"
[ "$fails" = 0 ]
