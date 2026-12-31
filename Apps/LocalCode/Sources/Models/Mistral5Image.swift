import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import LLM
import NNC

public struct Mistral5Image {
  public let digest: Data
  public let grid: (height: Int, width: Int)
  public let tokenCount: Int
  private let image: CGImage

  /// Each merged row has its own marker, including the final [IMG_END].
  public static func tokens(grid: (height: Int, width: Int)) -> [Int32] {
    let vision = Mistral5VisionConfiguration.mistral5
    let rows = grid.height / vision.spatialMergeSize
    let columns = grid.width / vision.spatialMergeSize
    var tokens = [Int32]()
    tokens.reserveCapacity(Mistral5VisionTokenCount(grid: grid))
    for row in 0..<rows {
      tokens += repeatElement(vision.imageTokenID, count: columns)
      tokens.append(row == rows - 1 ? vision.imageEndTokenID : vision.imageBreakTokenID)
    }
    return tokens
  }

  /// The patch grid from the file's size alone, upright after EXIF orientation.
  public static func grid(filePath: String) -> (height: Int, width: Int)? {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: filePath) as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      var width = properties[kCGImagePropertyPixelWidth] as? Int,
      var height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
    else { return nil }
    if let orientation = properties[kCGImagePropertyOrientation] as? Int,
      (5...8).contains(orientation)
    {
      swap(&width, &height)
    }
    return Mistral5VisionGrid(width: width, height: height)
  }

  public init?(filePath: String) {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ] as CFDictionary)
    else { return nil }
    self.image = image
    digest = Data(SHA256.hash(data: data))
    grid = Mistral5VisionGrid(width: image.width, height: image.height)
    tokenCount = Mistral5VisionTokenCount(grid: grid)
  }

  /// Composite transparency over white before normalizing the RGB patches.
  public func patches() -> Tensor<Float>? {
    let width = image.width
    let height = image.height
    guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: sRGB,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    var rgb = Tensor<Float>(.CPU, .NHWC(1, height, width, 3))
    rgb.withUnsafeMutableBytes { buffer in
      let values = buffer.bindMemory(to: Float.self)
      for i in 0..<(width * height) {
        for channel in 0..<3 {
          values[i * 3 + channel] = Float(pixels[i * 4 + channel]) / 255
        }
      }
    }
    return Mistral5VisionPreprocess(rgb)
  }
}
