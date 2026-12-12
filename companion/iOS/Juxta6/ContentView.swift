//
//  ContentView.swift
//  Juxta6
//
//  Created by Matt Gaidica on 8/11/25.
//

import SwiftUI
import UIKit
import CoreBluetooth
import CoreLocation
import UniformTypeIdentifiers
import Charts

// MARK: - BLE UUIDs
struct HublinkUUIDs {
    static let service = CBUUID(string: "57617368-5501-0001-8000-00805f9b34fb")
    static let filename = CBUUID(string: "57617368-5502-0001-8000-00805f9b34fb")
    static let fileTransfer = CBUUID(string: "57617368-5503-0001-8000-00805f9b34fb")
    static let gateway = CBUUID(string: "57617368-5504-0001-8000-00805f9b34fb")
    static let node = CBUUID(string: "57617368-5505-0001-8000-00805f9b34fb")
}

// MARK: - Gateway location + Open-Meteo ambient °C
/// Continuous location (~10 s) for the clock subtitle and Tag sync; outdoor °C
/// once per app session plus hourly refresh for the clock subtitle only.
final class GatewayLocationHelper: NSObject, CLLocationManagerDelegate {
    static let shared = GatewayLocationHelper()

    static let locationIntervalSeconds: TimeInterval = 10
    static let tempRefreshSeconds: TimeInterval = 3600

    /// Called on the main queue whenever lat/lon and/or temp change.
    var onContextUpdate: ((Double?, Double?, Double?) -> Void)?

    private let manager = CLLocationManager()
    private var locationTimer: Timer?
    private var tempTimer: Timer?
    private var locationContinuation: CheckedContinuation<CLLocation?, Never>?
    private var locationTimeoutWork: DispatchWorkItem?
    private var authWaiters: [CheckedContinuation<CLAuthorizationStatus, Never>] = []
    private var started = false
    private var lastLatitude: Double?
    private var lastLongitude: Double?
    private var lastTempC: Double?
    private var didFetchTempThisSession = false
    private var inFlightLocation = false

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// Latest values for Tag handshake (may be nil until first fix / fetch).
    var currentLatitude: Double? { lastLatitude }
    var currentLongitude: Double? { lastLongitude }
    var currentTempC: Double? { lastTempC }

    func startMonitoring(seedLatitude: Double? = nil, seedLongitude: Double? = nil, seedTempC: Double? = nil) {
        guard !started else { return }
        started = true
        if let seedLatitude, let seedLongitude {
            lastLatitude = seedLatitude
            lastLongitude = seedLongitude
        }
        if let seedTempC {
            lastTempC = seedTempC
        }
        publish()
        Task { @MainActor in
            await self.ensureAuthorized()
            self.scheduleLocationPolling()
            self.scheduleHourlyTempRefresh()
            // Kick immediately so the UI updates without waiting for the first tick.
            await self.pollLocationOnce()
        }
    }

    func stopMonitoring() {
        started = false
        locationTimer?.invalidate()
        locationTimer = nil
        tempTimer?.invalidate()
        tempTimer = nil
        locationTimeoutWork?.cancel()
        locationTimeoutWork = nil
        if let cont = locationContinuation {
            locationContinuation = nil
            cont.resume(returning: nil)
        }
    }

    @MainActor
    private func ensureAuthorized() async {
        let status = manager.authorizationStatus
        if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    _ = await withCheckedContinuation { (cont: CheckedContinuation<CLAuthorizationStatus, Never>) in
                        self.authWaiters.append(cont)
                    }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                }
                await group.next()
                group.cancelAll()
                // If the sleep won, resume any leftover waiters so we don't hang.
                if !self.authWaiters.isEmpty {
                    let waiters = self.authWaiters
                    self.authWaiters.removeAll()
                    for w in waiters {
                        w.resume(returning: self.manager.authorizationStatus)
                    }
                }
            }
        }
    }

    private func scheduleLocationPolling() {
        locationTimer?.invalidate()
        locationTimer = Timer.scheduledTimer(withTimeInterval: Self.locationIntervalSeconds, repeats: true) { [weak self] _ in
            Task { await self?.pollLocationOnce() }
        }
        if let locationTimer {
            RunLoop.main.add(locationTimer, forMode: .common)
        }
    }

    private func scheduleHourlyTempRefresh() {
        tempTimer?.invalidate()
        tempTimer = Timer.scheduledTimer(withTimeInterval: Self.tempRefreshSeconds, repeats: true) { [weak self] _ in
            Task { await self?.refreshTempIfPossible(force: true) }
        }
        if let tempTimer {
            RunLoop.main.add(tempTimer, forMode: .common)
        }
    }

    private func pollLocationOnce() async {
        guard !inFlightLocation else { return }
        let status = manager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            publish()
            return
        }

        inFlightLocation = true
        let location = await requestLocation(timeoutSeconds: 8)
        inFlightLocation = false

        if let location {
            lastLatitude = location.coordinate.latitude
            lastLongitude = location.coordinate.longitude
            publish()
            if !didFetchTempThisSession {
                await refreshTempIfPossible(force: false)
            }
        } else {
            publish()
        }
    }

    private func refreshTempIfPossible(force: Bool) async {
        guard let lat = lastLatitude, let lon = lastLongitude else { return }
        if !force && didFetchTempThisSession { return }
        if let t = await Self.fetchOpenMeteoTempC(latitude: lat, longitude: lon, timeoutSeconds: 8) {
            lastTempC = t
            didFetchTempThisSession = true
            publish()
        }
    }

    private func publish() {
        let lat = lastLatitude
        let lon = lastLongitude
        let temp = lastTempC
        DispatchQueue.main.async {
            self.onContextUpdate?(lat, lon, temp)
        }
    }

    /// Best-effort single fix; returns nil on deny, error, or timeout.
    private func requestLocation(timeoutSeconds: TimeInterval) async -> CLLocation? {
        let status = manager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            if locationContinuation != nil {
                continuation.resume(returning: nil)
                return
            }
            locationContinuation = continuation
            let work = DispatchWorkItem { [weak self] in
                self?.finishLocation(nil)
            }
            locationTimeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
            manager.requestLocation()
        }
    }

    private func finishLocation(_ location: CLLocation?) {
        locationTimeoutWork?.cancel()
        locationTimeoutWork = nil
        guard let cont = locationContinuation else { return }
        locationContinuation = nil
        cont.resume(returning: location)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        // Ignore the initial / intermediate .notDetermined callbacks so we don't
        // resume auth waiters before the user answers the permission sheet.
        if status != .notDetermined, !authWaiters.isEmpty {
            let waiters = authWaiters
            authWaiters.removeAll()
            for w in waiters {
                w.resume(returning: status)
            }
        }
        if status == .authorizedWhenInUse || status == .authorizedAlways, started {
            Task { await self.pollLocationOnce() }
        } else if started {
            publish()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        finishLocation(locations.last)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finishLocation(nil)
    }

    static func fetchOpenMeteoTempC(latitude: Double, longitude: Double,
                                    timeoutSeconds: TimeInterval = 5) async -> Double? {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "current", value: "temperature_2m"),
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutSeconds
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let current = root["current"] as? [String: Any] else {
                return nil
            }
            if let n = current["temperature_2m"] as? Double { return n }
            if let n = current["temperature_2m"] as? NSNumber { return n.doubleValue }
            return nil
        } catch {
            return nil
        }
    }
}

// MARK: - Device Info

/// ADV names are `JX_`/`JB_` + 6 hex; JXB stores `X`/`B` + 6 hex.
enum JuxtaPeerID {
    static func isDeviceFolderID(_ id: String) -> Bool {
        id.hasPrefix("JX_") || id.hasPrefix("JB_")
    }

    /// True for a full ADV identity: `JX_`/`JB_` + exactly 6 hex digits.
    static func isAdvIdentity(_ id: String) -> Bool {
        let p = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.count == 9, isDeviceFolderID(p) else { return false }
        let hex = p.dropFirst(3)
        return hex.count == 6 && hex.allSatisfy { $0.isHexDigit }
    }

    /// Reconstruct user-facing ADV name from a JXB `peer_id` cell.
    static func displayName(fromStored peer: String) -> String {
        let p = peer.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("JX_") || p.hasPrefix("JB_") { return p }
        if p.count == 7 {
            let role = p.first!
            let hex = String(p.dropFirst())
            if role == "X" || role == "x" { return "JX_\(hex)" }
            if role == "B" || role == "b" { return "JB_\(hex)" }
        }
        if p.count == 6 { return "JX_\(p)" } // legacy v8 bare hex
        return p
    }

    /// Swap or set Mobile/Base ADV prefix, preserving the 6-hex suffix when present.
    static func withRole(from name: String, isBaseStation: Bool) -> String {
        let prefix = isBaseStation ? "JB_" : "JX_"
        if name.count >= 9, name.hasPrefix("JX_") || name.hasPrefix("JB_") {
            return prefix + String(name.suffix(6))
        }
        if name.count == 6 { return prefix + name }
        if name.hasPrefix("JX_") { return name.replacingOccurrences(of: "JX_", with: prefix) }
        if name.hasPrefix("JB_") { return name.replacingOccurrences(of: "JB_", with: prefix) }
        return prefix + name
    }
}

struct DiscoveredDevice: Identifiable {
    let id = UUID()
    let peripheral: CBPeripheral
    var rssi: Int?
    
    var name: String? {
        return peripheral.name
    }
}

// MARK: - Daily Package Model
struct DailyPackage: Identifiable {
    let id = UUID()
    let dateKey: String      // e.g. "20260507"
    let deviceID: String     // e.g. "JX_XXXXXX"
    var files: [String: URL] // filename -> local URL
    /// Latest `contentModificationDate` among local CSVs; used for ordering because `dateKey` is day-only.
    let lastFileWriteAt: Date

    init(dateKey: String, deviceID: String, files: [String: URL] = [:], lastFileWriteAt: Date = .distantPast) {
        self.dateKey = dateKey
        self.deviceID = deviceID
        self.files = files
        self.lastFileWriteAt = lastFileWriteAt
    }

    /// Strongest signal for “most recently transferred” on this device; falls back to local noon on `dateKey` when mtimes are unavailable (e.g. in-memory listing paths).
    static func resolvedLastFileWriteAt(files: [String: URL], dateKey: String) -> Date {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        var best = Date.distantPast
        for (_, url) in files {
            guard let vals = try? url.resourceValues(forKeys: keys),
                  let d = vals.contentModificationDate else { continue }
            if d > best { best = d }
        }
        if best > .distantPast { return best }
        return noonOnDateKey(dateKey) ?? .distantPast
    }

    private static func noonOnDateKey(_ key: String) -> Date? {
        guard key.count == 8, key.allSatisfy({ $0.isNumber }) else { return nil }
        guard let y = Int(key.prefix(4)),
              let m = Int(key.dropFirst(4).prefix(2)),
              let d = Int(key.suffix(2)) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12, minute: 0, second: 0))
    }

    var displayDate: String {
        let inputFormatter = DateFormatter()
        inputFormatter.dateFormat = "yyyyMMdd"
        if let date = inputFormatter.date(from: dateKey) {
            let outputFormatter = DateFormatter()
            outputFormatter.dateStyle = .long
            return outputFormatter.string(from: date)
        }
        return dateKey
    }

    var vitalsURL: URL?    { files.first(where: { $0.key.hasPrefix("JXV") })?.value }
    var settingsURL: URL?  { files.first(where: { $0.key.hasPrefix("JXS") })?.value }
    var bleURL: URL?       { files.first(where: { $0.key.hasPrefix("JXB") })?.value }
    var isComplete: Bool   { vitalsURL != nil && settingsURL != nil && bleURL != nil }
    var fileCount: Int     { files.count }
}

// MARK: - Package Store
class PackageStore: ObservableObject {
    @Published var packages: [DailyPackage] = []

    enum StoreError: Error { case noDocumentsDirectory }

    private static let archivedKeysDefaultsKey = "archivedPackageKeys"
    @Published private(set) var archivedKeys: Set<String>

    init() {
        archivedKeys = Set(UserDefaults.standard.stringArray(forKey: Self.archivedKeysDefaultsKey) ?? [])
        refresh()
    }

    static func packageKey(deviceID: String, dateKey: String) -> String {
        "\(deviceID)|\(dateKey)"
    }

    private func packageKey(for package: DailyPackage) -> String {
        Self.packageKey(deviceID: package.deviceID, dateKey: package.dateKey)
    }

    private func persistArchivedKeys() {
        UserDefaults.standard.set(Array(archivedKeys), forKey: Self.archivedKeysDefaultsKey)
    }

    func isArchived(_ package: DailyPackage) -> Bool {
        archivedKeys.contains(packageKey(for: package))
    }

    func archive(_ package: DailyPackage) {
        archivedKeys.insert(packageKey(for: package))
        persistArchivedKeys()
    }

    func archiveAll() {
        for pkg in packages {
            archivedKeys.insert(packageKey(for: pkg))
        }
        persistArchivedKeys()
    }

    func unarchive(_ package: DailyPackage) {
        archivedKeys.remove(packageKey(for: package))
        persistArchivedKeys()
    }

    private func clearArchiveState(deviceID: String, dateKey: String) {
        archivedKeys.remove(Self.packageKey(deviceID: deviceID, dateKey: dateKey))
        persistArchivedKeys()
    }

    private func pruneStaleArchivedKeys(against packages: [DailyPackage]) {
        let liveKeys = Set(packages.map { packageKey(for: $0) })
        let pruned = archivedKeys.intersection(liveKeys)
        guard pruned.count != archivedKeys.count else { return }
        archivedKeys = pruned
        persistArchivedKeys()
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            var deviceMap: [String: [String: DailyPackage]] = [:]
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }

            let deviceDirs = (try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
            for deviceDir in deviceDirs {
                let isDir = (try? deviceDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let deviceID = deviceDir.lastPathComponent
                guard JuxtaPeerID.isDeviceFolderID(deviceID) else { continue }

                let csvFiles = (try? fm.contentsOfDirectory(at: deviceDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
                for fileURL in csvFiles {
                    let name = fileURL.lastPathComponent
                    guard let key = Self.dateKey(from: name) else { continue }
                    if deviceMap[deviceID] == nil { deviceMap[deviceID] = [:] }
                    if deviceMap[deviceID]![key] == nil {
                        deviceMap[deviceID]![key] = DailyPackage(dateKey: key, deviceID: deviceID, files: [:])
                    }
                    deviceMap[deviceID]![key]!.files[name] = fileURL
                }
            }

            var result: [DailyPackage] = []
            for (deviceID, dateMap) in deviceMap {
                for (key, pkg) in dateMap {
                    let writeAt = DailyPackage.resolvedLastFileWriteAt(files: pkg.files, dateKey: key)
                    result.append(DailyPackage(dateKey: key, deviceID: deviceID, files: pkg.files, lastFileWriteAt: writeAt))
                }
            }
            result.sort {
                if $0.lastFileWriteAt != $1.lastFileWriteAt { return $0.lastFileWriteAt > $1.lastFileWriteAt }
                if $0.dateKey != $1.dateKey { return $0.dateKey > $1.dateKey }
                return $0.deviceID > $1.deviceID
            }

            DispatchQueue.main.async {
                self.packages = result
                self.pruneStaleArchivedKeys(against: result)
            }
        }
    }

    @discardableResult
    func save(filename: String, content: String, deviceID: String) throws -> URL {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw StoreError.noDocumentsDirectory
        }
        let deviceDir = docs.appendingPathComponent(deviceID)
        try fm.createDirectory(at: deviceDir, withIntermediateDirectories: true)
        let fileURL = deviceDir.appendingPathComponent(filename)
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        if let dateKey = Self.dateKey(from: filename) {
            clearArchiveState(deviceID: deviceID, dateKey: dateKey)
        }
        return fileURL
    }

    func delete(_ package: DailyPackage) {
        let fm = FileManager.default
        for (_, url) in package.files { try? fm.removeItem(at: url) }
        clearArchiveState(deviceID: package.deviceID, dateKey: package.dateKey)
        refresh()
    }

    static func dateKey(from filename: String) -> String? {
        // "JXV20260507.csv" -> "20260507"
        guard filename.hasPrefix("JX"),
              filename.count >= 14,
              filename.hasSuffix(".csv") else { return nil }
        let start = filename.index(filename.startIndex, offsetBy: 3)
        let end = filename.index(start, offsetBy: 8, limitedBy: filename.endIndex) ?? filename.endIndex
        let key = String(filename[start..<end])
        guard key.count == 8, key.allSatisfy({ $0.isNumber }) else { return nil }
        return key
    }
}

// MARK: - App State
class AppState: ObservableObject {
    /// Advertisement RSSI plot data (its own ObservableObject so advertisements don't redraw all of ContentView).
    let scanPlot = ScanPlotModel()
    @Published var isScanning = false
    @Published var isConnected = false
    @Published var discoveredDevices: [DiscoveredDevice] = []
    @Published var connectedDevice: CBPeripheral?
    /// Maskable GAP name (CoreBluetooth `peripheral.name` is not writable after role Push).
    @Published var connectedDeviceDisplayName: String = ""
    @Published var connectedDeviceRSSI: Int = 0
    @Published var terminalLog: [String] = []
    @Published var connectionStatus = "Ready"
    @Published var availablePackages: [DailyPackage] = []
    @Published var selectedPackageDates: Set<String> = []
    @Published var isTransferringPackage = false
    /// Files finished in the current multi-day pull (saved or skipped).
    @Published var transferCompletedFiles = 0
    /// Files queued for the current multi-day pull.
    @Published var transferTotalFiles = 0
    /// Short in-progress label, e.g. "Vitals May 7 · 1/6".
    @Published var transferStatusLabel = ""

