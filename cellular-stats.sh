#!/bin/sh
# cellular-stats.sh - Query the GL.iNet X3000 (Spitz AX) Quectel RM520N-GL modem
# and expose cellular metrics for net-snmp `extend` / LibreNMS Custom OID sensors.
#
# Target: GL.iNet X3000 firmware (OpenWrt / BusyBox ash). POSIX sh only.
#
# Usage:
#   cellular-stats.sh collect          Force a modem query, refresh the cache.
#   cellular-stats.sh get <key>        Print one cached metric (refresh if stale).
#   cellular-stats.sh all              Print all key=value pairs (human/debug).
#   cellular-stats.sh json             Print all metrics as one JSON object.
#   cellular-stats.sh debug            Dump raw AT command output (for tuning).
#   cellular-stats.sh keys             List every metric key this script emits.
#
# net-snmp calls `cellular-stats.sh get <key>` per metric. The first call within
# CACHE_TTL queries the modem once and caches; the rest read the cache, so a full
# SNMP walk hits the modem only once per TTL.
#
# "Value unavailable" is emitted as the non-numeric token "U" (see NA_NUM
# below) so LibreNMS records a graph gap instead of a misleading number.
# String context fields fall back to "unknown".

set -u

CACHE_DIR="/tmp/cellular-stats"
CACHE_FILE="$CACHE_DIR/cache"
LOCK_FILE="$CACHE_DIR/lock"
METHOD_FILE="$CACHE_DIR/at_method"
CACHE_TTL="${CELLULAR_CACHE_TTL:-60}"   # seconds; LibreNMS polls every 300s
AT_TIMEOUT="${CELLULAR_AT_TIMEOUT:-8}"  # seconds per AT command
# Sentinel for "metric unavailable". Default "U" is non-numeric, so LibreNMS's
# Custom OID poller (is_numeric() check) writes RRD "U" -> a graph GAP and no
# false threshold alert. Set CELLULAR_NA=-9999 to restore a numeric sentinel.
# Note: modem_up is always 0/1 (0=down is a real state, not "no data").
NA_NUM="${CELLULAR_NA:-U}"
NA_STR="unknown"

mkdir -p "$CACHE_DIR" 2>/dev/null

# ---------------------------------------------------------------------------
# AT transport. The X3000 firmware ships `gl_modem`; flag syntax has varied
# across firmware revisions, so we probe a list of invocations and remember
# the first that returns a sane reply ("OK"/"ERROR"/"+"). Falls back to a raw
# serial AT port and to sms_tool if present.
# ---------------------------------------------------------------------------

_serial_at() {
	# Minimal raw-serial AT exchange. $1 = tty device, $2 = command.
	_dev="$1"; _c="$2"
	[ -c "$_dev" ] || return 1
	( stty -F "$_dev" 115200 raw -echo 2>/dev/null
	  printf '%s\r' "$_c" > "$_dev"
	  timeout "$AT_TIMEOUT" cat "$_dev" ) 2>/dev/null
}

_candidate_at_devs() {
	# Raw AT port fallback if gl_modem is unavailable.
	for d in /dev/mhi_DUN /dev/ttyUSB2 /dev/ttyUSB3 /dev/ttyUSB1 \
	         /dev/wwan0at0 /dev/cdc-wdm0; do
		[ -e "$d" ] && echo "$d"
	done
}

_glmodem_bus() {
	# gl_modem on the X3000 requires "-B <bus>" (e.g. 1-1.2). Resolve it:
	#   1) CELLULAR_BUS env override
	#   2) bus cached in METHOD_FILE from a previous run (no rescan)
	#   3) scan sysfs for a Quectel USB device (idVendor 2c7c)
	if [ -n "${CELLULAR_BUS:-}" ]; then echo "$CELLULAR_BUS"; return 0; fi
	if [ -r "$METHOD_FILE" ]; then
		_mm=$(cut -d' ' -f1 "$METHOD_FILE" 2>/dev/null)
		_bb=$(cut -d' ' -f2 "$METHOD_FILE" 2>/dev/null)
		[ "$_mm" = "glmodem-B" ] && [ -n "$_bb" ] && { echo "$_bb"; return 0; }
	fi
	for _d in /sys/bus/usb/devices/[0-9]*-*; do
		[ -f "$_d/idVendor" ] || continue
		case "$(cat "$_d/idVendor" 2>/dev/null)" in
			2c7c)  # Quectel
				_b=$(basename "$_d")
				case "$_b" in *:*) continue ;; esac  # skip interface nodes
				echo "$_b"; return 0 ;;
		esac
	done
	return 1
}

