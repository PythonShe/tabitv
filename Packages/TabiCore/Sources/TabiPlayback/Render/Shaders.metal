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

// MARK: Following motion

struct FollowParams {
    uint keep;        // lines that were sent
    float good, bad;  // mean error of a match that is taken whole, and of one that is not taken
};

constexpr sampler pixel_sampler(filter::linear, address::clamp_to_edge, coord::pixel);

static inline float4 cubic(float t) {
    return float4(((-0.5 * t + 1) * t - 0.5) * t, (1.5 * t - 2.5) * t * t + 1, ((-1.5 * t + 2) * t + 0.5) * t, (0.5 * t - 0.5) * t * t);
}

/// Sharper than the sampler's straight lines, which would soften a picture
/// more each time it is moved.
static float2 moved(texture2d<float, access::sample> t, float2 at) {
    float2 q = at - 0.5, b = floor(q), f = q - b;
    int2 limit = int2(t.get_width(), t.get_height()) - 1;
    float4 wx = cubic(f.x), wy = cubic(f.y);
    float2 sum = 0;
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 4; i++)
            sum += wx[i] * wy[j] * t.read(uint2(clamp(int2(b) + int2(i - 1, j - 1), int2(0), limit))).rg;
    return sum;
}

/// Mean error of a vector around a pixel, on lines that were really sent.
static float mismatch(texture2d<float, access::sample> current, texture2d<float, access::sample> other, int2 g, float2 v) {
    int2 limit = int2(current.get_width(), current.get_height()) - 1;
    float sum = 0;
    for (int j = -3; j <= 3; j += 2)
        for (int i = -4; i <= 4; i += 2) {
            int2 q = clamp(g + int2(i, j), int2(0), limit);
            sum += abs(current.read(uint2(q)).r - other.sample(pixel_sampler, float2(q) + 0.5 + v).r);
        }
    return sum / 20;
}

/// The same right beside the pixel. A snowflake or a clear logo is lost in the
/// wider mean, and moving it with its surroundings would leave a comb.
static float close_mismatch(texture2d<float, access::sample> current, texture2d<float, access::sample> other, int2 g, float2 v) {
    int2 limit = int2(current.get_width(), current.get_height()) - 1;
    float worst = 0;
    for (int j = -1; j <= 1; j += 2) {
        float sum = 0;
        for (int i = -1; i <= 1; i++) {
            int2 q = clamp(g + int2(i, j), int2(0), limit);
            sum += abs(current.read(uint2(q)).r - other.sample(pixel_sampler, float2(q) + 0.5 + v).r);
        }
        worst = max(worst, sum / 3);
    }
    return worst;
}

/// The estimator answers in steps of a few pixels for blocks of 16, which
/// blurs what moves by anything else. This finds the rest, down to a quarter
/// pixel, for blocks of 8.
kernel void refine_vectors(texture2d<float, access::sample> current [[texture(0)]],
                           texture2d<float, access::sample> other [[texture(1)]],
                           texture2d<float, access::read> coarse [[texture(2)]],
                           texture2d<float, access::write> fine [[texture(3)]],
                           constant FollowParams &p [[buffer(0)]],
                           uint2 g [[thread_position_in_grid]]) {
    int2 limit = int2(current.get_width(), current.get_height()) - 1;
    int2 origin = int2(g) * 8 + int2(-4, -2 + int(p.keep));
    float own[48];
    float2 place[48];
    for (int i = 0; i < 48; i++) {
        int2 q = clamp(origin + int2(i % 8, i / 8) * 2, int2(0, p.keep), limit);
        own[i] = current.read(uint2(q)).r;
        place[i] = float2(q) + 0.5;
    }
    auto error = [&](float2 v) {
        float sum = 0;
        for (int i = 0; i < 48; i++) sum += abs(own[i] - other.sample(pixel_sampler, place[i] + v).r);
        return sum / 48;
    };
    float2 best = 0;
    float least = error(0);
    int2 block = int2(g / 2), last = int2(coarse.get_width(), coarse.get_height()) - 1;
    for (int k = 0; k < 9 && least > 0.5 / 255; k++) {
        float2 v = coarse.read(uint2(clamp(block + int2(k % 3, k / 3) - 1, int2(0), last))).rg;
        float e = error(v) + 0.1 / 255;
        if (e < least) { least = e; best = v; }
    }
    for (float step = 2; step >= 0.25 && least > 0.5 / 255; step *= 0.5) {
        const float2 ways[8] = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}};
        float2 centre = best;
        for (int k = 0; k < 8; k++) {
            float e = error(centre + ways[k] * step);
            if (e < least) { least = e; best = centre + ways[k] * step; }
        }
    }
    fine.write(float4(best, 0, 1), g);
}

