import { compareReadback, summarize } from '../../core/color/probe'

// One visible 4:2:0 scanline, with native chroma resolution and no normalization.
export function integerUpload(row: number[][]) {
  const gl = document.createElement('canvas').getContext('webgl2')
  if (!gl) throw new Error('WebGL2 unavailable')
  const width = row.length
  const program = gl.createProgram()!
  const fb = gl.createFramebuffer()
  const textures = Array.from({length:4}, () => gl.createTexture())
  try {
    if (!gl.getExtension('EXT_color_buffer_float')) throw new Error('Float target unavailable')
    const debug = gl.getExtension('WEBGL_debug_renderer_info')
    const gpu = debug ? gl.getParameter(debug.UNMASKED_RENDERER_WEBGL) : null
    const sources = [
      [gl.VERTEX_SHADER, `void main(){
        vec2 p=vec2((gl_VertexID<<1)&2,gl_VertexID&2);
        gl_Position=vec4(p*2.-1.,0.,1.);
      }`],
      [gl.FRAGMENT_SHADER, `precision highp float;
        uniform highp usampler2D Y,U,V;
        out vec4 pixel;
        void main(){
          ivec2 p=ivec2(int(gl_FragCoord.x),0);
          pixel=vec4(float(texelFetch(Y,p,0).r),float(texelFetch(U,p/2,0).r),
                     float(texelFetch(V,p/2,0).r),1.);
        }`],
    ] as const
    for (const [type, source] of sources) {
      const shader = gl.createShader(type)!
      gl.shaderSource(shader, '#version 300 es\n' + source)
      gl.compileShader(shader)
      gl.attachShader(program, shader)
      gl.deleteShader(shader)
    }
    gl.linkProgram(program)
    if (!gl.getProgramParameter(program,gl.LINK_STATUS)) throw new Error('Shader link failed')
    gl.useProgram(program)
    gl.bindFramebuffer(gl.FRAMEBUFFER, fb)
    gl.bindTexture(gl.TEXTURE_2D, textures[3]!)
    gl.texStorage2D(gl.TEXTURE_2D, 1, gl.RGBA32F, width, 1)
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, textures[3]!, 0)
    if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) throw new Error('Incomplete target')
    gl.viewport(0,0,width,1)
    gl.disable(gl.DITHER)
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1)
    const planes = [0,1,2].map(c => Uint16Array.from(
      { length: c ? Math.ceil(width/2) : width }, (_, x) => row[c ? 2*x : x]![c]!))
    const start = performance.now()
    planes.forEach((plane, c) => {
      gl.activeTexture(gl.TEXTURE0 + c)
      gl.bindTexture(gl.TEXTURE_2D, textures[c]!)
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
      gl.texImage2D(gl.TEXTURE_2D,0,gl.R16UI,plane.length,1,0,gl.RED_INTEGER,gl.UNSIGNED_SHORT,plane)
      gl.uniform1i(gl.getUniformLocation(program,'YUV'[c]!), c)
    })
    const uploadMs = performance.now() - start
    gl.drawArrays(gl.TRIANGLES, 0, 3)
    const pixels = new Float32Array(width*4)
    gl.readPixels(0,0,width,1,gl.RGBA,gl.FLOAT,pixels)
    if (gl.getError() || gl.isContextLost()) throw new Error('Readback failed')
    const levels = summarize(row).levels
    return { gpu, uploadMs, levels, texture:'R16UI', readback:'RGBA32F', ...compareReadback(row,pixels) }
  } finally {
    textures.forEach(texture => gl.deleteTexture(texture))
    gl.deleteFramebuffer(fb)
    gl.deleteProgram(program)
    gl.getExtension('WEBGL_lose_context')?.loseContext()
  }
}
