#include <metal_stdlib>
using namespace metal;

struct VOut {
    float4 position [[position]];
    float2 uv;
};

// Full-screen triangle; uv has v pointing down (matches texture rows).
vertex VOut fullscreenVertex(uint vid [[vertex_id]]) {
    const float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    VOut o;
    o.position = float4(pos[vid], 0.0, 1.0);
    o.uv = float2((pos[vid].x + 1.0) * 0.5, 1.0 - (pos[vid].y + 1.0) * 0.5);
    return o;
}

struct CompositeUniforms {
    float4 tanAndImage;   // tanX, tanY (half extents of this eye), imageW, imageH
    float4 intrinsics;    // fx, fy, cx, cy  (camera image pixels)
    float4 params;        // 1/passthroughZoom, passthroughOpacity, depthA, depthB
    float4 flags;         // depthMasking, unused, handLayer, hasDepth
    float4 extra;         // envDepthBias, eyeOffsetX, roomDepth, handDepth
    float4 rot0;          // camera <- render-head rotation (timewarp), columns
    float4 rot1;
    float4 rot2;
};

static inline float3 srgbToLinear(float3 c) {
    float3 lo = c / 12.92;
    float3 hi = pow((c + 0.055) / 1.055, 2.4);
    return select(hi, lo, c <= float3(0.04045f));
}

constant float4x4 ycbcrToRGB = float4x4(
    float4(+1.0000, +1.0000, +1.0000, +0.0000),
    float4(+0.0000, -0.3441, +1.7720, +0.0000),
    float4(+1.4020, -0.7141, +0.0000, +0.0000),
    float4(-0.7010, +0.5291, -0.8860, +1.0000));

static inline float3 cameraLinear(texture2d<float> camY, texture2d<float> camCbCr, sampler s, float2 cuv) {
    float y = camY.sample(s, cuv).r;
    float2 cbcr = camCbCr.sample(s, cuv).rg;
    return srgbToLinear(saturate((ycbcrToRGB * float4(y, cbcr, 1.0)).rgb));
}

