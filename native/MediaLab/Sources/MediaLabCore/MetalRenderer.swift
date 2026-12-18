import CoreVideo
import Foundation
import Metal

struct Timing {
  let submit, start, end, callback: Double
  var values: [Double] { [submit, start, end, callback] }
}

final class Renderer {
  let device: MTLDevice, queue: MTLCommandQueue, cache: CVMetalTextureCache
  let unpack: MTLComputePipelineState, pipeline: MTLRenderPipelineState
  let outputs: [MTLTexture]
  private let lock = NSLock(), slots = DispatchSemaphore(value: 3), group = DispatchGroup()
  private var pending = 0, next = 0, failed = false
  var active: Int { lock.withLock { pending } }
  init() throws {
    guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else {
      throw Failure(status: -30)
    }
    device = d
    queue = q
    var c: CVMetalTextureCache?
    try check(CVMetalTextureCacheCreate(nil, nil, d, nil, &c))
    cache = c!
    let url = Bundle.module.url(forResource: "Lab", withExtension: "metal")!
    let lib = try d.makeLibrary(source: String(contentsOf: url), options: nil)
    unpack = try d.makeComputePipelineState(function: lib.makeFunction(name: "unpack")!)
    let desc = MTLRenderPipelineDescriptor()
    desc.vertexFunction = lib.makeFunction(name: "triangle")
    desc.fragmentFunction = lib.makeFunction(name: "mixPlanes")
    desc.colorAttachments[0].pixelFormat = .rgba16Float
    pipeline = try d.makeRenderPipelineState(descriptor: desc)
    let spec = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba16Float, width: 3840, height: 2160, mipmapped: false)
    spec.usage = .renderTarget
    spec.storageMode = .private
    outputs = try (0..<3).map { _ in
      guard let t = d.makeTexture(descriptor: spec) else { throw Failure(status: -31) }
      return t
    }
  }
  func planes(_ pixel: CVPixelBuffer) throws -> [CVMetalTexture] {
    guard CVPixelBufferGetIOSurface(pixel) != nil, CVPixelBufferGetPlaneCount(pixel) == 2 else {
      throw Failure(status: -32)
    }
    return try [MTLPixelFormat.r16Unorm, .rg16Unorm].enumerated().map { i, format in
      var t: CVMetalTexture?
      try check(
        CVMetalTextureCacheCreateTextureFromImage(
          nil, cache, pixel, nil, format, CVPixelBufferGetWidthOfPlane(pixel, i),
          CVPixelBufferGetHeightOfPlane(pixel, i), i, &t))
      guard let t, CVMetalTextureGetTexture(t) != nil else { throw Failure(status: -33) }
      return t
    }
  }
  func verify(_ pixel: CVPixelBuffer, _ url: URL) throws {
    let textures = try planes(pixel)
    defer { withExtendedLifetime(textures) {} }
    let w = CVPixelBufferGetWidth(pixel)
    let h = CVPixelBufferGetHeight(pixel)
    guard let buf = device.makeBuffer(length: w * h * 3, options: .storageModeShared),
      let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder()
    else { throw Failure(status: -34) }
    enc.setComputePipelineState(unpack)
    for (i, t) in textures.enumerated() { enc.setTexture(CVMetalTextureGetTexture(t), index: i) }
    enc.setBuffer(buf, offset: 0, index: 0)
    enc.dispatchThreads(
      MTLSize(width: w, height: h, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    enc.endEncoding()
    cmd.commit()
    cmd.waitUntilCompleted()
    guard cmd.status == .completed else { throw Failure(status: -35) }
    try Data(bytesNoCopy: buf.contents(), count: w * h * 3, deallocator: .none).write(
      to: url, options: .withoutOverwriting)
    withExtendedLifetime(buf) {}
  }
  func draw(_ images: [CVPixelBuffer], target: MTLTexture? = nil, done: @escaping (Timing) -> Void)
    throws
  {
    guard slots.wait(timeout: .now() + 5) == .success else { throw Failure(status: -36) }
    var committed = false
    defer { if !committed { slots.signal() } }
    let textures = try images.flatMap(planes)
    let pass = MTLRenderPassDescriptor()
    let index = lock.withLock { () -> Int in
      defer { next = (next + 1) % 3 }
      return next
    }
    pass.colorAttachments[0].texture = target ?? outputs[index]
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let cmd = queue.makeCommandBuffer(),
      let enc = cmd.makeRenderCommandEncoder(descriptor: pass)
    else { throw Failure(status: -37) }
    enc.setRenderPipelineState(pipeline)
    for i in 0..<4 {
      enc.setFragmentTexture(CVMetalTextureGetTexture(textures[i % textures.count]), index: i)
    }
    var weight: Float = images.count == 2 ? 0.5 : 0
    enc.setFragmentBytes(&weight, length: 4, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    group.enter()
    lock.withLock { pending += 1 }
    let submit = now()
    cmd.addCompletedHandler { [self] c in
      let t = Timing(
        submit: submit, start: c.gpuStartTime * 1000, end: c.gpuEndTime * 1000, callback: now())
      withExtendedLifetime((images, textures)) {}
      done(t)
      lock.withLock {
        if c.status != .completed || t.start <= 0 || t.end < t.start { failed = true }
        pending -= 1
      }
      slots.signal()
      group.leave()
    }
    committed = true
    cmd.commit()
  }
  func drain() throws {
    guard group.wait(timeout: .now() + 10) == .success, !lock.withLock({ failed }) else {
      throw Failure(status: -38)
    }
  }
}