    var transferFraction: Double {
        guard transferTotalFiles > 0 else { return 0 }
        return min(1, Double(transferCompletedFiles) / Double(transferTotalFiles))
    }
    @Published var showClearMemoryAlert = false
    @Published var showShelfModeAlert = false
    @Published var showDefaultSettingsAlert = false
    @Published var showIncompatibleFirmwareAlert = false
    @Published var currentTime = ""
    /// Small subtitle under the clock: last gateway lat/lon + ambient °C/°F.
    @Published var gatewayContextLine = "Location unavailable"
    /// Latest values for Tag sync (also mirrored in UserDefaults).
    @Published var lastLatitude: Double? = nil
    @Published var lastLongitude: Double? = nil
    @Published var lastTempC: Double? = nil
    @Published var batteryLevel: Int? = nil
    @Published var transferredDateKeys: Set<String> = []
    @Published var pushFeedback: String = ""
    /// Push blocked by a local check (shown in red next to Push).
    @Published var pushError: String = ""
    @Published var showShelfDisconnectOverlay = false
    /// True after compatible Juxta6 node JSON read populates Device Settings (or ladybug debug seed).
    @Published var hasFullNodeDeviceSettings = false
    /// Ladybug-only: connected UI without BLE — enables simulated Push. Cleared on real disconnect / ladybug off.
    @Published var isDebugDeviceSession = false

    private var shelfDisconnectTimeoutWorkItem: DispatchWorkItem?

    /// After "Reset to Shelf Mode", the node disconnects shortly; mask the stale connected UI until `didDisconnect` or timeout.
    func beginShelfDisconnectAwait() {
        shelfDisconnectTimeoutWorkItem?.cancel()
        showShelfDisconnectOverlay = true
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.showShelfDisconnectOverlay {
                self.showShelfDisconnectOverlay = false
                self.log("WARN: Shelf mode — no disconnect within 10s; dismissed overlay")
            }
        }
        shelfDisconnectTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    func endShelfDisconnectAwait() {
        shelfDisconnectTimeoutWorkItem?.cancel()
        shelfDisconnectTimeoutWorkItem = nil
        showShelfDisconnectOverlay = false
    }

    func resetSettingsToDefaults() {
        advInterval = 2
        scanInterval = 30
        advOff = false
        scanOff = false
        motionOff = false
        isBaseStation = false
        deployAt = nil
        log("Settings reset to defaults")
    }
    @Published var memoryLevel: Int? = nil
    @Published var firmwareVersion: String? = nil

    // Session settings (populated from node on connect).
    // When adding fields here, update SettingsSnapshot + applyDebugDeviceSettingsSession() (ladybug).
    @Published var subjectID: String = ""
    @Published var experiment: String = ""
    @Published var advInterval = 2
    @Published var scanInterval = 30
    @Published var advOff = false
    @Published var scanOff = false
    /// Firmware still supports `inactivityMultiplier` (scan interval × N while inactive); the
    /// companion has no UI for it and always pushes this value.
    static let pinnedInactivityMultiplier = 1
    /// When true, motion logging is disabled (`motionLogging: false`).
    @Published var motionOff = false
    /// Base Station advertises as `JB_*`; Mobile Tag as `JX_*` (default).
    @Published var isBaseStation = false
    /// Delayed Deployment start (gateway `deployAt`, Unix s; nil = off / start on disconnect).
    /// RAM only on the tag and cleared every sync, so the node reports 0 on each new connection.
    @Published var deployAt: Date? = nil

    /// Firmware `JUXTA_MAX_DEPLOY_DELAY_S`.
    static let maxDeployDelay: TimeInterval = 14 * 86_400
    /// Firmware `DELAYED_ADV_INTERVAL_S`.
    static let delayedAdvIntervalS = 10

    static func clampAdvOrScanInterval(_ value: Int) -> Int {
        if value <= 0 { return 0 }
        return max(1, min(120, value))
    }

    /// Whole-minute precision so the picker, baseline, and pushed Unix seconds agree.
    static func wholeMinute(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    /// Default when the user turns Delayed Deployment on: top of the hour, one day out.
    static func defaultDeployAt(now: Date = Date()) -> Date {
        let dayOut = now.addingTimeInterval(86_400)
        return Calendar.current.dateInterval(of: .hour, for: dayOut)?.end ?? wholeMinute(dayOut)
    }

    /// nil when `date` is pushable (nil = off, or in the future and within 14 days).
    static func deployAtValidationError(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        if date <= now { return "Deploy time has passed — pick a new time or Clear" }
        if date.timeIntervalSince(now) > maxDeployDelay { return "Deploy time must be within 14 days" }
        return nil
    }

    /// "in 2 d 4 h", "in 3 h 12 m", "in 5 m", or "now".
    static func deployRelativeText(_ date: Date, now: Date = Date()) -> String {
        let total = Int(date.timeIntervalSince(now))
        if total <= 0 { return "now" }
        let minutes = (total + 59) / 60
        let d = minutes / 1440, h = (minutes % 1440) / 60, m = minutes % 60
        if d > 0 { return "in \(d) d \(h) h" }
        if h > 0 { return "in \(h) h \(m) m" }
        return "in \(m) m"
    }

    static func deployDateText(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }

    /// Snapshot of settings as they exist on the connected device (after node read or successful Push).
    /// Compared against the live values to detect unsaved edits.
    /// When adding/removing fields here, also update `applyDebugDeviceSettingsSession()` (ladybug UI testing).
    private struct SettingsSnapshot: Equatable {
        var subjectID: String
        var experiment: String
        var advInterval: Int
        var scanInterval: Int
        var advOff: Bool
        var scanOff: Bool
        var motionOff: Bool
        var isBaseStation: Bool
        var deployAt: Date?
    }
    @Published private var settingsBaseline: SettingsSnapshot? = nil

    func captureSettingsBaseline() {
        settingsBaseline = SettingsSnapshot(
            subjectID: subjectID,
            experiment: experiment,
            advInterval: advInterval,
            scanInterval: scanInterval,
            advOff: advOff,
            scanOff: scanOff,
            motionOff: motionOff,
            isBaseStation: isBaseStation,
            deployAt: deployAt
        )
    }

    /// Message for the Disconnect confirmation when the device holds a Delayed Deployment
    /// time (from the last node read / Push, not unpushed edits); nil when none is set.
    func delayedDisconnectMessage(now: Date = Date()) -> String? {
        guard let baseline = settingsBaseline, let deployAt = baseline.deployAt else { return nil }
        let name = connectedDeviceDisplayName.isEmpty ? "The device" : connectedDeviceDisplayName
        let adv = baseline.advOff ? "Off" : "\(baseline.advInterval) s"
        let scan = baseline.scanOff ? "Off" : "\(baseline.scanInterval) s"
        let motion = baseline.motionOff ? "Off" : "On"
        let settings = "Adv \(adv) / Scan \(scan) / Motion \(motion)"
        if deployAt <= now {
            return "The Delayed Deployment time (\(AppState.deployDateText(deployAt))) has passed. \(name) will start logging immediately with \(settings)."
        }
        return "\(name) will advertise only (every \(AppState.delayedAdvIntervalS) s) until \(AppState.deployDateText(deployAt)) (\(AppState.deployRelativeText(deployAt, now: now))), then start logging with \(settings)."
    }

    func clearSettingsBaseline() {
        settingsBaseline = nil
    }

    /// Revert live fields to the last node/Push baseline (discard local edits).
    func discardSettingsEdits() {
        guard let baseline = settingsBaseline else { return }
        subjectID = baseline.subjectID
        experiment = baseline.experiment
        advInterval = baseline.advInterval
        scanInterval = baseline.scanInterval
        advOff = baseline.advOff
        scanOff = baseline.scanOff
        motionOff = baseline.motionOff
        isBaseStation = baseline.isBaseStation
        deployAt = baseline.deployAt
        pushFeedback = ""
        pushError = ""
        log("Settings edits discarded (restored from device baseline)")
    }

    /// Ladybug debug connect: seed session settings + baseline so Edit / Unsaved / Done / Push work without BLE.
    /// KEEP IN SYNC with `SettingsSnapshot` and the live `@Published` session settings above whenever those change.
    func applyDebugDeviceSettingsSession() {
        // Mirror production defaults / a plausible node payload — same fields as SettingsSnapshot.
        subjectID = "DEBUG"
        experiment = "debug"
        advInterval = 2
        scanInterval = 30
        advOff = false
        scanOff = false
        motionOff = false
        isBaseStation = false
        deployAt = nil
        firmwareVersion = "6.0.0-debug"
        hasFullNodeDeviceSettings = true
        isDebugDeviceSession = true
        connectedDeviceDisplayName = "JX_DEBUG0"
        pushFeedback = ""
        pushError = ""
        captureSettingsBaseline()
        log("DEBUG: Seeded device settings baseline (keep applyDebugDeviceSettingsSession in sync with SettingsSnapshot)")
    }

    /// Ladybug debug disconnect: drop the fake node settings session.
    func clearDebugDeviceSettingsSession() {
        clearSettingsBaseline()
        hasFullNodeDeviceSettings = false
        isDebugDeviceSession = false
        pushFeedback = ""
        pushError = ""
        deployAt = nil
        firmwareVersion = nil
        connectedDeviceDisplayName = ""
        isBaseStation = false
        log("DEBUG: Cleared device settings baseline")
    }

    func resetNodeDeviceSettingsAvailability() {
        hasFullNodeDeviceSettings = false
        isDebugDeviceSession = false
        showClearMemoryAlert = false
        showShelfModeAlert = false
    }

    var hasUnsavedSettings: Bool {
        guard let baseline = settingsBaseline else { return false }
        let current = SettingsSnapshot(
            subjectID: subjectID,
            experiment: experiment,
            advInterval: advInterval,
            scanInterval: scanInterval,
            advOff: advOff,
            scanOff: scanOff,
            motionOff: motionOff,
            isBaseStation: isBaseStation,
            deployAt: deployAt
        )
        return current != baseline
    }

    /// True when Edit role differs from the last node/Push baseline.
    var isBaseStationDirty: Bool {
        guard let baseline = settingsBaseline else { return false }
        return baseline.isBaseStation != isBaseStation
    }

    /// If Subject still looks like an ADV identity (`JX_`/`JB_` + 6 hex), rewrite
    /// its prefix to match the current role. Custom subjects are left alone.
    @discardableResult
    func syncSubjectPrefixWithRoleIfNeeded() -> Bool {
        let trimmed = subjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard JuxtaPeerID.isAdvIdentity(trimmed) else { return false }
        let next = JuxtaPeerID.withRole(from: trimmed, isBaseStation: isBaseStation)
        guard next != trimmed else { return false }
        subjectID = next
        return true
    }
    
    private var clearDevicesTimer: Timer?
    private var clockTimer: Timer?
    private var rssiTimer: Timer?
    
    func log(_ message: String) {
        let timestamp = DateFormatter.logFormatter.string(from: Date())
        terminalLog.append("[\(timestamp)] \(message)")
        if terminalLog.count > 1000 {
            terminalLog.removeFirst(100)
        }
    }
    
    func clearLog() {
        terminalLog.removeAll()
    }
    
    
    func scheduleClearDevices() {
        // Cancel existing timer
        clearDevicesTimer?.invalidate()
        
        // Schedule new timer to clear devices after 30 seconds
        clearDevicesTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                self?.discoveredDevices.removeAll()
            }
        }
        RunLoop.main.add(clearDevicesTimer!, forMode: .common)
    }
    
    func cancelClearDevices() {
        clearDevicesTimer?.invalidate()
        clearDevicesTimer = nil
    }

    func startClock() {
        loadGatewayContextFromDefaults()
        updateTime()
        clockTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            self.updateTime()
        }
        startGatewayContextMonitoring()
    }
    
    func stopClock() {
        clockTimer?.invalidate()
        clockTimer = nil
        GatewayLocationHelper.shared.stopMonitoring()
        GatewayLocationHelper.shared.onContextUpdate = nil
    }

    private func startGatewayContextMonitoring() {
        let helper = GatewayLocationHelper.shared
        helper.onContextUpdate = { [weak self] lat, lon, tempC in
            self?.updateGatewayContext(lat: lat, lon: lon, tempC: tempC)
        }
        helper.startMonitoring(
            seedLatitude: lastLatitude,
            seedLongitude: lastLongitude,
            seedTempC: lastTempC
        )
    }
    
    func startRSSIMonitoring(bleManager: BLEManager) {
        stopRSSIMonitoring()
        rssiTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            bleManager.readRSSI()
        }
    }
    
    func stopRSSIMonitoring() {
        rssiTimer?.invalidate()
        rssiTimer = nil
    }
    
    private func updateTime() {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd MMM yy • HH:mm:ss"
        currentTime = formatter.string(from: Date())
    }

    private static let udLatKey = "gateway.lastLatitude"
    private static let udLonKey = "gateway.lastLongitude"
    private static let udTempKey = "gateway.lastTempC"
    private static let udHasLocKey = "gateway.hasLocation"
    private static let udHasTempKey = "gateway.hasTemp"

    func loadGatewayContextFromDefaults() {
        let ud = UserDefaults.standard
        let hasLoc = ud.bool(forKey: Self.udHasLocKey)
        let hasTemp = ud.bool(forKey: Self.udHasTempKey)
        let lat = hasLoc ? ud.double(forKey: Self.udLatKey) : nil
        let lon = hasLoc ? ud.double(forKey: Self.udLonKey) : nil
        let tempC = hasTemp ? ud.double(forKey: Self.udTempKey) : nil
        lastLatitude = lat
        lastLongitude = lon
        lastTempC = tempC
        gatewayContextLine = Self.formatGatewayContext(lat: lat, lon: lon, tempC: tempC)
    }

    func updateGatewayContext(lat: Double?, lon: Double?, tempC: Double?) {
        let ud = UserDefaults.standard
        if let lat, let lon {
            ud.set(lat, forKey: Self.udLatKey)
            ud.set(lon, forKey: Self.udLonKey)
            ud.set(true, forKey: Self.udHasLocKey)
            lastLatitude = lat
            lastLongitude = lon
        }
        if let tempC {
            ud.set(tempC, forKey: Self.udTempKey)
            ud.set(true, forKey: Self.udHasTempKey)
            lastTempC = tempC
        }
        gatewayContextLine = Self.formatGatewayContext(
            lat: lastLatitude,
            lon: lastLongitude,
            tempC: lastTempC
        )
    }

    static func formatGatewayContext(lat: Double?, lon: Double?, tempC: Double?) -> String {
        // Location only; outdoor °C/°F is rendered with an icon in clockView.
        _ = tempC
        if let lat, let lon {
            return String(format: "%.4f, %.4f", lat, lon)
        }
        return "Location unavailable"
    }

    static func formatOutdoorTemp(tempC: Double) -> String {
        let tempF = tempC * 9.0 / 5.0 + 32.0
        return String(format: "%.0f°C / %.0f°F", tempC, tempF)
    }
}

// MARK: - BLE Manager
class BLEManager: NSObject, ObservableObject {
    private var centralManager: CBCentralManager?
    private var connectedPeripheral: CBPeripheral?
    private var filenameCharacteristic: CBCharacteristic?
    private var fileTransferCharacteristic: CBCharacteristic?
    private var gatewayCharacteristic: CBCharacteristic?
    private var nodeCharacteristic: CBCharacteristic?

    @Published var appState: AppState
    private var packageStore: PackageStore
    private var filesToTransfer: [String] = []
    private var currentFileIndex = 0
    private var currentTransferFilename = ""
    /// Listing `name|size` byte counts. A notify transfer is accepted only when the body matches.
    private var listedFileBytes: [String: Int] = [:]
    private var fileAttempt = 0
    private var transferWatchdog: DispatchWorkItem?
    private var currentTransferDeviceID = ""
    private var currentTransferDateKey = ""
    private var stagingContent = ""
    private var sessionHandshakeStarted = false
    /// Accumulates filename-characteristic indications until listing is complete (`EOF` / full `…;EOF` frame).
    private var filenameListingBuffer = ""
    /// Remaining date keys for the current pull, oldest first, not including the day in flight.
    private var packageQueue: [String] = []
    private var queueDeviceID = ""
    /// Bumped to drop a `asyncAfter` that would otherwise start the next file after cancel.
    private var transferGeneration = 0
    private var packageHadSaveFailure = false
    /// True once the in-flight file has been saved or skipped, so EOF and a write error cannot both advance it.
    private var currentFileSettled = true

    private static let scanTimeoutSeconds: TimeInterval = 120
    private var scanTimeoutWork: DispatchWorkItem?
    /// Duplicate advertisements arrive many times per second; the connectable list only refreshes RSSI this often.
    private var lastListRSSIUpdate: [UUID: Date] = [:]
    private var loggedPlotDevices: Set<UUID> = []

    init(appState: AppState, packageStore: PackageStore) {
        self.appState = appState
        self.packageStore = packageStore
        super.init()
        self.centralManager = CBCentralManager(delegate: self, queue: nil)
    }
    
