#!/bin/sh
# Field fixes for a USB modem that re-enumerates (FM650-CN on MangoPi M28C).
# These are structural guards: the behaviours were validated on hardware on
# 2026-12-06 and this test stops them from being silently removed later.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
REPO=$(CDPATH= cd -- "$ROOT/../.." && pwd)
DIAL="$ROOT/files/usr/share/qmodem/modem_dial.sh"
SCAND="$REPO/application/modem_scan/src/modem_scand.c"
HOTPLUG="$ROOT/files/etc/hotplug.d/usb/20-modem-usb"
SQWHOOK="$ROOT/files/etc/hotplug.d/net/30-qmodem-sqm"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail=0

check()
{
    if grep -Fq "$2" "$1"; then
        echo "PASS: $3"
    else
        echo "FAIL: $3"
        fail=1
    fi
}

check_absent()
{
    if grep -Fq "$2" "$1"; then
        echo "FAIL: $3"
        fail=1
    else
        echo "PASS: $3"
    fi
}

# A1: after 4 bad AT responses the dial worker refreshes the re-enumeration
# sensitive fields and retries on the new endpoint.
check "$DIAL" 'reload_runtime_config()' 'the dial worker has a runtime config reload helper'
check "$DIAL" 'config_get at_port $modem_config at_port' 'the reload re-reads at_port from UCI'
check "$DIAL" 'driver=$(get_driver)' 'the reload re-detects the data driver'
check "$DIAL" 'reload_runtime_config' 'the reload is wired into the monitor loop'

dial_monitor_body()
{
    awk '/^at_dial_monitor\(\)/{f=1} f{print} f&&/^}$/{exit}' "$DIAL"
}

if dial_monitor_body | grep -A 12 -- '-1)' | grep -q 'reload_runtime_config'; then
    echo 'PASS: the reload runs on the unparseable-response branch'
else
    echo 'FAIL: the reload runs on the unparseable-response branch'
    fail=1
fi

if dial_monitor_body | grep -A 2 'reload_runtime_config' | grep -q '\[ -c "\$at_port" \]'; then
    echo 'PASS: dialing is skipped while the new AT endpoint does not exist yet'
else
    echo 'FAIL: dialing is skipped while the new AT endpoint does not exist yet'
    fail=1
fi

# The reload must stay cheap: update_config() runs update_sim_slot(), which
# issues AT commands on the very port that is being recovered.
if dial_monitor_body | grep -q '^ *update_config$'; then
    echo 'FAIL: the reload must not call the full update_config()'
    fail=1
else
    echo 'PASS: the reload does not call the full update_config()'
fi

# A2: the APN the module was provisioned with is adopted instead of being wiped
# by an AT+CGDCONT without an APN.
check "$DIAL" 'parse_cgdcont_apn()' 'the dial worker can parse AT+CGDCONT? output'
check "$DIAL" 'read_module_apn' 'the dial worker reads the module APN when UCI has none'

# Unisoc answers ERROR to the documented AT+GTRNDIS=0,<cid> disconnect, so the
# dialer must fall back to the 3GPP deactivation.
check "$DIAL" 'cmd_cgact_set' 'the dialer falls back to AT+CGACT for the hang'
check "$ROOT/files/usr/share/qmodem/cmds/generic.sh" 'cmd_cgdcont_query()' 'a cmd wrapper exists for AT+CGDCONT?'
check "$ROOT/files/usr/share/qmodem/cmds/generic.sh" 'cmd_cgact_set()' 'a cmd wrapper exists for AT+CGACT='

# Functional check of the APN parser with a captured AT+CGDCONT? response.
awk '/^parse_cgdcont_apn\(\)/{f=1} f{print} f&&/^}$/{exit}' "$DIAL" > "$TMP/parse.sh"
# shellcheck disable=SC1090
. "$TMP/parse.sh"

fixture='+CGDCONT: 1,"IPV4V6","ctnet","10.38.237.37",0,0,0,0
+CGDCONT: 2,"IPV4V6","","0.0.0.0",0,0,0,0
OK'

