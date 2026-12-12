//
//  ScanRSSIPlot.swift
//  Juxta6
//
//  Advertisement RSSI plot for the Device tab: one column per advertiser (JX_ / JB_ names and
//  connectable Hublink devices), one dot per advertiser per 0.5 s (RSSI averaged over that window).
//  Tapping an advertiser's column or name opens `ScanDeviceDetailView`.
//

import SwiftUI
import Foundation

// MARK: - Model

/// Status manufacturer data (`juxta6-0-prod`), little-endian.
/// v1 (6.7.0): company ID (2) · version (1) · battery % (1) · JXV kB (2) · JXB kB (2) · motion count (2).
/// v2 (6.8.0+): v1 bytes, then mode (1) · minutes until Delayed Deployment start (2).
struct JuxtaAdvStatus: Equatable {
    static let companyID: UInt16 = 0xFFFF
    static let v1Length = 10
    static let v2Length = 13

    enum Mode: UInt8 {
        case production = 0
        case sync = 1
        case delayed = 2
    }

    let batteryPercent: Int
    let jxvKB: Int
    let jxbKB: Int
    /// ADXL ticks since the Tag's last JXV row; 0 when motion logging is off or in Delayed Deployment.
    let motion: Int
    /// nil for v1 firmware or an unknown mode value.
    let mode: Mode?
    /// Minutes until the Delayed Deployment start (v2; nil for v1, 0 when none is set).
    let minutesToStart: Int?

    var isDelayed: Bool { mode == .delayed }

    init?(manufacturerData: Data) {
        let b = [UInt8](manufacturerData)
        guard b.count >= Self.v1Length,
              (UInt16(b[0]) | UInt16(b[1]) << 8) == Self.companyID else { return nil }
        let version = b[2]
        guard version == 1 || (version >= 2 && b.count >= Self.v2Length) else { return nil }
        func le16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        batteryPercent = Int(b[3])
        jxvKB = le16(4)
        jxbKB = le16(6)
        motion = le16(8)
        if version >= 2 {
            mode = Mode(rawValue: b[10])
            minutesToStart = le16(11)
        } else {
            mode = nil
            minutesToStart = nil
        }
    }
}

struct ScanPlotDevice: Identifiable, Equatable {
    /// `CBPeripheral.identifier` (stable per advertiser address on iOS).
    let id: UUID
    var name: String
}

/// One plotted point: every advertisement from one device inside one 0.5 s window.
struct ScanPlotSighting {
    let deviceID: UUID
    /// Mean RSSI of the window, rounded to whole dBm.
    let rssi: Int
    let isConnectable: Bool
    let date: Date
    /// Newest decoded status in the window (nil for pre-6.7.0 firmware or a window with no scan response).
    /// v2 status with mode `delayed` colors the point amber.
    let status: JuxtaAdvStatus?
}

/// Separate from `AppState` so a burst of advertisements only redraws the plot, not all of `ContentView`.
final class ScanPlotModel: ObservableObject {
    /// First-seen order; this is the left-to-right column order.
    @Published private(set) var devices: [ScanPlotDevice] = []
    /// Oldest first.
    @Published private(set) var sightings: [ScanPlotSighting] = []
    /// True once a scan has started in this session (drives the "data stale" message and placeholder).
    @Published private(set) var hasScanned = false
    /// Start of the current (or last) scan; detail charts measure time from here.
    @Published private(set) var scanStartedAt: Date?
    /// Newest point per device (white dot and collapsing ring). Changes always come with a `sightings` update.
    private(set) var latestByDevice: [UUID: ScanPlotSighting] = [:]
    /// Newest point per device that carried a status blob.
    private(set) var latestStatusByDevice: [UUID: ScanPlotSighting] = [:]

    private struct PendingWindow {
        var name: String
        var rssiSum = 0
        var count = 0
        var isConnectable = false
        var status: JuxtaAdvStatus?
    }

