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
    float4 extra;         // envDepthBias, eyeOffsetX, 0, 0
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

    // Per-eye view: re-project the camera to each eye using depth. Hands use the sharper
    // people-segmentation depth so they don't smear; the rest of the room uses LiDAR.
    if (fabs(eyeX) > 1e-4f) {
        float3 eyeP = W * float3(eyeX, 0.0, 0.0);
        bool hasPeople = u.flags.z > 0.5;
        for (int i = 0; i < 3; i++) {
            float2 duv = saturate(float2(K.z + K.x * tc.x, K.w - K.y * tc.y) / imageSize);
            float z = 1.5f;
            if (hasDepth) {
                float d = sceneDepth.sample(pnt, duv).r;
                if (d > 0.08f) { z = d; }
            }
            if (hasPeople && segmentation.sample(pnt, duv).r > 0.5f) {
                float pd = personDepth.sample(pnt, duv).r;
                if (pd > 0.08f) { z = pd; }
            }
            float3 P = eyeP + dir * (z / max(-dir.z, 1e-3f));
            tc = P.xy / max(-P.z, 1e-3f);
        }
    }

    // True-scale camera coordinates (for occlusion) and displayed (optionally magnified) ones.
    float2 cuv1 = float2(K.z + K.x * tc.x, K.w - K.y * tc.y) / imageSize;
    float invZoom = u.params.x;
    float2 cuv = float2(K.z + K.x * tc.x * invZoom, K.w - K.y * tc.y * invZoom) / imageSize;
    float inside = (cuv.x >= 0.0 && cuv.x <= 1.0 && cuv.y >= 0.0 && cuv.y <= 1.0) ? 1.0 : 0.0;
    float inside1 = (cuv1.x >= 0.0 && cuv1.x <= 1.0 && cuv1.y >= 0.0 && cuv1.y <= 1.0) ? 1.0 : 0.0;

    // Virtual layer (premultiplied, linear because the target is sRGB).
    float4 v = virtualColor.sample(lin, uv);

    // Camera: sharp normally, frosted (blurred) behind translucent glass panels.
    float3 cam;
    if (v.a > 0.03f && v.a < 0.97f) {
        float3 acc = float3(0.0);
        float r = 0.014f;
        for (int i = 0; i < 12; i++) {
            float ang = float(i) * 0.5235988f;
            float rr = (i % 2 == 0) ? r : r * 0.5f;
            acc += cameraLinear(camY, camCbCr, lin, cuv + float2(cos(ang), sin(ang) * 1.33f) * rr);
        }
        cam = acc / 12.0f;
    } else {
        cam = cameraLinear(camY, camCbCr, lin, cuv);
    }
    cam *= inside;

    float vz = virtualDepth.sample(pnt, uv);
    float den = vz - u.params.z;
    float vd = (fabs(den) < 1e-7f) ? 1e6f : u.params.w / den;
    if (vd <= 0.0f || vz >= 0.999999f) { vd = 1e6f; }

    float occ = 0.0;
    if (u.flags.x > 0.5 && u.flags.z > 0.5 && inside1 > 0.5) {
        float seg = segmentation.sample(lin, cuv1).r;
        float pd = personDepth.sample(pnt, cuv1).r;
        if (pd > 0.01) {
            float inFront = smoothstep(-0.01, 0.03, vd - pd);
            occ = max(occ, seg * inFront);
        }
    }
    if (u.flags.y > 0.5 && hasDepth && inside1 > 0.5) {
        float sd = sceneDepth.sample(pnt, cuv1).r;
        if (sd > 0.05) {
            float inFront = smoothstep(u.extra.x - 0.02, u.extra.x + 0.04, vd - sd);
            occ = max(occ, inFront);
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
