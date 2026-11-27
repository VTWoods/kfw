#!/bin/sh
# coinstall-test.sh: two dual-Qt Kobo.tgz NickelHook mods installed together on
# firmware 4.x and 6.x, verified across reboot and independent uninstall.
#
# Two mods can collide through shared Qt plugin keys, hook chains, or uninstall
# cleanup. For each firmware in FIRMWARES, this script runs:
#
#   1. Boot the firmware with <pkg1>. Verify it loads with no failsafe file.
#   2. Copy <pkg2> to /mnt/onboard/.kobo/Kobo.tgz and reboot. Verify both mods
#      are present, no failsafe rollback happened, and Nickel stays running.
#   3. Reboot without changes. Verify both mods survive a plain reboot.
#   4. Trigger <flag1> and reboot. Verify mod 1 uninstalls while mod 2 stays.
#   5. Trigger <flag2> and reboot. Verify mod 2 uninstalls and no plugins remain.
#
# Usage, from the kfw folder:
#
#   sh examples/coinstall-test.sh <pkg1 Kobo.tgz> <pkg2 Kobo.tgz> <flag1> <flag2>
#
# <flag1> and <flag2> are paths relative to /mnt/onboard:
#   - Prefix with "!" for a must-exist flag (deleted to uninstall), for example
#     "!.adds/nickeldbus" or "!.adds/nickelsync/uninstall".
#   - Omit "!" for a create-to-uninstall flag (created to uninstall), for
#     example ".adds/nm/uninstall".
#
# Environment: KFW (default ./kfw), ID (default coinstall-test), FIRMWARES
# (default "4.46.23852 6.0.279225"; FW=<ver> selects a single firmware), WAIT
# (default "done init"), TIME (default 5m), and FAT=1 for a FAT32 user
# partition as on a device.
set -u
# Git Bash turns an argument such as /mnt/onboard/x into a Windows path for kfw.exe.
export MSYS_NO_PATHCONV=1

if [ $# -lt 4 ]; then
    echo "usage: sh examples/coinstall-test.sh <pkg1.tgz> <pkg2.tgz> <flag1> <flag2>" >&2
    exit 2
fi

PKG1=$1 PKG2=$2 FLAG1=$3 FLAG2=$4
KFW=${KFW:-./kfw}
ID=${ID:-coinstall-test}
FIRMWARES=${FIRMWARES:-${FW:-"4.46.23852 6.0.279225"}}
WAIT=${WAIT:-"done init"}
TIME=${TIME:-5m}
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

check() { # check <name> <command>: PASS if the command succeeds
    if sh -c "$2" >/dev/null 2>&1; then
        echo "PASS: $1"
    else
        echo "FAIL: $1"
        fails=$((fails + 1))
    fi
}

trigger_uninstall() { # trigger_uninstall <vmid> <flag-spec>
    vmid=$1 spec=$2
    case $spec in
        !*)
            path="/mnt/onboard/${spec#!}"
            $KFW vm exec "$vmid" "rm -f '$path'"
            ;;
        *)
            path="/mnt/onboard/$spec"
            dir=$(dirname "$path")
            $KFW vm exec "$vmid" "mkdir -p '$dir' && touch '$path'"
            ;;
    esac
}

check_no_failsafe() { # check_no_failsafe <label> <vmid>
    if $KFW vm exec "$2" 'test -z "$(ls /usr/local/Kobo/*.failsafe /usr/local/Kobo/imageformats/*.failsafe 2>/dev/null)"' >/dev/null 2>&1; then
        echo "PASS: $1"
    else
        echo "FAIL: $1"
        fails=$((fails + 1))
    fi
}