    func startScanning() {
        guard let centralManager = centralManager,
              centralManager.state == .poweredOn else {
            appState.log("ERROR: Bluetooth not available - State: \(centralManager?.state.rawValue ?? -1)")
            return
        }
        
        scanTimeoutWork?.cancel()
        appState.isScanning = true
        appState.discoveredDevices.removeAll()
        appState.scanPlot.beginScan()
        lastListRSSIUpdate.removeAll()
        loggedPlotDevices.removeAll()
        appState.cancelClearDevices() // Cancel any pending clear timer
        appState.log("Starting BLE scan (unfiltered; plotting JX_/JB_ names and Hublink service \(HublinkUUIDs.service.uuidString))")
        
        // Unfiltered: production (logging) advertisements are non-connectable, name-only (JX_/JB_), no service UUID.
        // Duplicates on so every advertisement is plotted (iOS delivers these in the foreground only).
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        
        armScanTimeout()
    }

    /// Stop scanning after 120 seconds (cancelled by a manual stop so it can't end a later scan early).
    private func armScanTimeout() {
        scanTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.stopScanning()
        }
        scanTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scanTimeoutSeconds, execute: work)
    }

    /// The scan-plot detail sheet keeps a running scan going; closing it re-arms a full timeout.
    func setScanTimeoutSuspended(_ suspended: Bool) {
        guard appState.isScanning else { return }
        if suspended {
            scanTimeoutWork?.cancel()
            scanTimeoutWork = nil
        } else {
            armScanTimeout()
        }
    }
    
    func stopScanning() {
        scanTimeoutWork?.cancel()
        scanTimeoutWork = nil
        centralManager?.stopScan()
        appState.scanPlot.endScan()
        appState.isScanning = false
        appState.log("Scan stopped")
        appState.scheduleClearDevices()
    }
    
    func connect(to peripheral: CBPeripheral) {
        appState.log("Connecting to \(peripheral.name ?? "Unknown")...")
        centralManager?.connect(peripheral, options: nil)
    }
    
    func disconnect() {
        if let peripheral = connectedPeripheral {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
    }
    
    func forceDisconnect() {
        if let peripheral = connectedPeripheral {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
    }
    
    @discardableResult
    private func writeGatewayJSONObject(_ object: [String: Any]) -> Bool {
        guard let characteristic = gatewayCharacteristic else {
            appState.log("ERROR: Gateway characteristic not available")
            return false
        }
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            guard let payload = String(data: jsonData, encoding: .utf8) else {
                appState.log("ERROR: Gateway JSON UTF-8 encode failed")
                return false
            }
            connectedPeripheral?.writeValue(jsonData, for: characteristic, type: .withResponse)
            appState.log("SENT: \(payload)")
            return true
        } catch {
            appState.log("ERROR: Failed to serialize gateway JSON - \(error.localizedDescription)")
            return false
        }
    }

    private func sendTimestampAndFilenamesRequest() {
        // Use the continuously refreshed gateway location (~10 s) — no blocking
        // location wait on the BLE path. Outdoor temp is display-only (not sent).
        var payload: [String: Any] = [
            "timestamp": Int(Date().timeIntervalSince1970),
            "sendFilenames": true,
        ]
        if let lat = appState.lastLatitude, let lon = appState.lastLongitude {
            payload["latitude"] = lat
            payload["longitude"] = lon
        }
        writeGatewayJSONObject(payload)
    }

    func clearMemory() {
        guard gatewayCharacteristic != nil else {
            appState.log("ERROR: Gateway characteristic not available")
            return
        }
        guard writeGatewayJSONObject(["clearMemory": true]) else { return }
        DispatchQueue.main.async {
            self.cancelPackageTransfer()
            self.appState.memoryLevel = 0
            self.appState.availablePackages = []
            self.appState.selectedPackageDates = []
            self.appState.log("Device memory cleared")
        }
    }

    func resetToShelfMode() {
        guard gatewayCharacteristic != nil else {
            appState.log("ERROR: Gateway characteristic not available")
            return
        }
        _ = writeGatewayJSONObject(["reset": true])
    }
    
    func readRSSI() {
        guard let peripheral = connectedPeripheral else { return }
        peripheral.readRSSI()
    }
    
    func readNodeCharacteristic() {
        guard let characteristic = nodeCharacteristic else {
            appState.log("ERROR: Node characteristic not available")
            return
        }
        
        connectedPeripheral?.readValue(for: characteristic)
        appState.log("Reading node characteristic for device info...")
    }
    
    func saveSettings() {
        guard appState.hasFullNodeDeviceSettings else {
            appState.log("ERROR: Push skipped — node has not reported full device settings")
            return
        }

        if let deployError = AppState.deployAtValidationError(appState.deployAt) {
            appState.pushFeedback = ""
            appState.pushError = deployError
            appState.log("Push blocked: \(deployError)")
            return
        }
        appState.pushError = ""

        let roleChanged = appState.isBaseStationDirty
        // Align subject prefix with role when it is still a default ADV identity.
        if roleChanged {
            _ = appState.syncSubjectPrefixWithRoleIfNeeded()
        }

        let trimmedSubject = appState.subjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        appState.subjectID = trimmedSubject

        let adv = appState.advOff ? 0 : AppState.clampAdvOrScanInterval(appState.advInterval)
        let scan = appState.scanOff ? 0 : AppState.clampAdvOrScanInterval(appState.scanInterval)
        var command: [String: Any] = [
            "subjectId": trimmedSubject,
            "advInterval": adv,
            "scanInterval": scan,
            "inactivityMultiplier": AppState.pinnedInactivityMultiplier,
            "motionLogging": !appState.motionOff,
            "isBaseStation": appState.isBaseStation,
            "deployAt": appState.deployAt.map { Int($0.timeIntervalSince1970) } ?? 0
        ]

        if roleChanged {
            command["clearMemory"] = true
        }

        let trimmedExperiment = appState.experiment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedExperiment.isEmpty {
            command["experiment"] = trimmedExperiment
        }

        // Ladybug session: no gateway — accept the local edit as if Push succeeded.
        if appState.isDebugDeviceSession {
            if roleChanged {
                appState.connectedDeviceDisplayName = JuxtaPeerID.withRole(
                    from: appState.connectedDeviceDisplayName.isEmpty
                        ? "JX_DEBUG0" : appState.connectedDeviceDisplayName,
                    isBaseStation: appState.isBaseStation)
                appState.memoryLevel = 0
                appState.availablePackages = []
                appState.selectedPackageDates = []
            }
            appState.pushFeedback = "Pushed"
            appState.captureSettingsBaseline()
            appState.log("DEBUG: Simulated settings push \(command)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak appState] in
                appState?.pushFeedback = ""
            }
            return
        }

        guard gatewayCharacteristic != nil else {
            appState.log("ERROR: Gateway characteristic not available")
            return
        }

        if writeGatewayJSONObject(command) {
            if roleChanged {
                let current = appState.connectedDeviceDisplayName.isEmpty
                    ? (appState.connectedDevice?.name ?? "JX_XXXXXX")
                    : appState.connectedDeviceDisplayName
                appState.connectedDeviceDisplayName = JuxtaPeerID.withRole(
                    from: current, isBaseStation: appState.isBaseStation)
                appState.memoryLevel = 0
                appState.availablePackages = []
                appState.selectedPackageDates = []
                cancelPackageTransfer()
                appState.log("Role changed — memory cleared; name \(appState.connectedDeviceDisplayName)")
            }
            appState.pushFeedback = "Pushed"
            appState.captureSettingsBaseline()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak appState] in
                appState?.pushFeedback = ""
            }
        }
    }
    
    func requestFilenames() {
        guard let characteristic = filenameCharacteristic else {
            appState.log("ERROR: Filename characteristic not available")
            return
        }
        
        let payload = "request"
        if let data = payload.data(using: .utf8) {
            connectedPeripheral?.writeValue(data, for: characteristic, type: .withResponse)
            appState.log("SENT: Request filenames")
        }
    }
    
    /// Pulls the chosen days oldest-first. Each day still walks JXV, JXS, then JXB, one confirmed file at a time.
    func startPackageTransfers(dateKeys: [String], deviceID: String) {
        guard !appState.isTransferringPackage else { return }
        guard filenameCharacteristic != nil else {
            appState.log("ERROR: Filename characteristic not available")
            return
        }

        var queue: [String] = []
        var total = 0
        for dateKey in dateKeys.sorted() {
            let names = filenames(for: dateKey, deviceID: deviceID)
            if names.isEmpty {
                appState.log("ERROR: No files found for package \(dateKey)")
                continue
            }
            queue.append(dateKey)
            total += names.count
        }
        guard let first = queue.first else { return }

        transferGeneration += 1
        queue.removeFirst()
        packageQueue = queue
        queueDeviceID = deviceID
        appState.transferCompletedFiles = 0
        appState.transferTotalFiles = total
        appState.isTransferringPackage = true
        openPackage(dateKey: first)
        transferNextFile()
    }

    /// Drops any in-flight pull, including a file step already scheduled after EOF.
    func cancelPackageTransfer() {
        let wasTransferring = appState.isTransferringPackage
        transferGeneration += 1
        packageQueue.removeAll()
        filesToTransfer.removeAll()
        currentFileIndex = 0
        currentTransferFilename = ""
        currentTransferDateKey = ""
        currentFileSettled = true
        stagingContent = ""
        fileAttempt = 0
        transferWatchdog?.cancel()
        transferWatchdog = nil
        appState.isTransferringPackage = false
        appState.transferCompletedFiles = 0
        appState.transferTotalFiles = 0
        appState.transferStatusLabel = ""
        if wasTransferring {
            packageStore.refresh()
        }
    }

    private func filenames(for dateKey: String, deviceID: String) -> [String] {
        let candidates = ["JXV\(dateKey).csv", "JXS\(dateKey).csv", "JXB\(dateKey).csv"]
        let deviceFiles = Set(appState.availablePackages
            .filter { $0.deviceID == deviceID && $0.dateKey == dateKey }
            .flatMap { $0.files.keys })
        return candidates.filter { deviceFiles.contains($0) }
    }

    private func openPackage(dateKey: String) {
        filesToTransfer = filenames(for: dateKey, deviceID: queueDeviceID)
        currentFileIndex = 0
        currentTransferDeviceID = queueDeviceID
        currentTransferDateKey = dateKey
        currentTransferFilename = ""
        packageHadSaveFailure = false
        currentFileSettled = true
        stagingContent = ""
    }

    private func transferNextFile() {
        guard appState.isTransferringPackage else { return }
        guard currentFileIndex < filesToTransfer.count else {
            finishCurrentPackage()
            return
        }

        let filename = filesToTransfer[currentFileIndex]
        currentTransferFilename = filename
        currentFileSettled = false
        fileAttempt = 0
        stagingContent = ""
        armTransferWatchdog()

        let step = min(appState.transferCompletedFiles + 1, max(appState.transferTotalFiles, 1))
        appState.transferStatusLabel = "\(Self.shortTransferName(filename)) · \(step)/\(appState.transferTotalFiles)"
        appState.log("Transferring \(step)/\(appState.transferTotalFiles): \(filename)")

        guard let characteristic = filenameCharacteristic else {
            appState.log("ERROR: Filename characteristic not available")
            cancelPackageTransfer()
            return
        }

        if let data = filename.data(using: .utf8) {
            connectedPeripheral?.writeValue(data, for: characteristic, type: .withResponse)
        }
    }

    private func finishCurrentPackage() {
        if !currentTransferDateKey.isEmpty && !packageHadSaveFailure && !filesToTransfer.isEmpty {
            appState.transferredDateKeys.insert(currentTransferDateKey)
        }
        let savedCount = filesToTransfer.count
        let dateKey = currentTransferDateKey
        appState.log("✓ Package \(dateKey) transfer complete (\(savedCount) file\(savedCount == 1 ? "" : "s"))")

        guard let next = packageQueue.first else {
            let total = appState.transferTotalFiles
            appState.log("✓ Package transfer complete (\(total) file\(total == 1 ? "" : "s"))")
            appState.selectedPackageDates = []
            cancelPackageTransfer()
            return
        }
        packageQueue.removeFirst()
        openPackage(dateKey: next)
        transferNextFile()
    }

    private func completeCurrentFileTransfer() {
        guard appState.isTransferringPackage, !currentFileSettled else { return }
        currentFileSettled = true
        if !currentTransferFilename.isEmpty && !stagingContent.isEmpty {
            do {
                try packageStore.save(filename: currentTransferFilename,
                                      content: stagingContent,
                                      deviceID: currentTransferDeviceID)
                appState.log("✓ Saved '\(currentTransferFilename)' (\(stagingContent.count) chars)")
            } catch {
                packageHadSaveFailure = true
                appState.log("ERROR: Could not save '\(currentTransferFilename)': \(error.localizedDescription)")
            }
        } else {
            packageHadSaveFailure = true
            appState.log("ERROR: Empty transfer for '\(currentTransferFilename)'")
        }
        currentFileIndex += 1
        noteFileStep()
        scheduleNextFile()
    }

    private var stagingByteCount: Int {
        stagingContent.data(using: .utf8)?.count ?? 0
    }

    /// Restarts the 20 s silence timer. A notify stream that stalls (lost EOF) retries the file.
    private func armTransferWatchdog() {
        transferWatchdog?.cancel()
        let generation = transferGeneration
        let name = currentTransferFilename
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.transferGeneration == generation,
                  self.currentTransferFilename == name, !self.currentFileSettled else { return }
            self.retryOrSkipCurrentFile(reason: "no EOF within 20 s (\(self.stagingByteCount) bytes)")
        }
        transferWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }

    /// Up to two retries of the same filename when the body length does not match the listing.
    private func retryOrSkipCurrentFile(reason: String) {
        guard appState.isTransferringPackage, !currentFileSettled else { return }
        fileAttempt += 1
        if fileAttempt < 3 {
            appState.log("RETRY \(fileAttempt)/2 '\(currentTransferFilename)': \(reason)")
            stagingContent = ""
            guard let characteristic = filenameCharacteristic,
                  let data = currentTransferFilename.data(using: .utf8) else {
                skipCurrentFile(reason: reason)
                return
            }
            connectedPeripheral?.writeValue(data, for: characteristic, type: .withResponse)
            armTransferWatchdog()
            return
        }
        skipCurrentFile(reason: reason)
    }

    /// A filename write that the tag rejects (missing file) must not stall the rest of the queue.
    private func skipCurrentFile(reason: String) {
        guard appState.isTransferringPackage, !currentFileSettled else { return }
        currentFileSettled = true
        packageHadSaveFailure = true
        transferWatchdog?.cancel()
        stagingContent = ""
        appState.log("ERROR: Skipped '\(currentTransferFilename)': \(reason)")
        currentFileIndex += 1
        noteFileStep()
        scheduleNextFile()
    }

    private func noteFileStep() {
        appState.transferCompletedFiles = min(appState.transferCompletedFiles + 1, appState.transferTotalFiles)
    }

    /// "JXV20260507.csv" → "Vitals May 7". Keeps the progress button to one short line.
    private static func shortTransferName(_ filename: String) -> String {
        let kind: String
        if filename.hasPrefix("JXV") {
            kind = "Vitals"
        } else if filename.hasPrefix("JXS") {
            kind = "Settings"
        } else if filename.hasPrefix("JXB") {
            kind = "BLE"
        } else {
            kind = "File"
        }
        guard let dateKey = PackageStore.dateKey(from: filename) else { return kind }
        let parser = DateFormatter()
        parser.calendar = Calendar(identifier: .gregorian)
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "yyyyMMdd"
        guard let date = parser.date(from: dateKey) else { return kind }
        let display = DateFormatter()
        display.calendar = parser.calendar
        display.locale = parser.locale
        display.timeZone = parser.timeZone
        display.dateFormat = "MMM d"
        return "\(kind) \(display.string(from: date))"
    }

    private func scheduleNextFile() {
        let generation = transferGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.transferGeneration == generation else { return }
            self.transferNextFile()
        }
    }
    
    private func checkAndReadNode() {
        guard gatewayCharacteristic != nil, nodeCharacteristic != nil else {
            return
        }
        readNodeCharacteristic()
    }

    private func startSessionHandshake() {
        guard !sessionHandshakeStarted else { return }
        sessionHandshakeStarted = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.sendTimestampAndFilenamesRequest()
        }
    }
}

