import SwiftUI

// MARK: - Top of the popover: verdict, memory map, alerts, vitals, AI capacity
//
// The first screen answers one question: can this Mac keep running my agents
// and models, and what is in the way? A sentence gives the verdict. The memory
// map shows where the RAM goes by kind of work, and swap shows past the RAM
// wall. Urgent things get their own row. The AI card says how much room is left
// for models and how busy the agents are.

// MARK: Palette

enum MapPalette {
    static let agents = Color(red: 0.49, green: 0.38, blue: 1.00)    // violet
    static let models = Color(red: 0.05, green: 0.70, blue: 0.62)    // teal
    static let browsers = Color(red: 0.25, green: 0.53, blue: 0.97)  // blue
    static let dev = Color(red: 0.86, green: 0.42, blue: 0.85)       // orchid
    static let apps = Color(red: 0.58, green: 0.64, blue: 0.72)      // slate
    static let system = Color.primary.opacity(0.28)
    static let free = Color.primary.opacity(0.07)
    static let swap = Color.orange
}

/// A grouped surface, as in the current macOS settings and inspector panes.
struct Surface<Content: View>: View {
    var tint: Color? = nil
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(tint.map { $0.opacity(0.13) } ?? Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
    }
}

// MARK: Memory map model

struct MemoryShare: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case agents, models, browsers, dev, apps, system

        var label: String {
            switch self {
            case .agents: return "Agents"
            case .models: return "AI models"
            case .browsers: return "Browsers"
            case .dev: return "Dev tools"
            case .apps: return "Apps"
            case .system: return "System"
            }
        }

        var color: Color {
            switch self {
            case .agents: return MapPalette.agents
            case .models: return MapPalette.models
            case .browsers: return MapPalette.browsers
            case .dev: return MapPalette.dev
            case .apps: return MapPalette.apps
            case .system: return MapPalette.system
            }
        }
    }

    let kind: Kind
    let mb: Int
    var id: String { kind.rawValue }
}

enum MemoryMap {
    /// The kind of work a process group belongs to, from its display name.
    static func kind(of name: String) -> MemoryShare.Kind {
        let n = name.lowercased()
        let system = ["windowserver", "kernel_task", "mds", "mdworker", "fseventsd", "wifiagent", "finder", "launchd",
                      "notificationcenter", "controlcenter", "replayd", "coreaudiod", "spotlight"]
        let agents = ["claude cli", "claude code", "codex", "gemini", "aider", "opencode", "cursor-agent", "amp", "goose", "copilot"]
        let models = ["ollama", "lm studio", "lmstudio", "llama", "mlx", "jan", "msty"]
        let browsers = ["chrome", "safari", "arc", "firefox", "comet", "dia", "brave", "edge", "webkit", "opera", "vivaldi"]
        let dev = ["cursor", "code", "xcode", "docker", "orbstack", "node", "ghostty", "iterm", "terminal", "warp", "zed",
                   "orca", "postgres", "java", "python", "bun", "deno", "tsserver", "ruby", "go", "rust", "simulator",
                   "com.apple.virtualization", "android", "jetbrains", "intellij", "webstorm", "colima", "redis", "mysql", "git"]
        if system.contains(where: { n.hasPrefix($0) }) { return .system }
        if n == "claude" || agents.contains(where: { n.hasPrefix($0) || n.contains($0) }) { return .agents }
        if models.contains(where: { n.hasPrefix($0) }) { return .models }
        if browsers.contains(where: { n.hasPrefix($0) || n.contains($0) }) { return .browsers }
        if dev.contains(where: { n.hasPrefix($0) }) { return .dev }
        return .apps
    }

    /// Shares of used RAM by kind. The top process groups are sorted by kind;
    /// heavy agent jobs move from "Dev tools" to "Agents"; loaded models count
    /// as "AI models"; the rest of used RAM is "System and other".
    static func shares(processes: [ProcessInfo_Memory], agentJobsMB: Int, ollamaMB: Int, usedMB: Int, wiredMB: Int = 0) -> [MemoryShare] {
        var by: [MemoryShare.Kind: Int] = [:]
        for p in processes where kind(of: p.name) != .system { by[kind(of: p.name), default: 0] += p.memoryMB }
        if agentJobsMB > 0 {
            let moved = min(agentJobsMB, by[.dev] ?? 0)
            by[.dev, default: 0] -= moved
            by[.agents, default: 0] += moved
        }
        by[.models] = max(by[.models] ?? 0, ollamaMB)
        var known = by.values.reduce(0, +)
        // A footprint counts compressed memory at its full size, so footprints
        // can add up to more than "used": scale them down. Wired memory is
        // never part of an app, so it always stays in "System".
        let room = max(0, usedMB - wiredMB)
        if known > room, known > 0 {
            let f = Double(room) / Double(known)
            for k in by.keys { by[k] = Int(Double(by[k]!) * f) }
            known = by.values.reduce(0, +)
        }
        by[.system] = max(0, usedMB - known)
        return MemoryShare.Kind.allCases.compactMap { k in
            guard let mb = by[k], mb > 0 else { return nil }
            return MemoryShare(kind: k, mb: mb)
        }
    }
}