/// Replaces the interpolated lines with what the pictures before and after
/// show in that place, as far as a vector explains the lines around them.
kernel void follow_motion(texture2d<float, access::sample> previous [[texture(0)]],
                          texture2d<float, access::sample> current [[texture(1)]],
                          texture2d<float, access::sample> next [[texture(2)]],
                          texture2d<float, access::read> back [[texture(3)]],
                          texture2d<float, access::read> ahead [[texture(4)]],
                          texture2d<float, access::write> output [[texture(5)]],
                          constant FollowParams &p [[buffer(0)]],
                          uint2 g [[thread_position_in_grid]]) {
    float plain = current.read(g).r;
    if ((g.y & 1) == p.keep) {
        output.write(float4(plain, 0, 0, 1), g);
        return;
    }
    // The four nearest blocks may each know the way.
    int2 block = int2(floor((float2(g) + 0.5) / 8 - 0.5)), last = int2(back.get_width(), back.get_height()) - 1;
    float2 best[2];
    float error[2];
    for (int d = 0; d < 2; d++) {
        best[d] = 0;
        error[d] = d == 0 ? mismatch(current, previous, int2(g), 0) : mismatch(current, next, int2(g), 0);
        for (int k = 0; k < 4 && error[d] > 1.0 / 255; k++) {
            uint2 at = uint2(clamp(block + int2(k & 1, k >> 1), int2(0), last));
            float2 v = d == 0 ? back.read(at).rg : ahead.read(at).rg;
            float e = (d == 0 ? mismatch(current, previous, int2(g), v) : mismatch(current, next, int2(g), v)) + 0.3 / 255;
            if (e < error[d]) {
                error[d] = e;
                best[d] = v;
            }
        }
    }
    error[0] = max(error[0], close_mismatch(current, previous, int2(g), best[0]));
    error[1] = max(error[1], close_mismatch(current, next, int2(g), best[1]));
    float a = moved(previous, float2(g) + 0.5 + best[0]).r, z = moved(next, float2(g) + 0.5 + best[1]).r;
    // A vector of whole line pairs lands on lines the other field sent. In
    // between there is only what was interpolated there.
    float2 sent = abs(fract(float2(best[0].y, best[1].y) * 0.5) - 0.5) * 2;
    float2 trust = 1 / (float2(error[0], error[1]) + 0.5 / 255);
    trust *= trust * (0.15 + sent);
    float found = dot(float2(a, z), trust) / (trust.x + trust.y);
    float doubt = dot(float2(error[0], error[1]), trust) / (trust.x + trust.y) + abs(a - z) * 0.25;
    float amount = (1 - smoothstep(p.good, p.bad, doubt)) * saturate(0.1 + 1.2 * max(sent.x, sent.y));
    output.write(float4(saturate(mix(plain, found, amount)), 0, 0, 1), g);
}

// MARK: Around the scaler

struct Tiles {
    int2 count, step, size;  // in pixels of the texture at hand
    float2 overlap;          // of enlarged pixels
};

kernel void cut_tile(texture2d<float, access::read> source [[texture(0)]],
                     texture2d<float, access::write> tile [[texture(1)]],
                     constant int2 &origin [[buffer(0)]],
                     uint2 g [[thread_position_in_grid]]) {
    int2 limit = int2(source.get_width(), source.get_height()) - 1;
    tile.write(source.read(uint2(min(int2(g) + origin, limit))), g);
}