// MARK: - CBCentralManagerDelegate
extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            appState.log("Bluetooth ready")
        case .poweredOff:
            appState.log("ERROR: Bluetooth powered off")
        case .unauthorized:
            appState.log("ERROR: Bluetooth unauthorized")
        case .unsupported:
            appState.log("ERROR: Bluetooth unsupported")
        default:
            appState.log("ERROR: Bluetooth state: \(central.state.rawValue)")
        }
    }
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let rssiValue = RSSI.intValue
        // 127 means RSSI is unavailable.
        guard rssiValue != 127 else { return }

        // The scan is unfiltered and delivers duplicates, so reject anything irrelevant before doing any work.
        let advertisedServices = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]
        let isHublinkAdvertiser = advertisedServices?.contains(HublinkUUIDs.service) ?? false
        // Non-connectable production packets often have no cached `peripheral.name`; use the advertised local name.
        let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let isJuxtaName = advertisedName.map { JuxtaPeerID.isDeviceFolderID($0) } ?? false
        guard isHublinkAdvertiser || isJuxtaName else { return }

        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? isHublinkAdvertiser
        let plotName = advertisedName ?? "ID-\(peripheral.identifier.uuidString.prefix(4))"
        let status = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
            .flatMap(JuxtaAdvStatus.init(manufacturerData:))
        appState.scanPlot.record(deviceID: peripheral.identifier, name: plotName, rssi: rssiValue,
                                 isConnectable: isConnectable, status: status)
        if isJuxtaName, loggedPlotDevices.insert(peripheral.identifier).inserted {
            appState.log("ADVERTISER: \(plotName) \(isConnectable ? "connectable" : "non-connectable") (RSSI: \(rssiValue))")
        }

        // Connectable list: Hublink advertisers only (same set as the previous service-filtered scan).
        guard isHublinkAdvertiser else { return }

        if let name = peripheral.name {
            if let existingIndex = appState.discoveredDevices.firstIndex(where: { $0.peripheral.identifier == peripheral.identifier }) {
                // Update existing device with new RSSI
                updateListRSSI(at: existingIndex, id: peripheral.identifier, rssi: rssiValue)
            } else {
                // Add new device
                let discoveredDevice = DiscoveredDevice(peripheral: peripheral, rssi: rssiValue)
                appState.discoveredDevices.append(discoveredDevice)
                lastListRSSIUpdate[peripheral.identifier] = Date()
                appState.log("DISCOVERED: \(name) (RSSI: \(rssiValue))")
            }
        } else {
            if let existingIndex = appState.discoveredDevices.firstIndex(where: { $0.peripheral.identifier == peripheral.identifier }) {
                // Update existing device with new RSSI
                updateListRSSI(at: existingIndex, id: peripheral.identifier, rssi: rssiValue)
            } else {
                // Add new device
                let discoveredDevice = DiscoveredDevice(peripheral: peripheral, rssi: rssiValue)
                appState.discoveredDevices.append(discoveredDevice)
                lastListRSSIUpdate[peripheral.identifier] = Date()
                appState.log("DISCOVERED: Unnamed device \(peripheral.identifier.uuidString) (RSSI: \(rssiValue))")
            }
        }
    }

    /// Duplicate advertisements make this fire many times per second, so limit list refreshes to twice per second.
    private func updateListRSSI(at index: Int, id: UUID, rssi: Int) {
        let now = Date()
        if let last = lastListRSSIUpdate[id], now.timeIntervalSince(last) < 0.5 { return }
        lastListRSSIUpdate[id] = now
        appState.discoveredDevices[index].rssi = rssi
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // Stop scanning when we connect
        stopScanning()
        
        appState.isConnected = true
        appState.connectedDevice = peripheral
        appState.connectedDeviceDisplayName = peripheral.name ?? ""
        appState.connectionStatus = peripheral.name ?? "Unknown"
        appState.log("CONNECTED: \(peripheral.name ?? "Unknown")")
        
        stagingContent = ""
        sessionHandshakeStarted = false
        filenameListingBuffer = ""
        appState.transferredDateKeys.removeAll()
        appState.clearSettingsBaseline()
        appState.resetNodeDeviceSettingsAvailability()
        connectedPeripheral = peripheral
        peripheral.delegate = self
        peripheral.discoverServices([HublinkUUIDs.service])
        
        // Start RSSI monitoring
        appState.startRSSIMonitoring(bleManager: self)
    }
    
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        appState.log("ERROR: Failed to connect - \(error?.localizedDescription ?? "Unknown error")")
        appState.connectionStatus = "Connection failed"
    }
    
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        appState.endShelfDisconnectAwait()
        appState.isConnected = false
        appState.connectedDevice = nil
        appState.connectedDeviceDisplayName = ""
        appState.connectionStatus = "Disconnected"
        
        if let error = error {
            appState.log("DISCONNECTED: \(peripheral.name ?? "Unknown") - Error: \(error.localizedDescription)")
        } else {
            appState.log("DISCONNECTED: \(peripheral.name ?? "Unknown") - Device disconnected")
        }
        
        // Clear connected state
        connectedPeripheral = nil
        filenameCharacteristic = nil
        fileTransferCharacteristic = nil
        gatewayCharacteristic = nil
        nodeCharacteristic = nil
        sessionHandshakeStarted = false
        filenameListingBuffer = ""
        stagingContent = ""
        
        // Clear any pending timers
        appState.cancelClearDevices()
        appState.stopRSSIMonitoring()
        
        cancelPackageTransfer()
        appState.availablePackages = []
        appState.selectedPackageDates = []
        appState.transferredDateKeys.removeAll()

        appState.connectedDeviceRSSI = 0
        appState.batteryLevel = nil
        appState.memoryLevel = nil
        appState.firmwareVersion = nil
        appState.clearSettingsBaseline()
        appState.resetNodeDeviceSettingsAvailability()
    }
}

// MARK: - CBPeripheralDelegate
extension BLEManager: CBPeripheralDelegate {
    /// Avoid flooding the terminal with megabytes of CSV during file transfer; still log control/listing frames.
    private func shouldLogReceivedPayload(characteristic: CBCharacteristic, utf8 payload: String) -> Bool {
        if characteristic.uuid == HublinkUUIDs.filename {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "EOF" || trimmed == "NFF" { return true }
            if payload.contains("|"), payload.contains(";") { return true }
            return payload.count <= 200
        }
        guard characteristic.uuid == HublinkUUIDs.fileTransfer else { return true }
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "EOF" || trimmed == "NFF" { return true }
        if payload.contains("|"), payload.contains(";"), payload.contains("EOF") { return true }
        return false
    }

    /// Parses a complete file-listing buffer (`name|size;…`). Completion is signaled by a separate `EOF` indication (buffer may not contain the literal `EOF`) or by `;…EOF` in one chunk.
    private func processFilenameListingPayload(_ buffer: String) {
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            DispatchQueue.main.async {
                self.appState.availablePackages = []
                self.appState.selectedPackageDates = []
                self.appState.log("File listing: empty")
            }
            return
        }
        guard trimmed.contains("|") else { return }

        var namesInListing: [String] = []
        var sizes: [String: Int] = [:]
        for raw in trimmed.components(separatedBy: ";") {
            let component = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !component.isEmpty else { continue }
            if component == "EOF" { continue }
            guard let pipe = component.firstIndex(of: "|") else { continue }
            let name = String(component[..<pipe]).trimmingCharacters(in: .whitespacesAndNewlines)
            let sizeText = component[component.index(after: pipe)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name != "EOF" {
                namesInListing.append(name)
                if let size = Int(sizeText), size >= 0 {
                    sizes[name] = size
                }
            }
        }

        let connectedDeviceID: String = {
            if !self.appState.connectedDeviceDisplayName.isEmpty {
                return self.appState.connectedDeviceDisplayName
            }
            return self.appState.connectedDevice?.name ?? "JX_UNKNOWN"
        }()
        var packageMap: [String: DailyPackage] = [:]
        var jxCsvCount = 0
        for name in namesInListing {
            guard let key = PackageStore.dateKey(from: name) else { continue }
            jxCsvCount += 1
            if packageMap[key] == nil {
                packageMap[key] = DailyPackage(dateKey: key, deviceID: connectedDeviceID, files: [:])
            }
            packageMap[key]!.files[name] = URL(fileURLWithPath: name)
        }
        let packages = packageMap.values
            .map { pkg in
                DailyPackage(
                    dateKey: pkg.dateKey,
                    deviceID: pkg.deviceID,
                    files: pkg.files,
                    lastFileWriteAt: DailyPackage.resolvedLastFileWriteAt(files: pkg.files, dateKey: pkg.dateKey)
                )
            }
            .sorted {
                if $0.lastFileWriteAt != $1.lastFileWriteAt { return $0.lastFileWriteAt > $1.lastFileWriteAt }
                return $0.dateKey > $1.dateKey
            }

        DispatchQueue.main.async {
            self.listedFileBytes = sizes
            self.appState.availablePackages = packages
            let validKeys = Set(packages.map { $0.dateKey })
            self.appState.selectedPackageDates = self.appState.selectedPackageDates.intersection(validKeys)
            let already = Set(packages.compactMap { pkg -> String? in
                let names = Array(pkg.files.keys)
                return self.localBytesMatch(deviceID: connectedDeviceID, dateKey: pkg.dateKey, names: names, sizes: sizes)
                    ? pkg.dateKey : nil
            })
            self.appState.transferredDateKeys = already
            self.appState.log("File listing: \(namesInListing.count) name(s), \(jxCsvCount) JX*.csv in package format → \(packages.count) daily package(s) on device")
            if !already.isEmpty {
                self.appState.log("\(already.count) day(s) already match a package on this phone")
            }
        }
    }

    /// A non-archived local package whose files are the same size as the tag's listing is already current.
    /// Tag files only grow, and each day has its own names, so equal size means the phone has that day.
    private func localBytesMatch(deviceID: String, dateKey: String, names: [String], sizes: [String: Int]) -> Bool {
        guard !names.isEmpty,
              let local = packageStore.packages.first(where: { $0.deviceID == deviceID && $0.dateKey == dateKey }),
              !packageStore.isArchived(local) else { return false }
        let fm = FileManager.default
        for name in names {
            guard let expected = sizes[name],
                  let url = local.files[name],
                  let bytes = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
                  bytes.intValue == expected else { return false }
        }
        return true
    }

    /// Handles UTF-8 payloads on the filename characteristic (chunked listing + `NFF`).
    private func handleFilenameCharacteristicUTF8(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "NFF" {
            filenameListingBuffer = ""
            DispatchQueue.main.async {
                self.appState.log("ERROR: File not found on device")
                self.stagingContent = ""
            }
            return
        }
        if trimmed == "EOF" {
            let buf = filenameListingBuffer
            filenameListingBuffer = ""
            processFilenameListingPayload(buf)
            return
        }
        filenameListingBuffer += string
        let buf = filenameListingBuffer
        if buf.contains("|"), buf.contains("EOF") {
            filenameListingBuffer = ""
            processFilenameListingPayload(buf)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else {
            appState.log("ERROR: Service discovery failed - \(error!.localizedDescription)")
            return
        }
        
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else {
            appState.log("ERROR: Characteristic discovery failed - \(error!.localizedDescription)")
            return
        }
        
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case HublinkUUIDs.filename:
                filenameCharacteristic = characteristic
                appState.log("Found filename characteristic")
            case HublinkUUIDs.fileTransfer:
                fileTransferCharacteristic = characteristic
                appState.log("Found file transfer characteristic")
            case HublinkUUIDs.gateway:
                gatewayCharacteristic = characteristic
                appState.log("Found gateway characteristic")
            case HublinkUUIDs.node:
                nodeCharacteristic = characteristic
                appState.log("Found node characteristic")
            default:
                break
            }
        }
        
        // Enable notifications for relevant characteristics
        if let filenameChar = filenameCharacteristic {
            peripheral.setNotifyValue(true, for: filenameChar)
        }
        if let fileTransferChar = fileTransferCharacteristic {
            peripheral.setNotifyValue(true, for: fileTransferChar)
        }
        
