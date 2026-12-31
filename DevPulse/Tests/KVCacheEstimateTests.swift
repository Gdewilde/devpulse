import XCTest
@testable import DevPulse

/// KV cache context estimate in the AI memory budget (popover "Max context" rows).
final class KVCacheEstimateTests: XCTestCase {

    private func budget(freeMB: Int, reclaimableMB: Int = 0) -> AIMemoryBudget {
        AIMemoryBudget(totalRAMMB: 131_072, gpuCeilingMB: 98_304, gpuAllocatedMB: 0,
                       ollamaModelsMB: 0, devStackMB: 0,
                       availableForAIMB: freeMB, reclaimableFromIdleMB: reclaimableMB)
    }

    func testLlama70BIsAbout320MBPerKTokens() {
        XCTAssertEqual(AIMemoryBudget.kvBytesPerTokenF16(modelParamB: 70), 327_680)
        XCTAssertEqual(AIMemoryBudget.kvCostPerKTokenMB(modelParamB: 70), 320, accuracy: 1)
    }

    func testPerTokenBytesForEachPopoverRow() {
        XCTAssertEqual(AIMemoryBudget.kvBytesPerTokenF16(modelParamB: 7), 57_344)
        XCTAssertEqual(AIMemoryBudget.kvBytesPerTokenF16(modelParamB: 14), 196_608)
        XCTAssertEqual(AIMemoryBudget.kvBytesPerTokenF16(modelParamB: 32), 262_144)
    }

    func testCostGrowsWithModelSize() {
        let costs = [3, 7, 14, 32, 70, 405].map { AIMemoryBudget.kvCostPerKTokenMB(modelParamB: $0) }
        XCTAssertEqual(costs, costs.sorted())
    }

    func testSeventyBContextSubtractsTheWeights() {
        // (49,152 - 40,551) MB / 0.3125 MB per token = 27,523 tokens.
        XCTAssertEqual(budget(freeMB: 49_152).maxContextTokens(modelParamB: 70), 27_523)
    }

    func testWeightsThatDoNotFitGiveZero() {
        XCTAssertEqual(budget(freeMB: 16_384).maxContextTokens(modelParamB: 70), 0)
        XCTAssertEqual(budget(freeMB: 40_551).maxContextTokens(modelParamB: 70), 0)
        XCTAssertGreaterThan(budget(freeMB: 40_552).maxContextTokens(modelParamB: 70), 0)
        XCTAssertEqual(budget(freeMB: 16_384).maxContextTokens(modelParamB: 32), 0)
        XCTAssertGreaterThan(budget(freeMB: 16_384).maxContextTokens(modelParamB: 14), 0)
    }

    func testContextStopsAtTheModelLimit() {
        XCTAssertEqual(budget(freeMB: 131_072).maxContextTokens(modelParamB: 7), 32_768)
        XCTAssertEqual(budget(freeMB: 131_072).maxContextTokens(modelParamB: 32), 32_768)
        XCTAssertEqual(budget(freeMB: 131_072).maxContextTokens(modelParamB: 70), 131_072)
        // Under the limit, memory decides.
        XCTAssertLessThan(budget(freeMB: 5_120).maxContextTokens(modelParamB: 7), 32_768)
    }

    func testMonotonicInFreeMemory() {
        for size in [7, 14, 32, 70] {
            var previous = -1
            for freeMB in stride(from: 0, through: 131_072, by: 4_096) {
                let tokens = budget(freeMB: freeMB).maxContextTokens(modelParamB: size)
                XCTAssertGreaterThanOrEqual(tokens, previous, "\(size)B at \(freeMB) MB")
                previous = tokens
            }
        }
        // Reclaimable memory from idle models counts the same as free memory.
        XCTAssertEqual(budget(freeMB: 40_960, reclaimableMB: 8_192).maxContextTokens(modelParamB: 70),
                       budget(freeMB: 49_152).maxContextTokens(modelParamB: 70))
    }

    func testNoFreeMemoryGivesZero() {
        XCTAssertEqual(budget(freeMB: 0).maxContextTokens(modelParamB: 70), 0)
    }

    func testQuantizedKVCacheScales() {
        let b = budget(freeMB: 49_152)
        let f16 = b.maxContextTokens(modelParamB: 70)
        XCTAssertEqual(Double(b.maxContextTokens(modelParamB: 70, kvCache: .q8_0)), Double(f16 * 2), accuracy: 2)
        XCTAssertEqual(Double(b.maxContextTokens(modelParamB: 70, kvCache: .q4_0)), Double(f16 * 4), accuracy: 4)
    }
}
