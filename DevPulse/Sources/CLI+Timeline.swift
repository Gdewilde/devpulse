import SwiftUI
import AppKit

// MARK: - devpulse timeline

extension CLI {

    /// `devpulse timeline [--png FILE] [--hours N]`: the last hours as text,
    /// or as the same chart the popover shows, saved as a PNG.
    static func runTimeline(flags: [String], json: Bool) -> Int32 {
        var hours = 24
        if let i = flags.firstIndex(of: "--hours"), i + 1 < flags.count, let h = Int(flags[i + 1]), h > 0 { hours = min(h, 168) }
        let store = TimelineStore()

        guard let i = flags.firstIndex(of: "--png"), i + 1 < flags.count else {
            print(store.exportAsText(hours: hours))
            let marks = GuardrailLogEvents.load(since: Date().addingTimeInterval(-Double(hours) * 3600))
            if !marks.isEmpty {
                print("")
                print("Events:")
                let df = DateFormatter()
                df.dateFormat = "EEE HH:mm"
                for m in marks { print("  \(df.string(from: m.at))  \(m.text)") }
            }
            return 0
        }

        let path = (flags[i + 1] as NSString).expandingTildeInPath
        let data = TimelineChartData.build(
            points: store.getSnapshots(hours: hours),
            marks: GuardrailLogEvents.load(since: Date().addingTimeInterval(-Double(hours) * 3600)),
            hours: hours, totalRAMGB: Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)
        let dark = flags.contains("--dark")
        let ok: Bool = MainActor.assumeIsolated {
            let compact = flags.contains("--compact")
            let view = TimelineChartView(data: data, compact: compact)
                .padding(16)
                .frame(width: compact ? 360 : 720)
                .background(dark ? Color(white: 0.1) : Color.white)
                .environment(\.colorScheme, dark ? .dark : .light)
            let r = ImageRenderer(content: view)
            r.scale = 2
            guard let img = r.nsImage, let tiff = img.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
            return (try? png.write(to: URL(fileURLWithPath: path))) != nil
        }
        if ok { print("Saved \(path)") } else { fputs("devpulse: could not draw the chart\n", stderr) }
        return ok ? 0 : 1
    }
}
