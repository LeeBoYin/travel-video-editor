import AVFoundation

struct Job: Decodable {
  let id: String, path: String, random: [Int64]
}

func shortStream(_ index: Index, _ mode: String, _ round: Int) throws -> Row {
  var row = try stream(index.clip, mode, round, seconds: .infinity, cap: index.shortPackets)
  let frames = index.ticks.prefix(while: { $0 - index.origin < 5 * Int64(index.scale) }).count
  row["fps"] = Double(frames) * 1000 / (row["elapsed"] as! Double)
  row["visibleFrames"] = frames
  return row
}

func stream(
  _ clip: Clip, _ mode: String, _ round: Int, seconds: Double = 5, pace: Double? = nil,
  cap: Int = Int.max, onStart: (Double) -> Void = { _ in }
) throws -> Row {
  let start = now()
  let decoder = try Decoder(clip)
  let setup = now() - start
  let output = Output()
  var row = try Batch().run(
    decoder, limit: seconds, pace: pace, onStart: onStart, stop: { _, n in n >= cap }
  ) {
    image, _ in
    if mode == "B" || mode == "C" { try output.receive(image, mode) }
  }
  row["setup"] = setup
  row["case"] = mode
  row["round"] = round
  row["bytes"] = output.data.count
  return row
}

// A single continuous decode starting at the sync point. Measure additional
// time until each next presentation frame is available, including reordering.
func nearby(_ index: Index, _ decoder: Decoder, _ round: Int) throws -> Row {
  let frames = Array(index.ticks.drop(while: { $0 < index.middle }).prefix(11))
  let start = covering(index.keys, index.middle)
  let lock = NSLock()
  var times = [Int64: Double]()
  let batch = Batch()
  var row = try batch.run(
    decoder, start: index.readerStart(start),
    stop: { _, _ in
      lock.withLock { frames.allSatisfy { times[$0] != nil } }
    }
  ) { _, t in lock.withLock { times[t] = now() } }
  guard var ready = times[index.middle] else { throw Failure(status: -11) }
  var waits = [Double]()
  for t in frames.dropFirst() {
    guard let time = times[t] else { throw Failure(status: -11) }
    let next = max(ready, time)
    waits.append(next - ready)
    ready = next
  }
  row["case"] = "near"
  row["round"] = round
  row["waits"] = waits
  return row
}

final class Generation {
  let lock = NSLock()
  private var current = 0
  private(set) var displayed = [Int64]()
  private(set) var stale = 0
  func advance() -> Int {
    lock.withLock {
      current += 1
      return current
    }
  }
  func publish(_ tick: Int64, _ token: Int) {
    lock.withLock {
      if current == token { displayed.append(tick) } else { stale += 1 }
    }
  }
}

func scrub(_ index: Index, _ round: Int) throws {
  let decoder = try Decoder(index.clip)
  let gate = Generation()
  let requests = [0.5, 2.1, 8.4, 3.2, 6.7]
  var token = gate.advance()
  var requested = now()
  for (i, seconds) in requests.enumerated() {
    let target = covering(
      index.ticks, index.origin + Int64((seconds * Double(index.scale)).rounded()))
    let key = covering(index.keys, target)
    let active = token
    let last = i == requests.count - 1
    let output = Output()
    let begin = requested
    var pending = 0
    let batch = Batch()
    var row = try batch.run(
      decoder, start: index.readerStart(key),
      stop: { tick, n in
        // Alternate mid-GOP cancellation with a target already in flight.
        if !last && ((i.isMultiple(of: 2) && n >= 3) || tick == target) {
          requested = now()
          token = gate.advance()
          pending = batch.lock.withLock { n - batch.pts.count }
          return true
        }
        return tick == target
      }
    ) { image, tick in
      if tick == target {
        try output.receive(image, "scrub")
        gate.publish(tick, active)
      }
    }
    row["case"] = "scrub"
    row["round"] = round
    row["pendingAtCancel"] = pending
    row["target"] = target
    row["seconds"] = seconds
    row["published"] = gate.displayed
    row["staleTargetsRejected"] = gate.stale
    row["wait"] = last ? output.available - begin : -1
    emit(row)
  }
}

func single(_ index: Index, _ random: [Int64], _ folder: String) throws {
  let clip = index.clip
  emit(try index.seek(nil, index.origin, "N0", 0))
  let fixture = clip.id.hasPrefix("F")
  for round in 1...3 {
    for target in fixture ? [index.origin] : [index.origin, index.middle] {
      emit(try index.seek(nil, target, "N1", round, folder: folder))
    }
  }
  if fixture { return }
  for mode in ["A", "B", "C"] {
    for round in 1...3 { emit(try shortStream(index, mode, round)) }
  }
  for round in 1...3 {
    let targets = [index.origin, index.middle, index.ticks.last!]
    for target in targets { emit(try index.seek(nil, target, "cold", round)) }
    let decoder = try Decoder(clip)
    _ = try index.seek(decoder, index.origin, "prime", round)
    for target in targets { emit(try index.seek(decoder, target, "warm", round)) }
    emit(try nearby(index, decoder, round))
    for tick in random {
      emit(try index.seek(decoder, covering(index.ticks, index.origin + tick), "random", round))
    }
  }
  if clip.id == "M4" { for round in 1...3 { try scrub(index, round) } }
}

