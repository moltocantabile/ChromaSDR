import simd

package enum SpectrumShaders {
    package static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 viewport;
        float tunedOffset;
        uint drawsGrid;
        uint dark;
        uint newestRow;
        uint rowCount;
    };
    struct DisplayParams {
        float startDB;
        float rangeDB;
        float viewportStart;
        float viewportWidth;
        float traceHeight;
    };
    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut gridVertex(uint id [[vertex_id]]) {
        float2 corners[6] = {float2(-1,-1), float2(1,-1), float2(-1,1), float2(-1,1), float2(1,-1), float2(1,1)};
        VertexOut out;
        out.position = float4(corners[id], 0, 1);
        out.uv = corners[id] * float2(0.5, -0.5) + 0.5;
        return out;
    }

    float scaledPower(float db, constant DisplayParams &p) {
        return isfinite(db) ? saturate((db - p.startDB) / p.rangeDB) : 0.0;
    }

    fragment float4 spectrumFragment(VertexOut in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                                     constant DisplayParams &p [[buffer(1)]],
                                     texture2d<float, access::read> history [[texture(0)]]) {
        float2 uv = in.uv;
        float3 color = u.dark ? float3(0.035, 0.045, 0.055) : float3(0.975, 0.98, 0.985);
        if (uv.y < p.traceHeight) {
            if (u.drawsGrid != 0) {
                float2 coords = uv * float2(10.0, 4.0 / p.traceHeight);
                float2 distance = abs(fract(coords + 0.5) - 0.5) / max(fwidth(coords), float2(0.0001));
                color += (u.dark ? 0.085 : -0.085) * (1.0 - min(min(distance.x, distance.y), 1.0));
            }
        } else {
            float y = (uv.y - p.traceHeight) / (1.0 - p.traceHeight);
            uint age = uint(y * min(float(history.get_height()), u.viewport.y * (1.0 - p.traceHeight)));
            color = u.dark ? float3(0.025, 0.055, 0.09) : float3(0.94, 0.96, 1.0);
            if (age < u.rowCount) {
                uint row = (u.newestRow + history.get_height() - age) % history.get_height();
                // Peak-reduce all FFT bins under the pixel. Nearest sampling loses narrow signals.
                uint width = history.get_width();
                float footprint = p.viewportWidth * width / u.viewport.x;
                float x = (p.viewportStart + uv.x * p.viewportWidth - 0.5) * width + float(width / 2);
                float low = footprint <= 1.0 ? ceil(x - 0.5) : ceil(x - footprint * 0.5);
                uint first = uint(clamp(low, 0.0, float(width - 1)));
                uint last = footprint <= 1.0 ? first + 1 : min(width, uint(ceil(x + footprint * 0.5)));
                float t = 0.0;
                for (uint i = first; i < last; ++i) {
                    t = max(t, scaledPower(history.read(uint2(i, row)).r, p));
                }
                float3 warm = u.dark ? float3(0.12, 0.48, 0.55) : float3(0.15, 0.62, 0.75);
                float3 hot = u.dark ? float3(1.0, 0.76, 0.25) : float3(0.90, 0.42, 0.12);
                color = t < 0.62 ? mix(color, warm, t / 0.62) : mix(warm, hot, (t - 0.62) / 0.38);
            }
        }
        if (u.drawsGrid && abs(uv.x - u.tunedOffset) * u.viewport.x < 1.0) {
            color = u.dark ? float3(0.22, 0.82, 0.72) : float3(0.0, 0.58, 0.50);
        }
        return float4(color, 1.0);
    }

    vertex VertexOut traceVertex(uint id [[vertex_id]], constant Uniforms &u [[buffer(0)]],
                                 constant uint &fill [[buffer(1)]], constant DisplayParams &p [[buffer(2)]],
                                 texture2d<float, access::read> history [[texture(0)]]) {
        uint index = fill ? id / 2 : id;
        uint width = history.get_width();
        float normalized = 0.5 + (float(index) - float(width / 2)) / width;
        float x = (normalized - p.viewportStart) / p.viewportWidth;
        float db = history.read(uint2(index, u.newestRow)).r;
        float power = (fill && (id % 2 == 0)) ? 0.0 : scaledPower(db, p);
        VertexOut out;
        out.position = float4(x * 2.0 - 1.0, 1.0 - (1.0 - power) * p.traceHeight * 2.0, 0, 1);
        out.uv = float2(power, float(fill));
        return out;
    }

    fragment float4 traceFragment(VertexOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        float3 low = u.dark ? float3(0.04, 0.11, 0.12) : float3(0.94, 0.98, 0.97);
        float3 high = u.dark ? float3(0.04, 0.39, 0.36) : float3(0.52, 0.86, 0.79);
        float3 trace = u.dark ? float3(0.20, 0.95, 0.72) : float3(0.0, 0.57, 0.43);
        return float4(in.uv.y > 0.5 ? mix(low, high, in.uv.x) : trace, 1.0);
    }
    """
}