at() {
	# Public AT entrypoint. Prefers `gl_modem -B <bus>`; falls back to a raw
	# serial port. Persists the working transport to METHOD_FILE so later
	# invocations (snmpd spawns one process per OID) skip rediscovery.
	_cmd="$1"
	[ -n "${AT_BUS+set}" ] || AT_BUS=$(_glmodem_bus 2>/dev/null || echo "")
	if [ -n "$AT_BUS" ]; then
		_out=$(timeout "$AT_TIMEOUT" gl_modem -B "$AT_BUS" AT "$_cmd" 2>/dev/null)
		case "$_out" in
			*OK*|*ERROR*) echo "glmodem-B $AT_BUS" > "$METHOD_FILE"
			              printf '%s\n' "$_out"; return 0 ;;
		esac
	fi
	for _d in $(_candidate_at_devs); do
		for _m in smstool serial; do
			if [ "$_m" = smstool ]; then
				_out=$(timeout "$AT_TIMEOUT" sms_tool -d "$_d" at "$_cmd" 2>/dev/null)
			else
				_out=$(_serial_at "$_d" "$_cmd")
			fi
			case "$_out" in
				*OK*|*ERROR*) echo "$_m $_d" > "$METHOD_FILE"
				              printf '%s\n' "$_out"; return 0 ;;
			esac
		done
	done
	return 1
}

# ---------------------------------------------------------------------------
# Parsing helpers
# ---------------------------------------------------------------------------

# Pull the argument list after a "+CMD:" prefix, strip CR, quotes optional.
_resp_args() {  # $1 = response text, $2 = +PREFIX
	echo "$1" | tr -d '\r' | grep "^$2" | head -n1 | sed "s/^$2[: ]*//"
}

# Field N (1-based) from a comma-separated string, quotes stripped, blank->NA.
_field() {  # $1 = csv, $2 = index
	_v=$(echo "$1" | awk -F',' -v n="$2" '{gsub(/^[ \t]+|[ \t]+$/,"",$n); print $n}' \
	     | tr -d '"')
	[ -n "$_v" ] && echo "$_v" || echo ""
}

# Normalize a possibly-empty / dash value to a numeric or sentinel.
_num() { case "${1:-}" in ''|'-'|'--'|'-32768'|'255') echo "$NA_NUM";; *) echo "$1";; esac; }
_str() { case "${1:-}" in '') echo "$NA_STR";; *) echo "$1";; esac; }

# ---------------------------------------------------------------------------
# Collection: run the AT commands once, parse, write key=value cache.
# ---------------------------------------------------------------------------