    private var pending: [UUID: PendingWindow] = [:]
    private var flushTimer: Timer?

    /// Duplicate advertisements arrive many times per second; the plot takes one averaged point per window.
    static let windowInterval: TimeInterval = 0.5
    /// Rolling history kept per device (main plot and detail charts). Matches the main-page scan timeout.
    static let historyInterval: TimeInterval = 120

    func slot(of deviceID: UUID) -> Int? {
        devices.firstIndex(where: { $0.id == deviceID })
    }

    func sightings(for deviceID: UUID) -> [ScanPlotSighting] {
        sightings.filter { $0.deviceID == deviceID }
    }

    /// Called when the user starts a scan; the previous plot is dropped here (not when the scan stops).
    func beginScan() {
        flushTimer?.invalidate()
        pending.removeAll()
        devices.removeAll()
        sightings.removeAll()
        latestByDevice.removeAll()
        latestStatusByDevice.removeAll()
        hasScanned = true
        scanStartedAt = Date()

        let timer = Timer(timeInterval: Self.windowInterval, repeats: true) { [weak self] _ in
            self?.flush()
        }
        RunLoop.main.add(timer, forMode: .common)
        flushTimer = timer
    }

    /// Plots whatever is still buffered and stops the window timer.
    func endScan() {
        flush()
        flushTimer?.invalidate()
        flushTimer = nil
    }

    func record(deviceID: UUID, name: String, rssi: Int, isConnectable: Bool, status: JuxtaAdvStatus?) {
        var window = pending[deviceID] ?? PendingWindow(name: name)
        window.name = name
        window.rssiSum += rssi
        window.count += 1
        window.isConnectable = isConnectable
        if let status { window.status = status }
        pending[deviceID] = window
    }

    private func flush() {
        let date = Date()
        let cutoff = date.addingTimeInterval(-Self.historyInterval)
        let expired = sightings.prefix(while: { $0.date < cutoff }).count
        guard !pending.isEmpty || expired > 0 else { return }

        var newDevices = devices
        var newSightings = Array(sightings.dropFirst(expired))

        for (deviceID, window) in pending where window.count > 0 {
            if let index = newDevices.firstIndex(where: { $0.id == deviceID }) {
                if newDevices[index].name != window.name { newDevices[index].name = window.name }
            } else {
                newDevices.append(ScanPlotDevice(id: deviceID, name: window.name))
            }

            let mean = (Double(window.rssiSum) / Double(window.count)).rounded()
            let sighting = ScanPlotSighting(deviceID: deviceID, rssi: Int(mean),
                                            isConnectable: window.isConnectable, date: date,
                                            status: window.status)
            latestByDevice[deviceID] = sighting
            if window.status != nil { latestStatusByDevice[deviceID] = sighting }
            newSightings.append(sighting)
        }
        pending.removeAll()

        if newDevices != devices { devices = newDevices }
        sightings = newSightings
    }
}

// MARK: - Style

enum ScanPlotStyle {
    // Brand violet / blue, lightened so they read on the navy panel.
    static let connectable = Color(red: 0.655, green: 0.545, blue: 0.980)     // Violet #A78BFA
    static let nonConnectable = Color(red: 0.376, green: 0.647, blue: 0.980)  // Blue #60A5FA
    /// Tags in Delayed Deployment (status mode 2): advertising only, not logging yet.
    static let delayed = Color(red: 0.984, green: 0.749, blue: 0.141)         // Amber #FBBF24

    static let ringDuration: TimeInterval = 10
    static let ringStartScale: CGFloat = 3
    static let dotRadius: CGFloat = 4
    static let olderOpacity = 0.4
    /// Columns reserved before the axis starts to compress, so the first devices fill in from the left.
    static let minimumSlots = 8

    static func color(connectable: Bool) -> Color { connectable ? Self.connectable : Self.nonConnectable }