/// Joins the enlarged tiles. Each fades into the next one over the middle of
/// what they share; its outermost pixels, made without knowing what follows,
/// are not used.
///
/// The scaler also draws rings around captions and dots along their edges, and
/// goes beyond the brightness of anything near, which flickers. A part of
/// plain interpolation and a limit bring it closer to the original.
kernel void join_tiles(array<texture2d<float, access::read>, 6> tiles [[texture(0)]],
                       texture2d<float, access::read> source [[texture(6)]],
                       texture2d<float, access::write> output [[texture(7)]],
                       constant Tiles &t [[buffer(0)]],
                       uint2 g [[thread_position_in_grid]]) {
    float sum = 0, total = 0;
    for (int j = 0; j < t.count.y; j++)
        for (int i = 0; i < t.count.x; i++) {
            int2 at = int2(g) - int2(i, j) * t.step;
            if (any(at < 0) || any(at >= t.size)) continue;
            float2 low = (float2(at) + 0.5 - t.overlap * 0.25) / (t.overlap * 0.5);
            float2 high = (float2(t.size - at) - 0.5 - t.overlap * 0.25) / (t.overlap * 0.5);
            float2 share = saturate(select(low, 1, int2(i, j) == 0)) * saturate(select(high, 1, int2(i, j) == t.count - 1));
            float w = share.x * share.y;
            if (w <= 0) continue;
            sum += w * tiles[j * t.count.x + i].read(uint2(at)).r;
            total += w;
        }
    float2 size = float2(source.get_width(), source.get_height());
    float2 place = (float2(g) + 0.5) / float2(output.get_width(), output.get_height()) * size - 0.5;
    int2 at = int2(floor(place)), limit = int2(size) - 1;
    float4 wx = cubic(fract(place.x)), wy = cubic(fract(place.y));
    float low = 1, high = 0, plain = 0;
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 4; i++) {
            float v = source.read(uint2(clamp(at + int2(i, j) - 1, int2(0), limit))).r;
            plain += wx[i] * wy[j] * v;
            low = min(low, v);
            high = max(high, v);
        }
    float room = 0.05 * (high - low);
    output.write(float4(clamp(mix(sum / total, plain, 0.25), low - room, high + room), 0, 0, 1), g);
}

/// The scaler washes strong colours out, so they come from the source.
kernel void keep_colour(texture2d<float, access::sample> source [[texture(0)]],
                        texture2d<float, access::write> output [[texture(1)]],
                        uint2 g [[thread_position_in_grid]]) {
    float2 scale = float2(source.get_width(), source.get_height()) / float2(output.get_width(), output.get_height());
    // Colour sits on the left one of its two pixels, a quarter of its own
    // width beside its middle.
    float2 at = float2((float(g.x) + 0.25) * scale.x + 0.25, (float(g.y) + 0.5) * scale.y);
    output.write(float4(saturate(moved(source, at)), 0, 1), g);
}

// MARK: Pictures in between

kernel void shrink_luma(texture2d<float, access::sample> luma [[texture(0)]],
                        texture2d<float, access::write> small [[texture(1)]],
                        uint2 g [[thread_position_in_grid]]) {
    float2 step = float2(luma.get_width(), luma.get_height()) / float2(small.get_width(), small.get_height());
    float sum = 0;
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 4; i++) sum += luma.sample(pixel_sampler, (float2(g) + (float2(i, j) + 0.5) / 4) * step).r;
    small.write(float4(sum / 16), g);
}

struct Change {
    atomic_uint difference;
    atomic_uint replaced;
    atomic_uint before[32];
    atomic_uint after[32];
};

kernel void compare_pictures(texture2d<float, access::read> a [[texture(0)]],
                             texture2d<float, access::read> b [[texture(1)]],
                             device Change &change [[buffer(0)]],
                             uint2 g [[thread_position_in_grid]]) {
    int2 limit = int2(a.get_width(), a.get_height()) - 1;
    float one = a.read(g).r, two = b.read(g).r;
    // A pan moves things a little, a cut replaces them.
    float least = 1;
    for (int j = -2; j <= 2; j++)
        for (int i = -2; i <= 2; i++) least = min(least, abs(one - b.read(uint2(clamp(int2(g) + int2(i, j), int2(0), limit))).r));
    atomic_fetch_add_explicit(&change.difference, uint(abs(one - two) * 1023), memory_order_relaxed);
    atomic_fetch_add_explicit(&change.replaced, uint(least * 1023), memory_order_relaxed);
    atomic_fetch_add_explicit(&change.before[min(31u, uint(one * 32))], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&change.after[min(31u, uint(two * 32))], 1, memory_order_relaxed);
}

struct VideoColor {
    float red, blue;  // their part of the brightness
    float chroma;     // range of the colour planes against that of the luma
    float unit;       // from a sample to its code of 255
};