// MARK: Verdict

struct MemoryVerdict {
    let title: String
    let detail: String
    let color: Color
    let symbol: String

    /// `room` is the agent room sentence ("Room for about 9 more agent
    /// sessions."). It replaces the general advice when it is known.
    static func make(stats: MemoryStats, swapTrend: AppState.SwapTrend, room: String? = nil) -> MemoryVerdict {
        let free = String(format: "%.0f GB", stats.freeGB)
        let swap = String(format: "%.0f GB", stats.swapUsedGB)
        switch stats.status {
        case .critical:
            return MemoryVerdict(
                title: "Out of room",
                detail: swapTrend == .rising
                    ? "Swap is at \(swap) and grows. Pause an agent job or close an app before you start more."
                    : "Swap is at \(swap). Pause an agent job or close an app before you start more.",
                color: .red, symbol: "exclamationmark.octagon.fill")
        case .warning:
            if stats.swapUsedGB >= 1 {
                return MemoryVerdict(
                    title: "Tight: \(swap) on swap",
                    detail: "\(free) of RAM is free. " + (room ?? "Start new agents or models with care."),
                    color: .orange, symbol: "exclamationmark.triangle.fill")
            }
            return MemoryVerdict(title: "Tight: \(free) free",
                                 detail: room ?? "Start new agents or models with care.",
                                 color: .orange, symbol: "exclamationmark.triangle.fill")
        case .healthy:
            return MemoryVerdict(title: "Room to work",
                                 detail: room.map { "\(free) free. \($0)" } ?? "\(free) free for agents and models.",
                                 color: .green, symbol: "checkmark.circle.fill")
        }
    }
}

// MARK: Hero

struct HeroSection: View {
    @ObservedObject var state: AppState
    var onAction: (AppAction) -> Void

    private var usedMB: Int { Int(state.stats.usedGB * 1024) }
    private var totalMB: Int { Int(state.stats.totalGB * 1024) }
    private var swapMB: Int { Int(state.stats.swapUsedMB) }

    private var shares: [MemoryShare] {
        let jobsMB = state.agentJobs.allJobs.filter { !$0.isStopped }.reduce(0) { $0 + $1.rssMB }
        let ollamaMB = state.ollamaStatus?.isRunning == true ? (state.ollamaStatus?.totalVRAMMB ?? 0) : 0
        return MemoryMap.shares(processes: state.processes, agentJobsMB: jobsMB, ollamaMB: ollamaMB, usedMB: usedMB,
                                wiredMB: Int(state.stats.wiredBytes / 1_048_576))
    }

