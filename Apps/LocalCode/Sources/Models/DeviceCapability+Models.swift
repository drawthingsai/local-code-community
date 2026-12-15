import DataModels
import LLM
import ModelZoo
import UIKit

extension DeviceCapability {
  /// Inkling 2 Mini and Qwen 4 35B A3B stream their experts on iPhone.
  /// iPads and Macs can download any model.
  static func canDownloadLocalModel(
    _ specification: LLMZoo.Specification, userInterfaceIdiom: UIUserInterfaceIdiom
  ) -> Bool {
    userInterfaceIdiom != .phone || specification.version == .inkling_2_mini
      || specification.version == .qwen_4_35b_a3b
  }

  /// A local model this device can pick: one it downloads, otherwise one whose required files are
  /// downloaded, as a missing drafter doesn't hold it back.
  static func canRunLocalModel(_ file: String, userInterfaceIdiom: UIUserInterfaceIdiom) -> Bool {
    guard let specification = LLMZoo.specificationForModel(file) else { return false }
    return canDownloadLocalModel(specification, userInterfaceIdiom: userInterfaceIdiom)
      || LLMZoo.isModelDownloaded(specification, required: true)
  }
}
