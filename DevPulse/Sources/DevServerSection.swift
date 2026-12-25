import SwiftUI

// MARK: - Old dev servers (popover)

struct DevServerSection: View {
    @ObservedObject var state: AppState
    var onAction: (AppAction) -> Void
    @State private var expanded = false

    private static let collapsedRows = 4

    var body: some View {
        let servers = state.oldDevServers
        let idle = servers.filter { !$0.inUse }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                SectionLabel("Dev servers older than a day")
                Spacer()
                Text(formatMB(servers.reduce(0) { $0 + $1.memoryMB }))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 16)
            }

            ForEach(expanded ? servers : Array(servers.prefix(Self.collapsedRows))) { s in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.project)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(s.kind) \(s.portText), \(formatElapsed(s.ageSec))\(s.inUse ? ", in use" : "")")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .help(s.folder)
                    Spacer()
                    Text(formatMB(s.memoryMB))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button("Stop") { onAction(.stopDevServers([s])) }
                        .font(.system(size: 10))
                        .buttonStyle(.borderless)
                        .foregroundStyle(.blue)
                        .disabled(state.isStoppingDevServers)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 3)
            }

            HStack {
                if servers.count > Self.collapsedRows {
                    Button(expanded ? "Show fewer" : "Show \(servers.count - Self.collapsedRows) more") { expanded.toggle() }
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if idle.count > 1 {
                    Button("Stop \(idle.count) not in use") { onAction(.stopDevServers(idle)) }
                        .foregroundStyle(.orange)
                        .disabled(state.isStoppingDevServers)
                }
            }
            .font(.system(size: 10))
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .padding(.bottom, 4)
    }
}