        // Read node characteristic first; gateway handshake runs after node payload is handled.
        checkAndReadNode()
    }
    
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == HublinkUUIDs.filename,
              let error else { return }
        skipCurrentFile(reason: error.localizedDescription)
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if let error = error {
            appState.log("ERROR: RSSI read failed - \(error.localizedDescription)")
        } else {
            DispatchQueue.main.async {
                self.appState.connectedDeviceRSSI = RSSI.intValue
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil else {
            appState.log("ERROR: Characteristic update failed - \(error!.localizedDescription)")
            return
        }
        
        guard let data = characteristic.value else {
            appState.log("ERROR: No data received from characteristic")
            return
        }

        // Try to decode as UTF-8 string first (for commands/responses)
        if let string = String(data: data, encoding: .utf8) {
            if shouldLogReceivedPayload(characteristic: characteristic, utf8: string) {
                appState.log("RECEIVED: \(string)")
            }
            
            // Handle node characteristic response (device info JSON)
            if characteristic.uuid == HublinkUUIDs.node {
                do {
                    if let jsonData = string.data(using: .utf8),
                       let json = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {

                        if let battery = json["batteryLevel"] as? Int {
                            DispatchQueue.main.async {
                                self.appState.batteryLevel = battery
                                self.appState.log("Device battery level: \(battery)%")
                            }
                        }

                        if let memory = json["memoryLevel"] as? Int {
                            DispatchQueue.main.async {
                                self.appState.memoryLevel = memory
                                self.appState.log("Device memory level: \(memory)%")
                            }
                        }

                        if let subjectID = json["subjectId"] as? String {
                            DispatchQueue.main.async {
                                self.appState.subjectID = subjectID
                            }
                        }

                        if let experiment = json["experiment"] as? String {
                            DispatchQueue.main.async {
                                self.appState.experiment = experiment
                            }
                        }

                        if let advInterval = json["advInterval"] as? Int {
                            DispatchQueue.main.async {
                                let clamped = AppState.clampAdvOrScanInterval(advInterval)
                                if clamped <= 0 {
                                    self.appState.advOff = true
                                } else {
                                    self.appState.advOff = false
                                    self.appState.advInterval = clamped
                                }
                            }
                        }

                        if let scanInterval = json["scanInterval"] as? Int {
                            DispatchQueue.main.async {
                                let clamped = AppState.clampAdvOrScanInterval(scanInterval)
                                if clamped <= 0 {
                                    self.appState.scanOff = true
                                } else {
                                    self.appState.scanOff = false
                                    self.appState.scanInterval = clamped
                                }
                            }
                        }

                        // `inactivityMultiplier` from the node is ignored (pinned; see AppState).

                        let deployAtUnix = json["deployAt"] as? Int ?? 0
                        DispatchQueue.main.async {
                            self.appState.deployAt = deployAtUnix > 0
                                ? Date(timeIntervalSince1970: TimeInterval(deployAtUnix)) : nil
                        }

                        if let motionLogging = json["motionLogging"] as? Bool {
                            DispatchQueue.main.async {
                                self.appState.motionOff = !motionLogging
                            }
                        } else {
                            DispatchQueue.main.async {
                                self.appState.motionOff = false
                            }
                        }

                        if let isBase = json["isBaseStation"] as? Bool {
                            DispatchQueue.main.async {
                                self.appState.isBaseStation = isBase
                            }
                        } else {
                            DispatchQueue.main.async {
                                self.appState.isBaseStation = false
                            }
                        }

                        if let deviceId = json["deviceId"] as? String {
                            DispatchQueue.main.async {
                                self.appState.connectedDeviceDisplayName = deviceId
                                self.appState.log("Device ID: \(deviceId)")
                            }
                        }

                        let firmware = json["firmwareVersion"] as? String
                        DispatchQueue.main.async {
                            if let firmware = firmware, firmware.hasPrefix("6.") {
                                self.appState.firmwareVersion = firmware
                                self.appState.log("Firmware version: \(firmware)")
                                self.appState.hasFullNodeDeviceSettings = true
                                self.appState.captureSettingsBaseline()
                                self.startSessionHandshake()
                            } else {
                                self.appState.firmwareVersion = firmware
                                self.appState.hasFullNodeDeviceSettings = false
                                self.appState.clearSettingsBaseline()
                                self.appState.log("Incompatible device (requires Juxta6 firmware 6.x)")
                                self.appState.showIncompatibleFirmwareAlert = true
                                self.forceDisconnect()
                            }
                        }
                    } else {
                        DispatchQueue.main.async {
                            self.appState.hasFullNodeDeviceSettings = false
                            self.appState.clearSettingsBaseline()
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.appState.hasFullNodeDeviceSettings = false
                        self.appState.clearSettingsBaseline()
                    }
                    appState.log("ERROR: Failed to parse node characteristic JSON - \(error.localizedDescription)")
                }
                return
            }

            if characteristic.uuid == HublinkUUIDs.filename {
                handleFilenameCharacteristicUTF8(string)
                return
            }
            
            // Handle NFF (No File Found) response
            if string.trimmingCharacters(in: .whitespacesAndNewlines) == "NFF" {
                DispatchQueue.main.async {
                    self.appState.log("ERROR: File not found on device")
                    self.stagingContent = ""
                }
                return
            }

            // Handle EOF — end of individual file in a package transfer
            if string.trimmingCharacters(in: .whitespacesAndNewlines) == "EOF" {
                DispatchQueue.main.async {
                    if self.appState.isTransferringPackage {
                        let got = self.stagingByteCount
                        let expected = self.listedFileBytes[self.currentTransferFilename]
                        if let expected, got != expected {
                            self.retryOrSkipCurrentFile(reason: "got \(got) bytes, listing says \(expected)")
                            return
                        }
                        self.transferWatchdog?.cancel()
                        self.appState.log("✓ '\(self.currentTransferFilename)' \(got) bytes")
                        self.completeCurrentFileTransfer()
                    } else {
                        self.appState.log("✓ File transfer completed")
                    }
                }
                return
            }

            if characteristic.uuid == HublinkUUIDs.fileTransfer {
                stagingContent += string
                if self.appState.isTransferringPackage {
                    self.armTransferWatchdog()
                }
            }
        } else if characteristic.uuid == HublinkUUIDs.fileTransfer {
            stagingContent += String(decoding: data, as: UTF8.self)
        } else {
            appState.log("WARNING: Received binary data on non-file-transfer characteristic")
        }
    }
}

// MARK: - Date Formatter Extension
extension DateFormatter {
    static let logFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
}

// MARK: - Custom Button Style
struct JuxtaButtonStyle: ButtonStyle {
    let color: Color
    let isDestructive: Bool
    let isOperatingMode: Bool
    let isSubtle: Bool
    
    /// When set, a light wash grows left to right over the filled button. Nil keeps the original fill.
    var progress: Double? = nil

    init(color: Color = .blue, isDestructive: Bool = false, isOperatingMode: Bool = false, isSubtle: Bool = false, progress: Double? = nil) {
        self.color = color
        self.isDestructive = isDestructive
        self.isOperatingMode = isOperatingMode
        self.isSubtle = isSubtle
        self.progress = progress
    }
    
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium, design: .default))
            .foregroundColor(isOperatingMode ? color : (isDestructive ? .white : .primary))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                Group {
                    if let progress {
                        GeometryReader { proxy in
                            let fraction = CGFloat(min(1, max(0, progress)))
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(LinearGradient(colors: [color, color.opacity(0.8)], startPoint: .top, endPoint: .bottom))
                                Rectangle()
                                    .fill(Color.white.opacity(0.32))
                                    .frame(width: proxy.size.width * fraction)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .animation(.linear(duration: 0.2), value: progress)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(
                                isSubtle ? AnyShapeStyle(Color(.systemGray6)) :
                                isDestructive ?
                                AnyShapeStyle(LinearGradient(colors: [color, color.opacity(0.8)], startPoint: .top, endPoint: .bottom)) :
                                isOperatingMode ?
                                AnyShapeStyle(Color(.systemBackground)) :
                                AnyShapeStyle(LinearGradient(colors: [Color(.systemGray6), Color(.systemGray5)], startPoint: .top, endPoint: .bottom))
                            )
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(
                        isOperatingMode ? color : color.opacity(0.3), 
                        lineWidth: isOperatingMode ? 2 : 0.5
                    )
            )
            .shadow(
                color: isSubtle ? Color.black.opacity(0.1) : 
                       isOperatingMode ? color.opacity(0.3) : color.opacity(0.2), 
                radius: configuration.isPressed ? 1 : (isSubtle ? 1 : (isOperatingMode ? 2 : 3)), 
                x: 0, 
                y: configuration.isPressed ? 1 : (isSubtle ? 1 : (isOperatingMode ? 1 : 2))
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Main Content View
struct ContentView: View {
    @StateObject private var appState: AppState
    @StateObject private var bleManager: BLEManager
    @StateObject private var packageStore: PackageStore

    init() {
        let state = AppState()
        let store = PackageStore()
        _appState = StateObject(wrappedValue: state)
        _packageStore = StateObject(wrappedValue: store)
        _bleManager = StateObject(wrappedValue: BLEManager(appState: state, packageStore: store))
        state.startClock()
    }

    enum AppTab: Hashable { case device, packages, terminal, info }

    @State private var selectedTab: AppTab = .device
    @State private var showDeviceSettingsEditor = false
    @State private var showUnpushedSettingsAlert = false
    @State private var showDelayedDisconnectAlert = false
    @State private var delayedDisconnectMessage = ""

    var body: some View {
        TabView(selection: $selectedTab) {
            deviceTab
                .tag(AppTab.device)
                .tabItem { Label("Device", systemImage: "antenna.radiowaves.left.and.right") }
            NavigationView {
                PackagesView()
            }
            .environmentObject(packageStore)
            .tag(AppTab.packages)
            .tabItem { Label("Packages", systemImage: "folder") }
            NavigationStack {
                TerminalTabView(appState: appState)
            }
            .tag(AppTab.terminal)
            .tabItem { Label("Terminal", systemImage: "terminal") }
            NavigationStack {
                InfoAboutView()
            }
            .tag(AppTab.info)
            .tabItem { Label("Info", systemImage: "info.circle") }
        }
        .background(
            DeviceTabBarTintRefresher(isConnected: appState.isConnected, selectedTab: selectedTab)
        )
        .onAppear {
            Self.applyDeviceTabBarConnectedTint(isConnected: appState.isConnected)
        }
        .onChange(of: appState.isConnected) { _, newValue in
            Self.applyDeviceTabBarConnectedTint(isConnected: newValue)
        }
        .onChange(of: selectedTab) { _, _ in
            Self.applyDeviceTabBarConnectedTint(isConnected: appState.isConnected)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("UITabBarControllerSelectionDidChange"))) { _ in
            Self.applyDeviceTabBarConnectedTint(isConnected: appState.isConnected)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            Self.applyDeviceTabBarConnectedTint(isConnected: appState.isConnected)
        }
    }

    /// Re-applies green Device tab styling from SwiftUI's update cycle (tab switches often reset `UITabBarItem`).
    private struct DeviceTabBarTintRefresher: UIViewControllerRepresentable {
        let isConnected: Bool
        let selectedTab: AppTab

        func makeUIViewController(context: Context) -> UIViewController {
            let vc = UIViewController()
            vc.view.isUserInteractionEnabled = false
            vc.view.backgroundColor = .clear
            return vc
        }

        func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
            ContentView.applyDeviceTabBarConnectedTint(isConnected: isConnected)
        }
    }

    /// SwiftUI tab items ignore conditional `foregroundStyle` for the inactive tab; set the underlying
    /// `UITabBarItem` image and title attributes directly. Re-applied on tab changes because SwiftUI
    /// may restore its own tab item rendering when switching tabs.
    private static func applyDeviceTabBarConnectedTint(isConnected: Bool) {
        DispatchQueue.main.async { apply(isConnected: isConnected) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { apply(isConnected: isConnected) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { apply(isConnected: isConnected) }
    }

    private static func apply(isConnected: Bool) {
        guard let tabVC = findRootTabBarController(),
              let items = tabVC.tabBar.items,
              let deviceItem = items.first else { return }
        let symbolName = "antenna.radiowaves.left.and.right"
        let config = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        guard let base = UIImage(systemName: symbolName, withConfiguration: config) else { return }
        if isConnected {
            let green = base.withTintColor(.systemGreen, renderingMode: .alwaysOriginal)
            deviceItem.image = green
            deviceItem.selectedImage = green
            let titleAttrs: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.systemGreen]
            deviceItem.setTitleTextAttributes(titleAttrs, for: .normal)
            deviceItem.setTitleTextAttributes(titleAttrs, for: .selected)
            deviceItem.setTitleTextAttributes(titleAttrs, for: .highlighted)
        } else {
            deviceItem.image = base.withRenderingMode(.alwaysTemplate)
            deviceItem.selectedImage = nil
            deviceItem.setTitleTextAttributes(nil, for: .normal)
            deviceItem.setTitleTextAttributes(nil, for: .selected)
            deviceItem.setTitleTextAttributes(nil, for: .highlighted)
        }
    }

    private static func findRootTabBarController() -> UITabBarController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                if let tab = findTabBarRecursively(from: window.rootViewController) {
                    return tab
                }
            }
        }
        return nil
    }

    private static func findTabBarRecursively(from vc: UIViewController?) -> UITabBarController? {
        guard let vc = vc else { return nil }
        if let tab = vc as? UITabBarController { return tab }
        for child in vc.children {
            if let tab = findTabBarRecursively(from: child) { return tab }
        }
        return findTabBarRecursively(from: vc.presentedViewController)
    }

    private var deviceTab: some View {
        VStack(spacing: 0) {
            clockView
            if appState.isConnected {
                connectedView
            } else {
                headerView
                // The RSSI plot takes the bottom 50% of this area. The list is inset above it so every
                // connectable device can still be scrolled into view and connected.
                GeometryReader { geo in
                    deviceListView
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            ScanRSSIPlotPanel(model: appState.scanPlot, isScanning: appState.isScanning,
                                              onDetailPresented: { bleManager.setScanTimeoutSuspended($0) })
                                .frame(height: geo.size.height * 0.5)
                        }
                }
            }
        }
        .background(Color(.systemBackground))
        .overlay {
            if appState.showShelfDisconnectOverlay {
                ZStack {
                    Color.black.opacity(0.5)
                        .ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView()
                            .scaleEffect(1.1)
                        Text("Disconnecting...")
                            .font(.system(size: 18, weight: .semibold))
                        Text("Resetting device to shelf mode")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .allowsHitTesting(true)
            }
        }
        .alert("Incompatible Device", isPresented: $appState.showIncompatibleFirmwareAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Incompatible device (requires Juxta6 firmware 6.x).")
        }
    }
    
    // MARK: - Clock View
    private var clockView: some View {
        HStack(alignment: .center) {
            Spacer()
            VStack(spacing: 2) {
                HStack(spacing: 0) {
                    let components = appState.currentTime.components(separatedBy: " • ")
                    if components.count == 2 {
                        Text(components[0])
                            .font(.system(size: 16, weight: .regular, design: .monospaced))
                            .foregroundColor(.primary)
                        Text(" • ")
                            .font(.system(size: 16, weight: .regular, design: .monospaced))
                            .foregroundColor(.primary)
                        Text(components[1])
                            .font(.system(size: 16, weight: .heavy, design: .monospaced))
                            .foregroundColor(.primary)
                    } else {
                        Text(appState.currentTime)
                            .font(.system(size: 16, weight: .regular, design: .monospaced))
                            .foregroundColor(.primary)
                    }
                }
                HStack(spacing: 4) {
                    Text(appState.gatewayContextLine)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if let tempC = appState.lastTempC {
                        Text("·")
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .foregroundColor(.secondary)
                        Image(systemName: "cloud.sun")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .accessibilityLabel("Outdoor temperature")
                        Text(AppState.formatOutdoorTemp(tempC: tempC))
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
            }
            Spacer()
            
            // Debug bug icon — toggles connected UI without BLE.
            // Seeds/clears Device Settings baseline via applyDebugDeviceSettingsSession /
            // clearDebugDeviceSettingsSession so Unsaved / Done prompts can be tested offline.
            Button(action: {
                appState.isConnected.toggle()
                if appState.isConnected {
                    appState.applyDebugDeviceSettingsSession()
                } else {
                    appState.clearDebugDeviceSettingsSession()
                }
                appState.log("DEBUG: Connection state toggled to \(appState.isConnected)")
            }) {
                Image(systemName: "ladybug.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.secondary)
                    .opacity(0.5)
            }
            .padding(.trailing, 16)
        }
        .padding(.vertical, 8)
        .background(Color(.systemBackground))
    }
    
    // MARK: - Header View
    private var headerView: some View {
        VStack(spacing: 16) {
            if !appState.isConnected {
                Button(action: {
                    if appState.isScanning {
                        bleManager.stopScanning()
                    } else {
                        bleManager.startScanning()
                    }
                }) {
                    Text(appState.isScanning ? "Stop" : "Scan")
                        .font(.system(size: 20, weight: .semibold, design: .default))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 56)
                        .background(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.145, green: 0.388, blue: 0.922), // Royal Blue #2563EB
                                    Color(red: 0.545, green: 0.361, blue: 0.965), // Violet #8B5CF6
                                    Color(red: 0.925, green: 0.051, blue: 0.851)  // Magenta #EC0DD9
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .shadow(
                            color: Color(red: 0.545, green: 0.361, blue: 0.965).opacity(0.35),
                            radius: 8, x: 0, y: 4
                        )
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 16)
    }
    
    // MARK: - Device List View
    private var deviceListView: some View {
        List {
            ForEach(appState.discoveredDevices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(device.name ?? "Unknown")
                            .font(.system(size: 16, weight: .medium, design: .default))
                        
                        if let rssi = device.rssi {
                            Text("RSSI: \(rssi)")
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundColor(.secondary)
                        } else {
                            Text("RSSI: --")
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    Spacer()
                    
                    Button(action: {
                        bleManager.connect(to: device.peripheral)
                    }) {
                        Text("Connect")
                            .font(.system(size: 14, weight: .medium, design: .default))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(height: 36)
                    }
                    .buttonStyle(.bordered)
                    .disabled(appState.isConnected)
                }
                .padding(.vertical, 8)
            }
        }
        .listStyle(PlainListStyle())
    }
    
    // MARK: - Connected View

    /// SF Symbol tier that matches `battery_level` (0–100) so the glyph is not stuck at "full".
    private func batterySystemImage(for percent: Int) -> String {
        let p = max(0, min(100, percent))
        switch p {
        case 0: return "battery.0"
        case 1...25: return "battery.25"
        case 26...50: return "battery.50"
        case 51...75: return "battery.75"
        default: return "battery.100"
        }
    }

    private var connectedView: some View {
        VStack(spacing: 16) {
            // Header with disconnect
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.connectedDeviceDisplayName.isEmpty
                         ? (appState.connectedDevice?.name ?? "Not Connected")
                         : appState.connectedDeviceDisplayName)
                        .font(.system(size: 20, weight: .semibold, design: .default))
                        .foregroundColor(.white)
                    
                    // Device status row
                    HStack(spacing: 12) {
                        HStack(spacing: 4) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.white.opacity(0.8))
                            Text("\(appState.connectedDeviceRSSI) dB")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(.white.opacity(0.8))
                        }
                        
                        if let battery = appState.batteryLevel {
                            HStack(spacing: 4) {
                                Image(systemName: batterySystemImage(for: battery))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(.white.opacity(0.8))
                                Text("\(battery)%")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.8))
                            }
                        }
                        
                        if let memory = appState.memoryLevel {
                            HStack(spacing: 4) {
                                Image(systemName: "internaldrive")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(.white.opacity(0.8))
                                Text("\(memory)%")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.8))
                            }
                        }
                        
                        if let firmware = appState.firmwareVersion {
                            HStack(spacing: 4) {
                                Image(systemName: "cpu")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(.white.opacity(0.8))
                                Text(firmware)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.8))
                            }
                        }
                    }
                }
                
                Spacer()
                
                Button(action: {
                    if let message = appState.delayedDisconnectMessage() {
                        delayedDisconnectMessage = message
                        showDelayedDisconnectAlert = true
                    } else {
                        bleManager.disconnect()
                    }
                }) {
                    Text("Disconnect")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(height: 36)
                }
                .buttonStyle(JuxtaButtonStyle(color: .red, isDestructive: true))
            }
            
            deviceSettingsSummaryCard

            dailyPackagesCard

            HStack(spacing: 12) {
                Button(action: {
                    appState.showShelfModeAlert = true
                }) {
                    Text("Shelf Mode")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                }
                .buttonStyle(JuxtaButtonStyle(color: .orange))

                Button(action: {
                    appState.showClearMemoryAlert = true
                }) {
                    Text("Clear Memory")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                }
                .buttonStyle(JuxtaButtonStyle(color: .orange))
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(.systemBackground))
        .sheet(isPresented: $showDeviceSettingsEditor) {
            NavigationStack {
                deviceSettingsEditor
                    .navigationTitle("Device Settings")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { attemptCloseDeviceSettingsEditor() }
                        }
                    }
            }
            .presentationDetents([.large])
            .interactiveDismissDisabled(appState.hasUnsavedSettings)
            .alert("Restore Defaults", isPresented: $appState.showDefaultSettingsAlert) {
                Button("Cancel", role: .cancel) { }
                Button("Restore", role: .destructive) {
                    appState.resetSettingsToDefaults()
                }
            } message: {
                Text("Advertising interval will be set to 2 s, scanning interval to 30 s, with motion logging on, role Mobile Tag, and Delayed Deployment off. Tap Push to send these values to the device.")
            }
            .alert("Unpushed Settings", isPresented: $showUnpushedSettingsAlert) {
                Button("Return to Edit", role: .cancel) { }
                Button("Dismiss Edits", role: .destructive) {
                    appState.discardSettingsEdits()
                    showDeviceSettingsEditor = false
                }
            } message: {
                Text("You have edited settings without pushing them to the device.")
            }
        }
        .alert("Delayed Deployment", isPresented: $showDelayedDisconnectAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Disconnect") { bleManager.disconnect() }
        } message: {
            Text(delayedDisconnectMessage)
        }
        .alert("Clear Memory", isPresented: $appState.showClearMemoryAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Clear Memory", role: .destructive) { bleManager.clearMemory() }
        } message: {
            Text("This will permanently clear all memory on the device. This action cannot be undone.")
        }
        .alert("Shelf Mode", isPresented: $appState.showShelfModeAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Reset to Shelf Mode", role: .destructive) {
                appState.beginShelfDisconnectAwait()
                bleManager.resetToShelfMode()
            }
        } message: {
            Text("This will reset the device to shelf mode. The device will restart, return to its default state, and chirp the white LED every 5 s until you connect again.")
        }
        .onChange(of: appState.isConnected) { _, connected in
            if !connected {
                showUnpushedSettingsAlert = false
                showDeviceSettingsEditor = false
                showDelayedDisconnectAlert = false
            }
        }
    }

    private func attemptCloseDeviceSettingsEditor() {
        if appState.hasUnsavedSettings {
            showUnpushedSettingsAlert = true
        } else {
            showDeviceSettingsEditor = false
        }
    }

    // MARK: - Device Settings summary (read-only)

    private var deviceSettingsSummaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Text("Device Settings")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.primary)
                if appState.hasUnsavedSettings {
                    Text("Unsaved")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.blue)
                }
                Spacer()
                Button(action: { showDeviceSettingsEditor = true }) {
                    Text("Edit")
                        .font(.system(size: 13, weight: .semibold))
                }
                .accessibilityLabel("Edit device settings")
            }

            deviceSettingsSummaryRow(
                label: "Subject",
                value: appState.subjectID.isEmpty ? "—" : appState.subjectID
            )
            deviceSettingsSummaryRow(
                label: "Experiment",
                value: appState.experiment.isEmpty ? "—" : appState.experiment
            )
            deviceSettingsSummaryRow(
                label: "Role",
                value: appState.isBaseStation ? "Base Station" : "Mobile Tag"
            )
            deviceSettingsSummaryPairRow(
                leftLabel: "Adv",
                leftValue: appState.advOff ? "Off" : "\(appState.advInterval)s",
                rightLabel: "Scan",
                rightValue: appState.scanOff ? "Off" : "\(appState.scanInterval)s"
            )
            deviceSettingsSummaryRow(
                label: "Motion",
                value: appState.motionOff ? "Off" : "On"
            )
            TimelineView(.everyMinute) { context in
                deviceSettingsSummaryRow(
                    label: "Delayed",
                    value: appState.deployAt.map {
                        "\(AppState.deployDateText($0)) (\(AppState.deployRelativeText($0, now: context.date)))"
                    } ?? "Off"
                )
            }
        }
        .padding(12)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(appState.hasUnsavedSettings ? Color.blue : Color.clear, lineWidth: 2)
        )
        .shadow(color: appState.hasUnsavedSettings ? Color.blue.opacity(0.45) : .clear,
                radius: appState.hasUnsavedSettings ? 8 : 0)
        .animation(.easeInOut(duration: 0.2), value: appState.hasUnsavedSettings)
    }

    private func deviceSettingsSummaryRow(label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(monospaced
                      ? .system(size: 12, design: .monospaced)
                      : .system(size: 12))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func deviceSettingsSummaryPairRow(
        leftLabel: String,
        leftValue: String,
        rightLabel: String,
        rightValue: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            deviceSettingsSummaryPairHalf(label: leftLabel, value: leftValue)
            deviceSettingsSummaryPairHalf(label: rightLabel, value: rightValue)
        }
    }

    private func deviceSettingsSummaryPairHalf(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Device Settings editor (sheet)

    private var deviceSettingsEditor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 10) {
                    Button(action: { appState.showDefaultSettingsAlert = true }) {
                        Text("Default")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Color(.systemGray))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset on-screen settings to defaults")
                    Spacer()
                    if !appState.pushFeedback.isEmpty {
                        Text(appState.pushFeedback)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.green)
                            .transition(.opacity)
                    } else if !appState.pushError.isEmpty {
                        Text(appState.pushError)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.red)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                            .transition(.opacity)
                    } else if appState.hasUnsavedSettings {
                        Text("Not pushed")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.blue)
                            .transition(.opacity)
                    }
                    Button(action: { bleManager.saveSettings() }) {
                        Image(systemName: appState.pushFeedback.isEmpty
                              ? (appState.hasUnsavedSettings ? "arrow.up.circle.fill" : "arrow.up.circle")
                              : "checkmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundColor(appState.pushFeedback.isEmpty
                                             ? (appState.hasUnsavedSettings ? .blue : Color(.systemGray3))
                                             : .green)
                    }
                    .accessibilityLabel("Push settings to device")
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(appState.hasUnsavedSettings ? Color.blue.opacity(0.08) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(appState.hasUnsavedSettings ? Color.blue : Color.clear, lineWidth: 1.5)
                )

                HStack(spacing: 8) {
                    Text("Subject")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 70, alignment: .leading)
                    TextField("Subject ID", text: $appState.subjectID)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13))
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.never)
                }

                HStack(spacing: 8) {
                    Text("Experiment")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 70, alignment: .leading)
                    TextField("Experiment", text: $appState.experiment)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13))
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.never)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Role")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Picker("Role", selection: Binding(
                        get: { appState.isBaseStation },
                        set: { newValue in
                            appState.isBaseStation = newValue
                            _ = appState.syncSubjectPrefixWithRoleIfNeeded()
                        }
                    )) {
                        Text("Mobile Tag").tag(false)
                        Text("Base Station").tag(true)
                    }
                    .pickerStyle(.segmented)
                    Text("Role change clears memory and advertisement prefix.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Text("Adv")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 70, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(appState.advInterval) },
                        set: {
                            let rounded = Int($0.rounded())
                            appState.advInterval = max(1, min(120, rounded))
                        }
                    ), in: 1...120, step: 1)
                    .disabled(appState.advOff)
                    Text(appState.advOff ? "—" : "\(appState.advInterval)s")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(appState.advOff ? .secondary : .primary)
                        .frame(width: 40, alignment: .trailing)
                    settingsEnabledToggle(isOff: $appState.advOff)
                }

                HStack(spacing: 8) {
                    Text("Scan")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 70, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(appState.scanInterval) },
                        set: {
                            let rounded = Int($0.rounded())
                            appState.scanInterval = max(1, min(120, rounded))
                        }
                    ), in: 1...120, step: 1)
                    .disabled(appState.scanOff)
                    Text(appState.scanOff ? "—" : "\(appState.scanInterval)s")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(appState.scanOff ? .secondary : .primary)
                        .frame(width: 40, alignment: .trailing)
                    settingsEnabledToggle(isOff: $appState.scanOff)
                }

                HStack(spacing: 8) {
                    Text("Motion")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 70, alignment: .leading)
                    Spacer()
                    settingsEnabledToggle(isOff: $appState.motionOff)
                }

                delayedDeploymentEditor
            }
            .padding(16)
        }
        .background(Color(.systemBackground))
        .animation(.easeInOut(duration: 0.2), value: appState.pushFeedback)
        .animation(.easeInOut(duration: 0.2), value: appState.hasUnsavedSettings)
        .onChange(of: appState.deployAt) { _, _ in appState.pushError = "" }
    }

    /// Off = production starts on disconnect; set = advertise-only until the chosen time (≤14 days).
    private var delayedDeploymentEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Delayed Deployment")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
                if appState.deployAt != nil {
                    Button("Clear") { appState.deployAt = nil }
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityLabel("Clear Delayed Deployment")
                }
            }

            if let deployAt = appState.deployAt {
                let now = Date()
                DatePicker(
                    "Start",
                    selection: Binding(
                        get: { deployAt },
                        set: { appState.deployAt = AppState.wholeMinute($0) }
                    ),
                    in: now...now.addingTimeInterval(AppState.maxDeployDelay),
                    displayedComponents: [.date, .hourAndMinute]
                )
                .datePickerStyle(.compact)
                .font(.system(size: 13))
                TimelineView(.everyMinute) { context in
                    Text(AppState.deployAtValidationError(deployAt, now: context.date)
                         ?? "Starts \(AppState.deployRelativeText(deployAt, now: context.date)). Until then the device only advertises (every \(AppState.delayedAdvIntervalS) s): no scanning, motion, or logging.")
                        .font(.system(size: 11))
                        .foregroundColor(AppState.deployAtValidationError(deployAt, now: context.date) == nil
                                         ? .secondary : .red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(spacing: 8) {
                    Text("Off — starts immediately on disconnect")
                        .font(.system(size: 13))
                        .foregroundColor(.primary)
                    Spacer()
                    Button("Set") { appState.deployAt = AppState.defaultDeployAt() }
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityLabel("Set a Delayed Deployment time")
                }
            }
        }
    }

    /// Standard iOS toggle: on (right) means the feature is enabled. Backing store is still `*Off`.
    private func settingsEnabledToggle(isOff: Binding<Bool>) -> some View {
        Toggle(
            "",
            isOn: Binding(
                get: { !isOff.wrappedValue },
                set: { isOff.wrappedValue = !$0 }
            )
        )
        .labelsHidden()
        .accessibilityLabel("Enabled")
    }

    private var dailyPackagesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Daily Packages")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("\(appState.availablePackages.count) on device")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            if appState.availablePackages.isEmpty {
                Text("No packages available")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 12)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(appState.availablePackages) { pkg in
                            packageRow(pkg)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Button(action: {
                let keys = Array(appState.selectedPackageDates)
                guard let deviceID = appState.availablePackages.first(where: { appState.selectedPackageDates.contains($0.dateKey) })?.deviceID else { return }
                bleManager.startPackageTransfers(dateKeys: keys, deviceID: deviceID)
            }) {
                Text(appState.isTransferringPackage
                     ? appState.transferStatusLabel
                     : "Transfer Selected")
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
            }
            .buttonStyle(JuxtaButtonStyle(
                color: .blue,
                isDestructive: true,
                progress: appState.isTransferringPackage ? appState.transferFraction : nil
            ))
            .disabled(!appState.isTransferringPackage && (appState.selectedPackageDates.isEmpty || appState.availablePackages.isEmpty))
            .allowsHitTesting(!appState.isTransferringPackage)
            .animation(.linear(duration: 0.2), value: appState.transferFraction)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func packageRow(_ pkg: DailyPackage) -> some View {
        let isSelected = appState.selectedPackageDates.contains(pkg.dateKey)
        let isDone = appState.transferredDateKeys.contains(pkg.dateKey)
        return Button(action: {
            if isSelected {
                appState.selectedPackageDates.remove(pkg.dateKey)
            } else {
                appState.selectedPackageDates.insert(pkg.dateKey)
            }
        }) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundColor(isSelected ? .blue : Color(.systemGray3))
                Text(pkg.displayDate)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(.primary)
                Spacer()
                Text("\(pkg.fileCount) file\(pkg.fileCount == 1 ? "" : "s")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                if isDone {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.green)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(isSelected ? Color.blue.opacity(0.34) : Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(appState.isTransferringPackage)
    }
}

// MARK: - Packages View
private enum PackageFilter: String, CaseIterable {
    case active = "Active"
    case archived = "Archived"
}

private struct DevicePackageGroup: Identifiable {
    let id: String
    let deviceID: String
    /// Newest first within the device.
    let packages: [DailyPackage]
}

struct PackagesView: View {
    @EnvironmentObject var packageStore: PackageStore
    @State private var packageFilter: PackageFilter = .active

    private static let lastTransferFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private var filteredPackages: [DailyPackage] {
        packageStore.packages.filter { pkg in
            let archived = packageStore.isArchived(pkg)
            return packageFilter == .archived ? archived : !archived
        }
    }

    /// Devices ordered by most recently written local package (`lastFileWriteAt`); `dateKey` alone is day-only.
    private var devicePackageGroups: [DevicePackageGroup] {
        let byDevice = Dictionary(grouping: filteredPackages, by: { $0.deviceID })
        return byDevice
            .map { deviceID, pkgs -> DevicePackageGroup in
                let sorted = pkgs.sorted {
                    if $0.lastFileWriteAt != $1.lastFileWriteAt { return $0.lastFileWriteAt > $1.lastFileWriteAt }
                    return $0.dateKey > $1.dateKey
                }
                return DevicePackageGroup(id: deviceID, deviceID: deviceID, packages: sorted)
            }
            .sorted { a, b in
                let newestA = a.packages.first?.lastFileWriteAt ?? .distantPast
                let newestB = b.packages.first?.lastFileWriteAt ?? .distantPast
                if newestA != newestB { return newestA > newestB }
                let keyA = a.packages.first?.dateKey ?? ""
                let keyB = b.packages.first?.dateKey ?? ""
                if keyA != keyB { return keyA > keyB }
                return a.deviceID < b.deviceID
            }
    }

    var body: some View {
        Group {
            if packageStore.packages.isEmpty {
                emptyPackagesView(
                    title: "No packages yet.",
                    subtitle: "Transfer data from a connected device."
                )
            } else if filteredPackages.isEmpty {
                emptyPackagesView(
                    title: packageFilter == .active ? "No active packages." : "No archived packages.",
                    subtitle: packageFilter == .active
                        ? "Check Archived or transfer new data from a device."
                        : "Archive packages from the Active tab to see them here."
                )
            } else {
                List {
                    ForEach(devicePackageGroups) { group in
                        NavigationLink {
                            DevicePackagesView(deviceID: group.deviceID, packageFilter: packageFilter)
                        } label: {
                            deviceCard(group)
                        }
                    }
                }
                .listStyle(PlainListStyle())
            }
        }
        .navigationTitle("Packages")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Filter", selection: $packageFilter) {
                    ForEach(PackageFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)
            }
        }
    }

    private func deviceCard(_ group: DevicePackageGroup) -> some View {
        let count = group.packages.count
        let complete = group.packages.filter(\.isComplete).count
        let bytes = group.packages.reduce(0) { total, pkg in
            total + pkg.files.values.reduce(0) { $0 + fileByteCount(at: $1) }
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(group.deviceID)
                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                .foregroundColor(.primary)
            Text("\(count) package\(count == 1 ? "" : "s") · \(dateSpan(for: group.packages))")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .lineLimit(2)
            Text("\(complete) of \(count) complete · \(formatByteCount(bytes))")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
            if let latest = group.packages.map(\.lastFileWriteAt).max(), latest > .distantPast {
                Text("Last transfer \(Self.lastTransferFormatter.string(from: latest))")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dateSpan(for packages: [DailyPackage]) -> String {
        let keys = packages.map(\.dateKey).sorted()
        guard let first = keys.first, let last = keys.last,
              let oldest = packages.first(where: { $0.dateKey == first }),
              let newest = packages.first(where: { $0.dateKey == last }) else { return "" }
        if first == last { return oldest.displayDate }
        return "\(oldest.displayDate) – \(newest.displayDate)"
    }

    private func emptyPackagesView(title: String, subtitle: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text(title)
                .font(.system(size: 18, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer()
        }
    }

}

private func packageFileBadge(_ letter: String, present: Bool) -> some View {
    Text(letter)
        .font(.system(size: 9, weight: .bold, design: .monospaced))
        .padding(.horizontal, 3)
        .padding(.vertical, 1)
        .background(present ? Color.blue.opacity(0.15) : Color(.systemGray5))
        .foregroundColor(present ? .blue : .secondary)
        .clipShape(RoundedRectangle(cornerRadius: 3))
}

// MARK: - Device Packages
private struct DevicePackagesView: View {
    let deviceID: String
    let packageFilter: PackageFilter

    @EnvironmentObject private var packageStore: PackageStore
    @State private var selectedDateKeys: Set<String> = []
    @State private var sharePayload: SharePayload?
    @State private var zipError: String?
    @State private var showDeleteConfirm = false
    @State private var packageToDelete: DailyPackage?

    private var packages: [DailyPackage] {
        packageStore.packages
            .filter { $0.deviceID == deviceID }
            .filter { pkg in
                let archived = packageStore.isArchived(pkg)
                return packageFilter == .archived ? archived : !archived
            }
            .sorted {
                if $0.lastFileWriteAt != $1.lastFileWriteAt { return $0.lastFileWriteAt > $1.lastFileWriteAt }
                return $0.dateKey > $1.dateKey
            }
    }

    private var selectedPackages: [DailyPackage] {
        packages.filter { selectedDateKeys.contains($0.dateKey) }
    }

    var body: some View {
        Group {
            if packages.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Text(packageFilter == .active ? "No active packages." : "No archived packages.")
                        .font(.system(size: 17, weight: .semibold))
                    Text("This device has nothing in this list.")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                    Spacer()
                }
            } else {
                List {
                    ForEach(packages) { pkg in
                        dayRow(pkg)
                    }
                }
                .listStyle(PlainListStyle())
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(deviceID)
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Reset") {
                    selectedDateKeys.removeAll()
                }
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .disabled(selectedDateKeys.isEmpty)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !packages.isEmpty {
                Group {
                    if selectedPackages.isEmpty {
                        fullWidthBarButton("Share All", color: .blue) {
                            export(packages)
                        }
                    } else if packageFilter == .active {
                        HStack(spacing: 10) {
                            fullWidthBarButton("Share", color: .blue) {
                                export(selectedPackages)
                            }
                            fullWidthBarButton("Archive", color: .orange) {
                                archiveSelected()
                            }
                        }
                    } else {
                        fullWidthBarButton("Share", color: .blue) {
                            export(selectedPackages)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(Color(.systemBackground))
            }
        }
        .onChange(of: packages.map(\.dateKey)) { _, keys in
            selectedDateKeys.formIntersection(keys)
        }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: payload.urls.map { $0 as Any }) {
                for url in payload.urls {
                    discardSharedZip(at: url)
                }
                sharePayload = nil
            }
        }
        .alert("Upload Failed", isPresented: Binding(
            get: { zipError != nil },
            set: { if !$0 { zipError = nil } }
        )) {
            Button("OK", role: .cancel) { zipError = nil }
        } message: {
            Text(zipError ?? "")
        }
        .alert("Delete Package", isPresented: $showDeleteConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if let pkg = packageToDelete {
                    packageStore.delete(pkg)
                }
            }
        } message: {
            Text("This will permanently delete all files in this package from the device. This cannot be undone.")
        }
    }

    @ViewBuilder
    private func dayRow(_ pkg: DailyPackage) -> some View {
        let row = HStack(spacing: 10) {
            Button {
                if selectedDateKeys.contains(pkg.dateKey) {
                    selectedDateKeys.remove(pkg.dateKey)
                } else {
                    selectedDateKeys.insert(pkg.dateKey)
                }
            } label: {
                Image(systemName: selectedDateKeys.contains(pkg.dateKey) ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundColor(selectedDateKeys.contains(pkg.dateKey) ? .blue : Color(.systemGray3))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(selectedDateKeys.contains(pkg.dateKey) ? "Deselect \(pkg.displayDate)" : "Select \(pkg.displayDate)")

            NavigationLink {
                DailyPackageView(package: pkg)
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Text(pkg.displayDate)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 8)
                    HStack(spacing: 3) {
                        packageFileBadge("V", present: pkg.vitalsURL != nil)
                        packageFileBadge("S", present: pkg.settingsURL != nil)
                        packageFileBadge("B", present: pkg.bleURL != nil)
                    }
                    Image(systemName: pkg.isComplete ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundColor(pkg.isComplete ? .green : .orange)
                        .font(.system(size: 14))
                        .imageScale(.small)
                }
            }
        }
        if packageFilter == .archived {
            row.swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button {
                    packageStore.unarchive(pkg)
                } label: {
                    Label("Unarchive", systemImage: "tray.and.arrow.up")
                }
                .tint(.blue)
                Button(role: .destructive) {
                    packageToDelete = pkg
                    showDeleteConfirm = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        } else {
            row
        }
    }

    private func fullWidthBarButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
        }
        .buttonStyle(JuxtaButtonStyle(color: color, isDestructive: true))
    }

    private func export(_ chosen: [DailyPackage]) {
        guard !chosen.isEmpty else { return }
        do {
            let url = try PackageZip.write(deviceID: deviceID, packages: chosen)
            sharePayload = SharePayload(urls: [url])
        } catch {
            zipError = error.localizedDescription
        }
    }

    private func archiveSelected() {
        for pkg in selectedPackages {
            packageStore.archive(pkg)
        }
        selectedDateKeys.removeAll()
    }
}

// MARK: - Daily Package View
/// Atomic payload for `.sheet(item:)` — using a `@State Bool` + separate `[Any]` was
/// causing the first share tap to present with stale (empty) items.
private struct SharePayload: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct DailyPackageView: View {
    let package: DailyPackage
    @State private var sharePayload: SharePayload?
    @State private var vitalsSummary: PackageFileSummary?
    @State private var settingsSummary: PackageFileSummary?
    @State private var bleSummary: PackageFileSummary?
    @State private var isCopying = false
    @State private var copyFeedback = ""
    @State private var zipError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                fileSection(title: "Vitals", filename: "JXV\(package.dateKey).csv",
                            url: package.vitalsURL, summary: vitalsSummary, action: .plots(.vitals))
                fileSection(title: "Settings", filename: "JXS\(package.dateKey).csv",
                            url: package.settingsURL, summary: settingsSummary, action: .table)
                fileSection(title: "BLE Activity", filename: "JXB\(package.dateKey).csv",
                            url: package.bleURL, summary: bleSummary, action: .plots(.ble))
            }
            .padding()
        }
        .navigationTitle("\(package.displayDate)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(action: copyAll) {
                    if isCopying {
                        ProgressView()
                    } else {
                        Label(copyFeedback.isEmpty ? "Copy" : copyFeedback, systemImage: copyFeedback.isEmpty ? "doc.on.doc" : "checkmark")
                    }
                }
                .disabled(isCopying || !hasAnyFile)
                Button(action: share) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(!hasAnyFile)
            }
        }
        .sheet(item: $sharePayload) { payload in
            ShareSheet(items: payload.urls.map { $0 as Any }) {
                for url in payload.urls {
                    discardSharedZip(at: url)
                }
                sharePayload = nil
            }
        }
        .alert("Share Failed", isPresented: Binding(
            get: { zipError != nil },
            set: { if !$0 { zipError = nil } }
        )) {
            Button("OK", role: .cancel) { zipError = nil }
        } message: {
            Text(zipError ?? "")
        }
        .task { await loadSummaries() }
    }

    private var hasAnyFile: Bool {
        package.vitalsURL != nil || package.settingsURL != nil || package.bleURL != nil
    }

    private func fileSection(title: String, filename: String, url: URL?, summary: PackageFileSummary?, action: SectionAction?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: fileIcon(for: title))
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                if let url, summary != nil, let action {
                    NavigationLink {
                        switch action {
                        case .plots(let kind):
                            PlotsView(fileURL: url, kind: kind, dateKey: package.dateKey, displayDate: package.displayDate)
                        case .table:
                            CSVFullTextView(fileURL: url, filename: filename, displayDate: package.displayDate)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: action.iconName)
                                .font(.system(size: 11, weight: .medium))
                            Text(action.linkLabel)
                                .font(.system(size: 12, weight: .medium))
                        }
                    }
                }
            }
            if let url {
                if let summary {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(summary.previewText.isEmpty ? "(empty)" : summary.previewText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.primary)
                            .padding(10)
                    }
                    .frame(maxHeight: 200)
                    .background(Color(.systemGray6))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    Text(fileSubtitle(filename: url.lastPathComponent, summary: summary))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 60)
                        .background(Color(.systemGray6))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            } else {
                Text("File not in this package.")
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.systemGray6))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func fileSubtitle(filename: String, summary: PackageFileSummary) -> String {
        var parts = ["\(filename) — \(formatLineCount(summary.lineCount)) lines", formatByteCount(summary.byteCount)]
        if summary.isTruncated {
            parts.append("preview")
        }
        return parts.joined(separator: " · ")
    }

    private func fileIcon(for title: String) -> String {
        switch title {
        case "Vitals":      return "heart.text.square"
        case "Settings":    return "gearshape"
        case "BLE Activity": return "dot.radiowaves.left.and.right"
        default:            return "doc.text"
        }
    }

    private func loadSummaries() async {
        async let vitals = loadSummary(for: package.vitalsURL)
        async let settings = loadSummary(for: package.settingsURL)
        async let ble = loadSummary(for: package.bleURL)
        let loaded = await (vitals, settings, ble)
        vitalsSummary = loaded.0
        settingsSummary = loaded.1
        bleSummary = loaded.2
    }

    private func loadSummary(for url: URL?) async -> PackageFileSummary? {
        guard let url else { return nil }
        return await Task.detached(priority: .userInitiated) {
            loadPackageFileSummary(at: url)
        }.value
    }

    private func copyAll() {
        guard !isCopying else { return }
        isCopying = true
        copyFeedback = ""
        let vitalsURL = package.vitalsURL
        let settingsURL = package.settingsURL
        let bleURL = package.bleURL
        let vitalsName = vitalsURL?.lastPathComponent ?? "JXV\(package.dateKey).csv"
        let settingsName = settingsURL?.lastPathComponent ?? "JXS\(package.dateKey).csv"
        let bleName = bleURL?.lastPathComponent ?? "JXB\(package.dateKey).csv"

        Task {
            let combined = await Task.detached(priority: .userInitiated) {
                var parts: [String] = []
                if let url = vitalsURL, let text = readFullFileText(at: url) {
                    parts.append("=== Vitals — \(vitalsName) ===\n\(text)")
                }
                if let url = settingsURL, let text = readFullFileText(at: url) {
                    parts.append("=== Settings — \(settingsName) ===\n\(text)")
                }
                if let url = bleURL, let text = readFullFileText(at: url) {
                    parts.append("=== BLE Activity — \(bleName) ===\n\(text)")
                }
                return parts.joined(separator: "\n\n")
            }.value

            await MainActor.run {
                if combined.isEmpty {
                    copyFeedback = "Empty"
                } else {
                    UIPasteboard.general.string = combined
                    copyFeedback = "Copied"
                }
                isCopying = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    copyFeedback = ""
                }
            }
        }
    }

    private func share() {
        guard hasAnyFile else { return }
        do {
            let url = try PackageZip.write(deviceID: package.deviceID, packages: [package])
            sharePayload = SharePayload(urls: [url])
        } catch {
            zipError = error.localizedDescription
        }
    }
}