kernel void video_to_rgb(texture2d<float, access::sample> luma [[texture(0)]],
                         texture2d<float, access::sample> chroma [[texture(1)]],
                         texture2d<float, access::write> rgb [[texture(2)]],
                         constant VideoColor &p [[buffer(0)]],
                         uint2 g [[thread_position_in_grid]]) {
    float2 scale = float2(luma.get_width(), luma.get_height()) / float2(rgb.get_width(), rgb.get_height());
    float2 at = (float2(g) + 0.5) * scale;
    float y = moved(luma, at).r * p.unit;
    // Colour sits on the left one of its two pixels.
    float2 c = (chroma.sample(pixel_sampler, float2((at.x + 0.5) * 0.5, at.y * 0.5)).rg * p.unit - 128.0 / 255) * p.chroma * 2;
    float r = y + c.y * (1 - p.red), b = y + c.x * (1 - p.blue);
    float green = (y - p.red * r - p.blue * b) / (1 - p.red - p.blue);
    rgb.write(float4(r, green, b, 1), g);
}

/// Runs once for each pixel of the colour, which has four of the luma.
kernel void rgb_to_video(texture2d<float, access::read> rgb [[texture(0)]],
                         texture2d<float, access::write> luma [[texture(1)]],
                         texture2d<float, access::write> chroma [[texture(2)]],
                         constant VideoColor &p [[buffer(0)]],
                         uint2 g [[thread_position_in_grid]]) {
    float3 weights = float3(p.red, 1 - p.red - p.blue, p.blue);
    int last = int(rgb.get_width()) - 1;
    float2 sum = 0;
    for (uint j = 0; j < 2; j++)
        for (int i = -1; i <= 1; i++) {
            int x = int(g.x) * 2 + i;
            float3 c = rgb.read(uint2(clamp(x, 0, last), g.y * 2 + j)).rgb;
            float y = dot(c, weights);
            sum += (i == 0 ? 0.25 : 0.125) * float2((c.b - y) / (1 - p.blue), (c.r - y) / (1 - p.red));
            if (i >= 0) luma.write(float4(saturate(y / p.unit)), uint2(x, g.y * 2 + j));
        }
    chroma.write(float4(saturate((sum / (2 * p.chroma) + 128.0 / 255) / p.unit), 0, 1), g);
}

struct MendParams {
    float phase;
    uint useFirst;
};

static inline float brightness(float4 c) { return dot(c.rgb, float3(0.2126, 0.7152, 0.0722)); }

/// How far each block of 8x8 of a made picture is from what either original
/// shows at the ends of its way, and whether the block stands still.
kernel void judge_made(texture2d<float, access::sample> first [[texture(0)]],
                       texture2d<float, access::sample> second [[texture(1)]],
                       texture2d<float, access::sample> made [[texture(2)]],
                       texture2d<float, access::sample> ahead [[texture(3)]],
                       texture2d<float, access::sample> back [[texture(4)]],
                       texture2d<float, access::write> doubts [[texture(5)]],
                       constant MendParams &p [[buffer(0)]],
                       uint2 g [[thread_position_in_grid]]) {
    // The vectors come at a quarter of the size, in their own pixels.
    float2 toFlow = float2(ahead.get_width(), ahead.get_height()) / float2(first.get_width(), first.get_height());
    float2 length = 1 / toFlow;
    float bad = 0, still = 0, mean = 0, square = 0, t = p.phase;
    for (int j = 0; j < 4; j++)
        for (int i = 0; i < 4; i++) {
            float2 at = float2(g) * 8 + float2(i, j) * 2 + 1;
            float2 f = ahead.sample(pixel_sampler, at * toFlow).rg * length;
            f = ahead.sample(pixel_sampler, (at - t * f) * toFlow).rg * length;
            float2 k = back.sample(pixel_sampler, at * toFlow).rg * length;
            k = back.sample(pixel_sampler, (at - (1 - t) * k) * toFlow).rg * length;
            float own = brightness(made.sample(pixel_sampler, at));
            float4 there = float4(brightness(first.sample(pixel_sampler, at - t * f)), brightness(second.sample(pixel_sampler, at + (1 - t) * f)),
                                  brightness(first.sample(pixel_sampler, at + t * k)), brightness(second.sample(pixel_sampler, at - (1 - t) * k)));
            float4 off = abs(there - own);
            bad += min(min(off.x, off.y), min(off.z, off.w));
            still += abs(brightness(first.sample(pixel_sampler, at)) - brightness(second.sample(pixel_sampler, at)));
            mean += own;
            square += own * own;
        }
    mean /= 16;
    float spread = sqrt(max(0.0, square / 16 - mean * mean));
    doubts.write(float4(bad / 16 / (0.04 + 0.5 * spread), still / 16, 0, 1), g);
}

