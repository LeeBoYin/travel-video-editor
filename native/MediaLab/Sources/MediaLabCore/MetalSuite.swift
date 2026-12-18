import AVFoundation
import Metal

func metalSuite(_ mode: String, _ indices: [String: Index], _ jobs: [Job], _ folder: String)
  async throws
{
  if mode == "metal-baseline" {
    for round in 1...30 {
      for common in [false, true] {
        try await dual(indices["M4"]!.clip, indices["M25"]!, [], "preload", round, common: common)
      }
    }
    return
  }
  let gpu = try Renderer()
  if mode != "metal-verify" {
    try await benchmarks(mode, indices, jobs, gpu)
    try gpu.drain()
    emit([
      "case": "empty", "active": gpu.active, "queued": FrameCounter.shared.held,
      "allocated": gpu.device.currentAllocatedSize,
    ])
    return
  }
  for job in jobs {
    let i = indices[job.id]!
    for tick in job.id.hasPrefix("F") ? [i.origin] : [i.origin, i.middle] {
      for round in 1...3 {
        let decoder = try Decoder(i.clip, metal: true)
        let name = "\(job.id)-\(tick)-\(round).raw"
        let row = try Batch().run(
          decoder, start: i.readerStart(covering(i.keys, tick)), stop: { $0 == tick && $1 > 0 }
        ) { pixel, t in
          if tick == t {
            try gpu.verify(pixel, URL(fileURLWithPath: folder).appendingPathComponent(name))
          }
        }
        emit([
          "case": "verify", "file": name, "tick": tick, "id": job.id, "origin": i.origin,
          "hw": decoder.hardware, "pts": row["pts"]!,
        ])
      }
    }
  }
}

// Limit packet lookahead even across loop boundaries. VT callbacks can arrive
// out of presentation order, so only the consumer advances the read cursor.
final class FrameCounter {
  static let shared = FrameCounter()
  let lock = NSLock()
  private var count = 0
  func change(_ n: Int) { lock.withLock { count += n } }
  var held: Int { lock.withLock { count } }
}
final class Feed {
  let condition = NSCondition(), group = DispatchGroup()
  var frames = [Int: CVPixelBuffer]()
  var cursor = 0, stopped = false, finished = false
  var error: Error?
  var request = 0.0, setup = 0.0, reader = 0.0, firstPacket = 0.0, targetPacket = 0.0, ready = 0.0
  var packets = 0

  func start(_ index: Index, count: Int, offset: Int = 0) {
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async { [self] in
      defer {
        condition.withLock {
          finished = true
          condition.broadcast()
        }
        group.leave()
      }
      do {
        request = now()
        let decoder = try Decoder(index.clip, metal: true)
        setup = now()
        guard decoder.hardware else { throw Failure(status: -41) }
        let ticks = index.ticks
        let positions = Dictionary(uniqueKeysWithValues: ticks.enumerated().map { ($1, $0) })
        var base = -offset
        while base < count {
          let from = max(0, -base)
          let key = covering(index.keys, ticks[from])
          let skip = from - positions[key]!
          let origin = base
          let limit = min(ticks.count, count - base)
          reader = now()
          try autoreleasepool { [self] in
            _ = try Batch().run(
              decoder, start: index.readerStart(key),
              beforeSend: { [self] n in
                self.condition.lock()
                defer { self.condition.unlock() }
                while !self.stopped && origin + from + n - skip >= self.cursor + 12 {
                  if !self.condition.wait(until: Date(timeIntervalSinceNow: 5)) {
                    throw Failure(status: -42)
                  }
                }
                if self.stopped { throw Failure(status: -43) }

              },
              onPacket: { [self] tick, n, sent in
                if n == 1 { self.firstPacket = sent }
                if tick == ticks[from] {
                  self.targetPacket = sent
                  self.packets = n
                }
              },
              stop: { _, n in
                return n >= limit - from + skip + 6
              }
            ) { [self] image, tick in
              guard let pos = positions[tick] else { throw Failure(status: -44) }
              if pos < from || pos >= limit { return }
              try condition.withLock {
                if stopped { return }
                let k = origin + pos
                guard k >= cursor, frames[k] == nil else { throw Failure(status: -45) }
                if k == 0 { ready = now() }
                FrameCounter.shared.change(1)
                frames[k] = image
                condition.broadcast()
              }
            }
          }
          base += ticks.count
        }
      } catch { condition.withLock { if !stopped { self.error = error } } }
    }
  }
  func pop() throws -> CVPixelBuffer {
    condition.lock()
    defer { condition.unlock() }
    while frames[cursor] == nil && !finished {
      if !condition.wait(until: Date(timeIntervalSinceNow: 6)) { throw Failure(status: -46) }
    }
    if let error { throw error }
    guard let frame = frames.removeValue(forKey: cursor) else { throw Failure(status: -47) }
    FrameCounter.shared.change(-1)
    cursor += 1
    condition.broadcast()
    return frame
  }
  func close() {
    condition.withLock {
      stopped = true
      FrameCounter.shared.change(-frames.count)
      frames.removeAll()
      condition.broadcast()
    }
    group.wait()
  }
}

