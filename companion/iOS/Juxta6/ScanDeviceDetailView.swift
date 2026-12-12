//
//  ScanDeviceDetailView.swift
//  Juxta6
//
//  Per-advertiser detail from the scan plot: latest status (battery, memory) and RSSI / motion
//  over the last 120 s. Reads the same 0.5 s averaged points as the plot. While open, the
//  scan does not time out.
//

import SwiftUI
import Charts

struct ScanDeviceDetailView: View {
    @ObservedObject var model: ScanPlotModel
    let deviceID: UUID
    let isScanning: Bool

    @Environment(\.dismiss) private var dismiss

    private var deviceName: String {
        model.devices.first(where: { $0.id == deviceID })?.name ?? "Unknown"
    }

    private var points: [ScanPlotSighting] { model.sightings(for: deviceID) }

    private var latest: ScanPlotSighting? { model.latestByDevice[deviceID] }

    private var latestStatus: JuxtaAdvStatus? { model.latestStatusByDevice[deviceID]?.status }

    private func elapsed(_ date: Date) -> Double {
        guard let start = model.scanStartedAt else { return 0 }
        return max(date.timeIntervalSince(start), 0)
    }

    /// Shared by both charts so RSSI and motion line up in time; follows the model's rolling history.
    private var xDomain: ClosedRange<Double> {
        let end = points.last.map { elapsed($0.date) } ?? 0
        let start = max(end - ScanPlotModel.historyInterval, 0)
        return start...max(end, start + 10)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    metrics
                    rssiCard
                    motionCard
                }
                .padding()
            }
            .navigationTitle(deviceName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(deviceName)
                .font(.system(size: 28, weight: .semibold, design: .monospaced))
            HStack(spacing: 6) {
                if let latest {
                    Circle()
                        .fill(ScanPlotStyle.color(for: latest))
                        .frame(width: 8, height: 8)
                    Text(latest.isConnectable ? "Connectable" : "Non-connectable")
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(lastHeardText(now: context.date))
                }
            }
            .font(.system(size: 13))
            .foregroundColor(.secondary)
            if let start = delayedStart {
                TimelineView(.everyMinute) { context in
                    Text("Delayed Deployment, starts \(AppState.deployDateText(start)) (\(AppState.deployRelativeText(start, now: context.date)))")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(ScanPlotStyle.delayed)
            }
        }
    }

    /// Estimated from the newest Delayed status: minutes-to-start counted from when it was received
    /// (rounded up to the minute by the Tag).
    private var delayedStart: Date? {
        guard let sighting = model.latestStatusByDevice[deviceID],
              let status = sighting.status, status.isDelayed,
              let minutes = status.minutesToStart else { return nil }
        return sighting.date.addingTimeInterval(TimeInterval(minutes * 60))
    }

    private func lastHeardText(now: Date) -> String {
        guard let latest else { return "Not heard" }
        let seconds = Int(now.timeIntervalSince(latest.date))
        let heard = seconds < 2 ? "heard just now" : "heard \(seconds) s ago"
        return isScanning ? "· \(heard)" : "· \(heard) (scan off)"
    }

    // MARK: - Metrics

    private var metrics: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                metricCard(title: "Battery", systemImage: batterySystemImage(latestStatus?.batteryPercent)) {
                    Text(latestStatus.map { "\($0.batteryPercent)%" } ?? "—")
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                }
                metricCard(title: "Memory", systemImage: "internaldrive") {
                    VStack(alignment: .leading, spacing: 2) {
                        memoryRow(label: "JXV", kb: latestStatus?.jxvKB)
                        memoryRow(label: "JXB", kb: latestStatus?.jxbKB)
                    }
                }
            }
            if latestStatus == nil {
                Text("No status in this device's advertisements yet. Tags on firmware 6.7.0 or later send it in both production and sync advertising.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func memoryRow(label: String, kb: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
            Text(kb.map { "\($0)" } ?? "—")
                .font(.system(size: 22, weight: .semibold, design: .rounded))
            if kb != nil {
                Text("kB")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func metricCard<Content: View>(title: String, systemImage: String,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
            content()
            Spacer(minLength: 0)
        }
        .padding()
        .frame(maxWidth: .infinity, minHeight: 110, alignment: .topLeading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func batterySystemImage(_ percent: Int?) -> String {
        guard let percent else { return "battery.0" }
        switch percent {
        case 76...: return "battery.100"
        case 51...75: return "battery.75"
        case 26...50: return "battery.50"
        case 1...25: return "battery.25"
        default: return "battery.0"
        }
    }

    // MARK: - Charts

    private var rssiCard: some View {
        chartCard(title: "RSSI (dBm)",
                  footnote: "Mean of all advertisements in each 0.5 s window; last 120 s.") {
            if points.isEmpty {
                emptyChart("No advertisements yet")
            } else {
                Chart {
                    ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                        LineMark(x: .value("Seconds", elapsed(point.date)),
                                 y: .value("RSSI", point.rssi))
                            .foregroundStyle(Color.secondary.opacity(0.4))
                            .lineStyle(StrokeStyle(lineWidth: 1))
                        PointMark(x: .value("Seconds", elapsed(point.date)),
                                  y: .value("RSSI", point.rssi))
                            .foregroundStyle(ScanPlotStyle.color(for: point))
                            .symbolSize(20)
                    }
                }
                .chartXScale(domain: xDomain)
                .chartYScale(domain: .automatic(includesZero: false))
                .chartXAxisLabel("Seconds since scan start")
            }
        }
    }

    private var motionCard: some View {
        let statusPoints = points.filter { $0.status != nil }
        return chartCard(title: "Motion (count)",
                         footnote: "ADXL ticks since the Tag's last vitals row; resets every vitals interval. 0 when motion logging is off or during Delayed Deployment.") {
            if statusPoints.isEmpty {
                emptyChart("No status advertisements yet")
            } else {
                Chart {
                    ForEach(Array(statusPoints.enumerated()), id: \.offset) { _, point in
                        if let motion = point.status?.motion {
                            LineMark(x: .value("Seconds", elapsed(point.date)),
                                     y: .value("Motion", motion))
                                .interpolationMethod(.stepEnd)
                                .foregroundStyle(Color.orange.opacity(0.6))
                            PointMark(x: .value("Seconds", elapsed(point.date)),
                                      y: .value("Motion", motion))
                                .foregroundStyle(Color.orange)
                                .symbolSize(20)
                        }
                    }
                }
                .chartXScale(domain: xDomain)
                .chartXAxisLabel("Seconds since scan start")
            }
        }
    }

    private func chartCard<Content: View>(title: String, footnote: String,
                                          @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            content()
                .frame(height: 180)
            Text(footnote)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func emptyChart(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 13))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
