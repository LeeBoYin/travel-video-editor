import CoreVideo
import Foundation
import XCTest

@testable import MediaLabCore

final class MediaLabTests: XCTestCase {
  func testFutureReferenceBeforeLastBFrame() {
    XCTAssertEqual(packetCount([0, 3, 1, 2, 6, 4, 5], before: 3), 4)
  }
  func testNearestRank() {
    XCTAssertEqual(stats([]), [])
    XCTAssertEqual(stats([1, 2]), [1, 2, 2])
    XCTAssertEqual(stats((1...20).reversed().map(Double.init)), [10, 19, 20])
  }
  func testCoveringWithVariableSpacing() {
    let timeline: [Int64] = [265, 1765, 3264, 6263]
    XCTAssertEqual(covering(timeline, 265), 265)
    XCTAssertEqual(covering(timeline, 3263), 1765)
    XCTAssertEqual(covering(timeline, 3264), 3264)
    XCTAssertEqual(covering(timeline, 9900), 6263)
  }
  func testLateCallbackCannotPublish() {
    let gate = Generation()
    let old = gate.advance()
    gate.publish(80, gate.advance())
    gate.publish(40, old)
    XCTAssertEqual(gate.displayed, [80])
    XCTAssertEqual(gate.stale, 1)
  }
  func testPaddedRowsAndInterleavedChroma() throws {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferBytesPerRowAlignmentKey: 64] as CFDictionary
    XCTAssertEqual(
      CVPixelBufferCreate(
        nil, 4, 2, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attributes, &buffer),
      kCVReturnSuccess)
    let image = try XCTUnwrap(buffer)
    CVPixelBufferLockBaseAddress(image, [])
    for i in 0...1 {
      let stride = CVPixelBufferGetBytesPerRowOfPlane(image, i)
      XCTAssertGreaterThan(stride, 8)
      let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, i))
      for y in 0..<(2 - i) {
        let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
        for x in 0..<4 { row[x] = (UInt16(8 * i + 4 * y + x) << 6) | 63 }
      }
    }
    CVPixelBufferUnlockBaseAddress(image, [])
    let result = try planes(image, mode: "N1")
    XCTAssertEqual(
      result.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) },
      [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 9, 11])
    let copy = try planes(image, mode: "C")
    XCTAssertEqual(
      copy.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) },
      (0..<12).map { UInt16($0 * 64 + 63) })
  }
}

extension MediaLabTests {
  func testPresentationOrderAndCancellation() throws {
    let feed = Feed()
    var pixel: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixel), 0)
    let frame = try XCTUnwrap(pixel)
    feed.frames[1] = frame
    feed.frames[0] = frame
    FrameCounter.shared.change(2)
    defer { feed.close() }
    XCTAssertTrue(try feed.pop() === frame)
    XCTAssertEqual(Array(feed.frames.keys), [1])
    feed.close()
    XCTAssertEqual(FrameCounter.shared.held, 0)
    XCTAssertTrue(feed.frames.isEmpty)
  }

  func testMissingTargetIsNotReplacedByLaterFrame() {
    let feed = Feed()
    feed.finished = true
    XCTAssertThrowsError(try feed.pop())
    XCTAssertEqual(feed.cursor, 0)
  }
}
