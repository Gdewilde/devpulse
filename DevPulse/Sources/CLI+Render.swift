import SwiftUI
import AppKit

// MARK: - devpulse render-popover (hidden: for design reviews)

extension CLI {

    /// `devpulse render-popover --png FILE [--dark] [--disk-hours N]`: draws the
    /// top of the popover with live data to a PNG, so a design change can be
    /// checked without opening the menu bar.
    static func runRenderPopover(flags: [String]) -> Int32 {
        guard let i = flags.firstIndex(of: "--png"), i + 1 < flags.count else {
            fputs("usage: devpulse render-popover --png FILE [--dark] [--disk-hours N]\n", stderr)
            return 2
        }
        let path = (flags[i + 1] as NSString).expandingTildeInPath
        let dark = flags.contains("--dark")

        let stats = MemoryStats.current()
        let gpu = getGPUMemoryInfo()
        let cpu = CPULoad()
        _ = cpu.next()
        let ollama = OllamaMonitor().getStatus()
        let procs = getTopProcesses(limit: 8)
        let docker = getDockerStats()
        let rows = readPSTable()
        let jobs = getAgentJobs(rows: rows)
        let sessions = getAgentSessionUsage(rows: rows)
        let models = RAMAdvisor().checkModels()
        let oldServers = getOldDevServers()
        let disk = currentDiskStatus()
        let store = TimelineStore()
        let chart = TimelineChartData.build(
            points: store.getSnapshots(hours: 24),
            marks: GuardrailLogEvents.load(since: Date().addingTimeInterval(-24 * 3600)),
            totalRAMGB: stats.totalGB)
        var hours: Double? = nil
        if let j = flags.firstIndex(of: "--disk-hours"), j + 1 < flags.count { hours = Double(flags[j + 1]) }

        let ok: Bool = MainActor.assumeIsolated {
            let state = AppState()
            state.stats = stats
            state.gpuMemory = gpu
            state.ollamaStatus = ollama
            state.aiMemoryBudget = AIMemoryBudget.calculate(stats: stats, gpu: gpu, ollama: ollama)
            state.processes = procs
            state.dockerStats = docker
            state.cpuLoadPercent = cpu.next()
            state.agentJobs = jobs
            state.agentSessions = sessions
            state.modelResults = models
            state.battery = getBatteryStats()
            state.oldDevServers = oldServers
            state.timelineChart = chart
            if let d = disk {
                state.diskFreeMB = d.freeMB
                state.diskLevel = DiskRules.effectiveLevel(freeMB: d.freeMB, totalMB: d.totalMB, usedGrowthMBPerHour: nil)
                state.diskHoursUntilFull = hours
            }
            let view = VStack(alignment: .leading, spacing: 0) {
                HeaderSection(state: state)
                if chart.points.count >= 2 {
                    Divider().padding(.horizontal, 16)
                    TimelineChartView(data: chart, compact: true)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                }
                Divider().padding(.horizontal, 16)
                AIMemorySection(state: state, onAction: { _ in })
                if !oldServers.isEmpty {
                    Divider().padding(.horizontal, 16)
                    DevServerSection(state: state, onAction: { _ in })
                }
            }
            .frame(width: 360)
            .background(dark ? Color(white: 0.17) : Color(white: 0.96))
            .environment(\.colorScheme, dark ? .dark : .light)
            let r = ImageRenderer(content: view)
            r.scale = 2
            guard let img = r.nsImage, let tiff = img.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
            return (try? png.write(to: URL(fileURLWithPath: path))) != nil
        }
        if ok { print("Saved \(path)") } else { fputs("devpulse: could not draw the popover\n", stderr) }
        return ok ? 0 : 1
    }
}