got=$(printf '%s\n' "$fixture" | tr -d '\r' | parse_cgdcont_apn 1)
[ "$got" = "ctnet" ] && echo 'PASS: the APN parser returns the provisioned APN' || { echo "FAIL: the APN parser returned '$got'"; fail=1; }

got=$(printf '%s\n' "$fixture" | tr -d '\r' | parse_cgdcont_apn 2)
[ -z "$got" ] && echo 'PASS: an empty APN stays empty' || { echo "FAIL: an empty APN produced '$got'"; fail=1; }

got=$(printf '%s\n' "$fixture" | tr -d '\r' | parse_cgdcont_apn 7)
[ -z "$got" ] && echo 'PASS: a missing cid yields nothing' || { echo "FAIL: a missing cid produced '$got'"; fail=1; }

# The Unisoc disconnect must deactivate the PDP. AT+GTRNDIS=<nat>,<cid> only
# toggles NAT (AT+GTRNDIS=? answers (0,1),(1-6)), so AT+GTRNDIS=0,<cid> used to
# disable NAT and leave the data session up.
hang_unisoc_branch()
{
    awk '/^ecm_hang\(\)/{f=1} f{print} f&&/^}$/{exit}' "$DIAL" \
        | awk '/"fibocom"/{f=1} f&&/"unisoc"/{u=1} u{print} u&&/;;/{exit}'
}

if hang_unisoc_branch | grep -q 'AT+CGACT=0'; then
    echo 'PASS: the Unisoc hang deactivates the PDP with AT+CGACT'
else
    echo 'FAIL: the Unisoc hang deactivates the PDP with AT+CGACT'
    fail=1
fi

if hang_unisoc_branch | sed '/^[[:space:]]*#/d' | grep -q 'AT+GTRNDIS=0'; then
    echo 'FAIL: the Unisoc hang must not rely on AT+GTRNDIS=0 (NAT toggle, not disconnect)'
    fail=1
else
    echo 'PASS: the Unisoc hang does not use the NAT toggle as a disconnect'
fi

# The Unisoc USB mode table must match AT+GTUSBMODE=? which answers (34-45).
for f in "$ROOT/files/usr/share/qmodem/at_commands_zh.json" "$ROOT/files/usr/share/qmodem/at_commands_en.json"; do
    for m in 34 36 38 40; do
        if grep -Fq "AT+GTUSBMODE=$m" "$f"; then :; else
            echo "FAIL: $(basename "$f") is missing AT+GTUSBMODE=$m"; fail=1
        fi
    done
done
grep -Fq 'AT+GTUSBMODE=34' "$ROOT/files/usr/share/qmodem/at_commands_zh.json" \
    && echo 'PASS: the Unisoc mode table carries the hardware-validated values'

# A3: modem_scand retries for a wall clock budget with backoff.
check "$SCAND" 'time_t deadline;' 'the scan event carries a retry deadline'
check "$SCAND" 'add_retry_window' 'the retry window is configurable'
check "$SCAND" 'budget_left=' 'retries report the remaining budget'
check "$SCAND" 'delay *= 2' 'retries back off exponentially'

# A4: hubs and interface nodes never reach the scanner.
check "$HOTPLUG" 'usb[0-9]*) exit 0' 'root hubs are ignored'
check "$HOTPLUG" '*:*) exit 0' 'interface nodes are ignored'
check "$HOTPLUG" 'bDeviceClass' 'hubs are filtered by device class'

# SQM must be re-applied only when the shaper is really missing.
check "$SQWHOOK" 'tc qdisc show dev' 'the SQM hook inspects the live qdisc'
check "$SQWHOOK" 'cake|fq_codel|htb' 'the SQM hook treats an existing shaper as healthy'
check_absent "$SQWHOOK" 'SQM_IFB' 'the SQM hook does not restart on its own ifb devices'

[ "$fail" -eq 0 ] || { echo 'runtime recovery tests FAILED'; exit 1; }
echo 'runtime recovery tests passed'