// MARK: - Plot Models
enum PlotKind {
    case vitals
    case ble

    var title: String {
        switch self {
        case .vitals: return "Vitals"
        case .ble:    return "BLE Activity"
        }
    }
}

enum SectionAction {
    case plots(PlotKind)
    case table

    var iconName: String {
        switch self {
        case .plots: return "chart.xyaxis.line"
        case .table: return "doc.plaintext"
        }
    }

    var linkLabel: String {
        switch self {
        case .plots: return "View Plots"
        case .table: return "View All"
        }
    }
}

struct VitalsRow: Identifiable {
    let id: Int
    let date: Date
    let battV: Double?
    let tempC: Double?
    let humidity: Double?
    let lux: Double?
    let motion: Double?
}

struct BLERow: Identifiable {
    let id: Int
    let date: Date
    let peerID: String
    let rssi: Int
}

private extension CharacterSet {
    /// Whitespace/newlines plus BOM, ZWSP, NBSP (common in exports / SD tools).
    static let csvCellTrimming = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{FEFF}\u{200B}\u{00A0}\u{202F}"))
}

/// SD card / PC exports often start with UTF-8 BOM (`U+FEFF`), which breaks keyed lookups for `sec`, etc.
private func stripUTF8BOMPrefix(from text: String) -> String {
    if text.hasPrefix("\u{FEFF}") {
        var t = text
        t.removeFirst()
        return t
    }
    return text
}

