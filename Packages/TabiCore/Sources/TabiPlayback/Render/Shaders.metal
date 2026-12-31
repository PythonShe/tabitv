#include <metal_stdlib>
using namespace metal;

// MARK: Field analysis

struct CombResult {
    atomic_uint maxCurrent;   // most combed 16x16 block when weaving the frame as it is
    atomic_uint maxPrevious;  // same, taking the second field from the previous frame
    atomic_uint sumCurrent;
    atomic_uint sumPrevious;
    atomic_uint maxRepeat;    // most changed block between this first field and the previous one
};

struct FieldParams {
    uint firstParity;  // 0 when the top field comes first
    uint keepParity;   // lines copied as they are
    uint mode;         // 0 interpolate, 1 weave this frame, 2 weave with the previous second field
    uint repair;       // the woven picture has an interlaced overlay
};

static inline float line(texture2d<float, access::read> t, int x, int y) {
    int h = int(t.get_height()), w = int(t.get_width());
    // Mirror inside the same field so that parity never flips at an edge.
    if (y < 0) y = -y;
    if (y >= h) y = 2 * (h - 1) - y;
    return t.read(uint2(clamp(x, 0, w - 1), y)).r;
}

// Combing leaves every other line brighter or darker than both neighbours.
static inline bool is_combed(float a, float b, float c, float d, float e) {
    const float t = 10.0 / 255.0;
    float up = c - b, down = c - d;
    if (!((up > t && down > t) || (up < -t && down < -t))) return false;
    return abs(a + 4 * c + e - 3 * (b + d)) > 6 * t;
}

