import SwiftUI
import Charts
import AppKit

// MARK: - 24 h timeline chart
//
// Memory used and swap (one chart, one GB axis), free disk space (its own
// chart: a second y-axis would mislead), GPU load (its own chart, large
// version only; the small one shows it on hover), and a mark for each thing DevPulse
// asked or did, from guardrail-log.txt. Hover shows the values and the
// events at that time. The popover has a small version; "Memory Timeline"
// opens a large one with the event list.

struct TimelineMark: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case asked, restart, pause, kill, clean, leak, disk, rule

        var symbol: String {
            switch self {
            case .asked: return "questionmark.circle"
            case .restart: return "arrow.clockwise"
            case .pause: return "pause.circle"
            case .kill: return "xmark.circle"
            case .clean: return "trash"
            case .leak: return "drop"
            case .disk: return "externaldrive"
            case .rule: return "checkmark.seal"
            }
        }

        var label: String {
            switch self {
            case .asked: return "DevPulse asked"
            case .restart: return "Restart"
            case .pause: return "Paused"
            case .kill: return "Closed an app"
            case .clean: return "Cleanup"
            case .leak: return "Leak found"
            case .disk: return "Disk low"
            case .rule: return "Rule"
            }
        }
    }

    let at: Date
    let kind: Kind
    let text: String
    var id: String { "\(at.timeIntervalSince1970)-\(kind.rawValue)-\(text.hashValue)" }
}

enum GuardrailLogEvents {
    /// The kind for a log line, or nil for lines the chart leaves out
    /// (warnings: there are too many; "started"; "no answer").
    static func kind(of message: String) -> TimelineMark.Kind? {
        if message.hasPrefix("RULE: ") || message.hasPrefix("RULE result") || message.hasPrefix("RULE added") { return .rule }
        if message.hasPrefix("User chose restart") || message.hasPrefix("Docker restart") { return .restart }
        if message.hasPrefix("User chose kill") { return .kill }
        if message.hasPrefix("User chose clean") || message.hasPrefix("Worktrees removed") { return .clean }
        if message.hasPrefix("CRITICAL pressure — paused") { return .pause }
        if message.hasPrefix("CRITICAL pressure — asked") || message.hasPrefix("Asked: ") { return .asked }
        if message.hasPrefix("LEAK: ") { return .leak }
        if message.hasPrefix("DISK ") { return .disk }
        return nil
    }

    /// "[2026-12-20T19:12:13Z] message" lines since `since`.
    static func parse(_ text: String, since: Date) -> [TimelineMark] {
        let iso = ISO8601DateFormatter()
        var out: [TimelineMark] = []
        for raw in text.split(separator: "\n") {
            guard raw.hasPrefix("["), let close = raw.firstIndex(of: "]") else { continue }
            guard let at = iso.date(from: String(raw[raw.index(after: raw.startIndex)..<close])), at >= since else { continue }
            let message = raw[raw.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard let k = kind(of: message) else { continue }
            out.append(TimelineMark(at: at, kind: k, text: message))
        }
        return out
    }

    static func load(since: Date) -> [TimelineMark] {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("DevPulse/guardrail-log.txt")
        // Read only the end of the file: it grows for months.
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let start = size > 2_000_000 ? size - 2_000_000 : 0
        try? h.seek(toOffset: start)
        let data = (try? h.readToEnd()) ?? Data()
        return parse(String(decoding: data, as: UTF8.self), since: since)
    }
}

struct TimelineChartData: Equatable {
    struct Point: Identifiable, Equatable {
        let at: Date
        let usedGB: Double
        let swapGB: Double
        let diskFreeGB: Double?
        var gpuLoad: Double? = nil
        var id: Date { at }
    }

    var points: [Point]
    var marks: [TimelineMark]
    var start: Date
    var end: Date
    var totalRAMGB: Double

