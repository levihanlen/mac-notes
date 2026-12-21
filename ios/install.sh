#!/bin/zsh
# Builds note and installs it on Levi's iPhone, over a cable or wifi, whichever is
# there. First-time steps are in the README.
#
#   ios/install.sh            build and install
#   ios/install.sh --check    only say whether the phone can be reached
set -eu
cd "$(dirname "$0")"

LOG=build/install.log
mkdir -p build

stop() { print -u2 "\n$1"; exit 1 }

# ---- Find the phone ----

# The iPhones this Mac knows, one a line: udid, pairing, connection, transport, developer
# mode, name. Simulators are listed too, so they're left out.
phones() {
    xcrun devicectl list devices --json-output build/devices.json >/dev/null 2>&1 || true
    /usr/bin/python3 -I - build/devices.json <<'PY'
import json, sys
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except (OSError, ValueError, KeyError):
    devices = []
for device in devices:
    # Older versions of devicectl say the same things under other names.
    new, old = device.get("properties", {}), device
    hardware = new.get("hardware") or old.get("hardwareProperties", {})
    connection = new.get("connection") or old.get("connectionProperties", {})
    state = {**old.get("deviceProperties", {}), **new.get("state", {})}
    if hardware.get("deviceType") != "iPhone" or hardware.get("reality") == "simulated":
        continue
    print("\t".join(str(v or "unknown") for v in (
        hardware.get("udid"), connection.get("pairingState"),
        connection.get("state") or connection.get("tunnelState"),
        connection.get("transportType"), state.get("developerModeStatus"), state.get("name"))))
PY
}

# A phone on wifi can be listed and still be out of reach, so ask it something.
reaches() { xcrun devicectl device info details --device "$1" --timeout 15 --quiet >/dev/null 2>&1 }

print "looking for the phone…"
FOUND=()
for try in 1 2 3; do
    LIST=$(phones)
    for line in ${(f)LIST}; do
        FOUND=("${(@ps:\t:)line}")
        if [[ $FOUND[2] != unpaired ]] && reaches $FOUND[1]; then break 2; fi
        FOUND[3]=unreachable
    done
    sleep 2
done

(( $#FOUND )) || stop "no iPhone found, and this Mac has never paired with one.
Plug it in with a cable, unlock it, tap Trust on it, then run this again."
UDID=$FOUND[1] PAIRING=$FOUND[2] REACH=$FOUND[3] TRANSPORT=$FOUND[4] DEVMODE=$FOUND[5] NAME=$FOUND[6]

[[ $PAIRING != unpaired ]] || stop "found $NAME, but it hasn't trusted this Mac.
Plug it in, unlock it, tap Trust on it, then run this again."
[[ $DEVMODE != disabled ]] || stop "found $NAME, but Developer Mode is off.
On the phone: Settings → Privacy & Security → Developer Mode → on. It restarts. Then run this again."
[[ $REACH != unreachable ]] || stop "this Mac knows $NAME but can't reach it.
Unlock the phone, and check it and the Mac are on the same wifi. College wifi often stops
devices seeing each other, and then only the cable works: plug it in and run this again."

print "found $NAME ($([[ $TRANSPORT == wired ]] && print cable || print wifi))."
[[ ${1:-} != --check ]] || exit 0

# ---- Build and sign ----

command -v xcodegen >/dev/null || stop "xcodegen is missing: brew install xcodegen"
xcodegen --quiet

print "building. if this sits for minutes, look at the Mac's screen: macOS may be asking to
use the signing key. type the Mac's password and click Always Allow."
if ! xcodebuild -project Note.xcodeproj -scheme Note -configuration Release \
    -destination "id=$UDID" -destination-timeout 60 -derivedDataPath build \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration build >$LOG 2>&1; then
    grep -E "error:|errSec" $LOG | sort -u | head -10 >&2 || true
    if grep -qE "No Accounts|No signing certificate|No profiles for|requires a development team|session has expired|Unable to log in" $LOG; then
        stop "Xcode couldn't sign it. Open Xcode → Settings → Accounts, sign in with the Apple ID
that's on the developer team (9LWJM2QQFF), then run this again."
    elif grep -qE "errSecInternalComponent|User interaction is not allowed" $LOG; then
        stop "macOS wouldn't let the build use the signing key. Log in on the Mac's own screen, run
this in Terminal there, and click Always Allow. After that it works from anywhere."
    elif grep -qiE "device is locked|unlock .* to continue" $LOG; then
        stop "the phone is locked. Unlock it and run this again."
    fi
    stop "the build failed. The whole log: $PWD/$LOG"
fi
APP=build/Build/Products/Release-iphoneos/Note.app

# ---- Install ----

print "installing…"
xcrun devicectl device install app --device "$UDID" "$APP" >>$LOG 2>&1 || {
    tail -5 $LOG >&2
    stop "the build is fine but installing it failed. Unlock the phone and run this again, or use
the cable. The whole log: $PWD/$LOG"
}

if xcrun devicectl device process launch --device "$UDID" com.levihanlen.notes >>$LOG 2>&1; then
    print "installed, and open on the phone."
else
    print "installed. unlock the phone and open note."
fi

security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null | /usr/bin/python3 -I -c '
import plistlib, sys
print("it runs until", plistlib.loads(sys.stdin.buffer.read())["ExpirationDate"].strftime("%Y-%m-%d") + ". installing again renews it.")' 2>/dev/null || true
