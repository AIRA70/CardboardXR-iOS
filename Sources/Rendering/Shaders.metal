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
    float4 flags;         // personOcclusion, envOcclusion, hasSegmentation, hasSceneDepth
    float4 extra;         // envDepthBias, eyeOffsetX, roomDepth, handDepth
    float4 rot0;          // camera <- render-head rotation (timewarp), columns; rot0.w = eye depth offset
    float4 rot1;
    float4 rot2;
};

struct GlassUniforms {
    float4x4 headToPanel;   // head space -> panel local (metres, panel in z = 0)
    float4 panel;           // halfW, halfH, cornerRadius, enabled
    float4 handle;          // grab bar: cx, cy, halfW, halfH
    float4 info;            // itemCount, hoverIndex, 0, 0
    float4 items[48];       // cx, cy, halfW, halfH (panel local)
    float4 tints[48];       // rgb, amount
};

static inline float sdRoundBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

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

// ARKit's people mask is only 256x192: blur it a little and use a smooth threshold so hand edges
// are soft instead of blocky.
static inline float softSeg(texture2d<float> seg, sampler s, float2 uv) {
    float2 texel = 1.0f / float2(seg.get_width(), seg.get_height());
    float acc = 0.0f;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            acc += seg.sample(s, uv + float2(x, y) * texel * 1.25f).r;
        }
    }
    return smoothstep(0.3f, 0.7f, acc / 9.0f);
}