    static func color(for sighting: ScanPlotSighting) -> Color {
        sighting.status?.isDelayed == true ? delayed : color(connectable: sighting.isConnectable)
    }
}

/// Y range fitted to the sightings, snapped to a 5 or 10 dBm tick. Empty plots keep −100…−30.
private struct ScanPlotDomain {
    let min: Double
    let max: Double
    let step: Double

    /// Placeholder grid before any advertisement arrives.
    static let empty = ScanPlotDomain(min: -100, max: -30, step: 10)

    private init(min: Double, max: Double, step: Double) {
        self.min = min
        self.max = max
        self.step = step
    }

    init(sightings: [ScanPlotSighting]) {
        guard let lo = sightings.map(\.rssi).min(), let hi = sightings.map(\.rssi).max() else {
            self = .empty
            return
        }
        // A few dBm of pad, and at least a 20 dBm window, so dots sit inside the grid.
        let pad = 4.0
        var lower = Double(lo) - pad
        var upper = Double(hi) + pad
        if upper - lower < 20 {
            let mid = (Double(lo) + Double(hi)) / 2
            lower = mid - 10
            upper = mid + 10
        }
        let step = (upper - lower) > 30 ? 10.0 : 5.0
        let snappedMin = floor(lower / step) * step
        var snappedMax = ceil(upper / step) * step
        if snappedMax <= snappedMin { snappedMax = snappedMin + step }
        self.min = snappedMin
        self.max = snappedMax
        self.step = step
    }

    var ticks: [Int] {
        Array(stride(from: Int(min), through: Int(max), by: Int(step)))
    }
}

private struct ScanPlotLayout {
    static let left: CGFloat = 30
    static let right: CGFloat = 8
    static let top: CGFloat = 6
    static let bottom: CGFloat = 38

    let size: CGSize
    let deviceCount: Int
    let domain: ScanPlotDomain

    var plot: CGRect {
        CGRect(x: Self.left,
               y: Self.top,
               width: max(size.width - Self.left - Self.right, 1),
               height: max(size.height - Self.top - Self.bottom, 1))
    }

    var slotWidth: CGFloat { plot.width / CGFloat(max(deviceCount, ScanPlotStyle.minimumSlots)) }

    func x(slot: Int) -> CGFloat { plot.minX + (CGFloat(slot) + 0.5) * slotWidth }

    func y(rssi: Int) -> CGFloat {
        let span = domain.max - domain.min
        let t = span > 0 ? (Double(rssi) - domain.min) / span : 0.5
        return plot.maxY - CGFloat(min(max(t, 0), 1)) * plot.height
    }

    /// Column under a tap in the plot or on the slanted name labels below it.
    func slot(at point: CGPoint) -> Int? {
        let labelTop = plot.maxY + Self.labelOffset
        var x = point.x
        if point.y > labelTop {
            // Names run down-left from their column at 30 degrees; follow the slant back up.
            x += (point.y - labelTop) / tan(Self.labelAngle.radians)
        }
        guard point.y >= plot.minY, x >= plot.minX else { return nil }
        let slot = Int((x - plot.minX) / slotWidth)
        return slot < deviceCount ? slot : nil
    }

    static let labelOffset: CGFloat = 6
    static let labelAngle = Angle.degrees(30)
}

// MARK: - Panel

/// Legend, stale note, and plot. The caller sets the height (50% of the Devices area).
struct ScanRSSIPlotPanel: View {
    @ObservedObject var model: ScanPlotModel
    let isScanning: Bool
    /// True when the detail sheet opens, false when it closes (the owner suspends the scan timeout meanwhile).
    var onDetailPresented: (Bool) -> Void = { _ in }

    @State private var selectedDevice: ScanPlotDevice?

    private var showStale: Bool { !isScanning && model.hasScanned }

