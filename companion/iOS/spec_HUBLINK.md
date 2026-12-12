# Hublink BLE protocol (Juxta6)

Contract between the **Juxta6** iOS companion and **juxta6-0-prod** Tags. Service UUID: `57617368-5501-0001-8000-00805f9b34fb`. Advertising name: `JX_*` (Mobile Tag) or `JB_*` (Base Station) + last 6 hex of public address = `deviceId`.

Firmware reference: `applications/juxta6-0-prod` (current ship **6.8.0**, log schema **`jxta-nor-csv-v10`**).

## Characteristics

### 1. Node (READ) — `57617368-5505-0001-8000-00805f9b34fb`

CamelCase JSON status + settings:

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

| Key | Notes |
| --- | --- |
| `firmwareVersion` | Companion accepts prefix `6.` only |
| `batteryLevel` / `memoryLevel` | 0–100 |
| `deviceId` | Current ADV name (`JX_*` or `JB_*`) |
| `advInterval` / `scanInterval` | Seconds between 1 s bursts; `0` = off; max 120 |
| `vitalsInterval` | Seconds; hard floor **60** on the Tag |
| `inactivityMultiplier` | 1–10 (companion ignores it; see Gateway) |
| `motionLogging` | bool |
| `isBaseStation` | `false` = Mobile Tag (`JX_`); `true` = Base Station (`JB_`) |
| `deployAt` | 6.8.0+. Delayed Deployment start, Unix UTC seconds; `0` = none. RAM only and cleared at the start of every sync, so it reads `0` on each new connection |

Unknown keys may be ignored.

### 2. Gateway (WRITE) — `57617368-5504-0001-8000-00805f9b34fb`

```json
{
  "timestamp": 1717003200,
  "sendFilenames": true,
  "latitude": 38.6270,
  "longitude": -90.1994,
  "subjectId": "001",
  "experiment": "trial-A",
  "advInterval": 2,
  "scanInterval": 30,
  "vitalsInterval": 60,
  "inactivityMultiplier": 1,
  "motionLogging": true,
  "isBaseStation": false,
  "deployAt": 1717200000,
  "clearMemory": true,
  "reset": true
}
```

| Key | Notes |
| --- | --- |
| `timestamp` | Unix **UTC** epoch seconds (required for logging clock) |
| `sendFilenames` | Request file listing via Filename indications |
| `latitude` / `longitude` | WGS84 degrees from the gateway phone; omit if unavailable. When both present, Tag stores last-known in NVS and writes them on the `time_set` JXS row |
| `isBaseStation` | Role / identity. Changing it **always** clears NOR CSV on the Tag (companion should also send `clearMemory: true`) |
| `clearMemory` | Erase NOR CSV regions |
| `reset` | Disconnect and enter shelf (white LED chirp every 5 s) |
| `deployAt` | 6.8.0+. Delayed Deployment start, Unix UTC seconds; `0` clears. Accepted only when the Tag clock is set, the value is in the future, and it is at most **14 days** (1 209 600 s) ahead; otherwise ignored (RTT warning). Not persisted. On disconnect with a future `deployAt` the Tag advertises only (1 s non-connectable burst every 10 s, no scan / motion / logging) until that time, then starts production. JXS rows `deploy_scheduled` / `deploy_start` |
| `inactivityMultiplier` | Still honoured by firmware; the companion has no UI for it and always sends `1` |
| settings keys | Persisted to NVS; `experiment` may be omitted when empty; `vitalsInterval` clamped to ≥60 |

### 3. Filename (READ/WRITE/INDICATE) — `57617368-5502-0001-8000-00805f9b34fb`

- **WRITE** filename to start transfer (e.g. `JXV20260507.csv`)
- **INDICATE** listing: `name|size;name|size;EOF` (may be chunked; buffer until `EOF`)

### 4. File Transfer (READ/NOTIFY) — `57617368-5503-0001-8000-00805f9b34fb`

- **NOTIFY** UTF-8 body chunks; terminal `"EOF"` (or `"NFF"` if missing). The companion accepts the file only when the body byte count matches the listing size, and retries the filename otherwise.

## Connection sequence

1. Connect (service UUID filter).
2. Read Node; reject if `firmwareVersion` does not start with `6.`.
3. Subscribe to Filename + File Transfer indications.
4. Gateway write: `{"timestamp": <UTC>, "sendFilenames": true}` plus optional `latitude` / `longitude` from the phone.
5. Further Gateway settings writes as needed.
6. LIST → write filename → stream File Transfer until `EOF`.

MTU: Tag negotiates large ATT MTU (companion should exchange MTU; firmware targets 247).

## Advertising status (6.7.0+)

Production and Delayed Deployment (non-connectable) and sync (connectable) adverts carry manufacturer data (`CBAdvertisementDataManufacturerDataKey`), little-endian. Production / Delayed put it in the ADV; sync puts it in the scan response (iOS merges it into the same advertisement data). DFU adverts do not.

Layout v1 (6.7.0) is bytes 0–9 (10 bytes). Layout v2 (6.8.0+) appends bytes 10–12 (13 bytes). Readers accept version `1` with ≥10 bytes, or version ≥`2` with ≥13 bytes.

| Bytes | Field |
| --- | --- |
| 0–1 | Company ID `0xFFFF` (Bluetooth SIG test/development) |
| 2 | Layout version (`1` or `2`) |
| 3 | Battery % (CR2032 estimate, same as Node `batteryLevel`) |
| 4–5 | JXV kB (sum of all JXV file lengths ÷ 1024) |
| 6–7 | JXB kB (same for JXB) |
| 8–9 | Motion count since the last JXV row (since boot during sync; `0` when `motionLogging` is off or during Delayed Deployment) |
| 10 | v2: mode — `0` production, `1` sync, `2` Delayed Deployment |
| 11–12 | v2: minutes until `deployAt`, rounded up (`0` = none; production always `0`) |

Production Tags skip mode-2 peers when scanning, so Tags waiting in Delayed Deployment never appear in JXB. The companion plots mode-2 points in amber ("Delayed").

JXV / JXB kB are a liveness trend: they climb over days, drop to ~0 after `clearMemory`, and go flat when a region is full.

## Daily packages on disk (companion)

```text
Documents/
  JX_A1B2C3/          # or JB_A1B2C3 for a base
    JXS20260507.csv
    JXV20260507.csv
    JXB20260507.csv
```

## NOR CSV (schema v10)

| File | Columns |
| --- | --- |
| JXS | `unix,event,device_id,subject_id,experiment,fw_version,scan_interval_s,adv_interval_s,vitals_interval_s,ble_name,latitude,longitude` |
| JXV | `sec,motion,batt_v,temp_c,humidity,lux` |
| JXB | `sec,peer_id,rssi` |

`sec` is day-relative UTC seconds (`unix % 86400`). Absolute time = UTC midnight of `YYYYMMDD` + `sec`. JXV `lux` is a whole number from the TEMT6200 (empty cell if the sample failed). JXB `peer_id` is `X` or `B` + 6 hex (reconstruct `JX_`/`JB_` for display).
