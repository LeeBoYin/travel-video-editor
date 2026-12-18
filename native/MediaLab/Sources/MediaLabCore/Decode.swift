import AVFoundation
import VideoToolbox

typealias Row = [String: Any]
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
private let outputLock = NSLock()
func emit(_ row: Row) {
  let data = try! JSONSerialization.data(withJSONObject: row)
  outputLock.withLock { FileHandle.standardOutput.write(data + Data([10])) }
}
func stats(_ values: [Double]) -> [Double] {
  let a = values.sorted()
  return a.isEmpty ? [] : [a[(a.count - 1) / 2], a[(95 * a.count - 1) / 100], a.last!]
}
final class Meter {
  static let shared = Meter()
  let lock = NSLock()
  var sessions = 0, sent = 0, done = 0, held = 0, errors = 0, drops = 0
  func sample(_ phase: String) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let status = withUnsafeMutablePointer(to: &info) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    lock.withLock {
      emit([
        "case": "sample", "phase": phase, "ms": now(), "rss": info.resident_size,
        "footprint": info.phys_footprint, "status": status,
        "thermal": ProcessInfo.processInfo.thermalState.rawValue, "sessions": sessions,
        "pending": sent - done, "held": held, "submitted": sent, "completed": done,
        "errors": errors, "drops": drops,
      ])
    }
  }
}
func memory() -> UInt64 {
  var info = mach_task_basic_info_data_t()
  var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
  let code = withUnsafeMutablePointer(to: &info) { ptr in
    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
    }
  }
  return code == 0 ? info.resident_size : 0
}
let meter = Meter.shared
struct Failure: Error { let status: OSStatus }
func check(_ code: OSStatus) throws { if code != 0 { throw Failure(status: code) } }
final class Clip {
  let scale: Int32, range: CMTimeRange, transform: CGAffineTransform, size: CGSize,
    segments: [AVAssetTrackSegment]
  let asset: AVURLAsset, track: AVAssetTrack, format: CMFormatDescription, id: String
  init(_ id: String, _ path: String) async throws {
    self.id = id
    asset = AVURLAsset(
      url: URL(fileURLWithPath: path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let t = try await asset.loadTracks(withMediaType: .video).first,
      let f = try await t.load(.formatDescriptions).first
    else { throw Failure(status: -1) }
    track = t
    format = f
    (scale, range, transform, size, segments) = try await t.load(
      .naturalTimeScale, .timeRange, .preferredTransform, .naturalSize, .segments)
  }
  func reader(_ start: CMTime) throws -> (AVAssetReader, AVAssetReaderTrackOutput) {
    let r = try AVAssetReader(asset: asset)
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    out.alwaysCopiesSampleData = false
    r.add(out)
    if start > .zero { r.timeRange = CMTimeRange(start: start, duration: .positiveInfinity) }
    guard r.startReading() else { throw Failure(status: -2) }
    return (r, out)
  }
}
final class Decoder {
  let session: VTDecompressionSession, hardware: Bool, requiredStatus: OSStatus, clip: Clip
  init(_ clip: Clip, metal: Bool = false) throws {
    self.clip = clip
    var s: VTDecompressionSession?
    func create(_ require: Bool) -> OSStatus {
      var attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      ]
      if metal { attributes[kCVPixelBufferMetalCompatibilityKey] = true }
      return VTDecompressionSessionCreate(
        allocator: nil, formatDescription: clip.format,
        decoderSpecification: [
          kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: require
        ] as CFDictionary,
        imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
        decompressionSessionOut: &s)
    }
    requiredStatus = create(true)
    if requiredStatus != 0 { try check(create(false)) }
    session = s!
    var value: CFTypeRef?
    let result = withUnsafeMutablePointer(to: &value) {
      VTSessionCopyProperty(
        s!, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil,
        valueOut: $0)
    }
    hardware = result == 0 && (value as? Bool) == true
    meter.lock.withLock { meter.sessions += 1 }
  }
  deinit {
    VTDecompressionSessionInvalidate(session)
    meter.lock.withLock { meter.sessions -= 1 }
  }
  func drain() throws {
    let finish = VTDecompressionSessionFinishDelayedFrames(session)
    try check(VTDecompressionSessionWaitForAsynchronousFrames(session))
    try check(finish)
  }
}
final class Batch {
  let lock = NSLock(), slots = DispatchSemaphore(value: 8)
  var pts = [Int64](), latency = [Double](), gaps = [Double](), access = [Double]()
  var peak = 0, submitted = 0, last = 0.0, first = 0.0
  var error: OSStatus = 0
  func run(
    _ decoder: Decoder, start: CMTime = .zero, limit: Double = .infinity, pace: Double? = nil,
    onStart: (Double) -> Void = { _ in }, beforeSend: (Int) throws -> Void = { _ in },
    onPacket: (Int64, Int, Double) -> Void = { _, _, _ in },
    stop: (Int64, Int) -> Bool = { _, _ in false },
    consume: @escaping (CVPixelBuffer, Int64) throws -> Void = { _, _ in }
  ) throws -> Row {
    let begin = now()
    onStart(begin)
    let memoryBefore = memory()
    let clip = decoder.clip
    let (reader, out) = try clip.reader(start)
    defer { reader.cancelReading() }
    var origin: CMTime?
    do {
      while let sample = out.copyNextSampleBuffer() {
        // AVAssetReader can emit empty edit markers. VT rejects these as invalid packets.
        if sample.numSamples == 0 { continue }
        let time = sample.presentationTimeStamp
        // VT reports the output presentation timestamp. Keep source ticks even
        // when the reader has applied an edit list to the output timestamp.
        if sample.outputPresentationTimeStamp != time {
          try check(CMSampleBufferSetOutputPresentationTimeStamp(sample, newValue: time))
        }
        if origin == nil { origin = time }
        if (time - origin!).seconds >= limit { break }
        if let pace {
          let delay = Double(submitted) / pace - (now() - begin) / 1000
          if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        }
        try beforeSend(submitted)
        slots.wait()
        lock.withLock {
          submitted += 1
          peak = max(peak, submitted - pts.count)
        }
        meter.lock.withLock { meter.sent += 1 }
        let sent = now()
        onPacket(time.convertScale(clip.scale, method: .default).value, submitted, sent)
        let code = VTDecompressionSessionDecodeFrame(
          decoder.session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression],
          infoFlagsOut: nil
        ) { [self] code, flags, image, presentation, _ in
          let arrival = now()
          meter.lock.withLock { meter.held += 1 }
          var status = code
          let tick = presentation.convertScale(clip.scale, method: .default).value
          if let image, code == 0,
            CVPixelBufferGetPixelFormatType(image)
              == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
          {
            do { try consume(image, tick) } catch { status = -3 }
          } else if code == 0 {
            status = -4
          }
          lock.withLock {
            let end = now()
            if status != 0 { error = status }
            if last > 0 { gaps.append(end - last) } else { first = end - begin }
            last = end
            pts.append(tick)
            latency.append(arrival - sent)
            access.append(end - arrival)
          }
          meter.lock.withLock {
            meter.done += 1
            meter.held -= 1
            if status != 0 { meter.errors += 1 }
            if flags.contains(.frameDropped) { meter.drops += 1 }
          }
          slots.signal()
        }
        if code != 0 {
          meter.lock.withLock {
            meter.errors += 1
            meter.sent -= 1
          }
          slots.signal()
          throw Failure(status: code)
        }
        if stop(time.convertScale(clip.scale, method: .default).value, submitted) { break }
      }
      if reader.status == .failed { throw Failure(status: -5) }
    } catch {
      try? decoder.drain()
      throw error
    }
    try decoder.drain()
    let elapsed = now() - begin
    try check(error)
    guard submitted == pts.count, !pts.isEmpty else { throw Failure(status: -6) }
    return [
      "rssBefore": memoryBefore, "rssAfter": memory(), "errors": 0, "id": clip.id,
      "hw": decoder.hardware, "requiredStatus": decoder.requiredStatus, "start": begin,
      "elapsed": elapsed, "fps": Double(pts.count) * 1000 / elapsed, "first": first,
      "latency": stats(latency), "gap": stats(gaps), "access": stats(access), "peak": peak,
      "pts": pts, "scale": clip.scale, "packets": submitted,
    ]
  }
}
public func soak(_ path: String) async throws {
  let clip = try await Clip("M4", path)
  let timer = DispatchSource.makeTimerSource()
  timer.schedule(deadline: .now(), repeating: 1)
  timer.setEventHandler { meter.sample("loop") }
  let start = now()
  timer.resume()
  repeat {
    try autoreleasepool {
      let before = now()
      let decoder = try Decoder(clip)
      let setup = now() - before
      var row = try Batch().run(decoder)
      row["case"] = "loop"
      row["setup"] = setup
      emit(row)
    }
    meter.sample("drain")
  } while now() - start < 600000
  timer.cancel()
  meter.sample("end")
}
