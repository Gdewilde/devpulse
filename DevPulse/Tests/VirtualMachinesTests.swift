import XCTest
@testable import DevPulse

/// The Docker VM is an Apple process: find its owner and its real size.
final class VirtualMachinesTests: XCTestCase {
    private let vm = "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
    private let backend = "/Applications/Docker.app/Contents/MacOS/com.docker.backend"

    func testOwner() {
        XCTAssertTrue(VirtualMachines.isDocker(args: vm, ownerArgs: backend))
        XCTAssertFalse(VirtualMachines.isDocker(args: vm, ownerArgs: "/Applications/UTM.app/Contents/MacOS/UTM"))
        XCTAssertFalse(VirtualMachines.isDocker(args: vm, ownerArgs: "/Applications/Ghostty.app/Contents/MacOS/ghostty"))
        XCTAssertFalse(VirtualMachines.isDocker(args: vm, ownerArgs: nil))
        XCTAssertFalse(VirtualMachines.isDocker(args: "/usr/bin/java", ownerArgs: backend))
    }

    /// A Docker VM, with a VM of another app next to it.
    func testDockerMemoryUsesTheVMFootprint() {
        let rows: [(pid: Int32, rssKB: Int, args: String)] = [
            (45108, 102_400, backend), (46052, 5_577_280, vm),
            (50, 102_400, "/Applications/UTM.app/Contents/MacOS/UTM"), (51, 4_194_304, vm),
        ]
        let owner: (Int32) -> Int32? = { $0 == 46052 ? 45108 : 50 }
        XCTAssertEqual(VirtualMachines.dockerMemoryMB(rows: rows, owner: owner, footprintMB: { _ in 8092 }), 8192)
        XCTAssertNil(VirtualMachines.dockerMemoryMB(rows: Array(rows.suffix(2)), owner: owner, footprintMB: { _ in 8092 }))
    }

    func testHelperAloneIsNotDocker() {
        XCTAssertNil(VirtualMachines.dockerMemoryMB(
            rows: [(810, 2224, "/Library/PrivilegedHelperTools/com.docker.vmnetd")], owner: { _ in nil }, footprintMB: { _ in 0 }))
    }

    func testMapKind() {
        XCTAssertEqual(MemoryMap.kind(of: "Docker"), .dev)
        XCTAssertEqual(MemoryMap.kind(of: VirtualMachines.processName), .dev)
    }

    func testSummary() {
        func stats(_ n: Int, known: Bool = true) -> DockerStats {
            DockerStats(vmMemoryMB: 8192, containerMemoryMB: 211, containerCount: n, isRunning: true,
                        isIdle: known && n == 0, statsKnown: known)
        }
        XCTAssertEqual(stats(2).summary, "Docker 8.0 GB, 2 containers use 211 MB")
        XCTAssertEqual(stats(1).summary, "Docker 8.0 GB, 1 container uses 211 MB")
        XCTAssertEqual(stats(0).summary, "Docker 8.0 GB, no containers")
        XCTAssertEqual(stats(0, known: false).summary, "Docker 8.0 GB")
    }

    func testColumn() {
        XCTAssertEqual(CLI.column("Chrome", 8), "Chrome  ")
        XCTAssertEqual(CLI.column("7 GB", 6, right: true), "  7 GB")
        XCTAssertEqual(CLI.column("a long name", 6), "a long")
    }
}
