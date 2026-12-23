import C_nnc
import DataModels
import Foundation
import LLM
import NNC
import SQLite3
import XCTest

final class Qwen4WeightsStreamingTests: XCTestCase {
  func testStreamingExpertOrder() throws {
    let graph = DynamicGraph()
    for count in [1, 1_024] {
      let x = Input()
      let moe = Qwen4MoE(prefix: "mlp", x: x, tokenLength: count, residentSlots: 64)
      let model = Model([x], [moe])
      let width = Qwen4ModelConfiguration.qwen4_35BA3B.hiddenSize
      model.compile(inputs: graph.variable(.CPU, .WC(count, width), of: Float.self))

      // Check the edges after compilation. Depending on an output view of the streaming
      // operation loses the ordering even though both operations still feed the routed path.
      typealias Nodes = [Int32: (command: UInt32, predecessors: Set<Int32>)]
      var nodes = Nodes()
      withUnsafeMutablePointer(to: &nodes) { pointer in
        ccv_cnnp_model_format(
          model.cModel,
          { _, id, _, command, _, incoming, size, _, _, _, _, _, _, context in
            let inputs = UnsafeBufferPointer(start: incoming, count: Int(size))
            context!.assumingMemoryBound(to: Nodes.self).pointee[id] = (command.cmd, Set(inputs))
          }, pointer)
      }
      let streaming = try XCTUnwrap(
        nodes.first { $0.value.command == CCV_NNC_MOE_WEIGHTS_STREAMING_FORWARD })
      let shared = try XCTUnwrap(nodes.first { $0.value.command == CCV_NNC_SWIGLU_FORWARD })
      XCTAssertTrue(shared.value.predecessors.contains(streaming.key))
      let down = try XCTUnwrap(
        nodes.first {
          $0.value.command == CCV_NNC_GEMM_FORWARD && $0.value.predecessors.contains(shared.key)
        })
      let routed = try XCTUnwrap(
        nodes.first { $0.value.command == CCV_NNC_SEGMENTED_SWIGLU_FORWARD })
      XCTAssertTrue(routed.value.predecessors.contains(down.key))
    }
  }

  func testFittedExpertPoolsStayWithinBudget() {
    // Gate, up and down payloads and scales per expert in qwen_4_35b_a3b_i2x.ckpt.
    let expertKiB = [
      1084, 1004, 1020, 1148, 1148, 1068, 1132, 1164, 1132, 1068,
      1148, 1100, 1052, 1068, 1116, 1244, 1196, 1068, 1068, 1276,
      1244, 1148, 1020, 1052, 1180, 1116, 1004, 1100, 1100, 988,
      1036, 1100, 1132, 1020, 1036, 1036, 924, 972, 828, 892,
    ]
    let configuration = Qwen4ModelConfiguration.qwen4_35BA3B
    for (gib, slots) in [
      (3.05, Qwen4TextGenerator.expertResidentSlotsAt3_05GiB),
      (3.75, Qwen4TextGenerator.expertResidentSlotsAt3_75GiB),
      (5.25, Qwen4TextGenerator.expertResidentSlotsAt5_25GiB),
      (6.75, Qwen4TextGenerator.expertResidentSlotsAt6_75GiB),
    ] {
      XCTAssertEqual(slots.count, configuration.layers)
      XCTAssertTrue(
        slots.allSatisfy { (configuration.routedExperts..<configuration.expertCount).contains($0) })
      // The mapped text prefix and inline tensors. Each FTQ payload is a multiple of
      // 16 KiB. Round its FP32 scales (2, 2 and 8 KiB) and 1 KiB codebook up to a page.
      var bytes = 2_202_900_480
      var cheapestStep = Int.max
      for (count, size) in zip(slots, expertKiB) {
        func poolBytes(_ slots: Int) -> Int {
          let gate = (slots * 2 + 1 + 15) / 16 * 16
          let down = (slots * 8 + 1 + 15) / 16 * 16
          return (slots * (size - 12) + 2 * gate + down) * 1_024
        }
        let current = poolBytes(count)
        bytes += current
        // The replay grid samples every capacity through 48, then every fourth one.
        let next = count < 48 ? count + 1 : count + 4
        cheapestStep = min(cheapestStep, poolBytes(next) - current)
      }
      let budget = Int(gib * Double(1 << 30))
      XCTAssertLessThanOrEqual(bytes, budget)
      XCTAssertLessThan(budget - bytes, cheapestStep)
    }
  }