    /// One point per `bucket` seconds: the peak of used and swap, and the
    /// low point of free disk, so that short peaks stay visible. GPU load is
    /// the average: a short peak must not look like a constant load.
    static func build(points raw: [TimelinePoint], marks: [TimelineMark], hours: Int = 24,
                      bucket: TimeInterval = 300, now: Date = Date(), totalRAMGB: Double) -> TimelineChartData {
        let start = now.addingTimeInterval(-Double(hours) * 3600)
        let groups = Dictionary(grouping: raw.filter { $0.timestamp >= start }) {
            ($0.timestamp.timeIntervalSince1970 / bucket).rounded(.down)
        }
        let points = groups.keys.sorted().map { k -> Point in
            let g = groups[k]!
            let disks = g.compactMap(\.diskFreeMB)
            let loads = g.compactMap(\.gpuLoadPercent)
            return Point(at: Date(timeIntervalSince1970: k * bucket),
                         usedGB: Double(g.map(\.usedMB).max() ?? 0) / 1024,
                         swapGB: Double(g.map(\.swapMB).max() ?? 0) / 1024,
                         diskFreeGB: disks.min().map { Double($0) / 1024 },
                         gpuLoad: loads.isEmpty ? nil : Double(loads.reduce(0, +)) / Double(loads.count))
        }
        return TimelineChartData(points: points, marks: marks.filter { $0.at >= start }, start: start, end: now,
                                 totalRAMGB: totalRAMGB)
    }

    /// The point nearest to `date`.
    func point(near date: Date) -> Point? {
        points.min { abs($0.at.timeIntervalSince(date)) < abs($1.at.timeIntervalSince(date)) }
    }

    /// Marks within `window` seconds of `date`.
    func marks(near date: Date, window: TimeInterval) -> [TimelineMark] {
        marks.filter { abs($0.at.timeIntervalSince(date)) <= window }
    }
}

// MARK: - Colors (dataviz default palette, slots 1 and 2; light and dark)

private func dynamic(light: String, dark: String) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(hex: isDark ? dark : light)
    })
}

private extension NSColor {
    convenience init(hex: String) {
        let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                  blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}

enum TimelineColors {
    static let used = dynamic(light: "#257de0", dark: "#338ced")
    static let swap = dynamic(light: "#f47230", dark: "#e76624")
    static let disk = dynamic(light: "#257de0", dark: "#338ced")
    static let gpu = dynamic(light: "#257de0", dark: "#338ced")
    static let mark = Color.secondary
}

// MARK: - View

struct TimelineChartView: View {
    let data: TimelineChartData
    var compact = false
    @State private var selected: Date?

    /// Hour ticks every 3 or 6 hours, not near the edges, so that no label is cut.
    private var ticks: [Date] {
        let step: TimeInterval = (compact ? 6 : 3) * 3600
        let cal = Calendar.current
        var t = cal.dateInterval(of: .hour, for: data.start)?.end ?? data.start
        var out: [Date] = []
        while t < data.end {
            if cal.component(.hour, from: t) % Int(step / 3600) == 0,
               t.timeIntervalSince(data.start) > 1800, data.end.timeIntervalSince(t) > 1800 { out.append(t) }
            t = t.addingTimeInterval(3600)
        }
        return out
    }

    private var hoursLabel: String {
        let h = Int((data.end.timeIntervalSince(data.start) / 3600).rounded())
        return h == 1 ? "hour" : "\(h) hours"
    }

    private var hasDisk: Bool { data.points.contains { $0.diskFreeGB != nil } }

    /// The popover has no room for a third chart.
    private var showsGPU: Bool { !compact && data.points.contains { $0.gpuLoad != nil } }