    private var placeholder: String? {
        guard model.sightings.isEmpty else { return nil }
        if isScanning { return "Listening for JX_ / JB_ advertisements…" }
        if model.hasScanned { return "No JX_ / JB_ advertisements seen" }
        return "Tap Scan to plot nearby\nJX_ / JB_ advertisements"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            legend

            Text("data stale; scanning is off")
                .font(.system(size: 10, weight: .regular))
                .foregroundColor(.white.opacity(0.45))
                .opacity(showStale ? 1 : 0)
                .frame(height: 12)

            ZStack {
                ScanPlotStaticCanvas(model: model)
                ScanPlotRingOverlay(model: model, isScanning: isScanning)
                if let placeholder {
                    Text(placeholder)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundColor(.white.opacity(0.5))
                        .multilineTextAlignment(.center)
                        .padding(.bottom, ScanPlotLayout.bottom / 2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { location in
                            let layout = ScanPlotLayout(size: geo.size, deviceCount: model.devices.count,
                                                        domain: .empty)
                            if let slot = layout.slot(at: location) {
                                selectedDevice = model.devices[slot]
                                onDetailPresented(true)
                            }
                        }
                }
            }
        }
        .sheet(item: $selectedDevice, onDismiss: { onDetailPresented(false) }) { device in
            ScanDeviceDetailView(model: model, deviceID: device.id, isScanning: isScanning)
        }
        .padding(10)
        .background(ScanPlotBackground())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Advertisement RSSI plot, \(model.devices.count) devices")
    }

    private var legend: some View {
        HStack(spacing: 12) {
            legendDot(color: ScanPlotStyle.connectable, text: "Connectable")
            legendDot(color: ScanPlotStyle.nonConnectable, text: "Non-connectable")
            legendDot(color: ScanPlotStyle.delayed, text: "Delayed")
            HStack(spacing: 4) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.7), lineWidth: 1).frame(width: 11, height: 11)
                    Circle().fill(Color.white).frame(width: 5, height: 5)
                }
                Text("Latest").lineLimit(1)
            }
            Spacer(minLength: 0)
            Text("dBm").lineLimit(1)
        }
        .font(.system(size: 10, weight: .regular))
        .foregroundColor(.white.opacity(0.65))
        .minimumScaleFactor(0.8)
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).lineLimit(1)
        }
    }
}

// MARK: - Background (welcome-screen aesthetic)

/// Deep navy with soft, blurred blue / violet / magenta glows, echoing the launch screen. Kept dim so dots and labels stay readable.
private struct ScanPlotBackground: View {
    private let blue = Color(red: 0.145, green: 0.388, blue: 0.922)     // #2563EB
    private let violet = Color(red: 0.545, green: 0.361, blue: 0.965)   // #8B5CF6
    private let magenta = Color(red: 0.925, green: 0.051, blue: 0.851)  // #EC0DD9

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.02, green: 0.04, blue: 0.16), Color(red: 0.043, green: 0.059, blue: 0.231)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Large, heavily blurred color washes: blue low-left, violet through the middle, magenta glow upper-right.
                // Only the washes are blurred, so the navy base stays solid to the panel edges.
                ZStack {
                    Ellipse()
                        .fill(blue)
                        .frame(width: w * 0.8, height: h * 0.7)
                        .position(x: w * 0.12, y: h * 0.95)
                        .opacity(0.55)
                    Ellipse()
                        .fill(violet)
                        .frame(width: w * 0.7, height: h * 0.7)
                        .position(x: w * 0.55, y: h * 0.62)
                        .opacity(0.4)
                    Ellipse()
                        .fill(magenta)
                        .frame(width: w * 0.55, height: h * 0.6)
                        .position(x: w * 0.98, y: h * 0.1)
                        .opacity(0.5)
                }
                .blur(radius: 38)
            }
            .frame(width: w, height: h)
        }
        .clipShape(shape)
        .overlay(shape.stroke(Color.white.opacity(0.08), lineWidth: 0.5))
    }
}