let interval = 1000.0 / 60
func until(_ time: Double) {
  let delay = time - now()
  if delay > 0 { Thread.sleep(forTimeInterval: delay / 1000) }
}
func play(
  _ inputs: [Index], _ gpu: Renderer, _ count: Int, _ paced: Bool, _ label: String
) throws {
  let feeds = inputs.map { _ in Feed() }
  defer { feeds.forEach { $0.close() } }
  let begin = now()
  for (i, f) in feeds.enumerated() { f.start(inputs[i], count: count) }
  let lock = NSLock()
  var samples = [[Double]](repeating: [], count: count)
  var start = 0.0
  for n in 0..<count {
    try autoreleasepool {
      if paced && start > 0 { until(start + Double(n - 3) * interval) }
      let images = try feeds.map { try $0.pop() }
      if start == 0 { start = now() + 3 * interval }
      try gpu.draw(images) { t in lock.withLock { samples[n] = t.values } }
    }
  }
  try gpu.drain()
  let end = now()
  if paced { until(start + Double(count - 1) * interval) }
  emit([
    "case": label, "ids": inputs.map { $0.clip.id }, "count": count, "begin": begin, "start": start,
    "end": end, "paced": paced, "timings": samples,
  ])
}
func benchmarks(_ mode: String, _ indices: [String: Index], _ jobs: [Job], _ gpu: Renderer)
  async throws
{
  let main = indices["M4"]!
  let dual = [main, indices["M25"]!]
  let sampler = DispatchQueue(label: "MediaLab.MetalSampler")
  let timer = DispatchSource.makeTimerSource(queue: sampler)
  timer.setEventHandler {
    meter.sample("running")
    emit([
      "case": "gpu", "ms": now(), "active": gpu.active, "queued": FrameCounter.shared.held,
      "allocated": gpu.device.currentAllocatedSize,
    ])
  }
  timer.schedule(deadline: .now(), repeating: 1)
  timer.resume()
  defer {
    timer.cancel()
    sampler.sync {}
  }
  try play(dual, gpu, 12, false, "startup")
  if mode == "metal-soak" || mode == "metal-pair" {
    let inputs = mode == "metal-soak" ? [main] : dual
    let begin = now()
    repeat {
      try play(inputs, gpu, 3600, true, "loop")
      CVMetalTextureCacheFlush(gpu.cache, 0)
      meter.sample("drain")
      emit([
        "case": "empty", "active": gpu.active, "queued": FrameCounter.shared.held,
        "allocated": gpu.device.currentAllocatedSize,
      ])
    } while now() - begin < 600000
  } else if mode == "metal-speed" {
    let singles = jobs.filter { $0.id.hasPrefix("M") }.map { [indices[$0.id]!] }
    let pairs = ["M6", "M25", "M1"].map { [main, indices[$0]!] }
    for inputs in singles + pairs {
      let count = inputs.map { i in i.ticks.prefix { $0 - i.origin < 5 * Int64(i.scale) }.count }
        .min()!
      for _ in 1...3 { try play(inputs, gpu, count, false, "speed") }
      try play(inputs, gpu, 3600, true, "paced")
    }
  } else if mode == "metal-stress" {
    for _ in 1...3 {
      try play(
        [main], gpu, main.ticks.prefix { $0 - main.origin < 60 * Int64(main.scale) }.count, false,
        "minute")
      try play([main], gpu, main.ticks.count, false, "full")
    }
    for _ in 1...30 {
      try autoreleasepool { try play([main], Renderer(), 5, false, "cycle") }
      meter.sample("drain")
    }
    for _ in 1...10 {
      let f = Feed()
      f.start(main, count: 300)
      defer { f.close() }
      for _ in 0..<150 { try autoreleasepool { try gpu.draw([f.pop()]) { _ in } } }
      f.close()
      try gpu.drain()
      try play([main], gpu, 300, false, "retry")
      meter.sample("drain")
    }
    for _ in 1...3 {
      let seeks = jobs.first { $0.id == "M13" }!.random
      let side = indices["M13"]!
      let work = Task.detached { try play([main], gpu, 300, true, "mixed") }
      for tick in seeks {
        let f = Feed()
        defer { f.close() }
        let target = covering(side.ticks, side.origin + tick)
        f.start(side, count: 1, offset: side.ticks.firstIndex(of: target)!)
        let image = try f.pop()
        try gpu.draw([image]) { _ in }
        f.close()
        emit(["case": "seek", "pts": target, "wait": f.ready - f.request])
      }
      try await work.value
    }
  } else if mode.hasPrefix("metal-cut") {
    try cuts(mode, main, dual[1], gpu, jobs.first { $0.id == "M25" }!.random)

  } else {
    throw Failure(status: -50)
  }
}

