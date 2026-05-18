# Cellular stats from GL.iNet X3000 → LibreNMS

Expose Quectel **RM520N-GL** cellular metrics from a GL.iNet **X3000 (Spitz AX)**
over SNMP and graph/alert them in LibreNMS — **without taking LibreNMS off its
standard update flow**.

## Why this design

LibreNMS has **no built-in cellular/modem application** (≈80 bundled apps, none
for LTE/5G). Adding a _new_ SNMP-extend "Application" would require app
definition files inside the LibreNMS core tree, which is exactly the kind of
out-of-tree change that breaks `daily.sh`/git updates.

Instead this uses LibreNMS **Custom OID sensors**: per-device sensors stored in
the **database**, polled by the stock sensor framework (graphs, thresholds,
alerting). Nothing is patched into LibreNMS core, so normal updates keep working.

On the router side we publish each metric at a stable enterprise OID using
OpenWrt's native `net-snmp` UCI `exec` mechanism (persistent across restarts).

```
RM520N modem ──AT──> cellular-stats.sh ──cache──> snmpd (UCI exec) ──SNMP──> LibreNMS Custom OID
```

## Files

| File                | Runs on | Purpose                                                       |
| ------------------- | ------- | ------------------------------------------------------------- |
| `cellular-stats.sh` | X3000   | Query modem via AT, parse LTE/5G, cache, emit metrics         |
| `snmpd-uci.sh`      | X3000   | Register every metric as a net-snmp UCI `exec` at a fixed OID |
| `README.md`         | —       | This guide + LibreNMS mapping table                           |

## Prerequisites on the X3000

SSH in (`ssh root@192.168.8.1` by default) and ensure the **full net-snmp
daemon** is installed (the lightweight `mini-snmpd` does **not** support `exec`):

```sh
opkg update
opkg list-installed | grep -E 'snmpd|mini-snmpd'
# If only mini-snmpd is present:
/etc/init.d/mini_snmpd disable; /etc/init.d/mini_snmpd stop
opkg remove mini-snmpd
opkg install snmpd
```

snmpd on GL.iNet firmware runs as **root**, which `gl_modem` needs — good. Make
sure a read community / v3 user exists and the LibreNMS server can reach UDP 161
(GL.iNet firewall: allow SNMP from the LibreNMS host, ideally over the WG/LAN).

## Deploy

From this folder, copy both scripts to the router:

```sh
scp cellular-stats.sh root@192.168.8.1:/usr/bin/cellular-stats.sh
scp snmpd-uci.sh      root@192.168.8.1:/root/snmpd-uci.sh
ssh root@192.168.8.1 'chmod +x /usr/bin/cellular-stats.sh /root/snmpd-uci.sh'
```

**Tune AT parsing first** (firmware revisions vary the `AT+QENG` field order):

```sh
ssh root@192.168.8.1 '/usr/bin/cellular-stats.sh debug'
```

Confirm an AT method is detected and that `AT+QENG="servingcell"` returns a
serving-cell line. Then sanity-check parsing:

```sh
ssh root@192.168.8.1 '/usr/bin/cellular-stats.sh all'
```

Every key should have a plausible value; `U` / `unknown` means "not parsed".
If `rsrp`/`rsrq`/`sinr` are `U` but `debug` clearly shows them, the field
offsets for your firmware differ — paste the `debug` output back and the
field maps in `collect()` can be adjusted (see **Troubleshooting**).

Register with snmpd:

```sh
ssh root@192.168.8.1 '/root/snmpd-uci.sh'
```

## Verify SNMP

From the LibreNMS server (replace community/IP):

```sh
snmpwalk -v2c -c public 10.x.x.x .1.3.6.1.4.1.8072.2
# Each metric's value is at  .1.3.6.1.4.1.8072.2.<n>.101.1
snmpget  -v2c -c public 10.x.x.x .1.3.6.1.4.1.8072.2.3.101.1   # rsrp
```

## LibreNMS: add the Custom OID sensors

Your LibreNMS build uses the **simple Custom OID** form (Device → **Edit** →
**Custom OID** tab). It has no sensor-class/state-map concept — every metric is
a **GAUGE** (or COUNTER) with a free-text Unit and optional inline
Warning/Alert thresholds. Per-field settings, the same for every row unless
noted:

- **OID:** `.1.3.6.1.4.1.8072.2.<n>.101.1` (from the table; leading dot is fine)
- **Data Type:** `GAUGE` for all (see _Throughput_ note re: bytes)
- **Unit:** free text, cosmetic — use the table's Unit column or leave blank
- **Divisor / Multiplier:** leave **blank** (= 1); all values are native units
- **User Function:** leave **blank** — values are already final units
  (RSRP/RSRQ/SINR come straight from the modem in dBm/dB; the `uW to dBm` /
  temperature converters do **not** apply here)