// MARK: - Static layer (axes, labels, dots)

private struct ScanPlotStaticCanvas: View {
    @ObservedObject var model: ScanPlotModel

    var body: some View {
        Canvas { context, size in
            let devices = model.devices
            let sightings = model.sightings
            let layout = ScanPlotLayout(size: size, deviceCount: devices.count,
                                         domain: ScanPlotDomain(sightings: sightings))
            let plot = layout.plot

            for dbm in layout.domain.ticks {
                let y = layout.y(rssi: dbm)
                var line = Path()
                line.move(to: CGPoint(x: plot.minX, y: y))
                line.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(line, with: .color(.white.opacity(0.08)), lineWidth: 0.5)
                context.draw(
                    Text("\(dbm)")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundColor(.white.opacity(0.5)),
                    at: CGPoint(x: plot.minX - 4, y: y),
                    anchor: .trailing
                )
            }

            guard !devices.isEmpty else { return }

            var slotByID: [UUID: Int] = [:]
            for (index, device) in devices.enumerated() { slotByID[device.id] = index }

            // Advertiser names, about 30 degrees, ending at each column.
            for (index, device) in devices.enumerated() {
                var labelContext = context
                labelContext.translateBy(x: layout.x(slot: index), y: plot.maxY + ScanPlotLayout.labelOffset)
                labelContext.rotate(by: -ScanPlotLayout.labelAngle)
                labelContext.draw(
                    Text(device.name)
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundColor(.white.opacity(0.75)),
                    at: .zero,
                    anchor: .trailing
                )
            }

            // Every advertisement, translucent. Each device's newest one is redrawn white on top below.
            let r = ScanPlotStyle.dotRadius
            for sighting in sightings {
                guard let slot = slotByID[sighting.deviceID] else { continue }
                let center = CGPoint(x: layout.x(slot: slot), y: layout.y(rssi: sighting.rssi))
                let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                context.fill(
                    Path(ellipseIn: rect),
                    with: .color(ScanPlotStyle.color(for: sighting).opacity(ScanPlotStyle.olderOpacity))
                )
            }

            // Newest advertisement of each device: opaque white, highest z-order.
            for latest in model.latestByDevice.values {
                guard let slot = slotByID[latest.deviceID] else { continue }
                let center = CGPoint(x: layout.x(slot: slot), y: layout.y(rssi: latest.rssi))
                let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                context.fill(Path(ellipseIn: rect), with: .color(.white))
            }
        }
    }
}

// MARK: - Ring overlay (newest advertisement per device)

/// Ring around each device's white dot: 3x radius collapsing to 1x over 10 s from that advertisement. Only animates while scanning.
private struct ScanPlotRingOverlay: View {
    @ObservedObject var model: ScanPlotModel
    let isScanning: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isScanning)) { timeline in
            Canvas { context, size in
                guard isScanning else { return }
                let layout = ScanPlotLayout(size: size, deviceCount: model.devices.count,
                                             domain: ScanPlotDomain(sightings: model.sightings))

                for (slot, device) in model.devices.enumerated() {
                    guard let latest = model.latestByDevice[device.id] else { continue }
                    let age = timeline.date.timeIntervalSince(latest.date)
                    guard age < ScanPlotStyle.ringDuration else { continue }
                    let progress = CGFloat(max(age, 0) / ScanPlotStyle.ringDuration)

                    let center = CGPoint(x: layout.x(slot: slot), y: layout.y(rssi: latest.rssi))
                    let scale = ScanPlotStyle.ringStartScale - (ScanPlotStyle.ringStartScale - 1) * progress
                    let radius = ScanPlotStyle.dotRadius * scale
                    let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)

                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(.white.opacity(0.9 - 0.5 * Double(progress))),
                        lineWidth: 1.5
                    )
                }
            }
        }
        .allowsHitTesting(false)
    }
}