private func isFinished(_ signal: DispatchSemaphore) -> Bool {
  signal.wait(timeout: .now()) == .success
}

func dual(
  _ main: Clip, _ second: Index, _ random: [Int64], _ mode: String, _ round: Int,
  common: Bool = false
)
  async throws
{
  let (started, signal) = AsyncStream<Double>.makeStream()
  let finished = DispatchSemaphore(value: 0)
  let task = Task.detached { () throws -> Row in
    defer { finished.signal() }
    defer { signal.finish() }
    if !common { signal.finish() }
    return try stream(
      main, mode, round, seconds: mode == "preload" ? 1.2 : 5, pace: mode == "preload" ? 60 : nil,
      onStart: { time in
        if common {
          signal.yield(time)
          signal.finish()
        }
      })
  }
  var anchor = 0.0
  for await time in started { anchor = time }
  var results = [Row]()
  switch mode {
  case "preload":
    // Only this test follows a playback clock. Hold the decoded buffer until cut.
    try await Task.sleep(
      nanoseconds: common ? UInt64(max(0, anchor + 800 - now()) * 1e6) : 800_000_000)
    let requested = now()
    let decoder = try Decoder(second.clip)
    let setup = now() - requested
    let key = covering(second.keys, second.middle)
    let lock = NSLock()
    var retained: CVPixelBuffer?
    var available = 0.0
    var row = try Batch().run(
      decoder, start: second.readerStart(key),
      stop: { tick, _ in tick == second.middle }
    ) { image, tick in
      if tick == second.middle {
        lock.withLock {
          retained = image
          available = now()
        }
      }
    }
    guard let retained else { throw Failure(status: -12) }
    let primary = try await task.value
    withExtendedLifetime(retained) {
      let cut = (primary["start"] as! Double) + 1000
      row["common"] = common
      row["lead"] = cut - requested
      row["margin"] = cut - available
      row["target"] = second.middle
      row["setup"] = setup
      row["wait"] = available - requested
      row["case"] = mode
      row["round"] = round
      row["lane"] = 2
      emit(row)
    }
  case "mixed":
    let setupStart = now()
    let decoder = try Decoder(second.clip)
    let creation = now() - setupStart
    for (i, tick) in random.enumerated() {
      var row = try second.seek(
        decoder, covering(second.ticks, second.origin + tick), mode, round,
        cap: i == 1 ? 3 : Int.max)
      row["decoderSetup"] = creation
      row["cancelled"] = i == 1
      results.append(row)
      if isFinished(finished) { break }
    }
  default:
    results.append(try shortStream(second, mode, round))
  }
  var primary = try await task.value
  primary["lane"] = 1
  emit(primary)
  for var row in results {
    row["lane"] = 2
    emit(row)
  }
}

func stress(_ clip: Clip) throws {
  let timer = DispatchSource.makeTimerSource()
  timer.schedule(deadline: .now(), repeating: 1)
  timer.setEventHandler { meter.sample("stress") }
  timer.resume()
  defer {
    timer.cancel()
    meter.sample("end")
  }
  for round in 1...3 {
    emit(try autoreleasepool { try stream(clip, "minute", round, seconds: 60) })
    meter.sample("drain")
    emit(try autoreleasepool { try stream(clip, "full", round, seconds: .infinity) })
    meter.sample("drain")
  }
  for i in 1...30 {
    emit(try stream(clip, "cycle", i, cap: 1))
    meter.sample("drain")
  }
  for i in 1...10 {
    emit(try stream(clip, "cancel", i, cap: 150))
    emit(try stream(clip, "retry", i))
    meter.sample("drain")
  }
}

public func suite(_ mode: String, _ folder: String, _ input: Data) async throws {
  let jobs = try JSONDecoder().decode([Job].self, from: input)
  guard jobs.map({ $0.id }) == ["F3", "F4", "M1", "M2", "M4", "M6", "M12", "M13", "M24", "M25"]
  else { throw Failure(status: -13) }
  var indices = [String: Index]()
  for job in jobs {
    let clip = try await Clip(job.id, job.path)
    let index = try Index(clip)
    indices[job.id] = index
    if mode == "index" {
      var row = index.metadata
      row["id"] = clip.id
      var starts = [Int64]()
      for key in Set([index.origin, covering(index.keys, index.middle), index.keys.last!]).sorted()
      {
        let (reader, out) = try clip.reader(index.readerStart(key))
        defer { reader.cancelReading() }
        while let sample = out.copyNextSampleBuffer() {
          if sample.numSamples > 0 {
            starts.append(
              sample.presentationTimeStamp.convertScale(index.scale, method: .default).value - key)
            break
          }
        }
      }
      row["offsets"] = starts
      emit(row)
    }
    if mode == "single" { try single(index, job.random, folder) }
  }
  if mode.hasPrefix("metal-") { try await metalSuite(mode, indices, jobs, folder) }
  if mode == "dual" {
    let main = indices["M4"]!.clip
    for (mode, id) in [
      ("hlg", "M6"), ("sdr", "M25"), ("hd", "M1"), ("mixed", "M13"), ("preload", "M25"),
    ] {
      for round in 1...3 {
        try await dual(main, indices[id]!, jobs.first { $0.id == id }!.random, mode, round)
      }
    }
  }
  if mode == "stress" { try stress(indices["M4"]!.clip) }
  meter.sample("finished")
}
