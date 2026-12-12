# Juxta6 (iOS companion)

iPhone companion for **Juxta6-0** Tags (`juxta6-0-prod`, firmware **6.8.0**, schema **`jxta-nor-csv-v10`**). Connect over Bluetooth Low Energy (Hublink), sync session settings, transfer daily CSV packages, and inspect plots offline.

Open **`Juxta6.xcodeproj`**, scheme **Juxta6**, on a physical iPhone (BLE is not available in the Simulator).

Bundle ID: `edu.wustl.neurotechhub.Juxta6`.

Developed by the [Neurotech Hub](https://neurotechhub.wustl.edu) at Washington University in St. Louis.

## Requirements

- iOS 17.0+
- Xcode 15.0+
- Physical Bluetooth-enabled iPhone
- Tag running Juxta6 firmware **6.x** (current: `6.8.0`)
- Location When In Use (optional) — used for gateway lat/lon; Open-Meteo outdoor °C is display-only on the clock

## Features

- **BLE scan & connect** — peripherals advertise as `JX_*` (Mobile) or `JB_*` (Base). The list shows connectable Hublink-service devices
- **Advertisement RSSI plot** — **Scan** is unfiltered (duplicates on, 120 s, **Stop** ends it early) and plots `JX_*` / `JB_*` advertisements (connectable or not) and every Hublink advertiser: one column per advertiser name (new ones fill left to right), one dot per advertiser every 0.5 s (mean RSSI of the advertisements in that window; each device keeps a rolling 120 s), Y axis scaled to the RSSI values seen, violet = connectable, blue = non-connectable, amber = Delayed Deployment (status mode 2, firmware 6.8.0+), each device's newest dot = white with its own ring collapsing over 10 s. The plot stays after a scan ends ("data stale; scanning is off") until the next scan. Production tags only advertise in a ~1 s burst each adv interval, so expect sparse dots. Foreground only, physical iPhone
- **Advertiser detail** — tap a column or its name in the RSSI plot: large battery % and memory (JXV / JXB kB) from the advertisement status (firmware 6.7.0+, production and sync), plus RSSI and motion over the last 120 s. Tags in Delayed Deployment also show an estimated start time (from the advertised minutes-to-start). While the detail is open the scan does not time out; closing it restarts the 120 s timeout. Older firmware shows "—"
- **Firmware gate** — Node `firmwareVersion` must start with `6.`; otherwise disconnect
- **Time sync + context** — Gateway write includes UTC `timestamp` and optional lat/lon; clock subtitle shows last fix plus outdoor °C/°F with a weather icon
- **Live location / ambient** — location refreshes ~every 10 s while the app is open; outdoor °C is fetched once per launch (and hourly if left open) for the clock subtitle only
- **Device settings** — subject, experiment, Mobile Tag / Base Station role, adv/scan interval (0 = off, else 1–120 s), vitals ≥60 s, motion logging, **Delayed Deployment**. Changing role clears on-device memory and renames the ADV identity (`JX_` ↔ `JB_`). The inactivity multiplier has no control and is always pushed as `1` (firmware still supports it)
- **Delayed Deployment** (firmware 6.8.0+) — optional start date/time, at most 14 days ahead (**Set** / **Clear**; Off = start on disconnect). Push is blocked if the time has passed or is more than 14 days out. Until then the Tag only advertises (every 10 s): no scanning, motion, or logging. The time lives in Tag RAM and is cleared every sync, so set it again on each connection. **Disconnect** asks for confirmation when one is set, showing the start time and the settings it will use
- **Daily packages** — multiselect days and transfer `JXV` / `JXS` / `JXB` + `YYYYMMDD` into `Documents/<device_id>/`
- **Packages / plots / terminal / info** tabs
- **Orientation Calibration** (Info tab) — one stationary `JX_*` Tag in production advertising; tap a point on the 13-point cross (center, then N/E/S/W at 1, 5, 10 m; ring spacing on screen is schematic) to average 5 s of advertisement RSSI there. The Tag defaults to the strongest `JX_*` heard; the menu at the top pins a specific one. Long-press a point to clear it. **Visualize** (needs ≥ 4 points; with none measured it shows labeled example data so the plots can be checked) draws two plots and shares them as one PNG: RSSI vs distance (mean ± 1 SD across directions, individual directions as dots) and a top-view radial heatmap of the radiation pattern (interpolated around each ring and between rings; dots mark the actual measurements); **Share CSV** exports the table (raw mean, SD, sample count, attenuation factor, adjusted mean, iOS model). The ••• menu holds a hidden **attenuation factor** (default 1.0) that multiplies each averaged RSSI to compensate for iPhone differences. Production advertises in ~1 s bursts every adv interval, so a 5 s window may catch only a few packets; a point with none is marked "no signal"

## Usage

1. Device tab → **Scan** → **Connect**.
2. App reads Node JSON, then writes Gateway `{"timestamp": <UTC epoch>, "sendFilenames": true}` plus optional `latitude` / `longitude`.
3. Check one or more days → **Transfer Selected**. The button fills left to right as each file finishes.
4. Browse offline under **Packages**. Each device card shows the last transfer time. Open it for **Share All**, or check days to replace that with **Share** and **Archive**. **Reset** clears the checkmarks. Export is one zip that expands to `DEVICE_ID/JX*YYYYMMDD.csv`. **Shelf Mode** / **Clear Memory** as needed.

## CSV formats (schema v10)

Filenames use the UTC calendar day (`JX{S|V|B}YYYYMMDD.csv`). Row times in JXV/JXB are **day-relative seconds** (`sec` = unix % 86400 UTC). Reconstruct absolute UTC as midnight of the filename date + `sec`.

### Vitals — `JXV<YYYYMMDD>.csv`

```csv
sec,motion,batt_v,temp_c,humidity,lux
7200,3,2.95,22.9,39.1,412
```

`temp_c` / `humidity` are BME688 one-shot values at one decimal (empty if sample failed). `lux` is a whole number from the TEMT6200 with its load FET on (empty if the sample failed).

### Settings — `JXS<YYYYMMDD>.csv`

Absolute `unix` event rows (including `day_start`) with trailing `latitude,longitude` (filled on `time_set` / `day_start`; blank otherwise). Preview / View All only.

### BLE Activity — `JXB<YYYYMMDD>.csv`

```csv
sec,peer_id,rssi
7205,XAABBCC,-56
7210,B112233,-61
```

`peer_id` is `X` (mobile) or `B` (base) + 6 hex. The companion reconstructs `JX_`/`JB_` labels in plots. Observer column is omitted (device id is in the package folder).

## BLE protocol

See [`spec_HUBLINK.md`](spec_HUBLINK.md). UUIDs match `juxta6-0-prod`.

### Node (READ) — keys used

```json
{
  "firmwareVersion": "6.8.0",
  "batteryLevel": 85,
  "memoryLevel": 42,
  "deviceId": "JX_XXXXXX",
  "subjectId": "001",
  "experiment": "trial-A",
  "advInterval": 2,
  "scanInterval": 30,
  "inactivityMultiplier": 1,
  "motionLogging": true,
  "isBaseStation": false,
  "deployAt": 0
}
```

`inactivityMultiplier` is read but ignored. `deployAt` is Unix UTC seconds, `0` = none.

### Gateway (WRITE)

UTC `timestamp`, `sendFilenames`, optional `latitude` / `longitude`, settings fields including `isBaseStation`, `deployAt` (Unix UTC seconds or `0`; future and ≤14 days), `clearMemory`, `reset` (shelf). Adv/scan intervals clamped to 0 or 1–120; vitals interval minimum 60 s. Role changes should include `clearMemory: true` (firmware also enforces erase).

## Development

- Primary UI + BLE: [`Juxta6/ContentView.swift`](Juxta6/ContentView.swift)
- Firmware contract: [`applications/juxta6-0-prod`](../../applications/juxta6-0-prod) in this monorepo
- Agents: do not `west`-build this tree; open in Xcode only

## Firmware update (DFU)

Firmware OTA uses Nordic **nRF Device Manager** (not this companion). From shelf (white chirp every 5 s), hold **BTN1 ≥10 s** — at 10 s the Tag enters DFU in place (3× green → fast blue). Connect in Device Manager and upload the app image. Leave DFU with a **≥3 s** hold (LED off at commit) then release. See [`applications/juxta6-0-prod/README.md`](../../applications/juxta6-0-prod/README.md).

## License

Proprietary — see the repository [LICENSE](../../LICENSE). Reuse requires explicit written permission.
