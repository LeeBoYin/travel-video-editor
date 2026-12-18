#include <metal_stdlib>
using namespace metal;

kernel void unpack(texture2d<float, access::read> y, texture2d<float, access::read> uv,
                   device ushort *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
    uint w = y.get_width(), n = w * y.get_height();
    out[p.y*w+p.x] = ushort(round(y.read(p).r*65535.f)) >> 6;
    if (p.x < w/2 && p.y < y.get_height()/2) {
        ushort2 c = ushort2(round(uv.read(p).rg*65535.f)) >> 6;
        uint i = n+p.y*(w/2)+p.x;
        out[i] = c.x;
        out[i+n/4] = c.y;
    }
}

vertex float4 triangle(uint i [[vertex_id]]) {
    return float4(i == 1 ? 3.f : -1.f, i == 2 ? 3.f : -1.f, 0, 1);
}

// Sample both planes at output resolution. No display color transform here.
fragment half4 mixPlanes(float4 pos [[position]], texture2d<float> y, texture2d<float> uv,
                         texture2d<float> y2, texture2d<float> uv2,
                         constant float &weight [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 p = pos.xy / float2(3840,2160);
    float3 a = float3(y.sample(s,p).r, uv.sample(s,p).rg);
    if (weight > 0) {
        float3 b = float3(y2.sample(s,p).r, uv2.sample(s,p).rg);
        a = mix(a,b,weight);
    }
    return half4(half3(a),1);
}
