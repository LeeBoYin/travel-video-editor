import { summarize } from '../../core/color/probe'

// Identity shader samples one physical row, without interpolation or display conversion.
export function probeUpload(frame: VideoFrame, y: number) {
  const context = document.createElement('canvas').getContext('webgl2')
  if (!context) throw new Error('WebGL2 unavailable')
  const gl = context
  const debug = gl.getExtension('WEBGL_debug_renderer_info')
  const gpu = debug ? gl.getParameter(debug.UNMASKED_RENDERER_WEBGL) : null
  const float = !!gl.getExtension('EXT_color_buffer_float')
  const program = gl.createProgram()!
  const fb = gl.createFramebuffer()
  const target = gl.createTexture()
  const width = frame.visibleRect!.width
  function check() {
    const error = gl.getError()
    if (error || gl.isContextLost()) throw new Error('GL ' + error)
  }
  function attach(type: number, source: string) {
    const shader = gl.createShader(type)!
    gl.shaderSource(shader, '#version 300 es\n' + source)
    gl.compileShader(shader)
    gl.attachShader(program, shader)
    gl.deleteShader(shader)
  }
  function upload(half: boolean) {
    const texture = gl.createTexture()
    const format = half ? 'RGBA16F' : 'RGBA8'
    try {
      gl.bindTexture(gl.TEXTURE_2D, texture)
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
      gl.pixelStorei(gl.UNPACK_COLORSPACE_CONVERSION_WEBGL, gl.NONE)
      gl.texImage2D(gl.TEXTURE_2D, 0, gl[format], gl.RGBA, half ? gl.HALF_FLOAT : gl.UNSIGNED_BYTE, frame)
      check()
      gl.drawArrays(gl.TRIANGLES, 0, 3)
      const pixels = float ? new Float32Array(width*4) : new Uint8Array(width*4)
      gl.readPixels(0, 0, width, 1, gl.RGBA, float ? gl.FLOAT : gl.UNSIGNED_BYTE, pixels)
      check()
      const row = Array.from({ length: width }, (_, x) =>
        [0,1,2].map(c => pixels[x*4+c]! / (float ? 1 : 255)))
      return { format, ...summarize(row) }
    } catch (e) {
      const code = gl.getError()
      return { format, error: e instanceof Error && /^GL \d+$/.test(e.message) ? e.message : 'upload failed ' + code }
    } finally { gl.deleteTexture(texture) }
  }
  try {
    attach(gl.VERTEX_SHADER, `void main(){
      vec2 p=vec2((gl_VertexID<<1)&2,gl_VertexID&2);
      gl_Position=vec4(p*2.-1.,0.,1.);
    }`)
    attach(gl.FRAGMENT_SHADER, `precision highp float;
      uniform highp sampler2D tex;
      uniform int line;
      out vec4 pixel;
      void main(){ pixel=texelFetch(tex,ivec2(int(gl_FragCoord.x),line),0); }`)
    gl.linkProgram(program)
    if (!gl.getProgramParameter(program,gl.LINK_STATUS)) throw new Error('shader link failed')
    gl.useProgram(program)
    gl.uniform1i(gl.getUniformLocation(program,'line'), y)
    gl.bindFramebuffer(gl.FRAMEBUFFER, fb)
    gl.bindTexture(gl.TEXTURE_2D, target)
    gl.texStorage2D(gl.TEXTURE_2D, 1, float ? gl.RGBA32F : gl.RGBA8, width, 1)
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, target, 0)
    if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) throw new Error('incomplete framebuffer')
    gl.viewport(0,0,width,1)
    gl.disable(gl.DITHER)
    check()
    return { gpu, readback: float ? 'RGBA32F' : 'RGBA8', unpack: 'NONE', textures: [upload(true), upload(false)] }
  } finally {
    gl.deleteTexture(target)
    gl.deleteFramebuffer(fb)
    gl.deleteProgram(program)
    gl.getExtension('WEBGL_lose_context')?.loseContext()
  }
}