func cutOffset(_ index: Index, _ tick: Int64) -> Int {
  index.ticks.firstIndex(of: covering(index.ticks, tick))!
}

// Keep the rendered first frame separate from the three rotating scratch targets.
func cuts(_ mode: String, _ main: Index, _ side: Index, _ gpu: Renderer, _ random: [Int64]) throws {
  let spec = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .rgba16Float, width: 3840, height: 2160, mipmapped: false)
  spec.usage = .renderTarget
  spec.storageMode = .private
  guard let pinned = gpu.device.makeTexture(descriptor: spec) else { throw Failure(status: -51) }
  let screening = mode == "metal-cut"
  let leads = screening ? [200, 300, 500, 800] : [Int(mode.dropFirst("metal-cut".count))!]
  let middle = cutOffset(side, side.middle)
  let offsets = random.map { cutOffset(side, side.origin + $0) }.filter {
    $0 + 61 <= side.ticks.count
  }
  guard !offsets.isEmpty else { throw Failure(status: -52) }
  for round in 0..<(screening ? 30 : 100) {
    for lead in leads {
      let offset = screening || round % 2 == 0 ? middle : offsets[(round / 2) % offsets.count]
      let a = Feed()
      let b = Feed()
      defer {
        a.close()
        b.close()
      }
      let begin = now()
      let start = begin + 50
      let cut = start + 1000
      let lock = NSLock()
      var primary = [[Double]](repeating: [], count: 60)
      var next = [[Double]](repeating: [], count: 61)
      let planned = cut - Double(lead)
      a.start(main, count: 60)
      var launched = false
      let cache = lead == 800
      let miss = cache && round % 3 == 2
      var invalidated = false
      var lookup = 0.0
      let stale = Feed()
      defer { stale.close() }
      for n in 0..<60 {
        let due = start + Double(n - 3) * interval
        if !launched && due >= planned {
          until(planned)
          if miss {
            stale.start(side, count: 61, offset: 0)
          } else {
            b.start(side, count: 61, offset: offset)
          }
          launched = true
        }
        if cache && lookup == 0 && due >= cut - 300 {
          until(cut - 300)
          lookup = now()
          if miss {
            _ = try stale.pop()
            stale.close()
            invalidated = true
            b.start(side, count: 61, offset: offset)
          }
        }
        until(due)
        try autoreleasepool {
          try gpu.draw([a.pop()]) { t in lock.withLock { primary[n] = t.values } }
        }
        if n == 59 { break }
        // Submit as soon as the correct frame is ready, without blocking the primary.
        if !cache || lookup > 0 {
          if b.condition.withLock({ b.frames[0] != nil }) {
            try autoreleasepool {
              try gpu.draw([b.pop()], target: pinned) { t in lock.withLock { next[0] = t.values } }
            }
          }
        }
      }
      let hit = cache && !miss && b.condition.withLock { b.ready > 0 && b.ready <= lookup }
      if b.cursor == 0 {
        try gpu.draw([b.pop()], target: pinned) { t in lock.withLock { next[0] = t.values } }
      }
      for n in 1...60 {
        until(cut + Double(n - 3) * interval)
        try autoreleasepool {
          try gpu.draw([b.pop()]) { t in lock.withLock { next[n] = t.values } }
        }
      }
      try gpu.drain()
      until(cut + 1000)
      a.close()
      b.close()
      emit(
        [
          "case": "cut", "lead": lead, "round": round, "start": start, "cut": cut,
          "planned": planned,
          "request": b.request, "setup": b.setup, "reader": b.reader, "firstPacket": b.firstPacket,
          "targetPacket": b.targetPacket,
          "packets": b.packets, "ready": b.ready, "tick": side.ticks[offset], "origin": side.origin,
          "lookup": lookup,
          "hit": hit, "invalidated": invalidated, "primary": primary, "next": next,
          "queued": FrameCounter.shared.held, "active": gpu.active,
        ] as Row)
    }
  }
}
