#!/bin/sh
# snmpd-uci.sh - Register the cellular metrics with OpenWrt's net-snmp via UCI.
#
# Run this ON THE X3000 (over SSH) AFTER copying cellular-stats.sh to
# /usr/bin/cellular-stats.sh and chmod +x.
#
# Why UCI `exec` (not raw snmpd.conf): OpenWrt regenerates snmpd.conf from UCI
# on every snmpd restart, so hand-edited snmpd.conf is lost. UCI `exec` sections
# are persistent and survive service restarts and config backups.
#
# Each metric gets a fixed enterprise OID under the net-snmp "playpen" arc
# .1.3.6.1.4.1.8072.2.<n> (safe for local/private use). net-snmp's extensible
# table then exposes the script's stdout at  <base>.<n>.101.1  as the value
# LibreNMS will poll. Exit code is at <base>.<n>.100.1.
#
# Idempotent: re-running clears prior 'cellular_*' exec sections first.

set -e

BASE=".1.3.6.1.4.1.8072.2"
SCRIPT="/usr/bin/cellular-stats.sh"

[ -x "$SCRIPT" ] || { echo "ERROR: $SCRIPT missing or not +x"; exit 1; }

# n:key  -- n is the OID leaf, key is the cellular-stats.sh metric.
# Leaves 1-15 are stable; do not renumber (keeps existing LibreNMS sensors
# valid). New metrics are appended at 16+.
MAP="1:modem_up 2:rssi_dbm 3:rsrp 4:rsrq 5:sinr 6:arfcn 7:pci \
8:mcc 9:mnc 10:reg_stat 11:sim_slot 12:temp_c 13:ca_count \
14:tx_bytes 15:rx_bytes 16:band 17:nr_rsrp 18:nr_rsrq 19:nr_sinr \
20:nr_band 21:nr_arfcn 22:nr_pci"

echo "Removing any previous cellular_* exec sections (leaving others intact)..."
# Iterate from the highest index down so deletions don't renumber sections we
# still need to inspect. Only sections named cellular_* are touched.
last=-1
i=0
while uci -q get "snmpd.@exec[$i]" >/dev/null 2>&1; do
	last=$i; i=$((i+1))
done
while [ "$last" -ge 0 ]; do
	nm=$(uci -q get "snmpd.@exec[$last].name" 2>/dev/null || echo "")
	case "$nm" in
		cellular_*) uci -q delete "snmpd.@exec[$last]" ;;
	esac
	last=$((last-1))
done

echo "Adding exec sections..."
for pair in $MAP; do
	n=${pair%%:*}; key=${pair##*:}
	s=$(uci add snmpd exec)
	uci set "snmpd.$s.name=cellular_$key"
	uci set "snmpd.$s.prog=$SCRIPT"
	uci set "snmpd.$s.args=get $key"
	uci set "snmpd.$s.miboid=$BASE.$n"
	echo "  $key -> $BASE.$n.101.1"
done

uci commit snmpd
echo "Restarting snmpd..."
/etc/init.d/snmpd enable 2>/dev/null || true
/etc/init.d/snmpd restart

echo
echo "Done. Verify with:"
echo "  snmpwalk -v2c -c <community> 127.0.0.1 $BASE"