for fw in $FIRMWARES; do
    vmid="${ID}-${fw}"
    echo "==== Firmware $fw ($vmid) ===="
    $KFW vm stop "$vmid" >/dev/null 2>&1
    active_vmid=$vmid

    echo "== 1. install pkg1 on $fw"
    if ! $KFW vm start -fw "$fw" -name "$vmid" $FATFLAG -pkg "$PKG1" -wait "$WAIT" -time "$TIME"; then
        echo "FAIL: [$fw] start with pkg1"
        fails=$((fails + 1))
        cleanup
        continue
    fi
    pkg1_count=$($KFW vm exec "$vmid" 'ls -1 /usr/local/Kobo/imageformats/*.so 2>/dev/null | wc -l' | tr -d ' \r\n')
    check "[$fw] pkg1 installed plugin(s)" "test '${pkg1_count:-0}' -ge 1"
    check_no_failsafe "[$fw] no failsafe after pkg1" "$vmid"
    check "[$fw] no uninstall on pkg1 boot" "! $KFW vm logs '$vmid' | grep -q uninstalling"

    echo "== 2. co-install pkg2 and reboot on $fw"
    $KFW vm cp "$PKG2" "$vmid:/mnt/onboard/.kobo/Kobo.tgz"
    $KFW vm reboot "$vmid" -wait "$WAIT" -time "$TIME"
    both_count=$($KFW vm exec "$vmid" 'ls -1 /usr/local/Kobo/imageformats/*.so 2>/dev/null | wc -l' | tr -d ' \r\n')
    check "[$fw] Kobo.tgz consumed from .kobo" "$KFW vm exec '$vmid' 'test ! -f /mnt/onboard/.kobo/Kobo.tgz'"
    check "[$fw] both mods present in imageformats" "test '${both_count:-0}' -gt '${pkg1_count:-0}'"
    check_no_failsafe "[$fw] no failsafe after co-install" "$vmid"
    check "[$fw] no uninstall after co-install" "! $KFW vm logs '$vmid' | grep -q uninstalling"
    check "[$fw] Nickel running after co-install" "$KFW vm exec '$vmid' 'ps | grep -q [n]ickel'"

    echo "== 3. plain reboot persistence on $fw"
    $KFW vm reboot "$vmid" -wait "$WAIT" -time "$TIME"
    reboot_count=$($KFW vm exec "$vmid" 'ls -1 /usr/local/Kobo/imageformats/*.so 2>/dev/null | wc -l' | tr -d ' \r\n')
    check "[$fw] plugin count unchanged after reboot" "test '${reboot_count:-0}' = '${both_count:-0}'"
    check_no_failsafe "[$fw] no failsafe after reboot" "$vmid"
    check "[$fw] Nickel running after reboot" "$KFW vm exec '$vmid' 'ps | grep -q [n]ickel'"

    echo "== 4. uninstall mod 1 ($FLAG1) on $fw"
    trigger_uninstall "$vmid" "$FLAG1"
    $KFW vm reboot "$vmid" -wait "uninstalling" -time "$TIME"
    after1_count=$($KFW vm exec "$vmid" 'ls -1 /usr/local/Kobo/imageformats/*.so 2>/dev/null | wc -l' | tr -d ' \r\n')
    check "[$fw] mod 1 logged uninstalling" "$KFW vm logs '$vmid' | grep -q uninstalling"
    check "[$fw] mod 1 removed while mod 2 stays" "test '${after1_count:-0}' -ge 1 && test '${after1_count:-0}' -lt '${both_count:-0}'"
    check_no_failsafe "[$fw] no failsafe after mod 1 uninstall" "$vmid"
    check "[$fw] Nickel running after mod 1 uninstall" "$KFW vm exec '$vmid' 'ps | grep -q [n]ickel'"

    echo "== 5. uninstall mod 2 ($FLAG2) on $fw"
    trigger_uninstall "$vmid" "$FLAG2"
    $KFW vm reboot "$vmid" -wait "uninstalling" -time "$TIME"
    after2_count=$($KFW vm exec "$vmid" 'ls -1 /usr/local/Kobo/imageformats/*.so 2>/dev/null | wc -l' | tr -d ' \r\n')
    check "[$fw] mod 2 logged uninstalling" "$KFW vm logs '$vmid' | grep -q uninstalling"
    check "[$fw] no plugins remain after both uninstalls" "test '${after2_count:-0}' = 0"
    check_no_failsafe "[$fw] no failsafe after mod 2 uninstall" "$vmid"
    check "[$fw] Nickel running after mod 2 uninstall" "$KFW vm exec '$vmid' 'ps | grep -q [n]ickel'"

    cleanup
done

echo "$fails failed checks"
[ "$fails" = 0 ]