private func normalizeCsvLineEndings(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
}

private func trimCsvCell(_ raw: Substring) -> String {
    var s = String(raw).trimmingCharacters(in: .csvCellTrimming)
    while let c = s.first, c == "\u{FEFF}" || c == "\u{200B}" {
        s.removeFirst()
    }
    return s
}

/// Reconstruct absolute UTC `Date` from package day key (`YYYYMMDD`) + seconds since that day's UTC midnight (schema jxta-nor-csv-v10).
private func dateFromUTCDayKey(_ dateKey: String, sec: Int) -> Date? {
    guard dateKey.count == 8, dateKey.allSatisfy({ $0.isNumber }) else { return nil }
    guard let y = Int(dateKey.prefix(4)),
          let m = Int(dateKey.dropFirst(4).prefix(2)),
          let d = Int(dateKey.suffix(2)) else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    guard let midnight = cal.date(from: DateComponents(year: y, month: m, day: d, hour: 0, minute: 0, second: 0)) else {
        return nil
    }
    return midnight.addingTimeInterval(TimeInterval(sec))
}

private func parseCsvDouble(_ raw: String?) -> Double? {
    guard var s = raw?.trimmingCharacters(in: .csvCellTrimming), !s.isEmpty else { return nil }
    if s.contains(","), !s.contains(".") { s = s.replacingOccurrences(of: ",", with: ".") }
    return Double(s)
}

private func parseCsvInt(_ raw: String?) -> Int? {
    guard let s = raw?.trimmingCharacters(in: .csvCellTrimming), !s.isEmpty else { return nil }
    if let i = Int(s) { return i }
    if let d = Double(s) { return Int(d.rounded()) }
    return nil
}

private func parseCSV(_ text: String) -> [[String: String]] {
    // Prefer streaming file parsers for production loads; kept for small in-memory paths only.
    let normalized = normalizeCsvLineEndings(stripUTF8BOMPrefix(from: text))
    let lines = normalized
        .components(separatedBy: "\n")
        .map { $0.trimmingCharacters(in: .csvCellTrimming) }
        .filter { !$0.isEmpty }
    guard let headerLine = lines.first else { return [] }
    let headers = headerLine
        .split(separator: ",", omittingEmptySubsequences: false)
        .map { trimCsvCell($0).lowercased() }
    var rows: [[String: String]] = []
    rows.reserveCapacity(max(0, lines.count - 1))
    for line in lines.dropFirst() {
        let cols = line
            .split(separator: ",", omittingEmptySubsequences: false)
            .map(trimCsvCell)
        var dict: [String: String] = [:]
        for (i, header) in headers.enumerated() where i < cols.count && !header.isEmpty {
            dict[header] = cols[i]
        }
        rows.append(dict)
    }
    return rows
}

// MARK: - Package CSV file helpers (streaming / bounded memory)

private enum PackageCSVConstants {
    static let previewLineCount = 40
    static let bleChartMaxPoints = 3_000
    static let largeFileThreshold = 1_048_576
}

private struct PackageFileSummary {
    var previewText: String
    var lineCount: Int
    var byteCount: Int
    var isTruncated: Bool
}

private struct CsvColumnMap {
    let headers: [String]

    func index(of name: String) -> Int? {
        headers.firstIndex(of: name.lowercased())
    }
}

private struct BLEParseResult {
    let rows: [BLERow]
    let totalEventCount: Int
}

private func fileByteCount(at url: URL) -> Int {
    (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
}

private func csvColumns(from line: String) -> [String] {
    line.split(separator: ",", omittingEmptySubsequences: false).map(trimCsvCell)
}

private func parseCsvHeaderMap(from line: String) -> CsvColumnMap? {
    let headers = csvColumns(from: line).map { $0.lowercased() }
    guard !headers.isEmpty else { return nil }
    return CsvColumnMap(headers: headers)
}

private func forEachCsvLine(in url: URL, _ body: (String) -> Bool) {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return }
    defer { try? handle.close() }

    var lineBuffer = ""
    var bomHandled = false

    func emitLine(_ raw: String) -> Bool {
        var line = raw
        if !bomHandled {
            line = stripUTF8BOMPrefix(from: line)
            bomHandled = true
        }
        return body(line)
    }

    while true {
        let chunk = handle.readData(ofLength: 65_536)
        if chunk.isEmpty { break }
        guard var chunkStr = String(data: chunk, encoding: .utf8) else { continue }
        chunkStr = normalizeCsvLineEndings(chunkStr)
        lineBuffer += chunkStr
        while let range = lineBuffer.range(of: "\n") {
            let line = String(lineBuffer[..<range.lowerBound])
            lineBuffer = String(lineBuffer[range.upperBound...])
            if !emitLine(line) { return }
        }
    }
    if !lineBuffer.isEmpty {
        _ = emitLine(lineBuffer)
    }
}

private func loadPackageFileSummary(at url: URL, maxPreviewLines: Int = PackageCSVConstants.previewLineCount) -> PackageFileSummary? {
    let byteCount = fileByteCount(at: url)
    var previewLines: [String] = []
    previewLines.reserveCapacity(maxPreviewLines)
    var lineCount = 0
    var hasMoreAfterPreview = false

    forEachCsvLine(in: url) { line in
        lineCount += 1
        if previewLines.count < maxPreviewLines {
            previewLines.append(line)
        } else {
            hasMoreAfterPreview = true
        }
        return true
    }

    let truncated = hasMoreAfterPreview || lineCount > previewLines.count
    return PackageFileSummary(
        previewText: previewLines.joined(separator: "\n"),
        lineCount: lineCount,
        byteCount: byteCount,
        isTruncated: truncated
    )
}

private func readFullFileText(at url: URL) -> String? {
    guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
          let text = String(data: data, encoding: .utf8) else { return nil }
    return stripUTF8BOMPrefix(from: normalizeCsvLineEndings(text))
}

private func vitalsRow(from cols: [String], map: CsvColumnMap, id: Int, dateKey: String) -> VitalsRow? {
    // JXV (jxta-nor-csv-v10): sec,motion,batt_v,temp_c,humidity,lux
    guard let secIdx = map.index(of: "sec"), secIdx < cols.count,
          let sec = parseCsvInt(cols[secIdx]),
          let date = dateFromUTCDayKey(dateKey, sec: sec) else { return nil }
    func col(_ name: String) -> String? {
        guard let idx = map.index(of: name), idx < cols.count else { return nil }
        return cols[idx]
    }
    return VitalsRow(
        id: id,
        date: date,
        battV: parseCsvDouble(col("batt_v")),
        tempC: parseCsvDouble(col("temp_c")),
        humidity: parseCsvDouble(col("humidity")),
        lux: parseCsvDouble(col("lux")),
        motion: parseCsvDouble(col("motion"))
    )
}

private func bleRow(from cols: [String], map: CsvColumnMap, id: Int, dateKey: String) -> BLERow? {
    // JXB (jxta-nor-csv-v9): sec,peer_id,rssi — peer_id is X|B + 6 hex
    guard let secIdx = map.index(of: "sec"), secIdx < cols.count,
          let sec = parseCsvInt(cols[secIdx]),
          let date = dateFromUTCDayKey(dateKey, sec: sec) else { return nil }
    guard let peerIdx = map.index(of: "peer_id"), peerIdx < cols.count else { return nil }
    let peer = JuxtaPeerID.displayName(fromStored: cols[peerIdx].trimmingCharacters(in: .csvCellTrimming))
    guard !peer.isEmpty else { return nil }
    guard let rssiIdx = map.index(of: "rssi"), rssiIdx < cols.count,
          let rssi = parseCsvInt(cols[rssiIdx]) else { return nil }
    return BLERow(id: id, date: date, peerID: peer, rssi: rssi)
}

private func parseVitalsRows(from url: URL, dateKey: String) -> [VitalsRow] {
    var headerMap: CsvColumnMap?
    var rows: [VitalsRow] = []

    forEachCsvLine(in: url) { line in
        let trimmed = line.trimmingCharacters(in: .csvCellTrimming)
        guard !trimmed.isEmpty else { return true }
        if headerMap == nil {
            headerMap = parseCsvHeaderMap(from: trimmed)
            return true
        }
        guard let map = headerMap else { return true }
        let cols = csvColumns(from: trimmed)
        if let row = vitalsRow(from: cols, map: map, id: rows.count, dateKey: dateKey) {
            rows.append(row)
        }
        return true
    }
    return rows
}

private func parseBLERows(from url: URL, dateKey: String, maxPoints: Int) -> BLEParseResult {
    var headerMap: CsvColumnMap?
    var total = 0

    forEachCsvLine(in: url) { line in
        let trimmed = line.trimmingCharacters(in: .csvCellTrimming)
        guard !trimmed.isEmpty else { return true }
        if headerMap == nil {
            headerMap = parseCsvHeaderMap(from: trimmed)
            return true
        }
        guard let map = headerMap else { return true }
        if bleRow(from: csvColumns(from: trimmed), map: map, id: 0, dateKey: dateKey) != nil {
            total += 1
        }
        return true
    }

    guard total > 0, let map = headerMap else {
        return BLEParseResult(rows: [], totalEventCount: 0)
    }

    let cap = max(1, maxPoints)
    let stride = max(1, total / cap)
    var rows: [BLERow] = []
    rows.reserveCapacity(min(total, cap))
    var dataIndex = 0
    var rowId = 0
    var headerSeen = false

    forEachCsvLine(in: url) { line in
        let trimmed = line.trimmingCharacters(in: .csvCellTrimming)
        guard !trimmed.isEmpty else { return true }
        if !headerSeen {
            headerSeen = true
            return true
        }
        let cols = csvColumns(from: trimmed)
        guard bleRow(from: cols, map: map, id: 0, dateKey: dateKey) != nil else { return true }
        if dataIndex % stride == 0 {
            if let row = bleRow(from: cols, map: map, id: rowId, dateKey: dateKey) {
                rows.append(row)
                rowId += 1
            }
            if rows.count >= cap { return false }
        }
        dataIndex += 1
        return true
    }

    return BLEParseResult(rows: rows, totalEventCount: total)
}