  func testStreamingSelectionAndWatermark() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    // A sparse file tests the tier boundary without a checkpoint.
    try Data().write(to: url)
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    let threshold = UInt64(8) << 30
    try file.truncate(atOffset: threshold)
    func generator(_ tier: DeviceCapability.WeightsStreaming?, chunk: Int = 2_048)
      -> Qwen4TextGenerator
    {
      Qwen4TextGenerator(
        filePath: url.path, ngramFilePath: url.path + ".ngram", chunkedPrefillMaxLength: chunk,
        weightsStreaming: tier)
    }
    XCTAssertEqual(generator(._8GiB).chunkedPrefillMaxLength, 2_048)
    XCTAssertEqual(
      Qwen4TextGenerator.streamingExpertResidentSlots(for: .minimal),
      Qwen4TextGenerator.expertResidentSlotsAt3_05GiB)
    let minimal = generator(.minimal)
    XCTAssertEqual(minimal.chunkedPrefillMaxLength, 1_024)
    XCTAssertEqual(minimal.residentWeightsSize, 3_975 * 1_024 * 1_024)
    try file.truncate(atOffset: threshold + 1)
    XCTAssertEqual(generator(.disabled).chunkedPrefillMaxLength, 2_048)
    XCTAssertEqual(generator(._8GiB, chunk: 512).chunkedPrefillMaxLength, 512)
    XCTAssertEqual(
      generator(nil).chunkedPrefillMaxLength,
      ProcessInfo.processInfo.physicalMemory < 32 << 30 ? 1_024 : 2_048)
    var streamed = generator(._8GiB)
    XCTAssertEqual(streamed.chunkedPrefillMaxLength, 1_024)
    XCTAssertLessThan(streamed.residentWeightsSize, threshold)
    let graph = DynamicGraph()
    var cache = Qwen4TextGenerator.KVCache()
    let original = DynamicGraph.weightsStreamingWatermarkBytes
    defer { DynamicGraph.weightsStreamingWatermarkBytes = original }
    DynamicGraph.weightsStreamingWatermarkBytes = 123
    var called = false
    _ = streamed.decode(
      graph: graph, tokens: graph.variable(Tensor<Int32>([1])), tokenOffset: 0,
      thinkingBudget: 0, kvCache: &cache, contextTokens: [1],
      contextCache: Qwen4ContextCache(projectPath: nil, checkpointStride: streamed.checkpointStride)
    ) { _, _, _, _ in
      called = true
      XCTAssertEqual(DynamicGraph.weightsStreamingWatermarkBytes, 1)
      return .abort
    }
    XCTAssertTrue(called)
    XCTAssertEqual(DynamicGraph.weightsStreamingWatermarkBytes, 123)
  }

  func testStreamingMappingKeepsSharedExperts() throws {
    var config = Qwen4ModelConfiguration.qwen4_35BA3B
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertEqual(Qwen4ResidentMappingSize(checkpoint: url.path, configuration: config), 0)
    config.expertResidentSlots[0] = config.routedExperts
    XCTAssertEqual(Qwen4ResidentMappingSize(checkpoint: url.path, configuration: config), 1)
    let page = Int(getpagesize())
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    XCTAssertEqual(
      sqlite3_exec(
        db,
        """
        CREATE TABLE tensors (name TEXT, type INTEGER, data BLOB);
        PRAGMA user_version = \(page);
        """, nil, nil, nil), SQLITE_OK)
    let names = [
      "0.mlp.experts-0-2", "0.mlp.experts-0-3", "0.mlp.experts.down_proj-0-1",
      "1.mlp.experts-0-0", "0.mlp.experts-0-0", "0.mlp.experts-0-1", "0.mlp.experts.down_proj-0-0",
    ]
    for (index, name) in names.enumerated() {
      let words = [UInt64(index * page), UInt64(page - 1)]
      let bytes = words.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
      let sql = """
        INSERT INTO tensors VALUES ('__text_model__[t-layers.\(name)]', \(Int64(0x1000_0000) << 32), X'\(bytes)');
        """
      XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }
    XCTAssertEqual(Qwen4ResidentMappingSize(checkpoint: url.path, configuration: config), 5 * page)
    config.expertResidentSlots[1] = config.routedExperts
    XCTAssertEqual(Qwen4ResidentMappingSize(checkpoint: url.path, configuration: config), 4 * page)
  }
}
