//!DESC legacy image statistics
//!REDUCE
//!BIND HOOKED
//!COMPUTE 64 32
//!STORE partials 64
// Reduce locally first: just one atomic update per channel per 64 x 32 region.
const BIG = 3.0e38;

// By bits: a compiler may take x == x as always true.
fn finite(v: vec4<f32>) -> vec4<bool> {
    let exponent = bitcast<vec4<u32>>(v) & vec4<u32>(0x7f800000u);
    return exponent != vec4<u32>(0x7f800000u);
}

var<workgroup> lo_s: array<vec4<f32>, 128>;
var<workgroup> hi_s: array<vec4<f32>, 128>;
var<workgroup> sum_s: array<vec4<f32>, 128>;
var<workgroup> n_s: array<vec4<f32>, 128>;

// Folds the workgroup's 128 into index 0. Every invocation calls it.
fn fold(li: u32, lo: vec4<f32>, hi: vec4<f32>, sum: vec4<f32>, n: vec4<f32>) {
    lo_s[li] = lo;
    hi_s[li] = hi;
    sum_s[li] = sum;
    n_s[li] = n;
    workgroupBarrier();
    for (var s = 64u; s > 0u; s >>= 1u) {
        if (li < s) {
            lo_s[li] = min(lo_s[li], lo_s[li + s]);
            hi_s[li] = max(hi_s[li], hi_s[li + s]);
            sum_s[li] = sum_s[li] + sum_s[li + s];
            n_s[li] = n_s[li] + n_s[li + s];
        }
        workgroupBarrier();
    }
}

var<immediate> hook: HookInfo;
@group(0) @binding(0) var src: texture_2d<f32>;
@group(0) @binding(1) var<storage, read_write> partials: array<atomic<u32>, 16>;

@compute @workgroup_size(16, 8)
fn main(
    @builtin(workgroup_id) group: vec3<u32>,
    @builtin(local_invocation_id) local: vec3<u32>,
    @builtin(local_invocation_index) li: u32,
) {
    var lo = vec4<f32>(BIG);
    var hi = vec4<f32>(-BIG);
    var sum = vec4<f32>(0.0);
    var n = vec4<f32>(0.0);
    let origin = group.xy * vec2<u32>(64u, 32u) + local.xy * 4u;
    for (var y = 0u; y < 4u; y++) {
        for (var x = 0u; x < 4u; x++) {
            let p = origin + vec2<u32>(x, y);
            if (all(p + vec2<u32>(hook.origin) < vec2<u32>(hook.page_size))) {
                // NaN and infinities, which an HDR image can hold, are left out.
                let c = textureLoad(src, p, 0);
                let ok = finite(c);
                lo = min(lo, select(vec4<f32>(BIG), c, ok));
                hi = max(hi, select(vec4<f32>(-BIG), c, ok));
                sum += select(vec4<f32>(0.0), c, ok);
                n += select(vec4<f32>(0.0), vec4<f32>(1.0), ok);
            }
        }
    }
    fold(li, lo, hi, sum, n);
    if (li == 0u) {
        for (var c = 0u; c < 4u; c++) {
            if (n_s[0][c] == 0.0) { continue; }
            // Buffers start at zero. Reverse the ordering for the minimum.
            atomicMax(&partials[c], ~float_to_ordered(lo_s[0][c]));
            atomicMax(&partials[4u + c], float_to_ordered(hi_s[0][c]));
            atomicAdd(&partials[8u + c], u32(n_s[0][c]));
            var old = atomicLoad(&partials[12u + c]);
            loop {
                let total = bitcast<f32>(old) + sum_s[0][c];
                let result = atomicCompareExchangeWeak(&partials[12u + c], old, bitcast<u32>(total));
                if (result.exchanged) { break; }
                old = result.old_value;
            }
        }
    }
}

//!DESC finish legacy image statistics
//!ONCE
//!STORE legacyStats 48
@group(0) @binding(0) var<storage, read> partials: array<u32, 16>;
@group(0) @binding(1) var<storage, read_write> legacyStats: array<vec4<f32>, 3>;

@compute @workgroup_size(1)
fn main() {
    for (var c = 0u; c < 4u; c++) {
        let count = partials[8u + c];
        if (count == 0u) {
            legacyStats[0][c] = 0.0;
            legacyStats[1][c] = 1.0;
            legacyStats[2][c] = 0.5;
        } else {
            legacyStats[0][c] = ordered_to_float(~partials[c]);
            legacyStats[1][c] = ordered_to_float(partials[4u + c]);
            legacyStats[2][c] = bitcast<f32>(partials[12u + c]) / f32(count);
        }
    }
}
