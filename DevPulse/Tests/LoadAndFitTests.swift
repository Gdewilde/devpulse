import XCTest
@testable import DevPulse

final class LoadAndFitTests: XCTestCase {
    func testCPULoad() {
        let a: CPULoad.Ticks = [(100, 1000), (0, 1000)]
        XCTAssertEqual(CPULoad.percent(from: a, to: [(150, 1100), (0, 1100)]), 25)
        XCTAssertNil(CPULoad.percent(from: a, to: a), "no time passed")
        XCTAssertNil(CPULoad.percent(from: a, to: [(1, 2)]))
        XCTAssertEqual(CPULoad.percent(from: a, to: [(5, 10), (100, 1100)]), 50, "a counter that starts again is left out")
        XCTAssertNil(CPULoad().next(), "the first reading has nothing to compare with")
    }

    private func model(_ name: String, _ mb: Int...) -> AIModel {
        AIModel(name: name, parameters: "", family: "", quantizations: mb.map { .init(level: "Q", ramRequiredMB: $0, quality: "") },
                tasks: [], ollamaSlug: nil, websiteSlug: nil)
    }

    /// With 26 GB free, an 8.8 GB model is too small an offer.
    func testLargestModelUsesFreeMemoryNow() {
        let models = [model("7B", 5_000, 9_000), model("14B", 9_500, 16_000), model("32B", 20_000, 35_000)]
        func fit(_ available: Int, free: Int) -> Int? {
            ModelFit.largest(in: models, availableMB: available, freeRAMMB: free, reserveMB: 9_830)?.quant.ramRequiredMB
        }
        XCTAssertEqual(fit(26_600, free: 26_600), 16_000)
        XCTAssertEqual(fit(12_000, free: 60_000), 9_500, "the GPU limit is the smaller one")
        XCTAssertNil(fit(10_000, free: 10_000))
    }
}