// ---------------------------------------------------------------------------------------------
// Live depth, every camera frame: LiDAR is only 256x192, so it is upsampled to 640x480 with a
// joint-bilateral filter guided by the camera image. Depth edges snap to the edges you actually
// see (your fingers, a table edge) instead of 7-pixel-wide blocks. ARKit already registers the
// LiDAR map to the wide camera, so the LiDAR-to-camera offset is handled; the camera-to-eye offset
// is handled per pixel in the compositor below.
kernel void refineDepth(texture2d<float, access::read> lidar [[texture(0)]],
                        texture2d<float, access::read> conf [[texture(1)]],
                        texture2d<float, access::sample> camY [[texture(2)]],
                        texture2d<float, access::write> outD [[texture(3)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outD.get_width() || gid.y >= outD.get_height()) return;
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float2 osize = float2(outD.get_width(), outD.get_height());
    float2 uv = (float2(gid) + 0.5f) / osize;
    float2 lsize = float2(lidar.get_width(), lidar.get_height());
    float yc = camY.sample(lin, uv).r;
    float2 lp = uv * lsize - 0.5f;
    int2 base = int2(floor(lp + 0.5f));
    int2 lmax = int2(lsize) - 1;
    float wsum = 0.0f, dsum = 0.0f;
    float nearest = 1e6f;
    for (int dy = -2; dy <= 2; dy++) {
        for (int dx = -2; dx <= 2; dx++) {
            int2 q = clamp(base + int2(dx, dy), int2(0), lmax);
            float d = lidar.read(uint2(q)).r;
            if (!(d > 0.02f) || d > 20.0f) continue;
            float c = conf.read(uint2(q)).r * 255.0f;              // ARKit confidence 0 / 1 / 2
            float wc = c > 1.5f ? 1.0f : (c > 0.5f ? 0.35f : 0.04f);
            float2 quv = (float2(q) + 0.5f) / lsize;
            float yq = camY.sample(lin, quv).r;
            float2 off = float2(q) - lp;
            float ws = exp(-dot(off, off) * 0.45f);
            float dl = yq - yc;
            float wr = exp(-dl * dl * 160.0f);                     // ~0.08 luma sigma
            float w = ws * (wr + 0.02f) * wc;
            wsum += w;
            dsum += w * d;
            nearest = min(nearest, d);
        }
    }
    float d = wsum > 1e-5f ? dsum / wsum : (nearest < 1e5f ? nearest : 0.0f);
    outD.write(float4(d, 0, 0, 0), gid);
}

// Anything nearer than your tracked hand (+ a margin for fingers): the "hand layer".
static inline float nearMask(texture2d<float> refined, sampler s, float2 uv, float handDepth) {
    if (handDepth < 0.05f) return 0.0f;
    float d = refined.sample(s, uv).r;
    if (d < 0.02f) return 0.0f;
    return smoothstep(handDepth + 0.14f, handDepth + 0.06f, d);
}

// Camera passthrough + SceneKit layer, with live depth masking.
// In Cardboard mode each eye gets its own view of the room: the camera image is re-projected
// to the eye position, so real and virtual objects line up in stereo.
fragment float4 compositeFragment(VOut in [[stage_in]],
                                  texture2d<float> camY [[texture(0)]],
                                  texture2d<float> camCbCr [[texture(1)]],
                                  texture2d<float> virtualColor [[texture(2)]],
                                  depth2d<float> virtualDepth [[texture(3)]],
                                  texture2d<float> refined [[texture(4)]],
                                  constant CompositeUniforms &u [[buffer(0)]]) {
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    constexpr sampler pnt(address::clamp_to_edge, filter::nearest);

    float2 uv = in.uv;
    float2 t = float2((uv.x * 2.0 - 1.0) * u.tanAndImage.x, (1.0 - uv.y * 2.0) * u.tanAndImage.y);
    float2 imageSize = u.tanAndImage.zw;
    float4 K = u.intrinsics;
    float eyeX = u.extra.y;           // eye position relative to the camera (metres, camera x axis)
    bool hasDepth = u.flags.w > 0.5;
    bool layers = u.flags.z > 0.5 && hasDepth;
    float handDepth = u.extra.w;

    // Timewarp: rotate this eye's ray into the camera that captured the frame.
    float3x3 W = float3x3(u.rot0.xyz, u.rot1.xyz, u.rot2.xyz);
    float3 dir = W * float3(t.x, t.y, -1.0);
    float2 tc = dir.xy / max(-dir.z, 1e-3f);
    float3 eyeP = W * float3(eyeX, 0.0, u.rot0.w);   // this eye, in camera space (incl. eye depth)

    // Per-eye view, in two layers so nothing warps:
    //  - the room is shifted as one surface at its typical distance;
    //  - your hand (anything at hand distance, from live depth) is shifted by its own depth.
    float2 tcBg = tc, tcH = tc;
    float wHand = 0.0f;
    if (fabs(eyeX) > 1e-4f) {
        float zBg = max(u.extra.z, 0.3f);
        float3 Pb = eyeP + dir * (zBg / max(-dir.z, 1e-3f));
        tcBg = Pb.xy / max(-Pb.z, 1e-3f);
        tcH = tcBg;
        if (layers && handDepth > 0.05f) {
            float3 Ph = eyeP + dir * (handDepth / max(-dir.z, 1e-3f));
            tcH = Ph.xy / max(-Ph.z, 1e-3f);
            float2 huv = saturate(float2(K.z + K.x * tcH.x, K.w - K.y * tcH.y) / imageSize);
            wHand = nearMask(refined, lin, huv, handDepth);
            // Background the camera couldn't see behind your hand: take it from just beside the hand.
            float2 buv = saturate(float2(K.z + K.x * tcBg.x, K.w - K.y * tcBg.y) / imageSize);
            float bgIsHand = nearMask(refined, lin, buv, handDepth);
            if (bgIsHand > 0.01f) {
                float2 dirStep = tcBg - tcH;
                float len = length(dirStep);
                dirStep = (len > 1e-5f) ? dirStep / len : float2(sign(eyeX), 0.0);
                float shift = max(len * 1.5f, 0.01f);
                tcBg = tcBg + dirStep * shift * bgIsHand;
            }
        }
    }
    tc = (wHand > 0.5f) ? tcH : tcBg;

    float invZoom = u.params.x;
    float2 cuv = float2(K.z + K.x * tc.x * invZoom, K.w - K.y * tc.y * invZoom) / imageSize;
    float2 cuvBg = float2(K.z + K.x * tcBg.x * invZoom, K.w - K.y * tcBg.y * invZoom) / imageSize;
    float2 cuvH = float2(K.z + K.x * tcH.x * invZoom, K.w - K.y * tcH.y * invZoom) / imageSize;
    float inside = (cuv.x >= 0.0 && cuv.x <= 1.0 && cuv.y >= 0.0 && cuv.y <= 1.0) ? 1.0 : 0.0;

    float4 v = virtualColor.sample(lin, uv);

    // Camera: sharp normally, frosted (blurred) behind translucent glass panels.
    float3 cam;
    float lum = dot(v.rgb, float3(0.299, 0.587, 0.114)) / max(v.a, 1e-3f);
    if (v.a > 0.03f && v.a < 0.97f && lum > 0.25f) {
        float3 acc = float3(0.0);
        float r = 0.014f;
        for (int i = 0; i < 12; i++) {
            float ang = float(i) * 0.5235988f;
            float rr = (i % 2 == 0) ? r : r * 0.5f;
            acc += cameraLinear(camY, camCbCr, lin, cuv + float2(cos(ang), sin(ang) * 1.33f) * rr);
        }
        cam = acc / 12.0f;
    } else if (wHand > 0.001f && wHand < 0.999f) {
        cam = mix(cameraLinear(camY, camCbCr, lin, cuvBg), cameraLinear(camY, camCbCr, lin, cuvH), wHand);
    } else {
        cam = cameraLinear(camY, camCbCr, lin, cuv);
    }
    cam *= inside;

    // ---- Depth masking ----
    // Take the virtual surface point seen by this eye, move it into the camera (eye-to-camera
    // offset), and compare it with the live depth the camera sees there. Real things in front of
    // it (your hand, a chair, a wall) cut it out with a soft edge.
    float occ = 0.0f;
    if (u.flags.x > 0.5f && hasDepth && v.a > 0.002f) {
        float vz = virtualDepth.sample(pnt, uv);
        float den = vz - u.params.z;
        float vd = (fabs(den) < 1e-7f) ? 1e6f : u.params.w / den;
        if (vd > 0.0f && vz < 0.999999f && vd < 1e5f) {
            float3 Pv = eyeP + dir * vd;                       // virtual point, camera space
            float zc = -Pv.z;
            if (zc > 0.05f) {
                float2 puv = float2(K.z + K.x * Pv.x / zc, K.w - K.y * Pv.y / zc) / imageSize;
                if (all(puv >= 0.0f) && all(puv <= 1.0f)) {
                    float sd = refined.sample(lin, puv).r;
                    if (sd > 0.02f) {
                        float bias = u.extra.x;
                        occ = smoothstep(bias - 0.015f, bias + 0.035f, zc - sd);
                    }
                }
            }
        } else if (layers) {
            // Depth-less layers (shadows on the room): hidden where your hand covers them.
            occ = wHand;
        }
    }
    float keep = 1.0 - occ;
    float a = v.a * keep;
    float camVisible = max(u.params.y, occ);
    float3 rgb = cam * camVisible * (1.0 - a) + v.rgb * keep;
    return float4(rgb, 1.0);
}

struct DistortUniforms {
    float4 lens;   // lensCentreX(px), lensCentreY(px), metresPerPixel, screenToLens(m)
    float4 k;      // k1, k2, eyeTanX, eyeTanY
};

// Cardboard barrel pre-distortion: the lens' pincushion turns it back into a straight image.
fragment float4 distortFragment(VOut in [[stage_in]],
                                texture2d<float> eye [[texture(0)]],
                                constant DistortUniforms &u [[buffer(0)]]) {
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    float2 p = in.position.xy;
    float2 t = (p - u.lens.xy) * u.lens.z / u.lens.w;   // tangent units, y down
    float r2 = dot(t, t);
    float f = 1.0 + u.k.x * r2 + u.k.y * r2 * r2;
    float2 td = t * f;
    float2 uv = float2(td.x / u.k.z * 0.5 + 0.5, td.y / u.k.w * 0.5 + 0.5);
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) { return float4(0.0, 0.0, 0.0, 1.0); }
    float2 e = min(uv, 1.0 - uv);
    float vignette = saturate(min(e.x, e.y) * 25.0);
    float3 c = eye.sample(lin, uv).rgb * vignette;
    return float4(c, 1.0);
}