    private var memoryHeight: CGFloat { compact ? 70 : 200 }
    private var diskHeight: CGFloat { compact ? 34 : 110 }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 6) {
            header
            memoryChart
            if showsGPU {
                HStack {
                    Text("GPU load, 5-minute average").font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    if let last = data.points.last(where: { $0.gpuLoad != nil })?.gpuLoad {
                        Text("\(Int(last.rounded()))% last").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 6)
                gpuChart
            }
            if hasDisk {
                HStack {
                    Text("Disk free").font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    if let now = data.points.last(where: { $0.diskFreeGB != nil })?.diskFreeGB {
                        Text("\(Int(now)) GB now").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, compact ? 4 : 6)
                diskChart
            }
            if let s = selected { detail(at: s) }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(compact ? "Last \(hoursLabel)" : "Memory, swap, GPU and free disk: last \(hoursLabel)")
                .font(.system(size: compact ? 11 : 13, weight: .semibold))
            Spacer()
            legendItem("Used", TimelineColors.used)
            legendItem("Swap", TimelineColors.swap)
            if !data.marks.isEmpty {
                HStack(spacing: 3) {
                    Rectangle().fill(TimelineColors.mark.opacity(0.8)).frame(width: 1.2, height: compact ? 5 : 9)
                    Text(compact ? "\(data.marks.count) events" : "Event").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func legendItem(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 10, height: 2)
            Text(name).font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    /// The top of the GB axis: the RAM size, or higher when used or swap went past it.
    private var memoryTop: Double {
        let peak = data.points.map { max($0.usedGB, $0.swapGB) }.max() ?? 0
        return max(data.totalRAMGB, peak) * 1.08
    }

    private var memoryChart: some View {
        Chart {
            ForEach(data.points) { p in
                AreaMark(x: .value("Time", p.at), y: .value("GB", p.usedGB), series: .value("Series", "Used"))
                    .foregroundStyle(LinearGradient(colors: [TimelineColors.used.opacity(0.28), TimelineColors.used.opacity(0.04)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", p.at), y: .value("GB", p.usedGB), series: .value("Series", "Used"))
                    .foregroundStyle(TimelineColors.used)
                    .lineStyle(StrokeStyle(lineWidth: compact ? 1.5 : 2))
                if p.swapGB > 0.05 {
                    LineMark(x: .value("Time", p.at), y: .value("GB", p.swapGB), series: .value("Series", "Swap"))
                        .foregroundStyle(TimelineColors.swap)
                        .lineStyle(StrokeStyle(lineWidth: compact ? 1.5 : 2))
                }
            }
            if data.totalRAMGB > 0 {
                RuleMark(y: .value("RAM", data.totalRAMGB))
                    .foregroundStyle(Color.primary.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .bottom, alignment: .leading, spacing: 1) {
                        Text("RAM \(Int(data.totalRAMGB.rounded())) GB")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
            }
            ForEach(data.marks) { m in
                if compact {
                    // A short tick on the time axis: many events stay readable.
                    RuleMark(x: .value("Time", m.at), yStart: .value("GB", 0), yEnd: .value("GB", memoryTop * 0.1))
                        .foregroundStyle(TimelineColors.mark.opacity(0.8))
                        .lineStyle(StrokeStyle(lineWidth: 1.2))
                } else {
                    RuleMark(x: .value("Time", m.at))
                        .foregroundStyle(TimelineColors.mark.opacity(0.55))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                        .annotation(position: .top, spacing: 0) {
                            Image(systemName: m.kind.symbol)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                }
            }
            if let s = selected {
                RuleMark(x: .value("Time", s))
                    .foregroundStyle(Color.primary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartXScale(domain: data.start...data.end)
        .chartYScale(domain: 0...memoryTop)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: compact ? 2 : 4)) { v in
                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.15))
                AxisValueLabel { if let g = v.as(Double.self) { Text("\(Int(g)) GB").font(.system(size: 9)) } }
            }
        }
        .chartXAxis {
            AxisMarks(values: ticks) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.15))
                if !hasDisk && !showsGPU { AxisValueLabel(format: .dateTime.hour()).font(.system(size: 9)) }
            }
        }
        .chartXSelection(value: $selected)
        .frame(height: memoryHeight)
        .accessibilityLabel("Memory used and swap in gigabytes over the last 24 hours")
    }

    private var gpuChart: some View {
        Chart {
            ForEach(data.points.filter { $0.gpuLoad != nil }) { p in
                LineMark(x: .value("Time", p.at), y: .value("Load", p.gpuLoad!))
                    .foregroundStyle(TimelineColors.gpu)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
            if let s = selected {
                RuleMark(x: .value("Time", s))
                    .foregroundStyle(Color.primary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartXScale(domain: data.start...data.end)
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 50, 100]) { v in
                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.15))
                AxisValueLabel { if let g = v.as(Double.self) { Text("\(Int(g))%").font(.system(size: 9)) } }
            }
        }
        .chartXAxis {
            AxisMarks(values: ticks) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.15))
                if !hasDisk { AxisValueLabel(format: .dateTime.hour()).font(.system(size: 9)) }
            }
        }
        .chartXSelection(value: $selected)
        .frame(height: 80)
        .accessibilityLabel("GPU load in percent over the last 24 hours")
    }

    private var diskChart: some View {
        Chart {
            ForEach(data.points.filter { $0.diskFreeGB != nil }) { p in
                LineMark(x: .value("Time", p.at), y: .value("Free GB", p.diskFreeGB!))
                    .foregroundStyle(TimelineColors.disk)
                    .lineStyle(StrokeStyle(lineWidth: compact ? 1.5 : 2))
            }
            if let s = selected {
                RuleMark(x: .value("Time", s))
                    .foregroundStyle(Color.primary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartXScale(domain: data.start...data.end)
        .chartYScale(domain: .automatic(includesZero: true))
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 2)) { v in
                AxisGridLine().foregroundStyle(Color.secondary.opacity(0.15))
                AxisValueLabel { if let g = v.as(Double.self) { Text("\(Int(g)) GB").font(.system(size: 9)) } }
            }
        }
        .chartXAxis {
            AxisMarks(values: ticks) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.secondary.opacity(0.15))
                AxisValueLabel(format: .dateTime.hour()).font(.system(size: 9))
            }
        }
        .chartXSelection(value: $selected)
        .frame(height: diskHeight + 14)
        .accessibilityLabel("Free disk space in gigabytes over the last 24 hours")
    }

    private func detail(at date: Date) -> some View {
        let p = data.point(near: date)
        let ms = data.marks(near: date, window: compact ? 900 : 600)
        let tf = DateFormatter()
        tf.dateFormat = "HH:mm"
        return VStack(alignment: .leading, spacing: 2) {
            if let p {
                Text("\(tf.string(from: p.at))  used \(String(format: "%.1f", p.usedGB)) GB · swap \(String(format: "%.1f", p.swapGB)) GB"
                     + (p.gpuLoad.map { " · GPU \(Int($0.rounded()))%" } ?? "")
                     + (p.diskFreeGB.map { " · disk free \(String(format: "%.0f", $0)) GB" } ?? ""))
                    .font(.system(size: 10, design: .monospaced))
            }
            ForEach(ms.prefix(compact ? 2 : 6)) { m in
                Label {
                    Text("\(tf.string(from: m.at)) \(m.text)").lineLimit(compact ? 1 : 2)
                } icon: {
                    Image(systemName: m.kind.symbol)
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            }
        }
    }
}

/// The large window: the chart and the list of events, newest first.
struct TimelinePanelView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let data = state.timelineChart, !data.points.isEmpty {
                TimelineChartView(data: data)
                Divider()
                Text("Events").font(.system(size: 12, weight: .semibold))
                if data.marks.isEmpty {
                    Text("DevPulse did not ask or act in the last 24 hours.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(data.marks.reversed()) { m in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: m.kind.symbol).frame(width: 14)
                                    Text(m.at, format: .dateTime.hour().minute())
                                        .font(.system(size: 11, design: .monospaced))
                                    Text(m.text).font(.system(size: 11)).textSelection(.enabled)
                                }
                                .foregroundStyle(.primary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                Text("No data yet. DevPulse records a point every minute while it runs.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(minWidth: 640, minHeight: 520)
    }
}
