#!/bin/sh
# dbus-service-test.sh: verify a NickelHook mod that registers a system D-Bus
# service on firmware 4.x and 6.x inside kfw vm.
#
# On firmware 6.x, Kobo.tgz can only extract under /usr/local/Kobo, and
# dbus-daemon starts before Nickel with strict /etc/dbus-1/system.d policy
# enforcement. A D-Bus mod must self-provision its policy file and reload
# dbus-daemon (org.freedesktop.DBus.ReloadConfig or SIGHUP) before claiming
# its bus name. For each firmware in FIRMWARES, this script checks:
#
#   1. First boot with <Kobo.tgz>: optional policy file exists on disk,
#      <bus-name> is owned on the system bus (NameHasOwner == true), and
#      <method> (default Introspect) succeeds over dbus-send.
#   2. Optional CLI RPC command (CLI_CMD) succeeds inside kfw vm exec.
#   3. Plain reboot: <bus-name> ownership and <method> still succeed.
#
# Usage, from the kfw folder:
#
#   sh examples/dbus-service-test.sh <Kobo.tgz> <bus-name> <object-path> [method] [policy-file]
#
# Example:
#
#   CLI_CMD="qndb -m ndbVersion" \
#     sh examples/dbus-service-test.sh build/Kobo.tgz \
#       com.github.shermp.nickeldbus /nickeldbus \
#       com.github.shermp.nickeldbus.ndbVersion \
#       /etc/dbus-1/system.d/com-github-shermp-nickeldbus.conf
#
# Environment: KFW (default ./kfw), ID (default dbus-service-test), FIRMWARES
# (default "4.46.23852 6.0.279225"; FW=<ver> selects a single firmware), WAIT
# (default "done init"), TIME (default 5m), CLI_CMD (optional command run via
# kfw vm exec), and FAT=1 for a FAT32 user partition.
set -u
# Git Bash turns an argument such as /mnt/onboard/x into a Windows path for kfw.exe.
export MSYS_NO_PATHCONV=1

if [ $# -lt 3 ]; then
    echo "usage: sh examples/dbus-service-test.sh <Kobo.tgz> <bus-name> <object-path> [method] [policy-file]" >&2
    exit 2
fi

PKG=$1 BUS=$2 OBJ=$3
METHOD=${4:-org.freedesktop.DBus.Introspectable.Introspect}
POLICY=${5:-}
KFW=${KFW:-./kfw}
ID=${ID:-dbus-service-test}
FIRMWARES=${FIRMWARES:-${FW:-"4.46.23852 6.0.279225"}}
WAIT=${WAIT:-"done init"}
TIME=${TIME:-5m}
CLI_CMD=${CLI_CMD:-}
FATFLAG=
[ "${FAT:-0}" = 1 ] && FATFLAG=-fat

fails=0
active_vmid=
cleanup() {
    if [ -n "$active_vmid" ]; then
        $KFW vm stop "$active_vmid" >/dev/null 2>&1
        active_vmid=
    fi
}
trap cleanup EXIT INT TERM

check_exec() { # check_exec <label> <vmid> <cmd>: PASS if kfw vm exec succeeds
    if $KFW vm exec "$2" "$3" >/dev/null 2>&1; then
        echo "PASS: $1"
    else
        echo "FAIL: $1"
        fails=$((fails + 1))
    fi
}

check_bus_owned() { # check_bus_owned <label> <vmid>
    out=$($KFW vm exec "$2" "dbus-send --system --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner string:$BUS" 2>&1)
    if printf '%s\n' "$out" | grep -q 'boolean true'; then
        echo "PASS: $1"
    else
        echo "FAIL: $1 ($out)"
        fails=$((fails + 1))
    fi
}

check_dbus_method() { # check_dbus_method <label> <vmid>
    out=$($KFW vm exec "$2" "dbus-send --system --print-reply --dest=$BUS $OBJ $METHOD" 2>&1)
    rc=$?
    if [ "$rc" = 0 ] && [ -n "$out" ]; then
        echo "PASS: $1"
    else
        echo "FAIL: $1 (exit $rc: $out)"
        fails=$((fails + 1))
    fi
}

for fw in $FIRMWARES; do
    vmid="${ID}-${fw}"
    echo "==== Firmware $fw ($vmid) ===="
    $KFW vm stop "$vmid" >/dev/null 2>&1
    active_vmid=$vmid

    echo "== 1. first boot with $PKG on $fw"
    if ! $KFW vm start -fw "$fw" -name "$vmid" $FATFLAG -pkg "$PKG" -wait "$WAIT" -time "$TIME"; then
        echo "FAIL: [$fw] start with $PKG"
        fails=$((fails + 1))
        cleanup
        continue
    fi
    check_exec "[$fw] system dbus-daemon running" "$vmid" 'ps | grep -q [d]bus-daemon'
    if [ -n "$POLICY" ]; then
        check_exec "[$fw] D-Bus policy file provisioned ($POLICY)" "$vmid" "test -f '$POLICY'"
    fi
    check_bus_owned "[$fw] bus name $BUS owned on first boot" "$vmid"
    check_dbus_method "[$fw] D-Bus call $METHOD succeeds on first boot" "$vmid"
    if [ -n "$CLI_CMD" ]; then
        check_exec "[$fw] CLI RPC succeeds ($CLI_CMD)" "$vmid" "$CLI_CMD"
    fi

    echo "== 2. reboot persistence on $fw"
    $KFW vm reboot "$vmid" -wait "$WAIT" -time "$TIME"
    check_bus_owned "[$fw] bus name $BUS owned after reboot" "$vmid"
    check_dbus_method "[$fw] D-Bus call $METHOD succeeds after reboot" "$vmid"
    if [ -n "$CLI_CMD" ]; then
        check_exec "[$fw] CLI RPC succeeds after reboot" "$vmid" "$CLI_CMD"
    fi

    cleanup
done

echo "$fails failed checks"
[ "$fails" = 0 ]