/// A caption that appears is explained in some blocks and not in others. Where
/// doubts crowd they spread to what else changed nearby, so that all of the
/// caption comes from the same original.
kernel void spread_doubts(texture2d<float, access::read> doubts [[texture(0)]],
                          texture2d<float, access::write> wider [[texture(1)]],
                          uint2 g [[thread_position_in_grid]]) {
    int2 last = int2(doubts.get_width(), doubts.get_height()) - 1;
    float2 own = doubts.read(g).rg;
    if (own.x < 2 && own.y > 0.03) {
        int crowd = 0;
        for (int j = -2; j <= 2; j++)
            for (int i = -2; i <= 2; i++) crowd += doubts.read(uint2(clamp(int2(g) + int2(i, j), int2(0), last))).r >= 2;
        if (crowd >= 5) own.x = 2;
    }
    wider.write(float4(own, 0, 1), g);
}

kernel void mend_made(texture2d<float, access::read> first [[texture(0)]],
                      texture2d<float, access::read> second [[texture(1)]],
                      texture2d<float, access::read> made [[texture(2)]],
                      texture2d<float, access::read> doubts [[texture(3)]],
                      texture2d<float, access::write> output [[texture(4)]],
                      constant MendParams &p [[buffer(0)]],
                      uint2 g [[thread_position_in_grid]]) {
    int2 block = int2(g / 8), last = int2(doubts.get_width(), doubts.get_height()) - 1;
    // One block further, so that no torn rim is left around a caption.
    float2 worst = 0;
    for (int j = -1; j <= 1; j++)
        for (int i = -1; i <= 1; i++) worst = max(worst, doubts.read(uint2(clamp(block + int2(i, j), int2(0), last))).rg);
    float3 a = first.read(g).rgb, b = second.read(g).rgb;
    float3 rgb = mix(made.read(g).rgb, p.useFirst ? a : b, smoothstep(1.0, 2.0, worst.x));
    // What stands still keeps the sharpness of the originals.
    rgb = mix(mix(a, b, p.phase), rgb, smoothstep(0.004, 0.010, worst.y));
    output.write(float4(rgb, 1), g);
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

/// One direction of the final resize. Two passes of 6 pixels cost a third of
/// one pass of 36.
template <typename F>
static inline float3 resampled(float position, float scale, F pixel) {
    scale = min(scale, 1.0);
    float base = floor(position);
    int radius = int(clamp(ceil(3.0 / scale), 3.0, 16.0));
    float3 sum = 0, low = 1e9, high = -1e9;
    float total = 0;
    for (int i = 1 - radius; i <= radius; i++) {
        float w = lanczos((base + i - position) * scale, 3);
        if (w == 0) continue;
        float3 s = pixel(int(base) + i);
        sum += s * w;
        total += w;
        if (i == 0 || i == 1) { low = min(low, s); high = max(high, s); }
    }
    float3 out = sum / total;
    // Ringing around captions is worse than a slightly softer edge.
    return scale >= 1 ? mix(out, clamp(out, low, high), 0.7) : out;
}

kernel void resize_rows(texture2d<float, access::read> source [[texture(0)]],
                        texture2d<float, access::write> output [[texture(1)]],
                        uint2 g [[thread_position_in_grid]]) {
    float scale = float(output.get_width()) / source.get_width();
    int last = int(source.get_width()) - 1;
    float3 rgb = resampled((float(g.x) + 0.5) / scale - 0.5, scale, [&](int x) { return source.read(uint2(clamp(x, 0, last), g.y)).rgb; });
    output.write(float4(rgb, 1), g);
}

struct PresentParams {
    float height;  // of the target
    float ditherAmount;
    uint frameIndex;
};

/// The picture already has the width of the target.
fragment float4 present_fragment(VertexOut in [[stage_in]],
                                 texture2d<float, access::read> picture [[texture(0)]],
                                 constant PresentParams &p [[buffer(0)]]) {
    uint x = uint(in.position.x);
    int last = int(picture.get_height()) - 1;
    float scale = p.height / picture.get_height();
    float3 rgb = scale == 1 ? picture.read(uint2(in.position.xy)).rgb
        : resampled(in.position.y / scale - 0.5, scale, [&](int y) { return picture.read(uint2(x, clamp(y, 0, last))).rgb; });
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
