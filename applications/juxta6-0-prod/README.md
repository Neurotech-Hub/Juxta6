# juxta6-0-prod (M3)

Juxta-style firmware for nRF54L15 Tag: shelf / button / **Hublink GATT sync** /
optional **Delayed Deployment** /
dual-antenna advertising RSSI / ADXL motion + BME688 T/RH + TEMT6200 lux + VDD vitals /
**MX25L3233 NOR CSV** / **MCUboot SMP BLE DFU** (nRF Device Manager).

External flash is Macronix **MX25L3233FZBI-08G-TR** (32 Mbit / 4 MiB) on Tag U8
SPI (`P2.01/02/04`, CS `P2.05`). Schema **`jxta-nor-csv-v10`** (firmware **6.8.0**):

| File | Columns |
|------|---------|
| JXV | `sec,motion,batt_v,temp_c,humidity,lux` — day-relative `sec`; `temp_c` / `humidity` from BME688 one-shot at one decimal (`22.9,39.1`); `lux` is a whole number from the TEMT6200; empty cells if a sample fails |
| JXB | `sec,peer_id,rssi` — `peer_id` is `X` (mobile) or `B` (base) + 6 MAC hex |
| JXS | absolute `unix` events + `latitude,longitude` from gateway sync |

**Identity:** Mobile Tag (default) advertises `JX_XXXXXX`; Base Station advertises `JB_XXXXXX` (same 6 hex from the public address). Gateway `isBaseStation` persists in NVS; flipping role always erases NOR CSV (identity change).

## NOR layout and JXV capacity

| Region | Start | Size |
|--------|-------|------|
| JXS | `0x000000` | 64 KB |
| JXV | `0x010000` | **1 MB** |
| JXB | `0x110000` | 2.875 MB |
| Checkpoint ring | `0x3F0000` | 64 KB |

**Vitals cadence** is hard-floored at **60 s** (Gateway cannot request denser). At
60 s → **1 440 rows/day**. With `XX.X` temp + humidity (~23 B/row typical),
JXV holds roughly **~30 days** of vitals before the region latches full; the
file catalog (`JUXTA_MAX_FILES` = 72 ≈ 24 days × 3 types) targets a **~22-day**
deployment with margin. Faster vitals are rejected so the 1 MiB budget stays
valid. `memoryLevel` is the **max** fill across JXS/JXV/JXB (a full JXV reports
nearly 100% even if JXB is empty).

RTT still mirrors `JXS` / `JXB` / `JXV` for debugger bring-up. Filename / File
Transfer are live (LIST + chunked offload). **DFU:** BTN1 ≥10 s → MCUboot SMP
BLE advertising for **nRF Device Manager** (fast blue blink; ≥3 s hold returns
to shelf). **No Channel Sounding.**

## Debugger / RTT

Every POR / soft reboot waits **500 ms** (contact settle — do not remove; temporarily
lengthened to validate reseat hypothesis). ADXL / BME / BMI / SPI NOR are
`zephyr,deferred-init` so they are **not** probed during `POST_KERNEL`;
`device_init()` runs only after that settle. Production vitals **resume → sample
→ suspend** BME688 each period (motion init leaves it suspended).

**Shelf mode** stays awake (no System OFF): radio and motion stop, then a
**~20 ms white LED chirp every 5 s** so the Tag is visibly waiting for a
connection. A valid BTN1 hold of 3–10 s soft-reboots into sync via a `__noinit`
wake handoff after the button is released. A hold of ≥10 s enters DFU in place
immediately (3× green → fast blue — that cue marks the 10 s threshold). Entry
cue chirp covers cold boot→shelf, prod / delayed button escape, gateway reset, and DFU exit.

A hardware **watchdog** (`wdt31`, 60 s) arms after bring-up and is fed from all
long-lived loops (paused while halted by the debugger). Fatal errors reboot
(`CONFIG_RESET_ON_FATAL_ERROR`).

Init fault (1 s on / 1 s off, no RTT needed) — shown only after **3 automatic
reboot retries** (~1 s apart) fail; a transient probe failure self-recovers:

| Color | Failed init |
| ----- | ----------- |
| Red (1 s) | SPI NOR |
| Blue | Antenna |
| Green | ADXL367 |
| White | Late `hardware_ready` guard |