collect() {
	# Single-flight: only one collector touches the modem at a time.
	exec 9>"$LOCK_FILE"
	if ! flock -n 9; then
		# Another collect is running; wait briefly for it to finish.
		flock -w "$AT_TIMEOUT" 9 || return 1
		return 0
	fi

	_csq=$(at 'AT+CSQ')
	_qeng=$(at 'AT+QENG="servingcell"')
	_qnw=$(at 'AT+QNWINFO')
	_cops=$(at 'AT+COPS?')
	_qspn=$(at 'AT+QSPN')
	_qtemp=$(at 'AT+QTEMP')
	_qca=$(at 'AT+QCAINFO')
	_cereg=$(at 'AT+CEREG?')
	_qslot=$(at 'AT+QUIMSLOT?')
	_qgd=$(at 'AT+QGDCNT?')
	_qgdnr=$(at 'AT+QGDNRCNT?')

	# --- Signal: AT+CSQ -> +CSQ: <rssi_idx>,<ber>  (rssi_idx 0..31, 99=NA)
	_csqargs=$(_resp_args "$_csq" '+CSQ')
	_rssi_idx=$(_field "$_csqargs" 1)
	if [ -n "$_rssi_idx" ] && [ "$_rssi_idx" != "99" ]; then
		csq_dbm=$(( -113 + 2 * _rssi_idx ))   # 3GPP mapping
	else
		csq_dbm="$NA_NUM"
	fi

	# --- Serving cell: AT+QENG="servingcell"
	# GL X3000 / RM520N firmware splits the reply into one line per RAT, e.g.:
	#   +QENG: "servingcell","NOCONN"
	#   +QENG: "LTE","FDD",<MCC>,<MNC>,<cellID>,<PCI>,<EARFCN>,<band>,
	#           <ULbw>,<DLbw>,<TAC>,<RSRP>,<RSRQ>,<RSSI>,<SINR>,...
	#   +QENG: "NR5G-NSA",<MCC>,<MNC>,<PCI>,<RSRP>,<SINR>,<RSRQ>,
	#           <ARFCN>,<band>,<DLbw>,...
	# For LTE / 5G-NSA the LTE leg is the primary serving cell (anchor); the
	# NR leg is reported separately as nr_*. For 5G-SA the NR leg is primary.
	_qe=$(echo "$_qeng" | tr -d '\r')
	_lte_line=$(echo "$_qe" | grep '+QENG: *"LTE"'      | head -n1 | sed 's/^+QENG: *//')
	_nsa_line=$(echo "$_qe" | grep '+QENG: *"NR5G-NSA"' | head -n1 | sed 's/^+QENG: *//')
	_sa_line=$(echo  "$_qe" | grep '+QENG: *"NR5G-SA"'  | head -n1 | sed 's/^+QENG: *//')

	rat="$NA_STR"; rsrp="$NA_NUM"; rsrq="$NA_NUM"; sinr="$NA_NUM"
	band="$NA_NUM"; arfcn="$NA_NUM"; pci="$NA_NUM"; cellid="$NA_STR"
	tac="$NA_STR"; mcc="$NA_NUM"; mnc="$NA_NUM"
	nr_rsrp="$NA_NUM"; nr_rsrq="$NA_NUM"; nr_sinr="$NA_NUM"
	nr_band="$NA_NUM"; nr_arfcn="$NA_NUM"; nr_pci="$NA_NUM"

	if [ -n "$_lte_line" ]; then
		# 1:"LTE" 2:dup 3:MCC 4:MNC 5:cellID 6:PCI 7:EARFCN 8:band
		# 9:ULbw 10:DLbw 11:TAC 12:RSRP 13:RSRQ 14:RSSI 15:SINR
		mcc=$(_field "$_lte_line" 3);    mnc=$(_field "$_lte_line" 4)
		cellid=$(_field "$_lte_line" 5); pci=$(_field "$_lte_line" 6)
		arfcn=$(_field "$_lte_line" 7);  band=$(_field "$_lte_line" 8)
		tac=$(_field "$_lte_line" 11)
		rsrp=$(_field "$_lte_line" 12);  rsrq=$(_field "$_lte_line" 13)
		sinr=$(_field "$_lte_line" 15)
	fi
	if [ -n "$_nsa_line" ]; then
		# 1:"NR5G-NSA" 2:MCC 3:MNC 4:PCI 5:RSRP 6:SINR 7:RSRQ
		# 8:ARFCN 9:band 10:DLbw
		nr_pci=$(_field "$_nsa_line" 4)
		nr_rsrp=$(_field "$_nsa_line" 5);  nr_sinr=$(_field "$_nsa_line" 6)
		nr_rsrq=$(_field "$_nsa_line" 7);  nr_arfcn=$(_field "$_nsa_line" 8)
		nr_band=$(_field "$_nsa_line" 9)
		case "$mcc" in ''|"$NA_NUM") mcc=$(_field "$_nsa_line" 2) ;; esac
		case "$mnc" in ''|"$NA_NUM") mnc=$(_field "$_nsa_line" 3) ;; esac
	fi
	if [ -n "$_sa_line" ]; then
		# 5G-SA layout not yet sampled on this firmware; best-effort guess:
		# 1:"NR5G-SA" 2:MCC 3:MNC 4:cellID 5:PCI 6:TAC 7:ARFCN 8:band
		# 9:DLbw 10:RSRP 11:RSRQ 12:SINR  (verify with `... debug` if on SA)
		mcc=$(_field "$_sa_line" 2);     mnc=$(_field "$_sa_line" 3)
		cellid=$(_field "$_sa_line" 4);  nr_pci=$(_field "$_sa_line" 5)
		tac=$(_field "$_sa_line" 6);     nr_arfcn=$(_field "$_sa_line" 7)
		nr_band=$(_field "$_sa_line" 8)
		nr_rsrp=$(_field "$_sa_line" 10); nr_rsrq=$(_field "$_sa_line" 11)
		nr_sinr=$(_field "$_sa_line" 12)
		# In SA the NR leg is the primary serving cell.
		rsrp="$nr_rsrp"; rsrq="$nr_rsrq"; sinr="$nr_sinr"
		band="$nr_band"; arfcn="$nr_arfcn"; pci="$nr_pci"
	fi

	if   [ -n "$_sa_line" ];  then rat="5G-SA"
	elif [ -n "$_nsa_line" ]; then rat="5G-NSA"
	elif [ -n "$_lte_line" ]; then rat="LTE"
	fi

	# --- Network info: +QNWINFO: "<act>","<oper_num>","<band>",<channel>
	_qnwargs=$(_resp_args "$_qnw" '+QNWINFO')
	net_act=$(_field "$_qnwargs" 1)
	band_str=$(_field "$_qnwargs" 3)

	# --- Operator name: prefer +QSPN (full name), else +COPS?
	_qspnargs=$(_resp_args "$_qspn" '+QSPN')
	operator=$(_field "$_qspnargs" 1)
	if [ -z "$operator" ]; then
		_copsargs=$(_resp_args "$_cops" '+COPS')
		operator=$(_field "$_copsargs" 3)
	fi

	# --- Registration: +CEREG: <n>,<stat>[,...]  stat 1=home 5=roaming
	_ceregargs=$(_resp_args "$_cereg" '+CEREG')
	reg_stat=$(_field "$_ceregargs" 2)
	reg_stat=$(echo "$reg_stat" | tr -dc '0-9')

	# --- SIM slot: +QUIMSLOT: <slot>
	_qslotargs=$(_resp_args "$_qslot" '+QUIMSLOT')
	sim_slot=$(_field "$_qslotargs" 1)

	# --- Temperature: pairs like +QTEMP:"modem-...","41". Take the max.
	temp_max="$NA_NUM"
	_tline=$(echo "$_qtemp" | tr -d '\r"' | grep '+QTEMP')
	for _t in $(echo "$_tline" | grep -oE '[-]?[0-9]+' ); do
		case "$_t" in ''|*[!0-9-]*) continue;; esac
		[ "$temp_max" = "$NA_NUM" ] && temp_max="$_t"
		[ "$_t" -gt "$temp_max" ] 2>/dev/null && temp_max="$_t"
	done

	# --- Carrier aggregation: count component carriers reported by +QCAINFO
	ca_count=$(echo "$_qca" | tr -d '\r' | grep -c '+QCAINFO')
	[ "$ca_count" -eq 0 ] 2>/dev/null && ca_count="$NA_NUM"

	# --- Data counters: +QGDCNT: <bytes_sent>,<bytes_recv> (LTE),
	#                    +QGDNRCNT: <bytes_sent>,<bytes_recv> (NR). Sum them.
	_gd=$(_resp_args "$_qgd" '+QGDCNT')
	_gdnr=$(_resp_args "$_qgdnr" '+QGDNRCNT')
	_tx_l=$(_field "$_gd" 1);   _rx_l=$(_field "$_gd" 2)
	_tx_n=$(_field "$_gdnr" 1); _rx_n=$(_field "$_gdnr" 2)
	tx_bytes=$(( ${_tx_l:-0} + ${_tx_n:-0} ))
	rx_bytes=$(( ${_rx_l:-0} + ${_rx_n:-0} ))
	[ "$tx_bytes" -eq 0 ] && [ -z "${_tx_l:-}${_tx_n:-}" ] && tx_bytes="$NA_NUM"
	[ "$rx_bytes" -eq 0 ] && [ -z "${_rx_l:-}${_rx_n:-}" ] && rx_bytes="$NA_NUM"

	# Reachable flag: registered (home/roaming) or a serving cell was parsed.
	if [ "$reg_stat" = "1" ] || [ "$reg_stat" = "5" ] \
	   || [ "$rsrp" != "$NA_NUM" ] || [ "$nr_rsrp" != "$NA_NUM" ]; then
		modem_up=1
	else
		modem_up=0
	fi

	# --- Write cache atomically.
	_tmp="$CACHE_FILE.$$"
	{
		echo "ts=$(date +%s)"
		echo "modem_up=$modem_up"
		echo "rat=$(_str "$rat")"
		echo "net_act=$(_str "$net_act")"
		echo "operator=$(_str "$operator")"
		echo "band=$(_num "$band")"
		echo "band_str=$(_str "$band_str")"
		echo "rssi_dbm=$(_num "$csq_dbm")"
		echo "rsrp=$(_num "$rsrp")"
		echo "rsrq=$(_num "$rsrq")"
		echo "sinr=$(_num "$sinr")"
		echo "arfcn=$(_num "$arfcn")"
		echo "pci=$(_num "$pci")"
		echo "cellid=$(_str "$cellid")"
		echo "tac=$(_str "$tac")"
		echo "mcc=$(_num "$mcc")"
		echo "mnc=$(_num "$mnc")"
		echo "nr_rsrp=$(_num "$nr_rsrp")"
		echo "nr_rsrq=$(_num "$nr_rsrq")"
		echo "nr_sinr=$(_num "$nr_sinr")"
		echo "nr_band=$(_num "$nr_band")"
		echo "nr_arfcn=$(_num "$nr_arfcn")"
		echo "nr_pci=$(_num "$nr_pci")"
		echo "reg_stat=$(_num "$reg_stat")"
		echo "sim_slot=$(_num "$sim_slot")"
		echo "temp_c=$(_num "$temp_max")"
		echo "ca_count=$(_num "$ca_count")"
		echo "tx_bytes=$(_num "$tx_bytes")"
		echo "rx_bytes=$(_num "$rx_bytes")"
	} > "$_tmp" 2>/dev/null
	mv -f "$_tmp" "$CACHE_FILE" 2>/dev/null
	flock -u 9
}

