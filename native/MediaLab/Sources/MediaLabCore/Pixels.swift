import CoreVideo
import CryptoKit
import Foundation

// x420 stores each 10-bit code in the high bits of a 16-bit word.
func unpack(
  _ src: UnsafePointer<UInt16>, _ dst: UnsafeMutablePointer<UInt16>, width: Int, step: Int
) {
  for i in 0..<width { dst[i] = (src[i * step] >> 6).littleEndian }
}

func planes(_ image: CVPixelBuffer, mode: String) throws -> Data {
  guard CVPixelBufferGetPlaneCount(image) == 2 else { throw Failure(status: -7) }
  try check(CVPixelBufferLockBaseAddress(image, .readOnly))
  defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
  let w = CVPixelBufferGetWidth(image)
  let h = CVPixelBufferGetHeight(image)
  var result = Data(count: mode == "B" ? 0 : w * h * 3)
  var sum: UInt64 = 0
  for plane in 0...1 {
    guard let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) else {
      throw Failure(status: -8)
    }
    let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
    let rows = h >> plane
    guard stride >= 2 * w, CVPixelBufferGetHeightOfPlane(image, plane) == rows else {
      throw Failure(status: -9)
    }
    if mode == "B" {
      // Touch every visible word and retain a reduction so the optimizer cannot elide reads.
      for y in 0..<rows {
        let p = base.advanced(by: y * stride).assumingMemoryBound(to: UInt64.self)
        for x in 0..<(w / 4) { sum &+= p[x] }
      }
    } else {
      result.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
        let dst = dest.baseAddress!.assumingMemoryBound(to: UInt16.self)
        for y in 0..<rows {
          let row = base.advanced(by: y * stride)
          let offset = plane * w * h + y * w
          if mode == "C" {
            memcpy(dst + offset, row, 2 * w)
          } else {
            let src = row.assumingMemoryBound(to: UInt16.self)
            if plane == 0 {
              unpack(src, dst + offset, width: w, step: 1)
            } else {
              let u = dst + w * h + y * (w / 2)
              unpack(src, u, width: w / 2, step: 2)
              unpack(src + 1, u + w * h / 4, width: w / 2, step: 2)
            }
          }
        }
      }
    }
  }
  if mode == "B" { return withUnsafeBytes(of: sum) { Data($0) } }
  return result
}

final class Output {
  let lock = NSLock()
  var data = Data(), metadata = Row()
  var available = 0.0
  func receive(_ image: CVPixelBuffer, _ mode: String) throws {
    let time = now()
    lock.lock()
    defer { lock.unlock() }
    available = time
    if mode == "N0" {
      metadata = [
        "pixel": "x420", "strides": (0...1).map { CVPixelBufferGetBytesPerRowOfPlane(image, $0) },
        "size": [CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)],
      ]
    }
    if ["N1", "B", "C"].contains(mode) { data = try planes(image, mode: mode) }
  }
  func verify(_ file: String) throws -> Row {
    try data.write(to: URL(fileURLWithPath: file))
    return ["sha": SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()]
  }
}