// Camera passthrough + SceneKit layer, with LiDAR / people occlusion.
// In Cardboard mode each eye gets its own view of the room: the camera image is re-projected
// to the eye position using LiDAR depth, so real and virtual objects line up in stereo.
fragment float4 compositeFragment(VOut in [[stage_in]],
                                  texture2d<float> camY [[texture(0)]],
                                  texture2d<float> camCbCr [[texture(1)]],
                                  texture2d<float> virtualColor [[texture(2)]],
                                  depth2d<float> virtualDepth [[texture(3)]],
                                  texture2d<float> segmentation [[texture(4)]],
                                  texture2d<float> personDepth [[texture(5)]],
                                  texture2d<float> sceneDepth [[texture(6)]],
                                  texture2d<float> uiColor [[texture(7)]],
                                  constant CompositeUniforms &u [[buffer(0)]],
                                  constant GlassUniforms &g [[buffer(1)]]) {
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    constexpr sampler pnt(address::clamp_to_edge, filter::nearest);

    float2 uv = in.uv;
    float2 t = float2((uv.x * 2.0 - 1.0) * u.tanAndImage.x, (1.0 - uv.y * 2.0) * u.tanAndImage.y);
    float2 imageSize = u.tanAndImage.zw;
    float4 K = u.intrinsics;
    float eyeX = u.extra.y;           // eye position relative to the camera (metres, camera x axis)
    bool hasDepth = u.flags.w > 0.5;

    // Timewarp: rotate this eye's ray into the camera that captured the frame (the camera runs at
    // 60 Hz, the display at 120 Hz, and the head pose is predicted to the moment of display).
    float3x3 W = float3x3(u.rot0.xyz, u.rot1.xyz, u.rot2.xyz);
    float3 dir = W * float3(t.x, t.y, -1.0);
    float2 tc = dir.xy / max(-dir.z, 1e-3f);

    // Per-eye view, in two layers so nothing warps:
    //  - the room is shifted as one surface at its typical distance (no per-pixel stretching);
    //  - your hand/body is shifted by its own depth and blended in with a soft edge.
    float2 tcBg = tc, tcH = tc;
    float wHand = 0.0f;
    bool hasPeople = u.flags.z > 0.5;
    if (fabs(eyeX) > 1e-4f) {
        float3 eyeP = W * float3(eyeX, 0.0, 0.0);
        float zBg = max(u.extra.z, 0.3f);
        float3 Pb = eyeP + dir * (zBg / max(-dir.z, 1e-3f));
        tcBg = Pb.xy / max(-Pb.z, 1e-3f);
        tcH = tcBg;
        float zHand = u.extra.w;
        if (hasPeople && zHand > 0.05f) {
            float3 Ph = eyeP + dir * (zHand / max(-dir.z, 1e-3f));
            tcH = Ph.xy / max(-Ph.z, 1e-3f);
            float2 huv = saturate(float2(K.z + K.x * tcH.x, K.w - K.y * tcH.y) / imageSize);
            wHand = softSeg(segmentation, lin, huv);
            // Background the camera couldn't see behind your hand: take it from just beside the hand.
            float2 buv = saturate(float2(K.z + K.x * tcBg.x, K.w - K.y * tcBg.y) / imageSize);
            float bgIsHand = softSeg(segmentation, lin, buv);
            if (bgIsHand > 0.01f) {
                float2 dirStep = tcBg - tcH;
                float len = length(dirStep);
                dirStep = (len > 1e-5f) ? dirStep / len : float2(sign(eyeX), 0.0);
                float shift = max(len * 1.5f, 0.01f);
                tcBg = tcBg + dirStep * shift * bgIsHand;
            }
        }
    } else if (hasPeople) {
        float2 huv = saturate(float2(K.z + K.x * tc.x, K.w - K.y * tc.y) / imageSize);
        wHand = softSeg(segmentation, lin, huv);
    }
    tc = (wHand > 0.5f) ? tcH : tcBg;

    // True-scale camera coordinates (for occlusion) and displayed (optionally magnified) ones.
    float invZoom = u.params.x;
    float2 cuv1 = float2(K.z + K.x * tc.x, K.w - K.y * tc.y) / imageSize;
    float2 cuv = float2(K.z + K.x * tc.x * invZoom, K.w - K.y * tc.y * invZoom) / imageSize;
    float2 cuvBg = float2(K.z + K.x * tcBg.x * invZoom, K.w - K.y * tcBg.y * invZoom) / imageSize;
    float2 cuvH = float2(K.z + K.x * tcH.x * invZoom, K.w - K.y * tcH.y * invZoom) / imageSize;
    float inside = (cuv.x >= 0.0 && cuv.x <= 1.0 && cuv.y >= 0.0 && cuv.y <= 1.0) ? 1.0 : 0.0;
    float inside1 = (cuv1.x >= 0.0 && cuv1.x <= 1.0 && cuv1.y >= 0.0 && cuv1.y <= 1.0) ? 1.0 : 0.0;

    // Virtual layer (premultiplied, linear because the target is sRGB).
    float4 v = virtualColor.sample(lin, uv);

    // Camera: sharp normally, frosted (blurred) behind translucent glass panels.
    float3 cam;
    // (Only bright translucent surfaces are glass; dark ones are shadows and stay sharp.)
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

    float vz = virtualDepth.sample(pnt, uv);
    float den = vz - u.params.z;
    float vd = (fabs(den) < 1e-7f) ? 1e6f : u.params.w / den;
    if (vd <= 0.0f || vz >= 0.999999f) { vd = 1e6f; }

    // Occlusion, per point: take the 3D point this eye sees on the virtual object, project that exact
    // point into the camera image, and cut it only if your hand (people depth) or a real surface (LiDAR)
    // is in front of it there. This keeps the mask aligned in both eyes.
    float3 eyeOff = W * float3(eyeX, 0.0, u.rot0.w);
    float occ = 0.0;
    if (vd < 1e5f) {
        float3 Pv = eyeOff + dir * vd;
        float zv = max(-Pv.z, 1e-3f);
        float2 tv = Pv.xy / zv;
        float2 vuv = float2(K.z + K.x * tv.x, K.w - K.y * tv.y) / imageSize;
        bool vin = vuv.x >= 0.0 && vuv.x <= 1.0 && vuv.y >= 0.0 && vuv.y <= 1.0;
        float segV = (hasPeople && vin) ? softSeg(segmentation, lin, vuv) : 0.0f;
        if (u.flags.x > 0.5 && segV > 0.001f) {
            float pd = personDepth.sample(pnt, vuv).r;
            if (pd > 0.01) { occ = max(occ, segV * smoothstep(-0.02, 0.03, zv - pd)); }
        }
        if (u.flags.y > 0.5 && hasDepth && vin) {
            float sd = sceneDepth.sample(pnt, vuv).r;
            if (sd > 0.05) { occ = max(occ, smoothstep(u.extra.x - 0.02, u.extra.x + 0.08, zv - sd) * (1.0f - segV)); }
        }
    }
    float keep = 1.0 - occ;
    float a = v.a * keep;
    // Where your hand (or a real object) is in front, the camera shows through even in fully
    // virtual scenes, so you always see your own hands.
    float camVisible = max(u.params.y, occ);
    float3 rgb = cam * camVisible * (1.0 - a) + v.rgb * keep;

    // ---- Liquid glass panel (ray-traced rounded slab, visible from both sides) ----
    float4 ui = uiColor.sample(lin, uv);
    float uiKeep = 1.0f;
    if (g.panel.w > 0.5f) {
        float3 ro = float3(eyeX, 0.0, u.rot0.w);
        float3 rd = float3(t.x, t.y, -1.0);
        float4 o4 = g.headToPanel * float4(ro, 1.0);
        float4 d4 = g.headToPanel * float4(rd, 0.0);
        if (fabs(d4.z) > 1e-6f) {
            float sp = -o4.z / d4.z;                  // eye-space depth of the panel at this pixel
            if (sp > 0.02f && sp < vd + 0.005f) {
                float2 p = o4.xy + d4.xy * sp;
                float dP = sdRoundBox(p, g.panel.xy, g.panel.z);
                float dH = sdRoundBox(p - g.handle.xy, g.handle.zw, g.handle.w);
                float dS = min(dP, dH);
                if (dS < 0.002f) {
                    // Your hand in front of the glass cuts it (same per-point test).
                    float3 Pg = eyeOff + dir * sp;
                    float zg = max(-Pg.z, 1e-3f);
                    float2 gv = float2(K.z + K.x * Pg.x / zg, K.w - K.y * Pg.y / zg) / imageSize;
                    float handG = 0.0f;
                    if (hasPeople && u.flags.x > 0.5 && gv.x >= 0.0 && gv.x <= 1.0 && gv.y >= 0.0 && gv.y <= 1.0) {
                        float sg = softSeg(segmentation, lin, gv);
                        float pd = personDepth.sample(pnt, gv).r;
                        if (pd > 0.01) { handG = sg * smoothstep(-0.02, 0.03, zg - pd); }
                    }
                    uiKeep = 1.0f - handG;

                    float e = 0.0008f;
                    float dPx = min(sdRoundBox(p + float2(e, 0.0), g.panel.xy, g.panel.z), sdRoundBox(p + float2(e, 0.0) - g.handle.xy, g.handle.zw, g.handle.w));
                    float dPy = min(sdRoundBox(p + float2(0.0, e), g.panel.xy, g.panel.z), sdRoundBox(p + float2(0.0, e) - g.handle.xy, g.handle.zw, g.handle.w));
                    float2 grad = float2(dPx - dS, dPy - dS) / e;
                    float inside = 1.0f - smoothstep(-0.0006f, 0.0006f, dS);
                    float bevel = 1.0f - smoothstep(0.0f, 0.016f, -dS);   // 1 at the rim, 0 in the middle
                    // Refraction: the rim bends what's behind it, like the thick edge of a lens.
                    float2 tr = t - grad * bevel * bevel * 0.05f;
                    float3 dr = W * float3(tr.x, tr.y, -1.0);
                    float2 tcr = dr.xy / max(-dr.z, 1e-3f);
                    float2 cr = float2(K.z + K.x * tcr.x * invZoom, K.w - K.y * tcr.y * invZoom) / imageSize;
                    float3 acc = float3(0.0);
                    for (int i = 0; i < 10; i++) {
                        float ang = float(i) * 0.6283185f;
                        float rr = (i % 2 == 0) ? 0.011f : 0.0055f;
                        acc += cameraLinear(camY, camCbCr, lin, cr + float2(cos(ang), sin(ang) * 1.33f) * rr);
                    }
                    float3 behind = (acc / 10.0f) * u.params.y;
                    float2 uvr = float2((tr.x / u.tanAndImage.x + 1.0f) * 0.5f, (1.0f - tr.y / u.tanAndImage.y) * 0.5f);
                    float4 vr = virtualColor.sample(lin, uvr);
                    behind = behind * (1.0f - vr.a) + vr.rgb;
                    float3 glass = behind * 0.9f + float3(0.045f);
                    // Buttons are smaller glass pills inside the slab.
                    int count = int(g.info.x);
                    int hover = int(g.info.y);
                    for (int k = 0; k < count && k < 48; k++) {
                        float4 it = g.items[k];
                        float r = min(it.z, it.w);
                        float dI = sdRoundBox(p - it.xy, it.zw, r);
                        if (dI < 0.0015f) {
                            float inI = 1.0f - smoothstep(-0.0005f, 0.0005f, dI);
                            float bI = 1.0f - smoothstep(0.0f, 0.006f, -dI);
                            float4 tint = g.tints[k];
                            float3 pill = glass + float3(0.05f) + ((k == hover) ? float3(0.12f) : float3(0.0f));
                            pill = mix(pill, pill * 0.55f + tint.rgb * 0.5f, tint.a);
                            pill += float3(0.22f) * bI * bI;
                            glass = mix(glass, pill, inI);
                        }
                    }
                    // Rim light (key light from the top left) and a crisp edge line.
                    float2 ng = (length(grad) > 1e-4f) ? normalize(grad) : float2(0.0, 1.0);
                    float key = 0.35f + 0.65f * saturate(dot(ng, normalize(float2(-0.55, 0.85))));
                    glass += float3(0.55f) * pow(bevel, 3.0f) * key;
                    glass += float3(0.25f) * (1.0f - smoothstep(0.0f, 0.0012f, fabs(dS + 0.0007f)));
                    rgb = mix(rgb, glass, inside * uiKeep);
                }
            }
        }
    }
    // Panel content (icons, text) on top of the glass.
    rgb = rgb * (1.0f - ui.a * uiKeep) + ui.rgb * uiKeep;
    if (any(isnan(rgb)) || any(isinf(rgb))) { rgb = cam; }
    return float4(saturate(rgb), 1.0);

}