- **Test OID** must pass before **Save OID** (the form won't poll until then),
  so register snmpd (`snmpd-uci.sh`) and confirm `snmpwalk` first. **Run the
  test while the metric has a real value** — an unavailable metric returns the
  non-numeric token `U`, which fails the test. Once saved, later `U` returns
  just create graph gaps; they don't disable the OID.
- **Alerts Enabled:** tick only on rows where you set thresholds below

**Threshold direction:** the form alerts when the value goes **above High** or
**below Low** (Warning and Alert independently). Signal metrics degrade
_downward_ → set **Low**. Temperature degrades _upward_ → set **High**.

> On **5G-NSA** (your state: LTE band 66 + NR n41) the non-`nr_` signal rows
> are the **LTE anchor**; the 5G leg is the `nr_*` rows. On plain LTE the
> `nr_*` rows read `U` (graph gap). On 5G-SA the non-`nr_` rows become the NR cell.

| Metric                | n   | Full OID (paste into the OID field) | Unit  | Warn Lo/Hi | Alert Lo/Hi | Alerts       |
| --------------------- | --- | ----------------------------------- | ----- | ---------- | ----------- | ------------ |
| 01 Modem up           | 1   | `.1.3.6.1.4.1.8072.2.1.101.1`       | —     | Lo `1`     | Lo `1`      | ✓ (0 = down) |
| 13 RSSI               | 2   | `.1.3.6.1.4.1.8072.2.2.101.1`       | dBm   | Lo `-90`   | Lo `-100`   | ✓            |
| 14 RSRP               | 3   | `.1.3.6.1.4.1.8072.2.3.101.1`       | dBm   | Lo `-100`  | Lo `-110`   | ✓            |
| 15 RSRQ               | 4   | `.1.3.6.1.4.1.8072.2.4.101.1`       | dB    | Lo `-15`   | Lo `-19`    | ✓            |
| 16 SINR               | 5   | `.1.3.6.1.4.1.8072.2.5.101.1`       | dB    | Lo `3`     | Lo `0`      | ✓            |
| 11 ARFCN/EARFCN       | 6   | `.1.3.6.1.4.1.8072.2.6.101.1`       | —     | —          | —           | —            |
| 12 PCI                | 7   | `.1.3.6.1.4.1.8072.2.7.101.1`       | —     | —          | —           | —            |
| 06 MCC                | 8   | `.1.3.6.1.4.1.8072.2.8.101.1`       | —     | —          | —           | —            |
| 07 MNC                | 9   | `.1.3.6.1.4.1.8072.2.9.101.1`       | —     | —          | —           | —            |
| 03 Reg state          | 10  | `.1.3.6.1.4.1.8072.2.10.101.1`      | —     | —          | Lo `1`      | ✓ (see note) |
| 02 SIM slot           | 11  | `.1.3.6.1.4.1.8072.2.11.101.1`      | —     | —          | —           | —            |
| 04 Modem temp         | 12  | `.1.3.6.1.4.1.8072.2.12.101.1`      | °C    | Hi `75`    | Hi `85`     | ✓            |
| 05 CA carriers        | 13  | `.1.3.6.1.4.1.8072.2.13.101.1`      | —     | —          | —           | —            |
| 08 TX bytes           | 14  | `.1.3.6.1.4.1.8072.2.14.101.1`      | bytes | —          | —           | —            |
| 09 RX bytes           | 15  | `.1.3.6.1.4.1.8072.2.15.101.1`      | bytes | —          | —           | —            |
| 10 Band (LTE/primary) | 16  | `.1.3.6.1.4.1.8072.2.16.101.1`      | —     | —          | —           | —            |
| 20 NR RSRP            | 17  | `.1.3.6.1.4.1.8072.2.17.101.1`      | dBm   | Lo `-100`  | Lo `-110`   | ✓            |
| 21 NR RSRQ            | 18  | `.1.3.6.1.4.1.8072.2.18.101.1`      | dB    | Lo `-15`   | Lo `-19`    | ✓            |
| 22 NR SINR            | 19  | `.1.3.6.1.4.1.8072.2.19.101.1`      | dB    | Lo `3`     | Lo `0`      | ✓            |
| 17 NR band            | 20  | `.1.3.6.1.4.1.8072.2.20.101.1`      | —     | —          | —           | —            |
| 18 NR ARFCN           | 21  | `.1.3.6.1.4.1.8072.2.21.101.1`      | —     | —          | —           | —            |
| 19 NR PCI             | 22  | `.1.3.6.1.4.1.8072.2.22.101.1`      | —     | —          | —           | —            |

Rows with `—` thresholds are inventory/diagnostic — add them for the graphs
but leave **Alerts Enabled** unticked.

**Caveats of this simple form:**

- **Unavailable metrics → graph gap, not a false value.** When a metric is
  briefly unavailable the script emits the non-numeric token `U`. LibreNMS's
  Custom OID poller runs `is_numeric()` and writes RRD `U` (unknown) → a clean
  **gap** in the graph, and **no false threshold alert** fires (nothing to
  compare). This is why the script no longer uses a numeric `-9999` sentinel.
  Set `CELLULAR_NA=-9999` in the snmpd environment to restore the old numeric
  behavior if you ever need it. **Modem up** stays a real `0/1` (0 = down is a
  genuine state, not "no data") so it remains your master health alert.
- **Reg state** can't express "alert unless home/roaming" with one Low value.
  `Lo 1` catches `0` (not registered). It will _not_ alert on `2`
  (searching) or `5` (roaming), since both are ≥ 1 — accept that, or build a
  full Alert Rule instead (below).
- Non-numeric context (`rat`, `operator`, `band_str`, `cellid`, `tac`,
  `net_act`) is not registered (must be numeric). See it via
  `cellular-stats.sh all` / `... json`.

## Alerting

The inline thresholds above are the simplest path and need no core changes.
If you later want multi-condition logic (e.g. "alert if reg_stat ∉ {1,5}", or
"RSRP low **and** modem up"), build it under **Alerts → Alert Rules** against
these Custom OID sensors instead of / in addition to the inline thresholds:

- **Weak signal:** RSRP `<= -110` for 15m → warning, `<= -118` → critical.
- **Poor quality:** SINR `<= 0` for 15m → warning.
- **Modem down:** Modem-up `= 0` → critical.
- **Lost registration:** Reg-state `not in (1,5)` → warning.
- **Modem hot:** temperature `>= 75` → warning, `>= 85` → critical.

## Throughput / data note

`tx_bytes`/`rx_bytes` come from `AT+QGDCNT?`/`AT+QGDNRCNT?` and **reset on every
modem reconnect**, so as a `count` gauge they sawtooth — fine for "is data
flowing", not for accurate volume. For real cellular throughput graphs, let
LibreNMS poll the **`wwan`/cellular interface via IF-MIB** (standard interface
discovery, already in core, proper 64-bit counters). These Custom OID counters
are a coarse complement, not a replacement.

## Troubleshooting

**`gl_modem` bus.** On the X3000, `gl_modem` requires `-B <bus>` (e.g.
`gl_modem -B 1-1.2 AT 'ATI'`); the bare form just prints usage. The script
auto-discovers the bus by scanning sysfs for the Quectel USB device
(`idVendor 2c7c`) and caches it in `/tmp/cellular-stats/at_method`. If discovery
fails, find it manually (`gl_modem` examples show the bus, or
`ls /sys/bus/usb/devices/`) and pin it: set `CELLULAR_BUS=1-1.2` in the snmpd
environment, or `echo "glmodem-B 1-1.2" > /tmp/cellular-stats/at_method`.

**It was slow (>30s).** That was the old build falling through to the slow
raw-serial fallback because `gl_modem` was called without `-B`. With bus
discovery a full `collect` is just ~12 quick `gl_modem -B` calls; steady state
is one collect per `CELLULAR_CACHE_TTL` (60s) since LibreNMS polls every 300s.

**Signal fields `U` but present in `debug`:** the `AT+QENG="servingcell"`
field map is tuned for this firmware's split-line format (LTE/NR5G-NSA lines).
If a future firmware changes it, the field maps in `collect()` are
clearly-labelled per RAT (`_field "$_lte_line" N`) — adjust the `N` indices to
match the comma positions in your `debug` dump and re-run `cellular-stats.sh all`.
The **5G-SA** layout is a best-effort guess (not yet sampled); if you ever camp
on SA, send a `debug` dump to confirm the offsets.

**snmpwalk returns nothing under `…8072.2`:** confirm `snmpd` (net-snmp, not
mini-snmpd) is running, the community/ACL allows the LibreNMS host, and
`uci show snmpd | grep cellular_` lists the exec sections. `logread | grep snmpd`
shows exec errors.

**Modem seems slow/locked:** AT calls are serialized with `flock` and cached for
`CELLULAR_CACHE_TTL` (default 60s) so a full SNMP walk hits the modem once. Raise
the TTL via the env var in the snmpd init environment if your modem is sensitive.

**Reset data counters:** `AT+QGDCNT=0` (LTE) / `AT+QGDNRCNT=0` (NR) on the modem.