    var body: some View {
        let verdict = MemoryVerdict.make(stats: state.stats, swapTrend: state.swapTrend, room: roomText)
        VStack(alignment: .leading, spacing: 10) {
            // Verdict
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: verdict.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(verdict.color)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verdict.title)
                        .font(.system(size: 19, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                    Text(verdict.detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if AgentRoom.needsRelief(pressure: state.stats.pressureLevel, roomCount: roomCount), let relief {
                        ReliefButton(relief: relief, color: verdict.color, onAction: onAction)
                            .padding(.top, 5)
                    }
                }
                Spacer(minLength: 0)
            }

            // Memory map
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(Int(state.stats.usedGB.rounded())) of \(Int(state.stats.totalGB.rounded())) GB used")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                    Spacer()
                    Text(pressureText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(pressureColor)
                }
                MemoryMapBar(shares: shares, totalMB: totalMB, swapMB: swapMB)
                    .frame(height: 16)
                MapLegend(shares: shares, swapMB: swapMB)
                if let docker = state.dockerStats, docker.isLarge {
                    HStack(spacing: 5) {
                        Image(systemName: "shippingbox")
                            .font(.system(size: 9))
                            .foregroundStyle(MapPalette.dev)
                            .frame(width: 8)
                            .accessibilityHidden(true)
                        Text(docker.summary)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .help("Docker Desktop and its virtual machine, compressed memory included. The VM keeps memory that the containers no longer use.")
                }
            }

            ForEach(alerts) { a in AlertRow(alert: a, onAction: onAction) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    private var roomCount: Int {
        AgentRoom.sessionsThatFit(freeMB: Int(state.stats.freeGB * 1024), totalMB: totalMB,
                                  swapMB: swapMB, sessions: state.agentSessions)
    }

    private var roomText: String? { AgentRoom.roomText(count: roomCount) }

    private var relief: AgentRoom.Relief? {
        let idleModels = (state.ollamaStatus?.idleModels ?? []).map { (name: $0.name, mb: $0.sizeMB) }
        var idleTabs: (count: Int, mb: Int)? = nil
        if let tabs = state.chromeTabs {
            let n = TabSuspend.candidates(tabs).count
            let live = TabSuspend.loadedCount(tabs)
            idleTabs = (n, TabSuspend.estimateMB(count: n, liveTabs: live,
                                                 rendererMB: state.chromeStats?.rendererMemoryMB ?? 0))
        }
        return AgentRoom.bestRelief(jobs: state.agentJobs.allJobs, sessions: state.agentSessions,
                                    idleModels: idleModels, idleTabs: idleTabs, totalRAMMB: totalMB)
    }

    private var pressureText: String {
        switch state.stats.pressureLevel {
        case .critical: return "Pressure critical"
        case .warning: return "Pressure raised"
        default: return swapHigh ? "Pressure normal, swap high" : "Pressure normal"
        }
    }

    /// macOS can report normal pressure while swap is large. The verdict then
    /// says "Tight" because of the swap, so the label must say why.
    private var swapHigh: Bool {
        state.stats.status != .healthy && state.stats.swapUsedGB >= 1
    }

    private var pressureColor: Color {
        switch state.stats.pressureLevel {
        case .critical: return .red
        case .warning: return .orange
        default: return swapHigh ? .orange : .secondary
        }
    }

    private var alerts: [HeroAlert] {
        var out: [HeroAlert] = []
        let hours = state.diskHoursUntilFull
        if let free = state.diskFreeMB,
           state.diskLevel == .critical || state.diskLevel == .low || (hours ?? 99) < 48 {
            let title: String
            if let h = hours, h < 48 {
                title = h < 1.5 ? "Disk full within the hour" : "Disk full in about \(Int(h.rounded())) hours"
            } else {
                title = "Disk almost full"
            }
            var detail = "\(formatMB(free)) free. Swap needs room on this disk too."
            if let g = state.topGrowth {
                detail = "\(formatMB(free)) free. \(g.group) grew \(formatMB(g.growthMB)) in \(Int(g.hours.rounded())) h."
            }
            let red = state.diskLevel == .critical || (hours ?? 99) < 12
            out.append(HeroAlert(id: "disk", symbol: "externaldrive.fill.badge.exclamationmark", title: title,
                                 detail: detail, color: red ? .red : .orange, action: .showTimeline,
                                 help: "Open the timeline to see the disk and what DevPulse did"))
        }
        return out
    }
}

// MARK: Memory map bar

struct MemoryMapBar: View {
    let shares: [MemoryShare]
    let totalMB: Int
    let swapMB: Int

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            // Swap shows past the RAM wall, at most half the width of RAM.
            let swapShown = min(Double(swapMB), Double(totalMB) * 0.5)
            let unit = w / CGFloat(Double(totalMB) + (swapMB > 0 ? swapShown + Double(totalMB) * 0.02 : 0))
            let ramW = unit * CGFloat(totalMB)
            let usedW = CGFloat(shares.reduce(0) { $0 + $1.mb }) * unit
            HStack(spacing: 0) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(MapPalette.free)
                    HStack(spacing: 1) {
                        ForEach(shares) { s in
                            Rectangle()
                                .fill(s.kind.color)
                                .frame(width: max(2, CGFloat(s.mb) * unit - 1))
                                .help("\(s.kind.label): \(formatMB(s.mb))")
                        }
                    }
                    .frame(width: min(usedW, ramW), alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .frame(width: ramW)
                if swapMB > 0 {
                    // The RAM wall
                    Rectangle()
                        .fill(Color.primary.opacity(0.7))
                        .frame(width: 2, height: geo.size.height + 6)
                        .padding(.horizontal, max(1, unit * CGFloat(totalMB) * 0.01 - 1))
                    Hatch(color: MapPalette.swap)
                        .frame(width: max(4, unit * CGFloat(swapShown)))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .help("Swap: \(formatMB(swapMB)) of memory moved to disk")
                }
            }
            .frame(height: geo.size.height)
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let parts = shares.map { "\($0.kind.label) \(formatMB($0.mb))" }
        return "Memory map: " + parts.joined(separator: ", ") + (swapMB > 0 ? ", swap \(formatMB(swapMB))" : "")
    }
}

/// Diagonal stripes: memory that spilled to disk.
struct Hatch: View {
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(color.opacity(0.22)))
            var p = Path()
            var x: CGFloat = -size.height
            while x < size.width {
                p.move(to: CGPoint(x: x, y: size.height))
                p.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 5
            }
            ctx.stroke(p, with: .color(color), lineWidth: 1.6)
        }
    }
}

