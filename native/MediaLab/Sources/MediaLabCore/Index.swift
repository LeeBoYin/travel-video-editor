import AVFoundation

func covering(_ sorted: [Int64], _ tick: Int64) -> Int64 {
  sorted.last(where: { $0 <= tick }) ?? sorted[0]
}

// A future reference frame may precede the final in-window B frames.
func packetCount(_ decodeOrder: [Int64], before end: Int64) -> Int {
  decodeOrder.lastIndex(where: { $0 < end }).map { $0 + 1 } ?? 0
}

struct Index {
  let shortPackets: Int
  let clip: Clip, origin: Int64, ticks: [Int64], keys: [Int64], scale: Int32
  let middle: Int64
  init(_ clip: Clip) throws {
    self.clip = clip
    let rate = clip.scale
    scale = rate
    let (reader, out) = try clip.reader(.zero)
    var all = [Int64]()
    var sync = [Int64]()
    while let sample = out.copyNextSampleBuffer() {
      if sample.numSamples == 0 { continue }
      let tick = sample.presentationTimeStamp.convertScale(rate, method: .default).value
      let attachments =
        CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[String: Any]]
      if (attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool) != true {
        sync.append(tick)
      }
      all.append(tick)
    }
    guard reader.status == .completed, let first = all.min(), sync.first == first else {
      throw Failure(status: -10)
    }
    origin = first
    shortPackets = packetCount(all, before: first + 5 * Int64(rate))
    ticks = all.sorted()
    keys = sync
    middle = covering(
      ticks, first + Int64((clip.range.duration.seconds * Double(rate) / 2).rounded(.down)))
  }
  func readerStart(_ key: Int64) -> CMTime {
    if key == origin { return .zero }
    let time = CMTime(value: key, timescale: scale)
    guard let map = clip.segments.first?.timeMapping else { return time }
    return CMTimeMapTimeFromRangeToRange(time, fromRange: map.source, toRange: map.target)
  }
  var metadata: Row {
    let t = clip
    let transform = t.transform
    let size = t.size.applying(transform)
    let edits = t.segments.map { segment in
      let m = segment.timeMapping
      return [
        m.source.start.seconds, m.source.duration.seconds, m.target.start.seconds,
        m.target.duration.seconds,
      ].map { $0.isFinite ? $0 : -1 }
    }
    return [
      "origin": origin, "last": ticks.last!, "middle": middle, "duration": t.range.duration.seconds,
      "edits": edits, "display": [abs(size.width), abs(size.height)],
      "rotation": atan2(transform.b, transform.a) * 180 / Double.pi, "keys": keys,
    ]
  }
  func seek(
    _ decoder: Decoder?, _ target: Int64, _ mode: String, _ round: Int, cap: Int = Int.max,
    folder: String = ""
  ) throws -> Row {
    let requested = now()
    let session = try decoder ?? Decoder(clip)
    let setup = now() - requested
    let key = covering(keys, target)
    let output = Output()
    var row = try Batch().run(
      session, start: readerStart(key), stop: { $0 == target || $1 >= cap }
    ) { image, tick in
      if tick == target { try output.receive(image, mode) }
    }
    guard output.available > 0 || cap < Int.max else {
      emit(["id": clip.id, "case": mode, "target": target, "pts": row["pts"]!])
      throw Failure(status: -11)
    }
    row["case"] = mode
    row["round"] = round
    row["target"] = target
    row["key"] = key
    row["setup"] = setup
    row["wait"] = output.available > 0 ? output.available - requested : -1
    if mode == "N0" {
      row.merge(metadata) { _, v in v }
      row.merge(output.metadata) { _, v in v }
    }
    if mode == "N1" {
      row.merge(try output.verify(folder + "/" + clip.id + "-\(target)-\(round).raw")) { _, v in v }
    }
    return row
  }
}