kernel void analyze_fields(texture2d<float, access::read> current [[texture(0)]],
                           texture2d<float, access::read> previous [[texture(1)]],
                           device CombResult &result [[buffer(0)]],
                           constant FieldParams &p [[buffer(1)]],
                           threadgroup atomic_uint *counts [[threadgroup(0)]],
                           uint2 g [[thread_position_in_grid]],
                           uint2 l [[thread_position_in_threadgroup]],
                           uint li [[thread_index_in_threadgroup]]) {
    if (li < 3) atomic_store_explicit(&counts[li], 0, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    int x = int(g.x), y = int(g.y);
    int h = int(current.get_height());
    if (y >= 2 && y < h - 2 && x < int(current.get_width())) {
        float own[5], other[5];
        for (int i = -2; i <= 2; i++) {
            own[i + 2] = line(current, x, y + i);
            other[i + 2] = line(previous, x, y + i);
        }
        if (is_combed(own[0], own[1], own[2], own[3], own[4]))
            atomic_fetch_add_explicit(&counts[0], 1, memory_order_relaxed);
        // Lines of the second field come from the previous frame.
        bool second = (uint(y) & 1) != p.firstParity;
        float v[5];
        for (int i = 0; i < 5; i++) v[i] = (((i & 1) == 0) == second) ? other[i] : own[i];
        if (is_combed(v[0], v[1], v[2], v[3], v[4]))
            atomic_fetch_add_explicit(&counts[1], 1, memory_order_relaxed);
        if (!second && abs(own[2] - other[2]) > 12.0 / 255.0)
            atomic_fetch_add_explicit(&counts[2], 1, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (li == 0) {
        uint c = atomic_load_explicit(&counts[0], memory_order_relaxed);
        uint q = atomic_load_explicit(&counts[1], memory_order_relaxed);
        uint r = atomic_load_explicit(&counts[2], memory_order_relaxed);
        atomic_fetch_max_explicit(&result.maxCurrent, c, memory_order_relaxed);
        atomic_fetch_max_explicit(&result.maxPrevious, q, memory_order_relaxed);
        atomic_fetch_add_explicit(&result.sumCurrent, c, memory_order_relaxed);
        atomic_fetch_add_explicit(&result.sumPrevious, q, memory_order_relaxed);
        atomic_fetch_max_explicit(&result.maxRepeat, r, memory_order_relaxed);
    }
}

// MARK: Deinterlacing

template <typename T>
static inline T row(texture2d<float, access::read> t, int x, int y);
template <>
inline float2 row<float2>(texture2d<float, access::read> t, int x, int y) {
    int h = int(t.get_height()), w = int(t.get_width());
    if (y < 0) y = -y;
    if (y >= h) y = 2 * (h - 1) - y;
    return t.read(uint2(clamp(x, 0, w - 1), y)).rg;
}

/// Motion-adaptive interpolation of the missing lines, with the filter
/// weights the BBC published for its three-field deinterlacer. Still areas
/// keep full detail from the neighbouring fields; moving ones are rebuilt
/// from the lines above and below.
kernel void deinterlace(texture2d<float, access::read> previous [[texture(0)]],
                        texture2d<float, access::read> current [[texture(1)]],
                        texture2d<float, access::read> next [[texture(2)]],
                        texture2d<float, access::write> output [[texture(3)]],
                        constant FieldParams &p [[buffer(1)]],
                        uint2 g [[thread_position_in_grid]]) {
    int x = int(g.x), y = int(g.y);
    uint parity = uint(y) & 1;

    if (p.mode != 0) {
        bool second = parity != p.firstParity;
        bool usePrevious = p.mode == 2;
        float2 v[5];
        for (int i = -2; i <= 2; i++) {
            bool s = ((i & 1) == 0) == second;
            v[i + 2] = s && usePrevious ? row<float2>(previous, x, y + i) : row<float2>(current, x, y + i);
        }
        float2 o = v[2];
        // Overlays such as scrolling captions stay interlaced on top of
        // film; repair just those pixels.
        if (p.repair && second && is_combed(v[0].r, v[1].r, v[2].r, v[3].r, v[4].r)) o = (v[1] + v[3]) * 0.5;
        output.write(float4(o, 0, 1), g);
        return;
    }

    if (parity == p.keepParity) {
        output.write(float4(row<float2>(current, x, y), 0, 1), g);
        return;
    }

    bool isFirst = p.keepParity == p.firstParity;
#define BEFORE(dy) (isFirst ? row<float2>(previous, x, y + (dy)) : row<float2>(current, x, y + (dy)))
#define AFTER(dy) (isFirst ? row<float2>(current, x, y + (dy)) : row<float2>(next, x, y + (dy)))
    float2 above = row<float2>(current, x, y - 1), below = row<float2>(current, x, y + 1);
    float2 b0 = BEFORE(0), a0 = AFTER(0);
    float2 still = (b0 + a0) * 0.5;
    float2 change0 = abs(b0 - a0);
    float2 change1 = (abs(row<float2>(previous, x, y - 1) - above) + abs(row<float2>(previous, x, y + 1) - below)) * 0.5;
    float2 change2 = (abs(row<float2>(next, x, y - 1) - above) + abs(row<float2>(next, x, y + 1) - below)) * 0.5;
    float2 diff = max(change0 * 0.5, max(change1, change2));
    // Nothing changed, so the neighbouring fields hold the real line.
    bool2 isQuiet = diff < 0.99 / 255.0;

    float2 b2u = BEFORE(-2), a2u = AFTER(-2), b2d = BEFORE(2), a2d = AFTER(2);
    float2 up = (b2u + a2u) * 0.5 - above, down = (b2d + a2d) * 0.5 - below;
    float2 dc = still - above, de = still - below;
    float2 high = max(max(de, dc), min(up, down));
    float2 low = min(min(de, dc), max(up, down));
    diff = max(diff, max(low, -high));

    float2 far = row<float2>(current, x, y - 3) + row<float2>(current, x, y + 3);
    float2 spatial = (5077.0 * (above + below) - 981.0 * far) / 8192.0;
    float2 temporal = ((5570.0 * (b0 + a0) - 3801.0 * (b2u + a2u + b2d + a2d)
                        + 1016.0 * (BEFORE(-4) + AFTER(-4) + BEFORE(4) + AFTER(4))) * 0.25
                       + 4309.0 * (above + below) - 213.0 * far) / 8192.0;
#undef BEFORE
#undef AFTER
    float2 value = select(spatial, temporal, abs(above - below) > change0);
    value = select(clamp(value, still - diff, still + diff), still, isQuiet);
    output.write(float4(saturate(value), 0, 1), g);
}

// MARK: Presentation

struct ColorParams {
    float4x4 toRGB;       // Y'CbCr with offset removed in column 3
    float2 chromaOffset;  // moves chroma from its broadcast position to the pixel centre
    float deband;         // the largest step taken for a band, 0 to leave them
    float shoulder;       // 0 cuts off what is brighter than white, 1 fits it in
    uint frameIndex;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut quad_vertex(uint id [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    // rect: x, y, width, height in clip space, origin top left.
    float2 c = float2(id & 1, id >> 1);
    VertexOut o;
    o.position = float4(rect.x + c.x * rect.z, rect.y - c.y * rect.w, 0, 1);
    o.uv = c;
    return o;
}

constexpr sampler smooth_sampler(filter::linear, address::clamp_to_edge);

static inline float noise(uint2 g, uint k) {
    uint n = g.x * 1973u + g.y * 9277u + k * 26699u;
    n = (n << 13) ^ n;
    return float((n * (n * n * 15731u + 789221u) + 1376312589u) & 0xffffffu) / 16777216.0;
}

/// Eight bits and a coder turn a soft gradient into bands. Where the points
/// of a ring around a pixel all lie within a step of it, their mean is closer
/// to the gradient than the pixel. The rings differ from pixel to pixel, so
/// that no pattern of their own shows.
template <typename T, typename S>
static inline T without_bands(texture2d<float, access::sample> t, S pick, T c, float2 uv, float2 pixel, uint2 g, constant ColorParams &p) {
    for (uint i = 1; i <= 3; i++) {
        float radius = noise(g, i + p.frameIndex * 7) * 12.0 * i;
        float angle = noise(g, i + 50 + p.frameIndex * 7) * M_PI_F * 0.5;
        float2 a = radius * float2(cos(angle), sin(angle)), b = float2(-a.y, a.x);
        T s0 = pick(t.sample(smooth_sampler, uv + a * pixel)), s1 = pick(t.sample(smooth_sampler, uv - a * pixel));
        T s2 = pick(t.sample(smooth_sampler, uv + b * pixel)), s3 = pick(t.sample(smooth_sampler, uv - b * pixel));
        T mean = (s0 + s1 + s2 + s3) * 0.25;
        T spread = max(max(abs(s0 - c), abs(s1 - c)), max(abs(s2 - c), abs(s3 - c)));
        float limit = p.deband / i;
        c = select(c, mean, spread < limit * 1.5 && abs(mean - c) < limit);
    }
    return c;
}

/// Broadcasts go 9 percent beyond white. The whole range fits below white
/// again by bending its top; the colour keeps its hue.
static inline float3 with_shoulder(float3 rgb, float amount) {
    const float knee = 0.9, top = 1.09, slope = (top - knee) / (1 - knee);
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    if (peak <= knee) return rgb;
    float t = min((peak - knee) / (top - knee), 1.0);
    float bent = knee + (1 - knee) * t * slope / (1 + (slope - 1) * t);
    return rgb * mix(1.0, bent / peak, amount);
}

kernel void convert_color(texture2d<float, access::sample> luma [[texture(0)]],
                          texture2d<float, access::sample> chroma [[texture(1)]],
                          texture2d<float, access::write> output [[texture(2)]],
                          constant ColorParams &p [[buffer(0)]],
                          device atomic_uint &beyondWhite [[buffer(1)]],
                          uint2 g [[thread_position_in_grid]]) {
    float2 pixel = 1 / float2(output.get_width(), output.get_height());
    float2 uv = (float2(g) + 0.5) * pixel;
    float y = luma.sample(smooth_sampler, uv).r;
    float2 c = chroma.sample(smooth_sampler, uv + p.chromaOffset).rg;
    // The clearest of a few pixels is enough to know whether a stream does it.
    if ((g.x & 7) == 0 && (g.y & 7) == 0 && (p.toRGB * float4(y, 128.0 / 255, 128.0 / 255, 1)).g > 1.02)
        atomic_fetch_add_explicit(&beyondWhite, 1, memory_order_relaxed);
    if (p.deband > 0) {
        y = without_bands(luma, [](float4 s) { return s.r; }, y, uv, pixel, g, p);
        c = without_bands(chroma, [](float4 s) { return s.rg; }, c, uv + p.chromaOffset, pixel, g, p);
    }
    float3 rgb = (p.toRGB * float4(y, c, 1)).rgb;
    if (p.shoulder > 0) rgb = with_shoulder(rgb, p.shoulder);
    output.write(float4(saturate(rgb), 1), g);
}

// Lanczos weights computed per pixel; `scale` below 1 widens the kernel so
// that shrinking to a small window does not shimmer.
static inline float lanczos(float x, float support) {
    x = abs(x);
    if (x < 1e-4) return 1;
    if (x >= support) return 0;
    float px = M_PI_F * x;
    return support * sin(px) * sin(px / support) / (px * px);
}

struct PresentParams {
    float2 sourceSize;
    float2 targetSize;
    uint filterMode;  // 0 the picture already has the target size, 1 resample
    float ditherAmount;
    uint frameIndex;
};

fragment float4 present_fragment(VertexOut in [[stage_in]],
                                 texture2d<float> picture [[texture(0)]],
                                 constant PresentParams &p [[buffer(0)]]) {
    float3 rgb;
    if (p.filterMode == 0) {
        rgb = picture.sample(smooth_sampler, in.uv).rgb;
    } else {
        float2 scale = min(p.targetSize / p.sourceSize, 1.0);
        float2 position = in.uv * p.sourceSize - 0.5;
        float2 base = floor(position);
        int2 radius = int2(clamp(ceil(3.0 / scale), 3.0, 8.0));
        float3 sum = 0;
        float total = 0;
        float3 low = 1e9, high = -1e9;
        for (int j = 1 - radius.y; j <= radius.y; j++) {
            float wy = lanczos((base.y + j - position.y) * scale.y, 3);
            if (wy == 0) continue;
            for (int i = 1 - radius.x; i <= radius.x; i++) {
                float w = wy * lanczos((base.x + i - position.x) * scale.x, 3);
                if (w == 0) continue;
                int2 at = clamp(int2(base) + int2(i, j), int2(0), int2(p.sourceSize) - 1);
                float3 s = picture.read(uint2(at)).rgb;
                sum += s * w;
                total += w;
                if (i >= 0 && i <= 1 && j >= 0 && j <= 1) { low = min(low, s); high = max(high, s); }
            }
        }
        rgb = sum / total;
        // Ringing around captions is worse than a slightly softer edge.
        if (all(scale >= 1.0)) rgb = mix(rgb, clamp(rgb, low, high), 0.7);
    }
    // A pinch of noise hides the rounding to the ten bits of the layer.
    float2 seed = in.position.xy + float(p.frameIndex % 64) * 5.588238;
    float n = fract(52.9829189 * fract(dot(seed, float2(0.06711056, 0.00583715))));
    rgb += (n - 0.5) * p.ditherAmount;
    return float4(rgb, 1);
}

fragment float4 overlay_fragment(VertexOut in [[stage_in]], texture2d<float> image [[texture(0)]],
                                 constant float &white [[buffer(0)]]) {
    float4 c = image.sample(smooth_sampler, in.uv);
    return float4(c.rgb * white, c.a);
}