struct MapLegend: View {
    let shares: [MemoryShare]
    let swapMB: Int

    private let columns = [GridItem(.flexible(), spacing: 8, alignment: .leading),
                           GridItem(.flexible(), spacing: 8, alignment: .leading)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
            ForEach(shares.filter { $0.mb >= 300 }) { s in
                item(s.kind.label, formatMB(s.mb)) {
                    RoundedRectangle(cornerRadius: 2).fill(s.kind.color).frame(width: 8, height: 8)
                }
            }
            if swapMB >= 100 {
                item("Swap", formatMB(swapMB)) {
                    Hatch(color: MapPalette.swap).frame(width: 8, height: 8)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                }
            }
        }
    }

    private func item<Swatch: View>(_ label: String, _ value: String, @ViewBuilder swatch: () -> Swatch) -> some View {
        HStack(spacing: 5) {
            swatch()
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 4)
            Text(value).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.primary)
        }
    }
}

// MARK: Alerts

struct HeroAlert: Identifiable {
    let id: String
    let symbol: String
    let title: String
    let detail: String
    let color: Color
    let action: AppAction
    let help: String
}

struct AlertRow: View {
    let alert: HeroAlert
    var onAction: (AppAction) -> Void

    var body: some View {
        Button { onAction(alert.action) } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: alert.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(alert.color)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(alert.title).font(.system(size: 12, weight: .semibold))
                    Text(alert.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(alert.color.opacity(0.13)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(alert.help)
    }
}

// MARK: Vitals

struct VitalsGrid: View {
    @ObservedObject var state: AppState

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .leading), count: 3)

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            ForEach(items, id: \.label) { v in
                VStack(alignment: .leading, spacing: 1) {
                    Text(v.label)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(v.value)
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(v.color ?? .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private struct Vital { let label: String; let value: String; var color: Color? = nil }

    private var items: [Vital] {
        var out: [Vital] = []
        let s = state.stats
        out.append(Vital(label: "Free", value: String(format: "%.1f GB", s.freeGB)))
        out.append(Vital(label: "Compressed", value: String(format: "%.1f GB", s.compressedGB)))
        let trend = state.swapTrend == .rising ? " ↑" : state.swapTrend == .falling ? " ↓" : ""
        out.append(Vital(label: "Swap", value: String(format: "%.1f GB", s.swapUsedGB) + trend,
                         color: s.swapUsedGB >= 30 ? .red : s.swapUsedGB >= 10 ? .orange : nil))
        if let disk = state.diskFreeMB {
            out.append(Vital(label: "Disk free", value: formatMB(disk),
                             color: state.diskLevel == .critical ? .red : state.diskLevel == .low ? .orange : nil))
        }
        if let load = state.cpuLoadPercent {
            out.append(Vital(label: "CPU load", value: "\(load)%", color: load >= 90 ? .orange : nil))
        }
        if let gpu = state.gpuMemory {
            if let load = gpu.loadPercent {
                out.append(Vital(label: "GPU load", value: "\(load)%"))
            }
            out.append(Vital(label: "GPU memory", value: gpu.allocatedFormatted))
        }
        if let b = state.battery {
            if !b.onAC {
                let time = b.timeToEmptyMinutes.map { $0 > 0 ? " · \($0 / 60)h\(String(format: "%02d", $0 % 60))" : "" } ?? ""
                out.append(Vital(label: b.lowPowerMode ? "Battery, low power" : "Battery", value: "\(b.percent)%" + time,
                                 color: b.percent <= 10 ? .red : b.percent <= 20 ? .orange : nil))
            } else if b.isCharging {
                out.append(Vital(label: "Battery, charging", value: "\(b.percent)%"))
            }
        }
        if let ssd = state.ssdHealth, ssd.available, !ssd.dataWrittenFormatted.hasPrefix("0 ") {
            out.append(Vital(label: "SSD written", value: ssd.dataWrittenFormatted))
        }
        return out
    }
}

// MARK: Relief

/// The one action under the verdict that frees the most memory.
struct ReliefButton: View {
    let relief: AgentRoom.Relief
    let color: Color
    var onAction: (AppAction) -> Void

    var body: some View {
        Button(action: run) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(relief.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.14)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var symbol: String {
        switch relief {
        case .pauseJob: return "pause.fill"
        case .endSessions: return "stop.fill"
        case .unloadModel: return "eject.fill"
        case .suspendTabs: return "moon.zzz.fill"
        }
    }

    private var help: String {
        switch relief {
        case .pauseJob: return "Stops the job for now. Resume it from Agent jobs below."
        case .endSessions: return "Ends sessions that did nothing for 10 minutes or more. claude --resume opens them again."
        case .unloadModel: return "Ollama loads the model again on the next request."
        case .suspendTabs: return "Chrome's own discard for tabs not used for 2 hours. History stays; a click reloads the tab."
        }
    }

    private func run() {
        switch relief {
        case .pauseJob(let pids, let label, _):
            onAction(.pauseProcesses(pids, label: label))
        case .endSessions(let sessions, _):
            onAction(.endAgentSessions(sessions, idleOnly: true))
        case .unloadModel(let name, _):
            onAction(.ollamaUnloadModel(name))
        case .suspendTabs:
            onAction(.suspendIdleTabs)
        }
    }
}

// MARK: AI capacity

struct AICapacityCard: View {
    @ObservedObject var state: AppState
    var onAction: (AppAction) -> Void

    var body: some View {
        Surface {
            VStack(alignment: .leading, spacing: 9) {
                if let gpu = state.gpuMemory, gpu.recommendedMaxMB > 0 {
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(formatMB(availableMB(gpu))) free for AI")
                            .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                        Spacer()
                        Text("of \(formatMB(gpu.recommendedMaxMB)) GPU limit")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    CapacityBar(free: availableMB(gpu), limit: gpu.recommendedMaxMB)
                        .frame(height: 6)
                }

                VStack(alignment: .leading, spacing: 6) {
                    line(symbol: "terminal", color: MapPalette.agents, text: agentsText)
                    if !state.agentSessions.isEmpty {
                        SessionRows(sessions: state.agentSessions, onAction: onAction)
                            .padding(.leading, 24)
                            .padding(.bottom, 2)
                    }
                    if let models = modelsText {
                        line(symbol: "cube", color: MapPalette.models, text: models)
                    }
                    if let fit = fitText {
                        line(symbol: "checkmark.seal", color: .green, text: fit)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    /// Room for a new model: the smallest of the GPU room and the free RAM.
    /// On Apple silicon the GPU uses the same RAM, so the GPU limit alone
    /// says too much when apps and agents already hold the memory.
    private func availableMB(_ gpu: GPUMemoryInfo) -> Int {
        let freeRAM = Int(state.stats.freeGB * 1024)
        return min(state.aiMemoryBudget?.availableForAIMB ?? gpu.availableForAIMB, gpu.availableForAIMB, freeRAM)
    }

    private func line(symbol: String, color: Color, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 16)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var agentsText: String {
        let sessions = state.agentSessions
        let n = sessions.isEmpty ? state.agentJobs.sessionCount : sessions.count
        let busy = state.agentJobs.sessions.count
        let paused = state.agentJobs.allJobs.filter(\.isStopped).count
        if n == 0 { return "No agent sessions run now" }
        var t = "\(n) agent session\(n == 1 ? "" : "s")"
        if !sessions.isEmpty {
            let working = sessions.filter { AgentRoom.activity($0) == "working" }.count
            t += working == 0 ? ", none working" : ", \(working) working"
        }
        if busy > 0 {
            let mb = state.agentJobs.allJobs.filter { !$0.isStopped }.reduce(0) { $0 + $1.rssMB }
            t += ", \(busy) with heavy jobs (\(formatMB(mb)))"
        } else if sessions.isEmpty {
            t += ", none busy"
        }
        if paused > 0 { t += ", \(paused) paused" }
        return t
    }

    private var modelsText: String? {
        guard let o = state.ollamaStatus, o.isRunning else { return nil }
        let n = o.loadedModels.count
        if n == 0 { return "Ollama runs, no model loaded" }
        return "Ollama: \(n) model\(n == 1 ? "" : "s") loaded, \(o.totalVRAMFormatted)"
    }

    /// From the memory that is free now. `checkModels()` is not right for this
    /// line: it plans with the peak use of the past days.
    private var fitText: String? {
        guard let gpu = state.gpuMemory, gpu.recommendedMaxMB > 0, !aiModelDatabase.isEmpty else { return nil }
        let reserve = AgentRoom.reserveMB(totalMB: Int(state.stats.totalGB * 1024), swapMB: Int(state.stats.swapUsedMB))
        guard let best = ModelFit.largest(in: aiModelDatabase, availableMB: availableMB(gpu),
                                          freeRAMMB: Int(state.stats.freeGB * 1024), reserveMB: reserve) else {
            return "No model in the list fits now"
        }
        return "Largest model that fits now: \(best.model.name) (\(formatMB(best.quant.ramRequiredMB)))"
    }
}

enum ModelFit {
    /// The largest model that fits in `availableMB` and leaves `reserveMB` of
    /// RAM free, so that macOS does not swap more.
    static func largest(in models: [AIModel], availableMB: Int, freeRAMMB: Int, reserveMB: Int)
        -> (model: AIModel, quant: AIQuantization)? {
        let limit = min(availableMB, freeRAMMB - reserveMB)
        return models.flatMap { m in m.quantizations.map { (model: m, quant: $0) } }
            .filter { $0.quant.ramRequiredMB <= limit }
            .max { $0.quant.ramRequiredMB < $1.quant.ramRequiredMB }
    }
}

/// One row for each agent session: folder, activity and memory. Working
/// sessions come first. Right-click a row to end that session.
struct SessionRows: View {
    let sessions: [AgentRoom.Session]
    var onAction: (AppAction) -> Void
    @State private var showAll = false

    private let collapsedCount = 4

    var body: some View {
        let rows = AgentRoom.ordered(sessions)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(showAll ? rows : Array(rows.prefix(collapsedCount)), id: \.pid) { s in
                row(s)
            }
            if rows.count > collapsedCount {
                Button(showAll ? "Show fewer" : "Show all \(rows.count)") { showAll.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
    }

    private func row(_ s: AgentRoom.Session) -> some View {
        let activity = AgentRoom.activity(s)
        let working = activity == "working"
        let asks = activity == "asks you"
        let folder = AgentRoom.folder(s)
        return HStack(spacing: 6) {
            Circle()
                .fill(working ? MapPalette.agents : asks ? Color.orange : Color.secondary.opacity(0.35))
                .frame(width: 6, height: 6)
            Text(AgentRoom.title(s))
                .font(.system(size: 11.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .help((s.name == nil ? folder : "\(s.name!), in \(folder)") + (s.orcaHandle != nil ? ". Click to show it in Orca" : ". Click to show it: its Ghostty tab, or its app"))
            if s.orcaHandle != nil {
                Text("Orca")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            if s.kind != "claude" {
                Text(PressurePlanner.agentTitle(s.kind))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Text(activity)
                .font(.system(size: 10.5))
                .foregroundStyle(working ? AnyShapeStyle(MapPalette.agents)
                                 : asks ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
            Text(formatMB(s.memoryMB))
                .font(.system(size: 11).monospacedDigit())
                .frame(width: 52, alignment: .trailing)
        }
        .contentShape(Rectangle())
        .onTapGesture { onAction(.showAgentSession(s)) }
        .contextMenu {
            Button(s.orcaHandle != nil ? "Show in Orca" : "Show") { onAction(.showAgentSession(s)) }
            Button("End \(AgentRoom.title(s))…") {
                onAction(.endAgentSessions([s], idleOnly: false))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The colored part is the room that is free for AI, so it matches the title.
struct CapacityBar: View {
    let free: Int
    let limit: Int

    var body: some View {
        GeometryReader { geo in
            let f = limit > 0 ? min(1, max(0, CGFloat(free) / CGFloat(limit))) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(MapPalette.free)
                Capsule().fill(MapPalette.models.opacity(0.85)).frame(width: max(3, geo.size.width * f))
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Free for AI: \(formatMB(free)) of \(formatMB(limit))")
    }
}