_cache_fresh() {
	[ -r "$CACHE_FILE" ] || return 1
	_now=$(date +%s)
	_ts=$(sed -n 's/^ts=//p' "$CACHE_FILE" 2>/dev/null)
	[ -n "$_ts" ] || return 1
	[ $(( _now - _ts )) -lt "$CACHE_TTL" ]
}

ensure_fresh() { _cache_fresh || collect; }

get() {
	ensure_fresh
	_k="$1"
	_v=$(sed -n "s/^$_k=//p" "$CACHE_FILE" 2>/dev/null | head -n1)
	if [ -n "$_v" ]; then echo "$_v"; else echo "$NA_NUM"; fi
}

KEYS="modem_up rat net_act operator band band_str rssi_dbm rsrp rsrq sinr \
arfcn pci cellid tac mcc mnc nr_rsrp nr_rsrq nr_sinr nr_band nr_arfcn nr_pci \
reg_stat sim_slot temp_c ca_count tx_bytes rx_bytes"

case "${1:-}" in
	collect) collect ;;
	get)     get "${2:?usage: get <key>}" ;;
	all)     ensure_fresh; cat "$CACHE_FILE" ;;
	keys)    echo $KEYS ;;
	json)
		ensure_fresh
		printf '{'
		_first=1
		for _k in $KEYS; do
			_v=$(sed -n "s/^$_k=//p" "$CACHE_FILE" | head -n1)
			[ -z "$_v" ] && _v="$NA_NUM"
			[ "$_first" = 1 ] && _first=0 || printf ','
			case "$_v" in
				''|*[!0-9-]*) printf '"%s":"%s"' "$_k" "$_v" ;;
				*)            printf '"%s":%s'   "$_k" "$_v" ;;
			esac
		done
		printf '}\n'
		;;
	debug)
		echo "== AT method =="; cat "$METHOD_FILE" 2>/dev/null || echo "(not probed yet)"
		for c in 'AT+CSQ' 'AT+QENG="servingcell"' 'AT+QNWINFO' 'AT+COPS?' \
		         'AT+QSPN' 'AT+QTEMP' 'AT+QCAINFO' 'AT+CEREG?' 'AT+QUIMSLOT?' \
		         'AT+QGDCNT?' 'AT+QGDNRCNT?'; do
			echo "== $c =="; at "$c"; echo
		done
		;;
	*)
		echo "usage: $0 {collect|get <key>|all|json|keys|debug}" >&2
		exit 2
		;;
esac
