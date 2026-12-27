import Metal
import QuartzCore

enum DebugView: String, CaseIterable, Codable, Identifiable {
    case off, flow, branch, kind

    var id: String { rawValue }

    var mode: Int32 {
        switch self {
        case .off: return 0
        case .flow: return 1
        case .branch: return 2
        case .kind: return 3
        }
    }

    var label: String {
        switch self {
        case .off: return "Off"
        case .flow: return "Motion Tint"
        case .branch: return "Branch Map"
        case .kind: return "Classic Kind"
        }
    }
}

/// Draws either a single source frame or a motion-compensated in-between frame.
final class Renderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let blitPipeline: MTLRenderPipelineState
    private let interpolation: InterpolationPipelines?
    private let stencilLock = NSLock()
    private var stencilTexture: MTLTexture?
    private let sampler: MTLSamplerState
    private let inFlightLock = NSLock()
    private var inFlightRenders = 0
    private var inFlightRenderLimit = 3

    var maxInFlightRenders: Int {
        get { inFlightLock.withLock { inFlightRenderLimit } }
        set { inFlightLock.withLock { inFlightRenderLimit = newValue } }
    }

    struct InterpParams {
        var t: Float
        var debugFlow: Int32
        var flowScale: SIMD2<Float>   // full-res px per flow px
        var globalCount: Int32
        var hasMask: Int32
        var content: Int32       // 0 games, 1 video, 2 anime
        var tol: Float           // colour-match tolerance scale (grain/compression noise)
        var hasHUDMask: Int32
        var lowOverhead: Int32
    }

    struct NeuralParams {
        var t: Float
        var debugFlow: Int32
        var scale: SIMD2<Float>       // full-res px per model input px
        var globalCount: Int32
        var hasMask: Int32
        var content: Int32
        var tol: Float
        var fscale: SIMD2<Float>      // full-res px per classic flow px
        var hasHUDMask: Int32
        var hasLearnedConf: Int32
        var lowOverhead: Int32
    }

    private static let blitSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 pos [[position]]; float2 uv; };

    // Full-screen triangle, no vertex buffer.
    vertex VOut fg_vertex(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        VOut o;
        o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    fragment half4 fg_blit(VOut in [[stage_in]],
                            texture2d<half> tex [[texture(0)]],
                            sampler s [[sampler(0)]]) {
        return half4(tex.sample(s, in.uv).rgb, 1.0h);
    }
    """

    static let shaderSource = blitSource + "\n\n" + """
    struct InterpParams { float t; int debugFlow; float2 flowScale; int globalCount; int hasMask; int content; float tol; int hasHUDMask; int lowOverhead; };
    struct NeuralParams { float t; int debugFlow; float2 scale; int globalCount; int hasMask; int content; float tol; float2 fscale; int hasHUDMask; int hasLearnedConf; int lowOverhead; };
    constant bool diagnostics [[function_constant(0)]];
    constant bool hdr [[function_constant(1)]];
    constant bool fastLearnedConfidence [[function_constant(2)]];
    constant bool fastVideo [[function_constant(3)]];
    // The confidence target in train.py maps these bounds to mean RGB errors of about 0.103 and 0.137.
    constant half cleanConfidenceThreshold = 0.35h;
    constant half rejectConfidenceThreshold = 0.10h;
    constant half videoGlobalMinDisagreement = 0.08h;

    inline half cdiff(half3 x, half3 y) {
        half3 d = abs(x - y);
        half m = max(d.x, max(d.y, d.z));
        if (!hdr) return m;
        half hi = max(max(x.x, max(x.y, x.z)), max(y.x, max(y.y, y.z)));
        return hi > 1.0h ? m / hi : m;
    }

    inline bool hudColor(float2 uv, float t, int hasHUDMask, half tol, texture2d<half> HUD,
                         texture2d<half> A, texture2d<half> B, sampler s, thread half3& color) {
        constexpr sampler ns(coord::normalized, filter::nearest, address::clamp_to_edge);
        if (hasHUDMask == 0 || HUD.sample(ns, uv).r <= 0.5h) return false;
        half3 a = A.sample(s, uv).rgb, b = B.sample(s, uv).rgb;
        half diff = cdiff(a, b);
        if (diff >= 0.06h * tol) return false;
        color = diff < 0.01h ? a : mix(a, b, half(t));
        return true;
    }

    inline bool inFrame(float2 uv, float2 px) {
        return all(uv >= 0.5 * px) && all(uv <= 1.0 - 0.5 * px);
    }

    // Follow motion back to the midpoint field so the same inference serves every phase.
    inline half4 midpointFlow(float2 uv, float t, float2 px, float2 scale,
                              texture2d<half> N, sampler s, thread float2& q) {
        q = uv;
        half4 n = N.sample(s, q);
        if (abs(t - 0.5) > 0.01) {
            for (int i = 0; i < 3; i++) {
                float2 v = (float2(n.zw) - float2(n.xy)) * scale;
                q = uv - (t - 0.5) * v * px;
                n = N.sample(s, q);
            }
        }
        return n;
    }

    inline uint2 flowCorner(int2 base, int2 limit, int corner) {
        return uint2(clamp(base + int2(corner & 1, corner >> 1), int2(0), limit));
    }

    inline float2 modelMotion(half4 n) {
        return float2(n.zw) - float2(n.xy);
    }

    // Gather-warp with occlusion reasoning from forward/backward consistency.
    //
    // FA: motion A→B defined on A's grid; FB: motion A→B defined on B's grid (full-res px after
    // scaling). For a candidate vector v at output pixel p and phase t:
    //   xa = p − t·v   (where the content came from in A)
    //   xb = p + (1−t)·v (where it goes to in B)
    // The A side is trusted only if A's own field at xa agrees with v, likewise B at xb.
    //   both agree → blend A and B (normal motion)
    //   only B     → content revealed between A and B (disocclusion): use B
    //   only A     → content about to be covered: use A
    // Candidates are the two fields' vectors at p, then at neighbours if none is consistent.
    struct Cand { float score; half3 c; int kind; float2 v; };

    inline int globalRank(float2 v, int gc, constant float2* globals, float tolPx = 1.0) {
        for (int g = 0; g < gc; g++) {
            if (length(v - globals[g]) < tolPx) return g == 0 ? 0 : 1;
        }
        return 2;
    }

    inline half3 compensatedNearest(float2 uv, float t, float2 px, float2 v, int gc, constant float2* globals,
                                    texture2d<half> A, texture2d<half> B, sampler s, half3 a0, half3 b0) {
        half3 nearest = t < 0.5 ? a0 : b0;
        float2 g = float2(0.0);
        float bd = 12.0;
        for (int k = 0; k < gc; k++) {
            float2 motion = globals[k];
            if (length(motion) < 0.5) continue;
            float d = length(v - motion);
            if (d < bd || length(g) < 0.5) {
                bd = min(bd, d);
                g = motion;
            }
        }
        if (length(g) >= 0.5) {
            float2 fbUV = t < 0.5 ? uv - t * g * px : uv + (1.0 - t) * g * px;
            if (inFrame(fbUV, px)) nearest = t < 0.5 ? A.sample(s, fbUV).rgb : B.sample(s, fbUV).rgb;
        }
        return nearest;
    }

    inline Cand evalCand(float2 v, float2 uv, float t, float2 px, float2 fscale, half tol,
                         texture2d<half> A, texture2d<half> B,
                         texture2d<half> FA, texture2d<half> FB, sampler s,
                         bool requireBoth = false, float scoreLimit = 100.0f, bool cleanOnly = false,
                         int gRank = 2) {
        float2 xa = uv - t * v * px;
        float2 xb = uv + (1.0 - t) * v * px;
        bool validA = inFrame(xa, px), validB = inFrame(xb, px);
        // Missing image data must not turn a clamped edge column into a moving band.
        if (!validA || !validB) {
            if (requireBoth) return { scoreLimit, half3(0.0h), -1, v };
            Cand edge;
            edge.v = v;
            edge.kind = validA ? 1 : (validB ? 2 : 0);
            edge.score = (validA || validB) ? 1.0f + 0.001f * length(v) : 3.0f;
            if (validA) edge.c = A.sample(s, xa).rgb;
            else if (validB) edge.c = B.sample(s, xb).rgb;
            else edge.c = (t < 0.5 ? A : B).sample(s, uv).rgb;
            return edge;
        }
        float mag = length(v);
        float vtol = 6.0 + 0.1 * mag;
        bool okA = length(float2(FA.sample(s, xa).xy) * fscale - v) < vtol;
        bool okB = length(float2(FB.sample(s, xb).xy) * fscale - v) < vtol;
        // Let the fast path issue the color reads before branching on the flow checks.
        half3 a, b;
        if (cleanOnly) {
            a = A.sample(s, xa).rgb;
            b = B.sample(s, xb).rgb;
        }
        if ((requireBoth && !(okA && okB)) || (!okA && !okB && scoreLimit < 2.0f))
            return { scoreLimit, half3(0.0h), -1, v };
        if (!cleanOnly) {
            a = A.sample(s, xa).rgb;
            b = B.sample(s, xb).rgb;
        }
        half d = cdiff(a, b);
        if (cleanOnly) {
            // Keep a threshold tie distinct from a candidate that failed validation.
            if (float(d) >= scoreLimit) return { scoreLimit, half3(0.0h), float(d) == scoreLimit ? -2 : -1, v };
            return { float(d), mix(a, b, half(t)), 3, v };
        }
        // Static content (HUD text, UI) can't be the source of moving content: if one side's sample
        // lands on something that is identical in both frames, that side is occluded by it.
        // Only relevant when the two sides disagree; a clean match needs no occlusion reasoning.
        if ((okA || okB) && mag > 1.0 && d >= 0.03h * tol) {
            // Checked over 3 taps so smooth moving texture doesn't pass by coincidence.
            float2 d1 = float2(1.5, 1.5) * px, d2 = float2(-1.5, 1.5) * px;
            bool staticA = cdiff(a, B.sample(s, xa).rgb) < 0.01h
                && cdiff(A.sample(s, xa + d1).rgb, B.sample(s, xa + d1).rgb) < 0.01h
                && cdiff(A.sample(s, xa + d2).rgb, B.sample(s, xa + d2).rgb) < 0.01h;
            bool staticB = cdiff(b, A.sample(s, xb).rgb) < 0.01h
                && cdiff(B.sample(s, xb + d1).rgb, A.sample(s, xb + d1).rgb) < 0.01h
                && cdiff(B.sample(s, xb + d2).rgb, A.sample(s, xb + d2).rgb) < 0.01h;
            if (staticA && !staticB) okA = false;
            if (staticB && !staticA) okB = false;
        }
        Cand r;
        r.v = v;
        // Prefer the area-dominant background motion (globals[0]) over foreground bleed on
        // one-sided disocclusions, while keeping every one-sided score in [1.0, 1.5).
        float occBase = gRank == 0 ? 1.0f : 1.12f;
        float occScale = gRank == 0 ? 0.0002f : 0.0005f;
        // A two-sided match whose colours disagree is not credible: rank it below a clean one-sided
        // (occlusion) explanation, but above no explanation at all.
        if (okA && okB) { r.kind = 3; r.score = d < 0.1h * tol ? float(d) : 1.5f + float(d); r.c = mix(a, b, half(t)); }
        else if (okB)   { r.kind = 2; r.score = min(1.49f, occBase + occScale * mag); r.c = b; }
        else if (okA)   { r.kind = 1; r.score = min(1.49f, occBase + occScale * mag); r.c = a; }
        else            { r.kind = 0; r.score = 2.0f + float(d); r.c = t < 0.5 ? a : b; }
        return r;
    }

    // Candidate vector i (full-res px): 0 = FA(p), 1 = FB(p), then the dominant motions, then the
    // fields' vectors at neighbours (motion boundaries are blurred at 1/8 res, and occlusion bands
    // need the background layer's vector from further away).
    inline float2 candidate(int i, float2 uv, float2 fsize, float2 fscale, int gc, constant float2* globals,
                            texture2d<half> FA, texture2d<half> FB, sampler s, bool lowOverhead = false) {
        if (i < 2) return float2((i == 0 ? FA : FB).sample(s, uv).xy) * fscale;
        if (i < 2 + gc) return globals[i - 2];
        int j = i - 2 - gc;
        const float2 dirs[4] = { float2(-1, 0), float2(1, 0), float2(0, -1), float2(0, 1) };
        const float radiiFull[3] = { 1.5, 4.0, 10.0 };
        const float radiiLow[2] = { 2.0, 7.0 };
        float radius = lowOverhead ? radiiLow[min(j / 8, 1)] : radiiFull[min(j / 8, 2)];
        float2 o = dirs[(j % 8) >> 1] * radius / fsize;
        return float2(((j & 1) == 0 ? FA : FB).sample(s, uv + o).xy) * fscale;
    }

    inline bool staticPixel(float2 uv, float2 px, half3 a0, half3 b0, int content,
                            int gc, constant float2* globals, texture2d<half> A,
                            texture2d<half> B, sampler s) {
        bool isStatic = false;
        if (cdiff(a0, b0) < 0.01h) {
            const float2 o[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
            bool explained = false, anyGlobal = false;
            for (int g = 0; g < gc && !explained; g++) {
                if (length(globals[g]) < 0.5) continue;
                anyGlobal = true;
                float2 gv = globals[g] * px;
                half mm = max(cdiff(a0, B.sample(s, uv + gv).rgb), cdiff(b0, A.sample(s, uv - gv).rgb));
                for (int i = 0; i < 4 && mm < 0.08h; i++) {
                    float2 q = uv + o[i] * 2.0 * px;
                    mm = max(mm, max(cdiff(A.sample(s, q).rgb, B.sample(s, q + gv).rgb),
                                     cdiff(B.sample(s, q).rgb, A.sample(s, q - gv).rgb)));
                }
                explained = mm < 0.08h;
            }
            if (!explained) {
                int support = 0;
                if (!anyGlobal || content != 2) {
                    // Two neighbours preserve stationary glyph edges under a dominant motion.
                    int needed = anyGlobal ? 2 : 4;
                    for (int i = 0; i < 4; i++) {
                        float2 q = uv + o[i] * px;
                        support += cdiff(A.sample(s, q).rgb, B.sample(s, q).rgb) < 0.01h;
                        if (support >= needed || support + 3 - i < needed) break;
                    }
                }
                isStatic = support == 4 || (anyGlobal && (content == 2 || support >= 2));
            }
        }
        return isStatic;
    }

    constant float neuralMotionTolerance = 6.0;
    constant half foregroundConfidence = 0.60h;
    constant half shadowMatchTolerance = 0.015h;

    inline bool shadowSamples(half3 a, half3 b, half limit) {
        half peakA = max(a.r, max(a.g, a.b));
        half peakB = max(b.r, max(b.g, b.b));
        return (peakA + peakB) * 0.5h < limit;
    }

    inline half3 neuralBlend(half3 a, half3 b, half m, float t, thread half& minWeight) {
        half wa = m * half(1.0 - t), wb = (1.0h - m) * half(t);
        half wsum = max(wa + wb, 1e-4h);
        minWeight = min(wa, wb) / wsum;
        return (a * wa + b * wb) / wsum;
    }

    inline half3 videoNeuralBlend(half3 a, half3 b, half m, float t) {
        // Keep the same half-precision operation order in both shader passes.
        #pragma clang fp reassociate(off) contract(off)
        half wa = m * half(1.0 - t), wb = (1.0h - m) * half(t);
        return (a * wa + b * wb) / max(wa + wb, 1e-4h);
    }

    inline bool staticEdge(float2 uv, float2 px, half3 a0, texture2d<half> A,
                           texture2d<half> B, sampler s) {
        // Matching flat colors can belong to different surfaces. A stable local edge
        // still identifies a stationary overlay when the model predicts motion there.
        const float2 offsets[4] = { float2(-1, 0), float2(1, 0), float2(0, -1), float2(0, 1) };
        for (int i = 0; i < 4; i++) {
            float2 q = uv + offsets[i] * 2.0 * px;
            half3 a = A.sample(s, q).rgb;
            if (cdiff(a0, a) >= 0.04h && cdiff(a, B.sample(s, q).rgb) < 0.01h) return true;
        }
        return false;
    }

    inline bool neuralStaticPixel(float2 uv, float2 px, half3 a0, half3 b0, float2 v, int content,
                                  int gc, constant float2* globals, texture2d<half> A,
                                  texture2d<half> B, sampler s) {
        return staticPixel(uv, px, a0, b0, content, gc, globals, A, B, s)
            && (length(v) <= 2.0 || staticEdge(uv, px, a0, A, B, s));
    }

    inline half fastMatch(float2 v, float2 uv, float t, float2 px, float2 fscale, half tol,
                          texture2d<half> A, texture2d<half> B, texture2d<half> FA,
                          texture2d<half> FB, sampler s, half limit, thread half3& color) {
        Cand cc = evalCand(v, uv, t, px, fscale, tol, A, B, FA, FB, s, true, float(limit), true);
        if (cc.kind == -2) return limit;
        if (cc.kind != 3) return INFINITY;
        color = cc.c;
        return half(cc.score);
    }

    // A lucky color match at the center can hide a mismatched textured patch.
    inline half videoGlobalDisagreement(half agree, int gc, float2 v, float2 xa, float2 xb, float2 px,
                                        float2 scale, texture2d<half> A, texture2d<half> B, sampler s) {
        if (gc == 0 || agree < 0.01h || agree >= videoGlobalMinDisagreement || length(v) < 8.0) return agree;
        float2 offset = 4.0 * scale * px;
        if (!inFrame(xa - offset, px) || !inFrame(xa + offset, px) ||
            !inFrame(xb - offset, px) || !inFrame(xb + offset, px)) return agree;
        half d1 = cdiff(A.sample(s, xa - offset).rgb, B.sample(s, xb - offset).rgb);
        half d2 = cdiff(A.sample(s, xa + offset).rgb, B.sample(s, xb + offset).rgb);
        half diagonal = max(d1, d2);
        if (diagonal >= videoGlobalMinDisagreement) return diagonal;
        offset.y = -offset.y;
        half d3 = cdiff(A.sample(s, xa - offset).rgb, B.sample(s, xb - offset).rgb);
        half d4 = cdiff(A.sample(s, xa + offset).rgb, B.sample(s, xb + offset).rgb);
        return max(agree, max(d3, d4));
    }

    inline half videoGlobalScoreLimit(half agree) {
        return agree < videoGlobalMinDisagreement ? 0.0h : min(0.03h, 0.35h * agree);
    }

    inline half4 fastWarp(float2 uv, float t, float2 px, float2 fscale, int hasMask, int content,
                          half tol, int gc, constant float2* globals, texture2d<half> A,
                          texture2d<half> B, texture2d<half> FA, texture2d<half> FB,
                          texture2d<half> M, texture2d<half> HUD, int hasHUDMask,
                          sampler s, bool neural, texture2d<half> N, float2 scale,
                          bool hasLearnedConf, texture2d<half> K, bool videoNeural) {
        constexpr sampler ns(coord::normalized, filter::nearest, address::clamp_to_edge);
        half3 hud;
        if (hudColor(uv, t, hasHUDMask, tol, HUD, A, B, s, hud)) return half4(hud, 1.0h);
        if (hasMask != 0 && M.sample(ns, uv).r == 0.0h) return half4(A.sample(s, uv).rgb, 1.0h);
        half3 a0 = A.sample(s, uv).rgb, b0 = B.sample(s, uv).rgb;
        half center = cdiff(a0, b0);
        if (videoNeural) {
            bool nearMidpoint = abs(t - 0.5) <= 0.01;
            if (center < 0.01h || (!hasLearnedConf && nearMidpoint)) {
                float2 q;
                half4 n = midpointFlow(uv, t, px, scale, N, s, q);
                float2 fa = float2(n.xy) * scale, fb = float2(n.zw) * scale;
                if (center < 0.01h && neuralStaticPixel(uv, px, a0, b0, fb - fa, content, gc, globals, A, B, s))
                    return half4(a0, 1.0h);
                if (!hasLearnedConf && nearMidpoint) {
                    float2 xa = q + fa * px, xb = q + fb * px;
                    if (inFrame(xa, px) && inFrame(xb, px)) {
                        half3 a = A.sample(s, xa).rgb, b = B.sample(s, xb).rgb;
                        half agree = cdiff(a, b);
                        // A coherent midpoint match needs neither a global override nor fallback.
                        if (videoGlobalDisagreement(agree, gc, fb - fa, xa, xb, px, scale, A, B, s)
                            < videoGlobalMinDisagreement) {
                            return half4(videoNeuralBlend(a, b, K.sample(s, q).r, t), 1.0h);
                        }
                    }
                }
            }
            discard_fragment();
            return half4(0.0h);
        }
        float2 va = float2(FA.sample(s, uv).xy) * fscale;
        half cleanScore = 0.03h * tol;
        float2 xa, xb, modelV;
        half2 mk;
        bool lowLight = hasLearnedConf && content == 0 && shadowSamples(a0, b0, 0.30h);
        if (neural) {
            float2 q;
            half4 n = midpointFlow(uv, t, px, scale, N, s, q);
            if (hasLearnedConf) {
                mk = K.sample(s, q).rg;
                if (mk.g < cleanConfidenceThreshold) discard_fragment();
            }
            float2 fa = float2(n.xy) * scale, fb = float2(n.zw) * scale;
            modelV = fb - fa;
            xa = q + fa * px;
            xb = q + fb * px;
        }

        // Resolve static overlays before checking the neural edge or trying moving matches.
        if (center < 0.01h && (lowLight
            ? neuralStaticPixel(uv, px, a0, b0, modelV, content, gc, globals, A, B, s)
            : staticPixel(uv, px, a0, b0, content, gc, globals, A, B, s))) {
            float2 vb = float2(FB.sample(s, uv).xy) * fscale;
            for (int i = 0; i < 2; i++) {
                float2 v = i == 0 ? va : vb;
                if (i == 1 && all(vb == va)) break;
                if (length(v) < 1.0) continue;
                bool dominant = false;
                for (int g = 0; g < gc; g++)
                    dominant |= length(globals[g]) >= 0.5 && length(v - globals[g]) < 6.0;
                if (dominant) continue;
                half3 color;
                half score = fastMatch(v, uv, t, px, fscale, tol, A, B, FA, FB, s, cleanScore, color);
                if (score < cleanScore && cdiff(color, a0) > 0.05h) return half4(color, 1.0h);
            }
            return half4(a0, 1.0h);
        }

        half exactScore = 0.01h * tol;
        float2 vb = va;
        bool stationary = all(va == float2(0.0));
        half3 color = half3(0.0h);
        half first;
        // Zero motion uses the centre colors and FA agrees with its own zero vector.
        if (stationary && inFrame(uv, px) && length(float2(FB.sample(s, uv).xy) * fscale) < 6.0) {
            color = mix(a0, b0, half(t));
            first = center;
        } else {
            first = fastMatch(va, uv, t, px, fscale, tol, A, B, FA, FB, s, cleanScore, color);
        }
        half best = min(first, cleanScore);
        // At equality, FA can suppress FB even though FA cannot qualify for the fast pass.
        if (first == cleanScore) discard_fragment();
        if (!neural && best < exactScore) return half4(color, 1.0h);

        // The neural shader checks its sample bounds before considering any moving match.
        bool longSearch = !neural;
        half earlyScore = 0.0h;
        bool protectShadow = false;
        half3 modelColor;
        if (neural) {
            if (!inFrame(xa, px) || !inFrame(xb, px)) discard_fragment();
            bool mayRefineConfidence = hasLearnedConf && t != 0.5;
            half3 a = A.sample(s, xa).rgb, b = B.sample(s, xb).rgb;
            half agree = cdiff(a, b);
            if (lowLight && mk.g >= foregroundConfidence && shadowSamples(a, b, 0.40h)) {
                // Close vectors can still sample different surfaces at the midpoint.
                half minWeight;
                modelColor = neuralBlend(a, b, mk.r, t, minWeight);
                protectShadow = true;
            }
            if (mayRefineConfidence && !protectShadow) {
                // Tier 2 can refine the flow and sample confidence at a different coordinate.
                if (agree >= cleanScore) discard_fragment();
            }
            // With no globals and identical local vectors, agreement cannot change the winner.
            bool sameLocal = gc == 0 && all(va == float2(FB.sample(s, uv).xy) * fscale);
            longSearch = agree >= 0.04h * tol;
            if (longSearch) earlyScore = max(exactScore, min(cleanScore, 0.25h * agree));
            if (best == 0.0h || sameLocal || best < earlyScore) {
                if (best >= cleanScore || (protectShadow && (length(va - modelV) > neuralMotionTolerance
                    || cdiff(color, modelColor) > shadowMatchTolerance))) discard_fragment();
                return half4(color, 1.0h);
            }
        }

        float2 bestV = va;
        bool triedB = !(longSearch && best < cleanScore);
        if (triedB) vb = float2(FB.sample(s, uv).xy) * fscale;
        if (triedB && !all(va == vb)) {
            half score = fastMatch(vb, uv, t, px, fscale, tol, A, B, FA, FB, s, best, color);
            if (score < best) bestV = vb;
            best = min(score, best);
        }
        for (int g = 0; g < gc; g++) {
            if (best == 0.0h || (longSearch && best < max(earlyScore, exactScore))) break;
            float2 cv = globals[g];
            if (all(cv == va) || (triedB && all(cv == vb))) continue;
            // An earlier global with the same vector cannot improve the now lower or equal score.
            half score = fastMatch(cv, uv, t, px, fscale, tol, A, B, FA, FB, s, best, color);
            if (score < best) bestV = cv;
            best = min(score, best);
        }
        // A clean local winner stops the full shader before the neighbour rings.
        if (best >= cleanScore || (protectShadow && (length(bestV - modelV) > neuralMotionTolerance
            || cdiff(color, modelColor) > shadowMatchTolerance))) discard_fragment();
        return half4(color, 1.0h);
    }

    fragment half4 fg_interp_fast(VOut in [[stage_in]],
                                  texture2d<half> A [[texture(0)]],
                                  texture2d<half> B [[texture(1)]],
                                  texture2d<half> FA [[texture(2)]],
                                  texture2d<half> FB [[texture(3)]],
                                  texture2d<half> M [[texture(4)]],
                                  texture2d<half> HUD [[texture(5)]],
                                  sampler s [[sampler(0)]],
                                  constant InterpParams& P [[buffer(0)]],
                                  constant float2* globals [[buffer(1)]]) {
        float2 px = 1.0 / float2(A.get_width(), A.get_height());
        return fastWarp(in.uv, P.t, px, P.flowScale, P.hasMask, P.content, half(P.tol),
                        P.globalCount, globals, A, B, FA, FB, M, HUD, P.hasHUDMask, s,
                        false, FA, float2(0.0), false, FA, false);
    }

    fragment half4 fg_neural_fast(VOut in [[stage_in]],
                                  texture2d<half> A [[texture(0)]],
                                  texture2d<half> B [[texture(1)]],
                                  texture2d<half> N [[texture(2)]],
                                  texture2d<half> K [[texture(3)]],
                                  texture2d<half> M [[texture(4)]],
                                  texture2d<half> FA [[texture(5)]],
                                  texture2d<half> FB [[texture(6)]],
                                  texture2d<half> HUD [[texture(7)]],
                                  sampler s [[sampler(0)]],
                                  constant NeuralParams& P [[buffer(0)]],
                                  constant float2* globals [[buffer(1)]]) {
        float2 px = 1.0 / float2(A.get_width(), A.get_height());
        return fastWarp(in.uv, P.t, px, P.fscale, P.hasMask, P.content, half(P.tol),
                        P.globalCount, globals, A, B, FA, FB, M, HUD, P.hasHUDMask, s,
                        true, N, P.scale, fastLearnedConfidence, K, fastVideo);
    }

    // Written as one candidate loop with a single evalCand call site: the shader stays small, which
    // keeps GPU occupancy high (an inlined copy per call site made every pixel pay for the worst path).
    [[early_fragment_tests]] fragment half4 fg_interp(VOut in [[stage_in]],
                              texture2d<half> A [[texture(0)]],
                              texture2d<half> B [[texture(1)]],
                              texture2d<half> FA [[texture(2)]],
                              texture2d<half> FB [[texture(3)]],
                              texture2d<half> M [[texture(4)]],
                              texture2d<half> HUD [[texture(5)]],
                              sampler s [[sampler(0)]],
                              constant InterpParams& P [[buffer(0)]],
                              constant float2* globals [[buffer(1)]]) {
        float2 size = float2(A.get_width(), A.get_height());
        float2 px = 1.0 / size;
        float2 fsize = float2(FA.get_width(), FA.get_height());
        float t = P.t;
        half tol = half(P.tol);
        int gc = P.globalCount;
        int debug = diagnostics ? P.debugFlow : 0;
        half3 hud;
        if (hudColor(in.uv, t, P.hasHUDMask, tol, HUD, A, B, s, hud)) return half4(hud, 1.0h);

        // Fast path: no change anywhere content could have travelled from (the mask is grown by
        // half the largest dominant motion plus a margin for local motion) → static region; one read.
        if (P.hasMask != 0) {
            constexpr sampler ns(coord::normalized, filter::nearest, address::clamp_to_edge);
            if (M.sample(ns, in.uv).r == 0.0h) {
                if (debug == 2) return half4(0.15, 0.15, 0.15, 1.0);
                return half4(A.sample(s, in.uv).rgb, 1.0);
            }
        }

        // Static pixels (UI, HUD text, subtitles): identical in A and B → copy exactly, unless
        //  - a dominant motion g explains the pixel (A(p) reappears in B at p+g): it is moving content
        //    that merely looks the same at p in both frames, e.g. gaps between scrolling lines; or
        //  - a local (non-dominant) motion consistently puts different content here at time t: a
        //    moving object passing over static background. Dominant motions count as background
        //    behind static overlays.
        half3 a0 = A.sample(s, in.uv).rgb;
        half3 b0 = B.sample(s, in.uv).rgb;
        bool isStatic = staticPixel(in.uv, px, a0, b0, P.content, gc, globals, A, B, s);

        // Anime: only rigid camera/layer motion (the dominant motions, or none) is interpolated.
        // Candidates 2 … 2+gc-1 are the dominant motions; index 2+gc stands for zero motion.
        bool anime = P.content == 2 && !isStatic;
        Cand best;
        best.kind = -1; best.score = 100.0f; best.c = a0; best.v = float2(0.0);
        bool lowOverhead = P.lowOverhead != 0;
        int start = anime ? 2 : 0;
        int localCount = 2 + gc;
        int count = isStatic ? 2 : (anime ? localCount + 1 : localCount + (lowOverhead ? 16 : 24));
        for (int i = start; i < count; i++) {
            if (!isStatic && !anime) {
                // Stop as soon as a good explanation is found.
                if (i == 1 && best.kind == 3 && best.score <= 0.03h * tol) i = 2;
                if (i >= 2 && i < localCount && best.kind == 3 && best.score < 0.01h * tol) i = localCount;
                if (i >= localCount && ((i - localCount) % 8) == 0 && best.kind == 3) {
                    if (best.score <= 0.08h * tol) break;
                }
            }
            float2 v = (anime && i == 2 + gc) ? float2(0.0)
                                             : candidate(i, in.uv, fsize, P.flowScale, gc, globals, FA, FB, s, lowOverhead);
            if (isStatic) {
                if (length(v) < 1.0) continue;
                bool dominant = false;
                for (int g = 0; g < gc; g++)
                    dominant = dominant || (length(globals[g]) >= 0.5 && length(v - globals[g]) < 6.0);
                if (dominant) continue;
            }
            Cand c = evalCand(v, in.uv, t, px, P.flowScale, tol, A, B, FA, FB, s,
                              false, 100.0f, false, globalRank(v, gc, globals));
            if (isStatic) {
                if (c.kind == 3 && c.score < 0.03h * tol && cdiff(c.c, a0) > 0.05h) { best = c; break; }
                continue;
            }
            if (c.score < best.score) best = c;
        }

        // Anime, and no rigid motion fits this pixel: it is a changing drawing (characters, effects).
        // Don't morph between two drawings: show the temporally nearer one, carried along with the
        // camera motion its region follows: the dominant motion closest to the local field vector,
        // or, where the drawing changed so much that the local vector is meaningless, the strongest
        // dominant motion (the camera; zero on a static shot).
        if (anime && !(best.kind == 3 && best.score < 0.03h * tol)) {
            float2 local = float2(FA.sample(s, in.uv).xy) * P.flowScale;
            float2 g = gc > 0 ? globals[0] : float2(0.0);
            float bd = 12.0;
            for (int k = 0; k < gc; k++) {
                float d = length(local - globals[k]);
                if (d < bd) { bd = d; g = globals[k]; }
            }
            half3 c = t < 0.5 ? A.sample(s, in.uv - t * g * px).rgb : B.sample(s, in.uv + (1.0 - t) * g * px).rgb;
            if (debug == 2) return half4(1.0, 0.6, 0.0, 1.0);
            return half4(c, 1.0);
        }

        if (isStatic && best.kind != 3) {
            if (debug == 2) return half4(0.3, 0.3, 0.3, 1.0);
            return half4(a0, 1.0);
        }

        half3 c = best.c;
        if (debug == 2) {
            const half3 k[4] = { half3(1, 0, 0), half3(1, 0, 1), half3(0.2, 0.4, 1), half3(0, 0.6, 0) };
            return half4(k[max(best.kind, 0)], 1.0);
        }
        // Avoid warping with badly mismatched unvalidated flow or cross-fading mismatched silhouettes.
        if (!anime && (best.kind == 0 || (best.kind == 3 && best.score >= 1.5f))) {
            half mismatch = half(best.score - (best.kind == 0 ? 2.0f : 1.5f));
            if (mismatch > 0.16h * tol) {
                half3 fallback = compensatedNearest(in.uv, t, px, best.v, gc, globals, A, B, s, a0, b0);
                c = mix(best.c, fallback, smoothstep(0.16h * tol, 0.30h * tol, mismatch));
            }
        }
        if (debug == 1) {
            float2 v = best.v;
            float mag = length(v);
            float ang = atan2(v.y, v.x);
            half3 hue = 0.5h + 0.5h * cos(half(ang) + half3(0.0h, 2.094h, 4.188h));
            c = mix(c, hue, half(clamp(mag / 40.0, 0.0, 0.85)));
        }
        return half4(c, 1.0);
    }

    // Warp from the neural model's midpoint fields (see NeuralFlow). N.xy / N.zw: where the content
    // at a midpoint pixel is in A / B (model input px; `scale` converts to full-res px); K: weight of A.
    // For t ≠ 0.5, each pixel follows its motion trajectory back to where it crosses the midpoint
    // (a fixed-point iteration on the field), so one inference per source frame serves every phase.
    [[early_fragment_tests]] fragment half4 fg_neural(VOut in [[stage_in]],
                              texture2d<half> A [[texture(0)]],
                              texture2d<half> B [[texture(1)]],
                              texture2d<half> N [[texture(2)]],
                              texture2d<half> K [[texture(3)]],
                              texture2d<half> M [[texture(4)]],
                              texture2d<half> FA [[texture(5)]],
                              texture2d<half> FB [[texture(6)]],
                              texture2d<half> HUD [[texture(7)]],
                              sampler s [[sampler(0)]],
                              constant NeuralParams& P [[buffer(0)]],
                              constant float2* globals [[buffer(1)]]) {
        float2 px = 1.0 / float2(A.get_width(), A.get_height());
        float t = P.t;
        half tol = half(P.tol);
        int gc = P.globalCount;
        int debug = diagnostics ? P.debugFlow : 0;
        half3 hud;
        if (hudColor(in.uv, t, P.hasHUDMask, tol, HUD, A, B, s, hud)) return half4(hud, 1.0h);

        if (P.hasMask != 0) {
            constexpr sampler ns(coord::normalized, filter::nearest, address::clamp_to_edge);
            if (M.sample(ns, in.uv).r == 0.0h) {
                if (debug == 2) return half4(0.15, 0.15, 0.15, 1.0);
                return half4(A.sample(s, in.uv).rgb, 1.0);
            }
        }

        // Keep stationary overlays, checking local edge support if the model predicts motion.
        half3 a0 = A.sample(s, in.uv).rgb, b0 = B.sample(s, in.uv).rgb;
        float2 q;
        half4 activeN = midpointFlow(in.uv, t, px, P.scale, N, s, q);
        float2 fa = float2(activeN.xy) * P.scale, fb = float2(activeN.zw) * P.scale;
        float2 v = fb - fa;
        bool video = P.content == 1;
        bool lowLight = P.hasLearnedConf != 0 && P.content == 0 && shadowSamples(a0, b0, 0.30h);
        bool isStatic = (video || lowLight)
            ? neuralStaticPixel(in.uv, px, a0, b0, v, P.content, gc, globals, A, B, s)
            : staticPixel(in.uv, px, a0, b0, P.content, gc, globals, A, B, s);
        if (video && isStatic) {
            if (debug == 2) return half4(0.3, 0.3, 0.3, 1.0);
            return half4(a0, 1.0h);
        }

        half agree = 0.0h;
        half globalAgree = 0.0h;
        half m = 0.0h;
        half minWeight = 0.0h;
        half learnedConf = 1.0h;
        half3 c = half3(0.0h);
        int branch = 0;
        bool refined = false;
        bool protectShadow = false;
        half3 modelColor;
        float flowDiv = 0.0;
        float fpErrPx = 0.0;
        if (!isStatic) {
            if (abs(t - 0.5) > 0.01) {
                fpErrPx = length(((q + (t - 0.5) * v * px) - in.uv) / px);
            }
            float2 xa = q + fa * px, xb = q + fb * px;
            bool validA = inFrame(xa, px), validB = inFrame(xb, px);
            if (!validA || !validB) {
                if (debug == 2) return half4(1.0, 0.0, 1.0, 1.0);
                half3 edge;
                if (validA) edge = A.sample(s, xa).rgb;
                else if (validB) edge = B.sample(s, xb).rgb;
                else edge = t < 0.5 ? a0 : b0;
                return half4(edge, 1.0h);
            }
            half3 a = A.sample(s, xa).rgb, b = B.sample(s, xb).rgb;
            agree = cdiff(a, b);
            if (video) globalAgree = videoGlobalDisagreement(agree, gc, v, xa, xb, px, P.scale, A, B, s);
            half2 mk = K.sample(s, q).rg;
            protectShadow = lowLight && mk.g >= foregroundConfidence && shadowSamples(a, b, 0.40h);
            // A poor bilinear match at a motion boundary can straddle two distinct surfaces.
            // In shadows, a nearby matching pair can come from an unrelated surface.
            if (!video && !protectShadow && agree >= 0.03h * tol) {
                float2 nsz = float2(N.get_width(), N.get_height());
                int2 base = int2(floor(q * nsz - 0.5));
                int2 limit = int2(nsz) - 1;
                half4 n00 = N.read(flowCorner(base, limit, 0));
                half4 n10 = N.read(flowCorner(base, limit, 1));
                half4 n01 = N.read(flowCorner(base, limit, 2));
                half4 n11 = N.read(flowCorner(base, limit, 3));
                float2 v00 = (float2(n00.zw) - float2(n00.xy)) * P.scale;
                float2 v10 = (float2(n10.zw) - float2(n10.xy)) * P.scale;
                float2 v01 = (float2(n01.zw) - float2(n01.xy)) * P.scale;
                float2 v11 = (float2(n11.zw) - float2(n11.xy)) * P.scale;
                float div = max(max(length(v00 - v10), length(v00 - v01)),
                                max(length(v11 - v10), length(v11 - v01)));
                flowDiv = div;
                if (div > 2.0) {
                    half bestDiff = agree * 0.75h;
                    int2 nearest = int2(floor(q * nsz));
                    // Search two texels beyond each edge of the bilinear footprint when
                    // its local taps still disagree across a strong motion boundary.
                    #pragma clang loop unroll(disable)
                    for (int i = 0; i < 8; i++) {
                        if (i == 4 && (div <= 6.0 || bestDiff < 0.08h * tol)) break;
                        bool odd = (i & 1) != 0;
                        half4 nc;
                        if (i < 4) {
                            nc = i < 2 ? (odd ? n10 : n00) : (odd ? n11 : n01);
                        } else {
                            int offset = odd ? 3 : -2;
                            int2 coord = i < 6 ? int2(base.x + offset, nearest.y)
                                               : int2(nearest.x, base.y + offset);
                            nc = N.read(uint2(clamp(coord, int2(0), limit)));
                        }
                        float2 vc = (float2(nc.zw) - float2(nc.xy)) * P.scale;
                        float2 qc = in.uv - (t - 0.5) * vc * px;
                        float2 xac = qc + float2(nc.xy) * P.scale * px;
                        float2 xbc = qc + float2(nc.zw) * P.scale * px;
                        if (!inFrame(xac, px) || !inFrame(xbc, px)) continue;
                        half3 ac = A.sample(s, xac).rgb, bc = B.sample(s, xbc).rgb;
                        half dc = cdiff(ac, bc);
                        if (dc >= bestDiff) continue;
                        bestDiff = dc;
                        refined = true;
                        activeN = nc;
                        v = vc;
                        q = qc;
                        xa = xac;
                        xb = xbc;
                        a = ac;
                        b = bc;
                    }
                    if (refined) {
                        agree = bestDiff;
                        fpErrPx = 0.0;
                        mk = K.sample(s, q).rg;
                    }
                }
            }
            // Sample visibility and confidence at the midpoint of the selected trajectory.
            m = mk.r;
            learnedConf = P.hasLearnedConf != 0 ? clamp(mk.g, 0.0h, 1.0h) : 1.0h;
            c = video ? videoNeuralBlend(a, b, m, t) : neuralBlend(a, b, m, t, minWeight);
            modelColor = c;
            // A sample on a static overlay is occluded. Video keeps coherent matches intact
            // at the same threshold used in the fast pass.
            if (!protectShadow && agree >= (video ? videoGlobalMinDisagreement : 0.03h * tol) && length(v) > 1.0) {
                float2 d1 = float2(1.5, 1.5) * px, d2 = float2(-1.5, 1.5) * px;
                bool staticA = cdiff(a, B.sample(s, xa).rgb) < 0.01h
                    && cdiff(A.sample(s, xa + d1).rgb, B.sample(s, xa + d1).rgb) < 0.01h
                    && cdiff(A.sample(s, xa + d2).rgb, B.sample(s, xa + d2).rgb) < 0.01h;
                bool staticB = cdiff(b, A.sample(s, xb).rgb) < 0.01h
                    && cdiff(B.sample(s, xb + d1).rgb, A.sample(s, xb + d1).rgb) < 0.01h
                    && cdiff(B.sample(s, xb + d2).rgb, A.sample(s, xb + d2).rgb) < 0.01h;
                if (video) {
                    staticA = staticA && staticEdge(xa, px, a, A, B, s);
                    staticB = staticB && staticEdge(xb, px, b, B, A, s);
                }
                if (staticA && !staticB) { c = b; branch = 2; }
                if (staticB && !staticA) { c = a; branch = 2; }
            }
        }

        // Video only tests dominant motion, which can recover rigid pans and periodic credits.
        // Games and Anime also use local classic candidates to recover crisp details.
        bool fullSearch = agree >= 0.04h * tol;
        bool optimized = debug == 0;
        bool lowOverhead = P.lowOverhead != 0;
        int localCount = 2 + gc;
        int neighborCount = lowOverhead ? 16 : 24;
        int start = video ? 2 : 0;
        int count = isStatic ? 2 : localCount + (!video && fullSearch && !protectShadow ? neighborCount : 0);
        float2 fsize = float2(FA.get_width(), FA.get_height());
        Cand best = { 100.0f, half3(0.0h), -1, float2(0.0) };
        half cleanScore = video ? videoGlobalScoreLimit(globalAgree) : 0.03h * tol;
        half exactScore = 0.01h * tol;
        half earlyScore = max(exactScore, min(cleanScore, 0.25h * agree));
        // A different trajectory needs a decisive two-sided match and clear model disagreement.
        half conflictingLimit = agree >= 0.12h * tol ? min(cleanScore, 0.25h * agree) : 0.0h;
        float2 previousNeighbor = float2(0.0);
        for (int i = start; i < count && (!video || cleanScore > 0.0h); i++) {
            if (!video && !isStatic && best.kind == 3) {
                if (fullSearch && i == 1 && best.score <= cleanScore) i = 2;
                if (i >= count) break;
                if (fullSearch && i >= 2 && i < localCount && best.score < exactScore) i = localCount;
                if (fullSearch && i >= localCount && ((i - localCount) % 8) == 0 && best.score <= 0.08h * tol) break;
            }
            float2 cv = candidate(i, in.uv, fsize, P.fscale, gc, globals, FA, FB, s, lowOverhead);
            if (video && length(cv) < 0.5) continue;
            if (isStatic) {
                if (length(cv) < 1.0) continue;
                bool dominant = false;
                for (int g = 0; g < gc; g++)
                    dominant = dominant || (length(globals[g]) >= 0.5 && length(cv - globals[g]) < 6.0);
                if (dominant) continue;
            } else if (optimized && i < localCount) {
                // The local stage has at most six entries (two fields and four global vectors).
                if (best.kind >= 0 && all(cv == best.v)) continue;
                bool duplicate = false;
                for (int j = 2; j < i; j++) duplicate |= all(cv == globals[j - 2]);
                if (duplicate) continue;
            } else if (optimized && lowOverhead) {
                // A repeated motion has already faced an equal or looser score limit.
                bool duplicate = (best.kind >= 0 && all(cv == best.v))
                    || (i > localCount && all(cv == previousNeighbor));
                previousNeighbor = cv;
                if (duplicate) continue;
            }
            bool requireBoth = video || isStatic || (optimized && (!fullSearch || best.score < 1.0f));
            float scoreLimit = video ? min(float(cleanScore), best.score) : (optimized ? best.score : 100.0f);
            Cand cc = evalCand(cv, in.uv, t, px, P.fscale, tol, A, B, FA, FB, s,
                               requireBoth, scoreLimit, video, globalRank(cv, gc, globals));
            if (video && cc.kind != 3) continue;
            if (isStatic) {
                if (cc.kind == 3 && cc.score < cleanScore && cdiff(cc.c, A.sample(s, in.uv).rgb) > 0.05h) {
                    if (debug == 2) return half4(0.2, 0.4, 1.0, 1.0);
                    return half4(cc.c, 1.0h);
                }
                continue;
            }
            if (protectShadow && cdiff(cc.c, modelColor) > shadowMatchTolerance) continue;
            if (protectShadow && cc.kind == 3 && length(cv - v) > neuralMotionTolerance
                && cc.score >= conflictingLimit) continue;
            if (cc.score < best.score) best = cc;
            if (best.kind == 3 && (video ? best.score == 0.0f :
                (fullSearch ? best.score < earlyScore : optimized && best.score == 0.0f))) break;
        }
        if (isStatic) {
            if (debug == 2) return half4(0.3, 0.3, 0.3, 1.0);
            return half4(A.sample(s, in.uv).rgb, 1.0h);
        }
        if (debug == 3) {
            const half3 k[5] = { half3(0.5, 0.5, 0.5), half3(1, 0, 0), half3(1, 0, 1), half3(0.2, 0.4, 1), half3(0, 0.6, 0) };
            return half4(k[best.kind + 1] * (best.kind == 3 && best.score >= cleanScore ? 0.5h : 1.0h), 1.0h);
        }
        // Clean, or a good match on a dominant motion (measured over large areas, so reliable even
        // where sub-pixel resampling of sharp edges keeps the colour match from being exact).
        bool clean = best.kind == 3 && best.score < cleanScore;
        if (!video && !clean && best.kind == 3 && best.score < 0.1h * tol) {
            for (int g = 0; g < gc && !clean; g++)
                clean = length(globals[g]) >= 0.5 && length(best.v - globals[g]) < 1.0;
        }
        bool betterBoth = !video && best.kind == 3 && fullSearch && best.score < 0.5h * agree;
        // A winning two-sided match is also below the anime cut threshold.
        if (optimized && (clean || betterBoth)) return half4(best.c, 1.0h);

        // A one-sided classic repair must agree with the model on that same side.
        bool oneSided = false;
        if (!video && agree >= 0.1h * tol && (best.kind == 1 || best.kind == 2)) {
            bool sideA = best.kind == 1;
            oneSided = sideA ? m > 0.75h : m < 0.25h;
            if (!oneSided) {
                // Only a possible one-sided repair needs an individual model color.
                float2 q;
                half4 n;
                if (refined) {
                    n = activeN;
                    q = in.uv - (t - 0.5) * v * px;
                } else {
                    n = midpointFlow(in.uv, t, px, P.scale, N, s, q);
                }
                float2 x = q + float2(sideA ? n.xy : n.zw) * P.scale * px;
                half3 side = (sideA ? A : B).sample(s, x, level(0)).rgb;
                oneSided = cdiff(best.c, side) < 0.05h * tol;
            }
        }
        if (clean || betterBoth || oneSided) {
            c = best.c; v = best.v; agree = half(best.score); branch = 1;
        }

        // Anime: where the two warped samples disagree, the drawing itself changed. Don't morph
        // between drawings: show the temporally nearer one, carried along the camera motion.
        if (P.content == 2 && agree > 0.12h * tol) {
            float2 g = gc > 0 ? globals[0] : float2(0.0);
            float bd = 12.0;
            for (int k = 0; k < gc; k++) {
                float d = length(v - globals[k]);
                if (d < bd) { bd = d; g = globals[k]; }
            }
            if (debug == 2) return half4(1.0, 0.6, 0.0, 1.0);
            return half4(t < 0.5 ? A.sample(s, in.uv - t * g * px).rgb : B.sample(s, in.uv + (1.0 - t) * g * px).rgb, 1.0);
        }

        // A confident local trajectory should not be blended with a different surface's pan.
        bool lowLearnedConf = learnedConf < cleanConfidenceThreshold;
        bool nonGlobal = globalRank(v, gc, globals, neuralMotionTolerance) == 2;
        bool confidentLocal = P.hasLearnedConf != 0 && learnedConf >= foregroundConfidence && nonGlobal && length(v) > 2.0;
        bool uncertain = video ? (agree > 0.10h || fpErrPx > 3.5 || lowLearnedConf)
                               : (!confidentLocal && (agree > 0.14h * tol || lowLearnedConf));
        if (branch == 0 && !protectShadow && uncertain) {
            float bidirErr = length(float2(activeN.xy) + float2(activeN.zw));
            half conf;
            half confidenceLimit = 1.0h;
            if (video) {
                // Coherent disocclusions select the exposed side. Shear between two visible,
                // disagreeing surfaces is weaker evidence than a failed trajectory.
                half visibilityMix = smoothstep(0.10h, 0.35h, min(m, 1.0h - m));
                half shear = 0.0h;
                if (nonGlobal && agree > 0.18h && visibilityMix > 0.0h) {
                    float2 nsz = float2(N.get_width(), N.get_height());
                    int2 base = int2(floor(q * nsz - 0.5));
                    int2 limit = int2(nsz) - 1;
                    float2 v00 = modelMotion(N.read(flowCorner(base, limit, 0)));
                    float2 v10 = modelMotion(N.read(flowCorner(base, limit, 1)));
                    float2 v01 = modelMotion(N.read(flowCorner(base, limit, 2)));
                    float2 v11 = modelMotion(N.read(flowCorner(base, limit, 3)));
                    float flowDivModel = max(max(length(v00 - v10), length(v00 - v01)),
                                             max(length(v11 - v10), length(v11 - v01)));
                    // The corner vectors are in model input pixels at every output resolution.
                    shear = smoothstep(4.0h, 11.0h, half(flowDivModel));
                }
                half ghost = smoothstep(0.18h, 0.28h, agree) * shear * visibilityMix;
                half bidir = smoothstep(1.5h, 4.0h, half(bidirErr));
                half mismatch = smoothstep(0.10h, 0.24h, agree);
                // A failed midpoint solve is independent of the temporal blend weights.
                half trajectory = smoothstep(3.5h, 11.5h, half(fpErrPx));
                confidenceLimit = 1.0h - max(trajectory, 0.30h * mismatch * ghost);
                conf = 1.0h - mismatch * bidir;
            } else {
                half bidirBad = clamp(half((bidirErr - 1.5) / 3.5), 0.0h, 1.0h);
                half blendMix = smoothstep(0.15h, 0.38h, minWeight);
                half divBad = nonGlobal ? clamp(half((flowDiv - 8.0) / 14.0), 0.0h, 1.0h) * blendMix : 0.0h;
                half fpBad = clamp(half((fpErrPx - 3.5) / 8.0), 0.0h, 1.0h) * blendMix;
                half ghostBad = (nonGlobal && length(v) > 4.0 && agree > 0.22h * tol) ? blendMix : 0.0h;
                half geomBad = max(max(bidirBad, ghostBad), max(divBad, fpBad));
                half agreeBad = clamp((agree - 0.14h * tol) / (0.22h * tol), 0.0h, 1.0h);
                conf = 1.0h - geomBad * agreeBad;
            }
            if (lowLearnedConf) {
                half learnedGate = smoothstep(rejectConfidenceThreshold, cleanConfidenceThreshold, learnedConf);
                confidenceLimit = min(confidenceLimit, learnedGate);
            }
            half weight = min(conf, confidenceLimit);
            if (!video && debug == 2 && weight < 0.5h) return half4(1.0h, 0.25h, 0.75h, 1.0h);
            if (weight < 0.999h) {
                half3 nearest = compensatedNearest(in.uv, t, px, v, gc, globals, A, B, s, a0, b0);
                if (video && conf < confidenceLimit) {
                    // Opposing flow supports motion even when the vectors are asymmetric.
                    // A large color jump to the nearest frame can replace that moving surface.
                    float motion = length(modelMotion(activeN));
                    half opposed = smoothstep(1.0h, 1.3h, half(motion / max(bidirErr, 0.01)));
                    half colorJump = smoothstep(0.05h, 0.15h, cdiff(nearest, c));
                    weight = min(confidenceLimit, mix(conf, 1.0h, opposed * colorJump));
                }
                if (debug == 2 && weight < 0.5h) return half4(1.0h, 0.25h, 0.75h, 1.0h);
                c = mix(nearest, c, weight);
            }
        }

        if (debug == 2) return branch == 1 ? half4(0.2, 0.4, 1.0, 1.0) : (branch == 2 ? half4(1.0, 0.0, 1.0, 1.0) : half4(0.0, 0.6, 0.0, 1.0));
        if (debug == 1) {
            float mag = length(v);
            half3 hue = 0.5h + 0.5h * cos(half(atan2(v.y, v.x)) + half3(0.0h, 2.094h, 4.188h));
            c = mix(c, hue, half(clamp(mag / 40.0, 0.0, 0.85)));
        }
        return half4(c, 1.0);
    }
    """

    private struct InterpolationPipelines {
        let interpPipeline: MTLRenderPipelineState
        let neuralPipeline: MTLRenderPipelineState
        let interpNoDebugPipeline: MTLRenderPipelineState
        let neuralNoDebugPipeline: MTLRenderPipelineState
        let interpFastPipeline: MTLRenderPipelineState
        let interpComplexPipeline: MTLRenderPipelineState
        let neuralFastPipeline: MTLRenderPipelineState
        let neuralFastConfidencePipeline: MTLRenderPipelineState
        let videoNeuralFastPipeline: MTLRenderPipelineState
        let videoNeuralFastConfidencePipeline: MTLRenderPipelineState
        let neuralComplexPipeline: MTLRenderPipelineState
        let fastStencilState: MTLDepthStencilState
        let complexStencilState: MTLDepthStencilState

        init(device: MTLDevice, library: MTLLibrary, vertex: MTLFunction, pixelFormat: MTLPixelFormat) throws {
            func pipeline(_ frag: String, stencil: Bool = false, diagnostics: Bool? = nil,
                          learnedConfidence: Bool? = nil, videoFastPass: Bool = false) throws -> MTLRenderPipelineState {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vertex
                let constants = MTLFunctionConstantValues()
                if var diagnostics {
                    constants.setConstantValue(&diagnostics, type: .bool, index: 0)
                }
                var isHDR = pixelFormat == .rgba16Float
                constants.setConstantValue(&isHDR, type: .bool, index: 1)
                if var learnedConfidence {
                    constants.setConstantValue(&learnedConfidence, type: .bool, index: 2)
                    var video = videoFastPass
                    constants.setConstantValue(&video, type: .bool, index: 3)
                }
                desc.fragmentFunction = try library.makeFunction(name: frag, constantValues: constants)
                desc.colorAttachments[0].pixelFormat = pixelFormat
                if stencil { desc.stencilAttachmentPixelFormat = .stencil8 }
                return try device.makeRenderPipelineState(descriptor: desc)
            }
            interpPipeline = try pipeline("fg_interp", diagnostics: true)
            neuralPipeline = try pipeline("fg_neural", diagnostics: true)
            interpNoDebugPipeline = try pipeline("fg_interp", diagnostics: false)
            neuralNoDebugPipeline = try pipeline("fg_neural", diagnostics: false)
            interpFastPipeline = try pipeline("fg_interp_fast", stencil: true)
            interpComplexPipeline = try pipeline("fg_interp", stencil: true, diagnostics: false)
            neuralFastPipeline = try pipeline("fg_neural_fast", stencil: true, learnedConfidence: false)
            neuralFastConfidencePipeline = try pipeline("fg_neural_fast", stencil: true, learnedConfidence: true)
            videoNeuralFastPipeline = try pipeline("fg_neural_fast", stencil: true, learnedConfidence: false,
                                                   videoFastPass: true)
            videoNeuralFastConfidencePipeline = try pipeline("fg_neural_fast", stencil: true, learnedConfidence: true,
                                                             videoFastPass: true)
            neuralComplexPipeline = try pipeline("fg_neural", stencil: true, diagnostics: false)

            func stencilState(compare: MTLCompareFunction, pass: MTLStencilOperation) throws -> MTLDepthStencilState {
                let stencil = MTLStencilDescriptor()
                stencil.stencilCompareFunction = compare
                stencil.depthStencilPassOperation = pass
                stencil.stencilFailureOperation = .keep
                stencil.depthFailureOperation = .keep
                let desc = MTLDepthStencilDescriptor()
                desc.frontFaceStencil = stencil
                desc.backFaceStencil = stencil
                guard let state = device.makeDepthStencilState(descriptor: desc) else {
                    throw FGError("no stencil state")
                }
                return state
            }
            fastStencilState = try stencilState(compare: .always, pass: .replace)
            complexStencilState = try stencilState(compare: .equal, pass: .keep)
        }
    }

    init(device: MTLDevice, pixelFormat: MTLPixelFormat, passthroughOnly: Bool = false) throws {
        self.device = device
        guard let q = device.makeCommandQueue() else { throw FGError("no Metal command queue") }
        queue = q

        // Explicit 1× never interpolates. Auto can return to interpolation on any frame.
        let source = passthroughOnly ? Self.blitSource : Self.shaderSource
        let library = try device.makeLibrary(source: source, options: nil)
        guard let vertex = library.makeFunction(name: "fg_vertex"),
              let blit = library.makeFunction(name: "fg_blit") else { throw FGError("missing blit shader") }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertex
        desc.fragmentFunction = blit
        desc.colorAttachments[0].pixelFormat = pixelFormat
        blitPipeline = try device.makeRenderPipelineState(descriptor: desc)
        interpolation = passthroughOnly ? nil : try InterpolationPipelines(
            device: device, library: library, vertex: vertex, pixelFormat: pixelFormat)

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        guard let s = device.makeSamplerState(descriptor: sd) else { throw FGError("no sampler") }
        sampler = s
    }

    enum Job {
        case single(CapturedFrame)
        case interpolate(CapturedFrame, CapturedFrame, flow: (a: MTLTexture, b: MTLTexture), t: Float)

        /// Identifies the displayed image without retaining frames or flow textures.
        enum Identity: Equatable {
            case single(UInt64, debugMode: Int32)
            case interpolate(UInt64, UInt64, phaseBits: UInt32, debugMode: Int32)
        }

        func identity(debugMode: Int32) -> Identity {
            switch self {
            case .single(let f):
                return .single(f.index, debugMode: debugMode)
            case .interpolate(let a, let b, _, let t):
                return .interpolate(a.index, b.index, phaseBits: t.bitPattern, debugMode: debugMode)
            }
        }
    }

    /// Present one job to the layer if a render slot, drawable and command buffer are available.
    @discardableResult
    func draw(_ job: Job, to layer: CAMetalLayer, debugFlow: Bool = false, debugMode: Int32? = nil,
              targetTime: Double? = nil, stats: Stats? = nil) -> Bool {
        guard inFlightLock.withLock({
            guard inFlightRenders < inFlightRenderLimit else { return false }
            inFlightRenders += 1
            return true
        }) else {
            stats?.recordDrawable(wait: 0, available: false)
            return false
        }

        let tex: MTLTexture
        switch job {
        case .single(let f): tex = f.texture
        case .interpolate(let a, _, _, _): tex = a.texture
        }
        let size = CGSize(width: tex.width, height: tex.height)
        if layer.drawableSize != size { layer.drawableSize = size }   // render 1:1 with the capture

        let waitStart = CACurrentMediaTime()
        let next = layer.nextDrawable()
        stats?.recordDrawable(wait: CACurrentMediaTime() - waitStart, available: next != nil)
        guard let drawable = next,
              let cmd = queue.makeCommandBuffer() else {
            releaseRenderSlot()
            return false
        }
        guard encode(job, into: drawable.texture, cmd: cmd, debugFlow: debugFlow, debugMode: debugMode) else {
            releaseRenderSlot()
            return false
        }
        if let targetTime, let stats {
            drawable.addPresentedHandler { d in
                if d.presentedTime > 0 { stats.recordPresented(offset: d.presentedTime - targetTime) }
            }
        }
        cmd.present(drawable)
        cmd.addCompletedHandler { [self] _ in releaseRenderSlot() }
        cmd.commit()
        return true
    }

    private func releaseRenderSlot() {
        inFlightLock.withLock { inFlightRenders -= 1 }
    }

    /// Encode a job into an arbitrary render target (also used by the self-test).
    /// What the renderer is tuned for; set by the session.
    var content: ContentType = .games
    /// Use the neural model's motion when a frame has it (else the classic fields).
    var engine: Engine = .neural
    /// Anime uses the classic warp unless the model was fine-tuned on anime.
    var neuralForAnime = false
    var lowOverheadGamesWarp = false

    private func stencilTexture(width: Int, height: Int) -> MTLTexture? {
        stencilLock.withLock {
            if let cached = stencilTexture, cached.width == width, cached.height == height { return cached }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .stencil8,
                                                               width: width, height: height, mipmapped: false)
            desc.usage = .renderTarget
            desc.storageMode = device.supportsFamily(.apple3) ? .memoryless : .private
            let texture = device.makeTexture(descriptor: desc)
            stencilTexture = texture
            return texture
        }
    }

    @discardableResult
    func encode(_ job: Job, into target: MTLTexture, cmd: MTLCommandBuffer, debugFlow: Bool = false,
                debugMode: Int32? = nil, useFastPass: Bool = true) -> Bool {
        let debug = debugMode ?? (debugFlow ? DebugView.flow : .off).mode
        let content = self.content
        let lowOverhead: Int32 = content == .games && lowOverheadGamesWarp ? 1 : 0
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        if case .single(let f) = job {
            guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.setRenderPipelineState(blitPipeline)
            enc.setFragmentTexture(f.aux?.copy ?? f.texture, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            // Keep the source frame (and its IOSurface) alive until the GPU is done with it.
            cmd.addCompletedHandler { _ in _ = f }
            return true
        }

        guard case .interpolate(let a, let b, let flow, let t) = job, let pipes = interpolation else { return false }
        // Anime keeps the classic warp unless the model was fine-tuned on anime.
        let neural = engine == .neural && (content != .anime || neuralForAnime) ? b.aux?.neural : nil
        if useFastPass && debug == 0 && (neural != nil || content != .anime),
           let attachment = pass.stencilAttachment,
           let texture = stencilTexture(width: target.width, height: target.height) {
            attachment.texture = texture
            attachment.loadAction = .clear
            attachment.clearStencil = 0
            attachment.storeAction = .dontCare
        }
        let useStencil = pass.stencilAttachment?.texture != nil
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setFragmentSamplerState(sampler, index: 0)
        let pipeline: MTLRenderPipelineState
        if let nf = neural {
            pipeline = useStencil ? pipes.neuralComplexPipeline
                : (debug == 0 ? pipes.neuralNoDebugPipeline : pipes.neuralPipeline)
            enc.setFragmentTexture(a.aux?.copy ?? a.texture, index: 0)
            enc.setFragmentTexture(b.aux?.copy ?? b.texture, index: 1)
            enc.setFragmentTexture(nf.flow, index: 2)
            enc.setFragmentTexture(nf.mask, index: 3)
            var globals = b.aux?.globalMotion ?? []
            let mask = b.aux?.changeMask
            enc.setFragmentTexture(mask ?? nf.mask, index: 4)
            enc.setFragmentTexture(flow.a, index: 5)
            enc.setFragmentTexture(flow.b, index: 6)
            let hudMask = b.aux?.hudMask
            enc.setFragmentTexture(hudMask ?? mask ?? nf.mask, index: 7)
            var p = NeuralParams(
                t: t, debugFlow: debug,
                scale: SIMD2(Float(a.texture.width) / Float(nf.flow.width * 4),
                             Float(a.texture.height) / Float(nf.flow.height * 4)),
                globalCount: Int32(globals.count),
                hasMask: mask == nil ? 0 : 1,
                content: content == .games ? 0 : (content == .video ? 1 : 2),
                tol: content.matchTolerance,
                fscale: SIMD2(Float(a.texture.width) / Float(flow.a.width), Float(a.texture.height) / Float(flow.a.height)),
                hasHUDMask: hudMask == nil ? 0 : 1,
                hasLearnedConf: nf.mask.pixelFormat == .rg16Float ? 1 : 0,
                lowOverhead: lowOverhead)
            if globals.isEmpty { globals = [SIMD2(0, 0)] }
            enc.setFragmentBytes(&p, length: MemoryLayout<NeuralParams>.stride, index: 0)
            enc.setFragmentBytes(&globals, length: MemoryLayout<SIMD2<Float>>.stride * globals.count, index: 1)
        } else {
            pipeline = useStencil ? pipes.interpComplexPipeline
                : (debug == 0 ? pipes.interpNoDebugPipeline : pipes.interpPipeline)
            enc.setFragmentTexture(a.aux?.copy ?? a.texture, index: 0)
            enc.setFragmentTexture(b.aux?.copy ?? b.texture, index: 1)
            enc.setFragmentTexture(flow.a, index: 2)
            enc.setFragmentTexture(flow.b, index: 3)
            var globals = b.aux?.globalMotion ?? []
            let mask = b.aux?.changeMask
            enc.setFragmentTexture(mask ?? flow.a, index: 4)
            let hudMask = b.aux?.hudMask
            enc.setFragmentTexture(hudMask ?? mask ?? flow.a, index: 5)
            var p = InterpParams(
                t: t, debugFlow: debug,
                flowScale: SIMD2(Float(a.texture.width) / Float(flow.a.width),
                                 Float(a.texture.height) / Float(flow.a.height)),
                globalCount: Int32(globals.count),
                hasMask: mask == nil ? 0 : 1,
                content: content == .games ? 0 : (content == .video ? 1 : 2),
                tol: content.matchTolerance,
                hasHUDMask: hudMask == nil ? 0 : 1,
                lowOverhead: lowOverhead)
            if globals.isEmpty { globals = [SIMD2(0, 0)] }
            enc.setFragmentBytes(&p, length: MemoryLayout<InterpParams>.stride, index: 0)
            enc.setFragmentBytes(&globals, length: MemoryLayout<SIMD2<Float>>.stride * globals.count, index: 1)
        }
        cmd.addCompletedHandler { _ in _ = (a, b) }
        if useStencil {
            // Only pixels written by the fast shader replace stencil. Discards leave it at zero.
            let fastPipeline = if let neural, content == .video {
                neural.mask.pixelFormat == .rg16Float ? pipes.videoNeuralFastConfidencePipeline
                    : pipes.videoNeuralFastPipeline
            } else if let neural {
                neural.mask.pixelFormat == .rg16Float ? pipes.neuralFastConfidencePipeline : pipes.neuralFastPipeline
            } else {
                pipes.interpFastPipeline
            }
            enc.setRenderPipelineState(fastPipeline)
            enc.setDepthStencilState(pipes.fastStencilState)
            enc.setStencilReferenceValue(1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.setDepthStencilState(pipes.complexStencilState)
            enc.setStencilReferenceValue(0)
        }
        enc.setRenderPipelineState(pipeline)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        return true
    }

    func makeCommandBuffer() -> MTLCommandBuffer? { queue.makeCommandBuffer() }
}
