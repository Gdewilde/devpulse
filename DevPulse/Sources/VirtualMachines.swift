import Foundation

// MARK: - Virtual machines
//
// Docker Desktop runs its containers in an Apple process,
// `com.apple.Virtualization.VirtualMachine`. Its parent is launchd and its path
// is in /System, so its name, path and parents do not say "Docker". macOS does
// know which app is responsible for it.
//
// `ps` RSS is wrong for a VM: macOS compresses the idle pages of the guest,
// so its footprint can be some GB larger than its RSS.

enum VirtualMachines {
    static let processName = "com.apple.Virtualization.VirtualMachine"

    static func isVM(args: String) -> Bool {
        args.contains("/" + processName)
    }

    /// True when Docker Desktop owns the VM. Other tools use the same Apple
    /// process, so an unknown owner is not Docker. Only Docker gets a name: the
    /// responsible app of a Lima VM can be the terminal that started it.
    static func isDocker(args: String, ownerArgs: String?) -> Bool {
        guard isVM(args: args), let ownerArgs else { return false }
        return extractAppBundleName(from: ownerArgs) == "Docker"
    }

    /// Memory of all Docker Desktop processes, VM included, in MB. Nil when
    /// Docker does not run.
    static func dockerMemoryMB(rows: [(pid: Int32, rssKB: Int, args: String)],
                               owner: (Int32) -> Int32?, footprintMB: (Int32) -> Int) -> Int? {
        let patterns = ["com.docker", "Docker Desktop", "docker-desktop", "vms/0/"]
        let argsByPid = Dictionary(rows.map { ($0.pid, $0.args) }, uniquingKeysWith: { a, _ in a })
        var kb = 0
        var found = false
        for r in rows {
            if isVM(args: r.args) {
                guard isDocker(args: r.args, ownerArgs: owner(r.pid).flatMap { argsByPid[$0] }) else { continue }
                kb += max(r.rssKB, footprintMB(r.pid) * 1024)
                found = true
            } else if r.args.contains("/PrivilegedHelperTools/") {
                continue  // com.docker.vmnetd runs even when Docker Desktop does not
            } else if patterns.contains(where: { r.args.contains($0) }) {
                kb += r.rssKB
                found = true
            }
        }
        return found ? kb / 1024 : nil
    }

    // MARK: Live system

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    /// Not in the public headers, so look it up and accept that it can be missing.
    private static let responsibleFn: ResponsibleFn? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let sym = dlsym(defaultHandle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    /// The process that macOS holds responsible for `pid`.
    static func responsiblePid(_ pid: Int32) -> Int32? {
        guard let owner = responsibleFn?(pid), owner > 0, owner != pid else { return nil }
        return owner
    }
}