private func formatLineCount(_ count: Int) -> String {
    count.formatted()
}

private func formatByteCount(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

// MARK: - Plots View
struct PlotsView: View {
    let fileURL: URL
    let kind: PlotKind
    let dateKey: String
    let displayDate: String

    @State private var vitalsRows: [VitalsRow] = []
    @State private var bleRows: [BLERow] = []
    @State private var bleTotalEvents = 0
    @State private var errorText: String? = nil
    @State private var isLoading = true

    private var isLargeFile: Bool {
        fileByteCount(at: fileURL) >= PackageCSVConstants.largeFileThreshold
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if isLoading {
                    ProgressView("Loading plots…")
                        .frame(maxWidth: .infinity)
                        .padding()
                } else if let err = errorText {
                    Text(err)
                        .foregroundColor(.red)
                        .padding()
                } else {
                    if isLargeFile {
                        Text("Large file — charts use streaming parse.")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    switch kind {
                    case .vitals:
                        if vitalsRows.isEmpty { emptyState } else { vitalsCharts }
                    case .ble:
                        if bleRows.isEmpty { emptyState } else { bleSection }
                    }
                }
            }
            .padding()
        }
        .navigationTitle("\(kind.title) — \(displayDate)")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await parseCsvForCharts()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 32))
                .foregroundColor(.secondary)
            Text("No plottable data in this file.")
                .font(.system(size: 13))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    @ViewBuilder
    private var vitalsCharts: some View {
        chartCard(title: "Battery Voltage (V)") {
            Chart {
                ForEach(vitalsRows) { row in
                    if let v = row.battV {
                        LineMark(
                            x: .value("Time", row.date),
                            y: .value("Voltage", v)
                        )
                    }
                }
            }
        }
        chartCard(title: "Temperature (°C) & Humidity (%)") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.orange).frame(width: 8, height: 8)
                        Text("Temp °C").font(.caption2).foregroundColor(.secondary)
                    }
                    HStack(spacing: 4) {
                        Circle().fill(Color.cyan).frame(width: 8, height: 8)
                        Text("Humidity %").font(.caption2).foregroundColor(.secondary)
                    }
                }
                ZStack {
                    Chart {
                        ForEach(vitalsRows) { row in
                            if let t = row.tempC {
                                LineMark(
                                    x: .value("Time", row.date),
                                    y: .value("Temp", t)
                                )
                                .foregroundStyle(Color.orange)
                            }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading)
                    }

                    Chart {
                        ForEach(vitalsRows) { row in
                            if let h = row.humidity {
                                LineMark(
                                    x: .value("Time", row.date),
                                    y: .value("Humidity", h)
                                )
                                .foregroundStyle(Color.cyan)
                            }
                        }
                    }
                    .chartYScale(domain: 0...100)
                    .chartYAxis {
                        AxisMarks(position: .trailing)
                    }
                    .chartXAxis(.hidden)
                    .allowsHitTesting(false)
                }
            }
        }
        chartCard(title: "Light (lux)") {
            Chart {
                ForEach(vitalsRows) { row in
                    if let lux = row.lux {
                        LineMark(
                            x: .value("Time", row.date),
                            y: .value("Lux", lux)
                        )
                    }
                }
            }
        }
        chartCard(title: "Motion (Count)") {
            Chart {
                ForEach(vitalsRows) { row in
                    if let m = row.motion {
                        LineMark(
                            x: .value("Time", row.date),
                            y: .value("Motion", m)
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var bleSection: some View {
        chartCard(title: "BLE Peers Over Time") {
            Chart {
                ForEach(bleRows) { row in
                    PointMark(
                        x: .value("Time", row.date),
                        y: .value("Peer", row.peerID)
                    )
                    .foregroundStyle(Self.rssiColor(row.rssi))
                    .symbolSize(40)
                }
            }
        }
        if bleTotalEvents > bleRows.count {
            Text("Showing \(formatLineCount(bleRows.count)) of \(formatLineCount(bleTotalEvents)) events")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("RSSI legend")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            HStack(spacing: 16) {
                legendDot(.red, "≤ -90 dBm")
                legendDot(.yellow, "-90 to -80")
                legendDot(.green, "> -80")
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 10, height: 10)
            Text(label).font(.system(size: 11))
        }
    }

    private func chartCard<Content: View>(title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
            content()
                .frame(height: 200)
        }
        .padding()
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    static func rssiColor(_ rssi: Int) -> Color {
        if rssi <= -90 { return .red }
        if rssi <= -80 { return .yellow }
        return .green
    }

    private func parseCsvForCharts() async {
        let url = fileURL
        let k = kind
        let dayKey = dateKey
        let result: (vitals: [VitalsRow], ble: BLEParseResult?, error: String?) = await Task.detached(priority: .userInitiated) {
            switch k {
            case .vitals:
                return (parseVitalsRows(from: url, dateKey: dayKey), nil, nil)
            case .ble:
                let ble = parseBLERows(from: url, dateKey: dayKey, maxPoints: PackageCSVConstants.bleChartMaxPoints)
                return ([], ble, nil)
            }
        }.value

        isLoading = false
        errorText = result.error
        switch k {
        case .vitals:
            vitalsRows = result.vitals
        case .ble:
            if let ble = result.ble {
                bleRows = ble.rows
                bleTotalEvents = ble.totalEventCount
            }
        }
    }
}

// MARK: - CSV full text (Settings “View All”)

private struct CSVFileTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = UIFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        textView.backgroundColor = UIColor.systemGray6
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        textView.text = text
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }
}

private struct CSVFullTextView: View {
    let fileURL: URL
    let filename: String
    let displayDate: String

    @State private var fileText: String?
    @State private var lineCount = 0
    @State private var loadError: String?

    private var byteCount: Int { fileByteCount(at: fileURL) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if byteCount >= PackageCSVConstants.largeFileThreshold {
                Text("Large file (\(formatByteCount(byteCount))) — loaded for viewing.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Group {
                if let loadError {
                    Text(loadError)
                        .foregroundColor(.red)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let fileText {
                    CSVFileTextView(text: fileText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("Loading file…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color(.systemGray6))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            if lineCount > 0 {
                Text("\(filename) — \(formatLineCount(lineCount)) lines")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(.systemBackground))
        .navigationTitle("\(filename) — \(displayDate)")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadFile() }
    }

    private func loadFile() async {
        let url = fileURL
        let summary = await Task.detached(priority: .userInitiated) {
            (
                text: readFullFileText(at: url),
                lines: loadPackageFileSummary(at: url)?.lineCount ?? 0
            )
        }.value
        if let text = summary.text {
            fileText = text
            lineCount = summary.lines
        } else {
            loadError = "Could not read \(filename)."
        }
    }
}

// MARK: - Info / About

private enum AppVersionInfo {
    static var marketing: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "—"
    }
    static var build: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "—"
    }
}

private struct ButtonGestureRow: Identifiable {
    let id: String
    let gesture: String
    let ledFeedback: String
    let effect: String

    init(gesture: String, ledFeedback: String, effect: String) {
        self.id = gesture
        self.gesture = gesture
        self.ledFeedback = ledFeedback
        self.effect = effect
    }

    static let reference: [ButtonGestureRow] = [
        ButtonGestureRow(
            gesture: "Idle in shelf mode (no button press)",
            ledFeedback: "White chirp ~20 ms every 5 s",
            effect: "Needs connection indicator; radio off; waiting for a valid button hold"
        ),
        ButtonGestureRow(
            gesture: "Press while in shelf mode",
            ledFeedback: "Red LED ON immediately",
            effect: "Starts hold timing; LED off at 3 s is the commit cue (keep holding for DFU)"
        ),
        ButtonGestureRow(
            gesture: "Release < 3 s while in shelf",
            ledFeedback: "LED off on release; chirps resume",
            effect: "False positive — stays in shelf; no datetime sync or DFU; no JXS write"
        ),
        ButtonGestureRow(
            gesture: "Release 3 s ≤ t < 10 s while in shelf",
            ledFeedback: "LED off at 3 s → release → soft reboot → slow green blink (50/450 ms)",
            effect: "Sync wake: connectable advertising; waits for time sync. JXS shelf_exit, user_connected, time_set deferred until sync"
        ),
        ButtonGestureRow(
            gesture: "Hold ≥ 10 s while in shelf",
            ledFeedback: "LED off at 3 s → at 10 s: 3× green → fast blue (50/50 ms)",
            effect: "DFU in place (no reboot). Release when ready; advertising SMP for nRF Device Manager"
        ),
        ButtonGestureRow(
            gesture: "Any connect event",
            ledFeedback: "Solid ON",
            effect: "Active BLE connection (user_connected in JXS once clock is valid)"
        ),
        ButtonGestureRow(
            gesture: "Disconnect after valid timestamp",
            ledFeedback: "5× blink → LED off",
            effect: "Production begins (LED off). JXS user_disconnected then boot"
        ),
        ButtonGestureRow(
            gesture: "Disconnect without timestamp",
            ledFeedback: "Slow blink resumes",
            effect: "Restarts connectable advertising"
        ),
        ButtonGestureRow(
            gesture: "Brief press during DFU fast-blink (< 3 s)",
            ledFeedback: "Fast blue continues",
            effect: "False positive — stays in DFU"
        ),
        ButtonGestureRow(
            gesture: "Hold ≥ 3 s during DFU, then release",
            ledFeedback: "Fast blue until 3 s → LED off (committed) → release",
            effect: "Returns to shelf (white chirps) only after release"
        ),
        ButtonGestureRow(
            gesture: "Brief press during production (< 3 s)",
            ledFeedback: "LED ON on press → off on release",
            effect: "False positive — production continues"
        ),
        ButtonGestureRow(
            gesture: "Confirmed hold ≥ 3 s during production",
            ledFeedback: "LED ON → off at 3 s → 5× blink → white chirps resume",
            effect: "Release after commit cue; 5 s debounce then shelf mode; appends shelf_entry to JXS"
        ),
        ButtonGestureRow(
            gesture: "NOR or accelerometer init failure",
            ledFeedback: "Long blink (1 s / 1 s)",
            effect: "Fault loop; no production operation"
        )
    ]
}

struct InfoAboutView: View {
    private static let quickStartSteps: [String] = [
        "Shelf mode is the default after boot or a companion Reset: radio off, white LED chirps ~20 ms every 5 s so you can tell the Tag still needs a connection.",
        "Hold the button ~3 s to leave shelf for sync: red LED ON on press, off at 3 s as a commit cue, then release — soft reboot into sync (slow green blink 50 ms on / 450 ms off). Holds under 3 s are false positives and chirps resume.",
        "In Juxta6, scan and connect. The LED stays solid ON for the duration of the BLE connection.",
        "Time sync runs automatically; device settings populate the app. Tap Edit to change them, then Push to send changes back. Mobile Tag (default) advertises as JX_*; Base Station as JB_* — changing role clears on-device memory.",
        "Disconnect to enter production: 5× blink, LED off, then vitals/logging run with LED off throughout.",
        "Return to shelf during production with a ~3 s button hold: solid ON → off at 3 s → 5× blink → grace period → shelf chirps resume. A shelf_entry row is written to JXS.",
        "Hold ≥ 10 s only to enter DFU: LED off at 3 s; at 10 s the Tag enters DFU in place (3× green → fast blue — that cue means the threshold was reached). Release between 3 s and 10 s if you only want sync. To leave DFU, hold ≥ 3 s (LED off at commit) then release.",
        "For a full device reset, reseat or replace the battery (coin cell)."
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Juxta6")
                        .font(.system(size: 22, weight: .bold, design: .default))
                    Text("Companion app for Juxta6-0 Tag (nRF54L15).")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Quick start")
                        .font(.system(size: 13, weight: .semibold))
                    Text("End-to-end flow in Juxta6. Button timing is enforced by firmware (3 s minimum hold, 10 s for DFU) — see Button gestures below.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(Self.quickStartSteps.enumerated()), id: \.offset) { index, step in
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(index + 1).")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundColor(.secondary)
                                    .frame(width: 22, alignment: .trailing)
                                Text(step)
                                    .font(.system(size: 13))
                                    .foregroundColor(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.systemGray6))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Button gestures & LED feedback")
                        .font(.system(size: 13, weight: .semibold))
                    Text("In shelf mode the white LED chirps ~20 ms every 5 s until a valid hold. Every button gesture requires a confirmed 3 s minimum hold; shorter presses are false positives. At 3 s the LED turns off as a commit cue on shelf wake, DFU exit, and production paths — for sync wake, release after that cue; for DFU entry, keep holding until fast blue starts at 10 s. A full device reset is performed by reseating or replacing the battery.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .top, spacing: 8) {
                            gestureHeaderCell("Gesture")
                            gestureHeaderCell("LED feedback")
                            gestureHeaderCell("Effect")
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 10)
                        .background(Color(.secondarySystemBackground))

                        Divider()

                        ForEach(Array(ButtonGestureRow.reference.enumerated()), id: \.element.id) { index, row in
                            HStack(alignment: .top, spacing: 8) {
                                gestureBodyCell(row.gesture)
                                gestureBodyCell(row.ledFeedback)
                                gestureBodyCell(row.effect)
                            }
                            .padding(.vertical, 8)
                            .padding(.horizontal, 10)
                            if index < ButtonGestureRow.reference.count - 1 {
                                Divider()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.systemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color(.separator), lineWidth: 0.5)
                    )
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Firmware update (DFU)")
                        .font(.system(size: 13, weight: .semibold))
                    (Text("DFU mode starts in place at a ≥ 10 s button hold (3× green → fast blue; see gestures above). Once in DFU, use Nordic Semiconductor's ")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                     + Text("nRF Device Manager")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                     + Text(" app to upload the firmware image. Leave DFU with a ≥ 3 s hold (LED off at commit) then release. Image files are supplied by the developer.")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
                }

                NavigationLink {
                    OrientationCalibrationView()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "scope")
                            .font(.system(size: 16, weight: .semibold))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Orientation Calibration")
                                .font(.system(size: 15, weight: .semibold))
                            Text("Map RSSI vs distance around a single JX_ Tag.")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.systemGray6))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 6) {
                    Text("App version")
                        .font(.system(size: 13, weight: .semibold))
                    Text("For support, include this build when reporting an issue.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("\(AppVersionInfo.marketing) (\(AppVersionInfo.build))")
                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.systemGray6))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Text("Developed by the Neurotech Hub at WashU in St. Louis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Info")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func gestureHeaderCell(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .multilineTextAlignment(.leading)
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gestureBodyCell(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(.primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Terminal tab
struct TerminalTabView: View {
    @ObservedObject var appState: AppState
    @State private var copyConfirmation = ""

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(appState.terminalLog.enumerated().reversed()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.green)
                            .textSelection(.enabled)
                            .id(index)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.black)
            .onChange(of: appState.terminalLog.count) { _, _ in
                // Newest entry is last in the array and first visually (reversed ForEach).
                if let newestIndex = appState.terminalLog.indices.last {
                    withAnimation(.easeOut(duration: 0.1)) {
                        proxy.scrollTo(newestIndex, anchor: .top)
                    }
                }
            }
            .onAppear {
                if let newestIndex = appState.terminalLog.indices.last {
                    proxy.scrollTo(newestIndex, anchor: .top)
                }
            }
        }
        .navigationTitle("Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(action: clearLog) {
                    Image(systemName: "trash")
                }
                .disabled(appState.terminalLog.isEmpty)

                Button(action: copyLog) {
                    HStack(spacing: 4) {
                        Image(systemName: copyConfirmation.isEmpty ? "doc.on.doc" : "checkmark")
                        if !copyConfirmation.isEmpty {
                            Text(copyConfirmation).font(.system(size: 12))
                        }
                    }
                }
                .disabled(appState.terminalLog.isEmpty)
            }
        }
    }

    private func copyLog() {
        // Match on-screen order (newest first).
        let joined = appState.terminalLog.reversed().joined(separator: "\n")
        UIPasteboard.general.string = joined
        copyConfirmation = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            copyConfirmation = ""
        }
    }

    private func clearLog() {
        appState.clearLog()
    }
}

/// Removes the temp folder that holds a shared `DEVICE_ID.zip`.
private func discardSharedZip(at url: URL) {
    let parent = url.deletingLastPathComponent()
    let temp = FileManager.default.temporaryDirectory.standardizedFileURL
    if parent.standardizedFileURL != temp {
        try? FileManager.default.removeItem(at: parent)
    } else {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Share Sheet
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onComplete: () -> Void
    
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        
        // Set completion handler to hide the sheet after sharing
        controller.completionWithItemsHandler = { _, _, _, _ in
            DispatchQueue.main.async {
                onComplete()
            }
        }
        
        return controller
    }
    
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#Preview {
    ContentView()
}