// Fallback compositor (no glass panel / per-point occlusion) if the full one fails to build on this GPU.
fragment float4 compositeFragmentLite(VOut in [[stage_in]],
                                  texture2d<float> camY [[texture(0)]],
                                  texture2d<float> camCbCr [[texture(1)]],
                                  texture2d<float> virtualColor [[texture(2)]],
                                  depth2d<float> virtualDepth [[texture(3)]],
                                  texture2d<float> segmentation [[texture(4)]],
                                  texture2d<float> personDepth [[texture(5)]],
                                  texture2d<float> sceneDepth [[texture(6)]],
                                  constant CompositeUniforms &u [[buffer(0)]]) {
    constexpr sampler lin(address::clamp_to_edge, filter::linear);
    constexpr sampler pnt(address::clamp_to_edge, filter::nearest);

    float2 uv = in.uv;
    float2 t = float2((uv.x * 2.0 - 1.0) * u.tanAndImage.x, (1.0 - uv.y * 2.0) * u.tanAndImage.y);
    float2 imageSize = u.tanAndImage.zw;
    float4 K = u.intrinsics;
    float eyeX = u.extra.y;           // eye position relative to the camera (metres, camera x axis)
    bool hasDepth = u.flags.w > 0.5;

    // Timewarp: rotate this eye's ray into the camera that captured the frame (the camera runs at
    // 60 Hz, the display at 120 Hz, and the head pose is predicted to the moment of display).
    float3x3 W = float3x3(u.rot0.xyz, u.rot1.xyz, u.rot2.xyz);
    float3 dir = W * float3(t.x, t.y, -1.0);
    float2 tc = dir.xy / max(-dir.z, 1e-3f);

    // Per-eye view, in two layers so nothing warps:
    //  - the room is shifted as one surface at its typical distance (no per-pixel stretching);
    //  - your hand/body is shifted by its own depth and blended in with a soft edge.
    float2 tcBg = tc, tcH = tc;
    float wHand = 0.0f;
    bool hasPeople = u.flags.z > 0.5;
    if (fabs(eyeX) > 1e-4f) {
        float3 eyeP = W * float3(eyeX, 0.0, 0.0);
        float zBg = max(u.extra.z, 0.3f);
        float3 Pb = eyeP + dir * (zBg / max(-dir.z, 1e-3f));
        tcBg = Pb.xy / max(-Pb.z, 1e-3f);
        tcH = tcBg;
        float zHand = u.extra.w;
        if (hasPeople && zHand > 0.05f) {
            float3 Ph = eyeP + dir * (zHand / max(-dir.z, 1e-3f));
            tcH = Ph.xy / max(-Ph.z, 1e-3f);
            float2 huv = saturate(float2(K.z + K.x * tcH.x, K.w - K.y * tcH.y) / imageSize);
            wHand = softSeg(segmentation, lin, huv);
            // Background the camera couldn't see behind your hand: take it from just beside the hand.
            float2 buv = saturate(float2(K.z + K.x * tcBg.x, K.w - K.y * tcBg.y) / imageSize);
            float bgIsHand = softSeg(segmentation, lin, buv);
            if (bgIsHand > 0.01f) {
                float2 dirStep = tcBg - tcH;
                float len = length(dirStep);
                dirStep = (len > 1e-5f) ? dirStep / len : float2(sign(eyeX), 0.0);
                float shift = max(len * 1.5f, 0.01f);
                tcBg = tcBg + dirStep * shift * bgIsHand;
            }
        }
    } else if (hasPeople) {
        float2 huv = saturate(float2(K.z + K.x * tc.x, K.w - K.y * tc.y) / imageSize);
        wHand = softSeg(segmentation, lin, huv);
    }
    tc = (wHand > 0.5f) ? tcH : tcBg;

    // True-scale camera coordinates (for occlusion) and displayed (optionally magnified) ones.
    float invZoom = u.params.x;
    float2 cuv1 = float2(K.z + K.x * tc.x, K.w - K.y * tc.y) / imageSize;
    float2 cuv = float2(K.z + K.x * tc.x * invZoom, K.w - K.y * tc.y * invZoom) / imageSize;
    float2 cuvBg = float2(K.z + K.x * tcBg.x * invZoom, K.w - K.y * tcBg.y * invZoom) / imageSize;
    float2 cuvH = float2(K.z + K.x * tcH.x * invZoom, K.w - K.y * tcH.y * invZoom) / imageSize;
    float inside = (cuv.x >= 0.0 && cuv.x <= 1.0 && cuv.y >= 0.0 && cuv.y <= 1.0) ? 1.0 : 0.0;
    float inside1 = (cuv1.x >= 0.0 && cuv1.x <= 1.0 && cuv1.y >= 0.0 && cuv1.y <= 1.0) ? 1.0 : 0.0;

    // Virtual layer (premultiplied, linear because the target is sRGB).
    float4 v = virtualColor.sample(lin, uv);

    // Camera: sharp normally, frosted (blurred) behind translucent glass panels.
    float3 cam;
    // (Only bright translucent surfaces are glass; dark ones are shadows and stay sharp.)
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

    float vz = virtualDepth.sample(pnt, uv);
    float den = vz - u.params.z;
    float vd = (fabs(den) < 1e-7f) ? 1e6f : u.params.w / den;
    if (vd <= 0.0f || vz >= 0.999999f) { vd = 1e6f; }

    float occ = 0.0;
    float segHere = (hasPeople && inside1 > 0.5) ? softSeg(segmentation, lin, cuv1) : 0.0f;
    if (u.flags.x > 0.5 && segHere > 0.001f) {
        float pd = personDepth.sample(pnt, cuv1).r;
        if (pd > 0.01) {
            float inFront = smoothstep(-0.03, 0.05, vd - pd);
            occ = max(occ, segHere * inFront);
        }
    }
    // Real room surfaces (LiDAR). Your hand is excluded here: its LiDAR depth is coarse and lags,
    // which made blocky cut-outs; the smooth body mask above handles the hand.
    if (u.flags.y > 0.5 && hasDepth && inside1 > 0.5) {
        float sd = sceneDepth.sample(pnt, cuv1).r;
        if (sd > 0.05) {
            float inFront = smoothstep(u.extra.x - 0.02, u.extra.x + 0.08, vd - sd);
            occ = max(occ, inFront * (1.0f - segHere));
        }
    }
    float keep = 1.0 - occ;
    float a = v.a * keep;
    // Where your hand (or a real object) is in front, the camera shows through even in fully
    // virtual scenes, so you always see your own hands.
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