**UVLO / replace battery** (distinct from NOR red fault): after settle, before
sensors/NOR/BT — and on each vitals sample — if VDD **&lt; 2500 mV** for 3
samples → sticky **short red chirp** (~40 ms) / **~2 s off**. Skipped with
debugger attached. No consequential I/O in lockout.

Cold CR2032 boot: **500 ms** settle → VDD/UVLO gate → deferred `device_init`
(ADXL/NOR/…) → antenna → `bt_enable` → shelf (white chirps every 5 s).

## Production radio

`scan_interval_s` / `adv_interval_s` are **cadence** (seconds between bursts), not
burst length. Defaults: **scan every 30 s**, **adv every 2 s** (0 = disable that
modality). Each burst is fixed ~**1 s** (scan = 500 ms ANT1 + 500 ms ANT2;
adv = 1000 ms non-connectable). Never both at once; scan wins if both due.

Production ADV and sync scan response carry status manufacturer data (see [6.7.0](#670-advertising-status),
v2 fields in [6.8.0](#680-delayed-deployment)). Production scans ignore peers whose status says Delayed Deployment.

## Battery life

Measured average current on this firmware. Estimates assume a Panasonic CR2032
(225 mAh nominal) at room temperature (20–21 °C) with a 2.6 V cutoff. Usable
capacity is taken from published discharge curves and reduced for the load,
rather than treating all 225 mAh as available at 2.6 V.

| Mode | Current (µA) | Usable capacity (mAh) | Runtime (days) |
| --- | ---: | ---: | ---: |
| Shelf | 29 | ~215 | 309 |
| Connectable advertising | 265 | ~198 | 31 |
| Connected | 413 | ~186 | 19 |
| adv 2 s / scan 30 s | 141 | ~207 | 61 |
| adv 5 s / scan 30 s | 128 | ~209 | 68 |
| adv 5 s / scan 60 s | 95 | ~212 | 93 |

The default production cadence (advertise every 2 s, scan every 30 s) is about
**61 days**. Slowing to advertise every 5 s and scan every 60 s is about
**52% longer** (93 days). Shelf, the connectable sync advert, and an open
connection are much shorter.

Assumptions: a fresh CR2032 directly on the measured load, currents that are
true time averages, and negligible self-discharge over these spans.

BLE transmit and receive peaks sag the cell. Voltage can dip under 2.6 V before
the estimated capacity is used, especially with too little decoupling. These
are nominal estimates, not guaranteed runtimes.

Sources: [Panasonic CR2032](https://energy.panasonic.com/dam/master/pdf/en/datasheet/lithium/CR2032_Datasheet_EN.pdf),
[Energizer CR2032](https://energizer.com/wp-content/uploads/2024/09/cr2032.pdf).

## Build / flash (user)

- Board: `nrf54l15tag/nrf54l15/cpuapp`
- Snippet: `rtt-console`
- App: `applications/juxta6-0-prod`
- **Sysbuild / MCUboot required** (`sysbuild.conf`, Partition Manager **off**).
  In nRF Connect: enable Sysbuild so MCUboot + app are flashed. Slots come from
  Tag DTS (`boot` 64 KB, `slot0`/`slot1` 664 KB, `storage` 36 KB). First
  MCUboot bring-up — or a switch from a Partition Manager image — needs a full
  chip erase / recover.
- DFU images are **unsigned** (`CONFIG_BOOT_SIGNATURE_TYPE_NONE`) for local
  Device Manager uploads.

## DFU (nRF Device Manager)

This zip is the **app slot** only. First-time programming (or after erase) still
uses Sysbuild `merged.hex` so MCUboot is on the device.

After a successful Sysbuild in nRF Connect, copy a versioned package out of
`build/` (do not commit that folder):

```bash
applications/juxta6-0-prod/scripts/export-dfu.sh
```

Writes `dist/juxta6-0-prod-<version>.zip` from `JUXTA_FIRMWARE_VERSION` in
[`src/juxta_prod.h`](src/juxta_prod.h). Bump that string before exporting a new
image. Commit `dist/` when you want to share the zip; `build/` stays gitignored.

1. From shelf, hold **BTN1 ≥10 s** (red LED on, then off at 3 s commit cue —
   keep holding through the dark period). At 10 s the tag enters DFU in place:
   3× green → fast blue (that is the cue that 10 s passed). Battery must be
   ≥2700 mV or the wake falls through to normal sync.
2. Release whenever convenient; advertising SMP UUID as `JX_XXXXXX`.
3. Open **nRF Device Manager**, connect, upload `dist/juxta6-0-prod-<version>.zip`.
   MCUboot swaps slots on reset.
4. Hold **BTN1 ≥3 s** to leave: blue blink until 3 s, then LED off (committed).
   Release to return to shelf (white chirps every 5 s).

## Companion flow

1. Power on → device shelves (white chirp ~20 ms every 5 s).
2. Hold **BTN1** 3–10 s, then release → soft reboot → slow green blink, connectable
   Hublink advertising (`JX_*` / `JB_*` via `bt_set_name` + scan response; Hublink UUID in ADV).
   Hold ≥10 s for DFU (fast blue starts at the threshold; release when ready).
3. Connect; peripheral negotiates **MTU 247**. Read **Node** (`firmwareVersion`
   `6.8.0`, `isBaseStation`, `memoryLevel` from NOR fill, refreshed at vitals
   cadence); write **Gateway** JSON with `"timestamp": <unix>` plus optional
   `latitude` / `longitude` (and optional settings including `isBaseStation`).
   Open-Meteo outdoor temp is display-only on the phone — not sent to the tag.
4. Disconnect → 5× blink → production (LED off), or Delayed Deployment first if
   the gateway set a future `deployAt` (see [6.8.0](#680-delayed-deployment)). BT callbacks only set flags;
   `user_connected` / `user_disconnected` JXS rows are written from the main
   thread (or the gateway time-set work), so a disconnect never waits on NOR.
5. During production or Delayed Deployment, hold **BTN1** ≥3 s to shelf: **red+blue** while holding,
   LEDs off at 3 s (commit) → **5× green blink** → **1 s** release debounce →
   shelf chirps resume.
6. RTT shows `JXB` / `JXV`; companion **LIST** / pull dated `JX{S|V|B}YYYYMMDD.csv`.
7. Gateway `clearMemory` erases CSV regions (deferred workqueue) then empty LIST.
   Every 4 KB sector of every region is read (~3.9 MB, expect ~4-5 s; measure
   with `applications/tag-nor-dpd`) and only non-blank sectors are erased
   (contiguous runs coalesced into 64 KB block erases where aligned), so stale
   data past a gap is always removed. While erasing, LIST returns `EOF` and
   file requests are refused.

iOS companion: [companion/iOS](../../companion/iOS) (`Juxta6.xcodeproj`, firmware `6.8.0` / schema v10).

## 6.8.0 Delayed Deployment

Saves battery while Tags wait to be collared. The gateway may write
`"deployAt": <unix>` (`0` clears). The tag accepts it only if the clock is set
and the time is in the future and at most **14 days** ahead
(`JUXTA_MAX_DEPLOY_DELAY_S`); otherwise it logs a warning and ignores it. The
value is RAM only and is cleared at the start of every sync, so every sync
starts with no schedule. Node echoes it as `"deployAt"` (`0` = none).

On disconnect with a future `deployAt`, the tag enters Delayed Deployment
instead of production:

- Non-connectable `ad_prod` advert, 1 s burst every **10 s**
  (`DELAYED_ADV_INTERVAL_S`), offset by the same per-device phase as production.
- No scanning, no motion polling, no JXV/JXB rows, no LED.
- Battery/UVLO check every **5 min** (`DELAYED_BATT_CHECK_S`); a trip logs
  `low_battery` and enters UVLO lockout, like production.
- BTN1 ≥3 s → shelf (same cue as production); gateway reset is honoured.
- JXS rows `deploy_scheduled` on entry and `deploy_start` when the time is
  reached. Motion restarts (count from zero) and production begins with the
  saved settings.

A reset during the delay lands in shelf, as in production (the clock is RAM
only). Estimated average current is about 58 µA (shelf baseline plus a 10 s
advert), against 141 µA for the default production cadence. Not yet measured.

The status blob is now **v2** (13 bytes): bytes 0–9 are unchanged from v1, and
two fields are appended. Production ADV uses 29 of 31 bytes; the sync scan
response uses 26.

| Bytes | Field | Notes |
|-------|-------|-------|
| 2 | Layout version | `2` |
| 8–9 | Motion count | Also `0` during Delayed Deployment |
| 10 | Mode | `0` production, `1` sync, `2` Delayed Deployment |
| 11–12 | Minutes to start | Minutes until `deployAt`, rounded up (`0` = none). Production always reports `0` |

The internal op mode is `JUXTA_OP_MODE_DELAYED` (4). Readers should accept
v1 (10 bytes) and v2 (≥13 bytes).

## 6.7.0 Advertising status

Production and sync adverts (`JX_*` / `JB_*`) carry 10 bytes of manufacturer
data, little-endian. Production puts it in the non-connectable ADV (26 of 31
bytes). Sync puts it in the scan response next to the name (23 of 31 bytes),
because the 128-bit Hublink UUID fills the ADV; iOS merges the scan response
into the same advertisement data. DFU adverts are unchanged.

| Bytes | Field | Notes |
|-------|-------|-------|
| 0–1 | Company ID | `0xFFFF` (Bluetooth SIG test/development; no Juxta CID) |
| 2 | Layout version | `1` |
| 3 | Battery % | CR2032 estimate (same as Node `batteryLevel`). Production: last vitals sample, seeded at production start. Sync: read once at sync start |
| 4–5 | JXV kB | Sum of all JXV pseudo-file lengths ÷ 1024 (headers included) |
| 6–7 | JXB kB | Same for JXB |
| 8–9 | Motion count | ADXL ticks since the last JXV row (during sync: since boot); `0` when `motionLogging` is off |

JXV / JXB kB are a liveness trend, not exact row counts: they should climb over
days, drop to ~0 after `clearMemory`, and go flat when a region latches full.
All fields are RAM reads; nothing scans NOR. Production refreshes before each
burst. Sync refreshes about every 1 s while unconnected (`bt_le_adv_update_data`),
skipping refreshes while a `clearMemory` erase is running.

## 6.6.2 Notify file transfer

The file-transfer characteristic notifies (the listing stays indicated). The companion
accepts a file only when the body byte count matches the listing size, and retries
the filename up to twice otherwise.

## 6.6.1 Shelf / DFU hold

DFU enters in place at the 10 s hold threshold (3× green → fast blue; no soft reboot).
Exit: hold ≥3 s (LED off at commit) and release. Sync wake (3–10 s) still soft-reboots
after release. SMP GATT is registered once at boot — do not call `smp_bt_register()` again.

## 6.6.0 Light vitals

JXV gains a `lux` column. Each vitals tick drives `LHT_SNS_CTRL` (`P2.06`) high
for 10 ms, reads the TEMT6200 emitter on `LIGHT_SENSE` (`P1.14`, SAADC AIN7)
through the 2.7 kΩ load, then drives the gate low again. Lux is
`JUXTA_LIGHT_LUX_PER_MV` times that millivolt reading, with millivolts clamped
at 0 so the result is never negative, rounded to a whole number. A failed read
leaves the cell empty. Calibration points and the fit are in
[`applications/tag-light`](../tag-light).

## 6.5.5 NOR hardening

Follows a bad JXV (garbled head, ~100 KB of `0xFF` padding) seen after 6.5.1 → 6.5.2.

- **NOR deep power-down on** (`zephyr,pm-device-runtime-auto` and
  `CONFIG_PM_DEVICE_RUNTIME`). HIL-14 [`applications/tag-nor-dpd`](../tag-nor-dpd)
  passed with `rpm=on` (200 boots, 3201 scans, 0 failures).
  `CONFIG_PM_DEVICE_RUNTIME_DEFAULT_ENABLE` is off, and `i2c21` deletes
  `zephyr,pm-device-runtime-auto`, so the ADXL bus stays awake. The BME688
  heater-off change from 6.5.2 is kept.
- **clearMemory scans every sector** instead of stopping at the first erased byte.
- **Boot length re-measure is verified**: two agreeing scans, no `0x00` byte, and an
  erased tail after the end (up to 3 attempts). If it still fails, that region is
  **latched full** (appends stop, `memoryLevel` 100 %, JXS/RTT region-full event)
  until `clearMemory`. A file already AND-overwritten (contains `0x00`) latches.
- **`#EOF` / header ordering**: on daily rotation the new filename header is written
  after the old file's `#EOF` instead of on top of it.
- **`subjectId` / `experiment`** are sanitized to printable ASCII without `,` or `"`
  (offenders become `_`) before they reach NOR.

## RTT line shapes

```
JXS unix=<u> event=<name>
JXB unix=<u> peer=JX_…|JB_… rssi=<dBm>
JXV unix=<u> motion=<n> batt_mv=<mv> temp_c=<c> humidity=<rh> lux=<lux>
```

## Later milestones

- M4: Encounter Manager + optional CS
