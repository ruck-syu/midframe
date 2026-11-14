import Metal
import QuartzCore

/// Draws either a single source frame or a motion-compensated in-between frame.
final class Renderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let blitPipeline: MTLRenderPipelineState
    private let interpPipeline: MTLRenderPipelineState
    private let neuralPipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState

    struct InterpParams {
        var t: Float
        var debugFlow: Int32
        var flowScale: SIMD2<Float>   // full-res px per flow px
        var globalCount: Int32
        var hasMask: Int32
        var content: Int32       // 0 games, 1 video, 2 anime
        var tol: Float           // colour-match tolerance scale (grain/compression noise)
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
    }

    static let shaderSource = """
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

    fragment float4 fg_blit(VOut in [[stage_in]],
                            texture2d<float> tex [[texture(0)]],
                            sampler s [[sampler(0)]]) {
        return float4(tex.sample(s, in.uv).rgb, 1.0);
    }

    struct InterpParams { float t; int debugFlow; float2 flowScale; int globalCount; int hasMask; int content; float tol; };

    inline float cdiff(float3 x, float3 y) { float3 d = abs(x - y); return max(d.x, max(d.y, d.z)); }

    inline bool inFrame(float2 uv, float2 px) {
        return all(uv >= 0.5 * px) && all(uv <= 1.0 - 0.5 * px);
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
    struct Cand { float score; float3 c; int kind; float2 v; };

    inline Cand evalCand(float2 v, float2 uv, float t, float2 px, float2 fscale, float tol,
                         texture2d<float> A, texture2d<float> B,
                         texture2d<float> FA, texture2d<float> FB, sampler s) {
        float2 xa = uv - t * v * px;
        float2 xb = uv + (1.0 - t) * v * px;
        float vtol = 6.0 + 0.1 * length(v);
        bool validA = inFrame(xa, px), validB = inFrame(xb, px);
        bool okA = validA && length(FA.sample(s, xa).xy * fscale - v) < vtol;
        bool okB = validB && length(FB.sample(s, xb).xy * fscale - v) < vtol;
        float3 a = A.sample(s, xa).rgb;
        float3 b = B.sample(s, xb).rgb;
        // Missing image data must not turn a clamped edge column into a moving band.
        if (!validA || !validB) {
            Cand edge;
            edge.v = v;
            edge.kind = validA ? 1 : (validB ? 2 : 0);
            edge.score = (validA || validB) ? 1.0 + 0.001 * length(v) : 3.0;
            edge.c = validA ? a : (validB ? b : (t < 0.5 ? A.sample(s, uv).rgb : B.sample(s, uv).rgb));
            return edge;
        }
        // Static content (HUD text, UI) can't be the source of moving content: if one side's sample
        // lands on something that is identical in both frames, that side is occluded by it.
        // Only relevant when the two sides disagree; a clean match needs no occlusion reasoning.
        if (length(v) > 1.0 && cdiff(a, b) >= 0.03 * tol) {
            // Checked over 3 taps so smooth moving texture doesn't pass by coincidence.
            float2 d1 = float2(1.5, 1.5) * px, d2 = float2(-1.5, 1.5) * px;
            bool staticA = cdiff(a, B.sample(s, xa).rgb) < 0.01
                && cdiff(A.sample(s, xa + d1).rgb, B.sample(s, xa + d1).rgb) < 0.01
                && cdiff(A.sample(s, xa + d2).rgb, B.sample(s, xa + d2).rgb) < 0.01;
            bool staticB = cdiff(b, A.sample(s, xb).rgb) < 0.01
                && cdiff(B.sample(s, xb + d1).rgb, A.sample(s, xb + d1).rgb) < 0.01
                && cdiff(B.sample(s, xb + d2).rgb, A.sample(s, xb + d2).rgb) < 0.01;
            if (staticA && !staticB) okA = false;
            if (staticB && !staticA) okB = false;
        }
        Cand r;
        r.v = v;
        // A two-sided match whose colours disagree is not credible: rank it below a clean one-sided
        // (occlusion) explanation, but above no explanation at all.
        if (okA && okB) { float d = cdiff(a, b); r.kind = 3; r.score = d < 0.1 * tol ? d : 1.5 + d; r.c = mix(a, b, t); }
        else if (okB)   { r.kind = 2; r.score = 1.0 + 0.001 * length(v); r.c = b; }
        else if (okA)   { r.kind = 1; r.score = 1.0 + 0.001 * length(v); r.c = a; }
        else            { r.kind = 0; r.score = 2.0 + cdiff(a, b); r.c = t < 0.5 ? a : b; }
        return r;
    }

    // Candidate vector i (full-res px): 0 = FA(p), 1 = FB(p), then the dominant motions, then the
    // fields' vectors at neighbours in 3 rings (motion boundaries are blurred at 1/8 res, and
    // occlusion bands need the background layer's vector from further away).
    inline float2 candidate(int i, float2 uv, float2 fsize, float2 fscale, int gc, constant float2* globals,
                            texture2d<float> FA, texture2d<float> FB, sampler s) {
        if (i < 2) return (i == 0 ? FA : FB).sample(s, uv).xy * fscale;
        if (i < 2 + gc) return globals[i - 2];
        int j = i - 2 - gc;
        const float2 dirs[4] = { float2(-1, 0), float2(1, 0), float2(0, -1), float2(0, 1) };
        const float radii[3] = { 1.5, 4.0, 10.0 };
        float2 o = dirs[(j % 8) >> 1] * radii[j / 8] / fsize;
        return ((j & 1) == 0 ? FA : FB).sample(s, uv + o).xy * fscale;
    }

    // Written as one candidate loop with a single evalCand call site: the shader stays small, which
    // keeps GPU occupancy high (an inlined copy per call site made every pixel pay for the worst path).
    fragment float4 fg_interp(VOut in [[stage_in]],
                              texture2d<float> A [[texture(0)]],
                              texture2d<float> B [[texture(1)]],
                              texture2d<float> FA [[texture(2)]],
                              texture2d<float> FB [[texture(3)]],
                              texture2d<float> M [[texture(4)]],
                              sampler s [[sampler(0)]],
                              constant InterpParams& P [[buffer(0)]],
                              constant float2* globals [[buffer(1)]]) {
        float2 size = float2(A.get_width(), A.get_height());
        float2 px = 1.0 / size;
        float2 fsize = float2(FA.get_width(), FA.get_height());
        float t = P.t;
        int gc = P.globalCount;

        // Fast path: no change anywhere content could have travelled from (the mask is grown by
        // half the largest dominant motion + 16 px) → static region; one read.
        if (P.hasMask != 0) {
            constexpr sampler ns(coord::normalized, filter::nearest, address::clamp_to_edge);
            if (M.sample(ns, in.uv).r == 0.0) {
                if (P.debugFlow == 2) return float4(0.15, 0.15, 0.15, 1.0);
                return float4(A.sample(s, in.uv).rgb, 1.0);
            }
        }

        // Static pixels (UI, HUD text, subtitles): identical in A and B → copy exactly, unless
        //  - a dominant motion g explains the pixel (A(p) reappears in B at p+g): it is moving content
        //    that merely looks the same at p in both frames, e.g. gaps between scrolling lines; or
        //  - a local (non-dominant) motion consistently puts different content here at time t: a
        //    moving object passing over static background. Dominant motions count as background
        //    behind static overlays.
        const float2 o[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        float3 a0 = A.sample(s, in.uv).rgb;
        float3 b0 = B.sample(s, in.uv).rgb;
        bool centreSame = cdiff(a0, b0) < 0.01;
        bool isStatic = false;
        if (centreSame) {
            int support = 0;
            for (int i = 0; i < 4; i++)
                support += cdiff(A.sample(s, in.uv + o[i] * px).rgb, B.sample(s, in.uv + o[i] * px).rgb) < 0.01 ? 1 : 0;
            bool explained = false, anyGlobal = false;
            for (int g = 0; g < gc && !explained; g++) {
                if (length(globals[g]) < 0.5) continue;
                anyGlobal = true;
                float2 gv = globals[g] * px;
                float m = max(cdiff(a0, B.sample(s, in.uv + gv).rgb), cdiff(b0, A.sample(s, in.uv - gv).rgb));
                // Looser than the static test: g is sub-pixel, so this compares resampled pixels.
                for (int i = 0; i < 4 && m < 0.08; i++) {
                    float2 q = in.uv + o[i] * 2.0 * px;
                    m = max(m, max(cdiff(A.sample(s, q).rgb, B.sample(s, q + gv).rgb),
                                   cdiff(B.sample(s, q).rgb, A.sample(s, q - gv).rgb)));
                }
                explained = m < 0.08;
            }
            // Games need neighbourhood support even under a pan: one coincidental colour
            // match must not freeze a moving texel. Two neighbours preserve HUD glyph edges.
            isStatic = !explained && (support == 4 || (anyGlobal && (P.content != 0 || support >= 2)));
        }

        // Anime: only rigid camera/layer motion (the dominant motions, or none) is interpolated.
        // Candidates 2 … 2+gc-1 are the dominant motions; index 2+gc stands for zero motion.
        bool anime = P.content == 2 && !isStatic;
        float tol = P.tol;
        Cand best;
        best.kind = -1; best.score = 1e9; best.c = a0; best.v = float2(0.0);
        int start = anime ? 2 : 0;
        int count = isStatic ? 2 : (anime ? 3 + gc : 2 + gc + 24);
        for (int i = start; i < count; i++) {
            if (!isStatic && !anime) {
                // Stop as soon as a good explanation is found.
                if (i == 1 && best.kind == 3 && best.score <= 0.03 * tol) i = 2;
                if (i >= 2 && i < 2 + gc && best.kind == 3 && best.score < 0.01 * tol) i = 2 + gc;
                if (i >= 2 + gc && ((i - 2 - gc) % 8) == 0 && best.kind == 3 && best.score <= 0.08 * tol) break;
            }
            float2 v = (anime && i == 2 + gc) ? float2(0.0)
                                             : candidate(i, in.uv, fsize, P.flowScale, gc, globals, FA, FB, s);
            if (isStatic) {
                if (length(v) < 1.0) continue;
                bool dominant = false;
                for (int g = 0; g < gc; g++)
                    dominant = dominant || (length(globals[g]) >= 0.5 && length(v - globals[g]) < 6.0);
                if (dominant) continue;
            }
            Cand c = evalCand(v, in.uv, t, px, P.flowScale, P.tol, A, B, FA, FB, s);
            if (isStatic) {
                if (c.kind == 3 && c.score < 0.03 * tol && cdiff(c.c, a0) > 0.05) { best = c; break; }
                continue;
            }
            if (c.score < best.score) best = c;
        }

        // Anime, and no rigid motion fits this pixel: it is a changing drawing (characters, effects).
        // Don't morph between two drawings: show the temporally nearer one, carried along with the
        // camera motion its region follows: the dominant motion closest to the local field vector,
        // or, where the drawing changed so much that the local vector is meaningless, the strongest
        // dominant motion (the camera; zero on a static shot).
        if (anime && !(best.kind == 3 && best.score < 0.03 * tol)) {
            float2 local = FA.sample(s, in.uv).xy * P.flowScale;
            float2 g = gc > 0 ? globals[0] : float2(0.0);
            float bd = 12.0;
            for (int k = 0; k < gc; k++) {
                float d = length(local - globals[k]);
                if (d < bd) { bd = d; g = globals[k]; }
            }
            float3 c = t < 0.5 ? A.sample(s, in.uv - t * g * px).rgb : B.sample(s, in.uv + (1.0 - t) * g * px).rgb;
            if (P.debugFlow == 2) return float4(1.0, 0.6, 0.0, 1.0);
            return float4(c, 1.0);
        }

        if (isStatic && best.kind != 3) {
            if (P.debugFlow == 2) return float4(0.3, 0.3, 0.3, 1.0);
            return float4(a0, 1.0);
        }

        float3 c = best.c;
        if (P.debugFlow == 2) {
            const float3 k[4] = { float3(1, 0, 0), float3(1, 0, 1), float3(0.2, 0.4, 1), float3(0, 0.6, 0) };
            return float4(k[max(best.kind, 0)], 1.0);
        }
        if (P.debugFlow == 1) {
            float2 v = best.v;
            float mag = length(v);
            float ang = atan2(v.y, v.x);
            float3 hue = 0.5 + 0.5 * cos(ang + float3(0.0, 2.094, 4.188));
            c = mix(c, hue, clamp(mag / 40.0, 0.0, 0.85));
        }
        return float4(c, 1.0);
    }

    struct NeuralParams { float t; int debugFlow; float2 scale; int globalCount; int hasMask; int content; float tol; float2 fscale; };

    // Warp from the neural model's midpoint fields (see NeuralFlow). N.xy / N.zw: where the content
    // at a midpoint pixel is in A / B (model input px; `scale` converts to full-res px); K: weight of A.
    // For t ≠ 0.5, each pixel follows its motion trajectory back to where it crosses the midpoint
    // (a fixed-point iteration on the field), so one inference per source frame serves every phase.
    fragment float4 fg_neural(VOut in [[stage_in]],
                              texture2d<float> A [[texture(0)]],
                              texture2d<float> B [[texture(1)]],
                              texture2d<float> N [[texture(2)]],
                              texture2d<float> K [[texture(3)]],
                              texture2d<float> M [[texture(4)]],
                              texture2d<float> FA [[texture(5)]],
                              texture2d<float> FB [[texture(6)]],
                              sampler s [[sampler(0)]],
                              constant NeuralParams& P [[buffer(0)]],
                              constant float2* globals [[buffer(1)]]) {
        float2 px = 1.0 / float2(A.get_width(), A.get_height());
        float t = P.t;
        int gc = P.globalCount;

        if (P.hasMask != 0) {
            constexpr sampler ns(coord::normalized, filter::nearest, address::clamp_to_edge);
            if (M.sample(ns, in.uv).r == 0.0) {
                if (P.debugFlow == 2) return float4(0.15, 0.15, 0.15, 1.0);
                return float4(A.sample(s, in.uv).rgb, 1.0);
            }
        }

        // Static pixels (UI, HUD text, subtitles): decided exactly as in the classic warp. Identical in
        // A and B and not explained by a dominant motion → copy, unless a local (non-dominant) motion
        // consistently carries different content over it (a moving object passing a static backdrop).
        {
            const float2 o[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
            float3 a0 = A.sample(s, in.uv).rgb, b0 = B.sample(s, in.uv).rgb;
            if (cdiff(a0, b0) < 0.01) {
                int support = 0;
                for (int i = 0; i < 4; i++)
                    support += cdiff(A.sample(s, in.uv + o[i] * px).rgb, B.sample(s, in.uv + o[i] * px).rgb) < 0.01 ? 1 : 0;
                bool explained = false, anyGlobal = false;
                for (int g = 0; g < gc && !explained; g++) {
                    if (length(globals[g]) < 0.5) continue;
                    anyGlobal = true;
                    float2 gv = globals[g] * px;
                    float mm = max(cdiff(a0, B.sample(s, in.uv + gv).rgb), cdiff(b0, A.sample(s, in.uv - gv).rgb));
                    for (int i = 0; i < 4 && mm < 0.08; i++) {
                        float2 qq = in.uv + o[i] * 2.0 * px;
                        mm = max(mm, max(cdiff(A.sample(s, qq).rgb, B.sample(s, qq + gv).rgb),
                                         cdiff(B.sample(s, qq).rgb, A.sample(s, qq - gv).rgb)));
                    }
                    explained = mm < 0.08;
                }
                if (!explained && (support == 4 || (anyGlobal && (P.content != 0 || support >= 2)))) {
                    float2 fsize = float2(FA.get_width(), FA.get_height());
                    for (int i = 0; i < 2; i++) {
                        float2 cv = candidate(i, in.uv, fsize, P.fscale, gc, globals, FA, FB, s);
                        if (length(cv) < 1.0) continue;
                        bool dominant = false;
                        for (int g = 0; g < gc; g++)
                            dominant = dominant || (length(globals[g]) >= 0.5 && length(cv - globals[g]) < 6.0);
                        if (dominant) continue;
                        Cand cc = evalCand(cv, in.uv, t, px, P.fscale, P.tol, A, B, FA, FB, s);
                        if (cc.kind == 3 && cc.score < 0.03 * P.tol && cdiff(cc.c, a0) > 0.05) {
                            if (P.debugFlow == 2) return float4(0.2, 0.4, 1.0, 1.0);
                            return float4(cc.c, 1.0);
                        }
                    }
                    if (P.debugFlow == 2) return float4(0.3, 0.3, 0.3, 1.0);
                    return float4(a0, 1.0);
                }
            }
        }

        float2 q = in.uv;
        float4 n = N.sample(s, q);
        if (abs(t - 0.5) > 0.01) {
            for (int i = 0; i < 3; i++) {
                float2 v = (n.zw - n.xy) * P.scale;
                q = in.uv - (t - 0.5) * v * px;
                n = N.sample(s, q);
            }
        }
        float2 fa = n.xy * P.scale, fb = n.zw * P.scale;
        float2 v = fb - fa;                         // A→B motion of the content at this pixel
        float m = K.sample(s, q).r;
        float2 xa = q + fa * px, xb = q + fb * px;
        bool validA = inFrame(xa, px), validB = inFrame(xb, px);
        float3 a = A.sample(s, xa).rgb;
        float3 b = B.sample(s, xb).rgb;
        if (!validA || !validB) {
            float3 edge = validA ? a : (validB ? b : (t < 0.5 ? A.sample(s, in.uv).rgb : B.sample(s, in.uv).rgb));
            if (P.debugFlow == 2) return float4(1.0, 0.0, 1.0, 1.0);
            return float4(edge, 1.0);
        }
        float wa = m * (1.0 - t), wb = (1.0 - m) * t;
        float3 c = (a * wa + b * wb) / max(wa + wb, 1e-4);
        float agree = cdiff(a, b);   // how well the two warped samples match
        int branch = 0;

        // A sample that lands on static content (identical in A and B: HUD, UI) can't be where moving
        // content came from: that side is occluded by the overlay, so use the other side alone.
        if (length(v) > 1.0 && agree >= 0.03 * P.tol) {
            float2 xa = q + fa * px, xb = q + fb * px;
            float2 d1 = float2(1.5, 1.5) * px, d2 = float2(-1.5, 1.5) * px;
            bool staticA = cdiff(a, B.sample(s, xa).rgb) < 0.01
                && cdiff(A.sample(s, xa + d1).rgb, B.sample(s, xa + d1).rgb) < 0.01
                && cdiff(A.sample(s, xa + d2).rgb, B.sample(s, xa + d2).rgb) < 0.01;
            bool staticB = cdiff(b, A.sample(s, xb).rgb) < 0.01
                && cdiff(B.sample(s, xb + d1).rgb, A.sample(s, xb + d1).rgb) < 0.01
                && cdiff(B.sample(s, xb + d2).rgb, A.sample(s, xb + d2).rgb) < 0.01;
            if (staticA && !staticB) { c = b; branch = 2; }
            if (staticB && !staticA) { c = a; branch = 2; }
        }

        // Hybrid: the classic candidates (exact block matches, dominant motions) are tried too. A
        // clean two-sided classic match wins ties: it is exact on rigid motion, text and pans, where
        // the model's soft 1/4-res fields blur edges or miss periodic motion. Everywhere classic has
        // no clean answer (deforming, blurred, noisy real content) the model decides.
        {
            float2 fsize = float2(FA.get_width(), FA.get_height());
            Cand best;
            best.kind = -1; best.score = 1e9; best.c = c; best.v = v;
            int count = 2 + gc + 24;
            for (int i = 0; i < count; i++) {
                if (i == 1 && best.kind == 3 && best.score <= 0.03 * P.tol) i = 2;
                if (i >= 2 && i < 2 + gc && best.kind == 3 && best.score < 0.01 * P.tol) i = 2 + gc;
                if (i >= 2 + gc && ((i - 2 - gc) % 8) == 0 && best.kind == 3 && best.score <= 0.08 * P.tol) break;
                float2 cv = candidate(i, in.uv, fsize, P.fscale, gc, globals, FA, FB, s);
                Cand cc = evalCand(cv, in.uv, t, px, P.fscale, P.tol, A, B, FA, FB, s);
                if (cc.score < best.score) best = cc;
            }
            bool onDominant = false;
            for (int g = 0; g < gc; g++)
                onDominant = onDominant || (length(globals[g]) >= 0.5 && length(best.v - globals[g]) < 1.0);
            // Clean, or a good match on a dominant motion (measured over large areas, so reliable even
            // where sub-pixel resampling of sharp edges keeps the colour match from being exact).
            bool clean = best.kind == 3 && (best.score < 0.03 * P.tol || (onDominant && best.score < 0.1 * P.tol));
            // A one-sided classic repair must agree with the model on that same side.
            bool sideConsistent = (best.kind == 1 && (m > 0.75 || cdiff(best.c, a) < 0.05 * P.tol))
                || (best.kind == 2 && (m < 0.25 || cdiff(best.c, b) < 0.05 * P.tol));
            bool better = (best.kind == 3 && agree >= 0.04 * P.tol && best.score < 0.5 * agree)
                // a consistent one-sided (occlusion) explanation where the model's samples conflict
                || (sideConsistent && agree >= 0.1 * P.tol);
            if (P.debugFlow == 3) {
                const float3 k[5] = { float3(0.5, 0.5, 0.5), float3(1, 0, 0), float3(1, 0, 1), float3(0.2, 0.4, 1), float3(0, 0.6, 0) };
                return float4(k[best.kind + 1] * (best.kind == 3 && best.score >= 0.03 * P.tol ? 0.5 : 1.0), 1.0);
            }
            if (clean || better) { c = best.c; v = best.v; agree = best.score; branch = 1; }
        }

        // Anime: where the two warped samples disagree, the drawing itself changed. Don't morph
        // between drawings: show the temporally nearer one, carried along the camera motion.
        if (P.content == 2 && agree > 0.12 * P.tol) {
            float2 g = gc > 0 ? globals[0] : float2(0.0);
            float bd = 12.0;
            for (int k = 0; k < gc; k++) {
                float d = length(v - globals[k]);
                if (d < bd) { bd = d; g = globals[k]; }
            }
            if (P.debugFlow == 2) return float4(1.0, 0.6, 0.0, 1.0);
            return float4(t < 0.5 ? A.sample(s, in.uv - t * g * px).rgb : B.sample(s, in.uv + (1.0 - t) * g * px).rgb, 1.0);
        }

        if (P.debugFlow == 2) return branch == 1 ? float4(0.2, 0.4, 1.0, 1.0) : (branch == 2 ? float4(1.0, 0.0, 1.0, 1.0) : float4(0.0, 0.6, 0.0, 1.0));
        if (P.debugFlow == 1) {
            float mag = length(v);
            float3 hue = 0.5 + 0.5 * cos(atan2(v.y, v.x) + float3(0.0, 2.094, 4.188));
            c = mix(c, hue, clamp(mag / 40.0, 0.0, 0.85));
        }
        return float4(c, 1.0);
    }
    """

    init(device: MTLDevice, pixelFormat: MTLPixelFormat) throws {
        self.device = device
        guard let q = device.makeCommandQueue() else { throw FGError("no Metal command queue") }
        queue = q

        let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        func pipeline(_ frag: String) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "fg_vertex")
            desc.fragmentFunction = library.makeFunction(name: frag)
            desc.colorAttachments[0].pixelFormat = pixelFormat
            return try device.makeRenderPipelineState(descriptor: desc)
        }
        blitPipeline = try pipeline("fg_blit")
        interpPipeline = try pipeline("fg_interp")
        neuralPipeline = try pipeline("fg_neural")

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

        /// Same frames and phase → identical output; lets the caller skip a redundant redraw.
        var identity: String {
            switch self {
            case .single(let f): return "s\(f.index)"
            case .interpolate(let a, let b, _, let t): return "i\(a.index)-\(b.index)@\(t)"
            }
        }
    }

    /// Present one job to the layer. Returns false if no drawable was available this vsync.
    @discardableResult
    func draw(_ job: Job, to layer: CAMetalLayer, debugFlow: Bool = false, debugMode: Int32? = nil,
              targetTime: Double? = nil, stats: Stats? = nil) -> Bool {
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
              let cmd = queue.makeCommandBuffer() else { return false }
        encode(job, into: drawable.texture, cmd: cmd, debugFlow: debugFlow, debugMode: debugMode)
        if let targetTime, let stats {
            drawable.addPresentedHandler { d in
                if d.presentedTime > 0 { stats.recordPresented(offset: d.presentedTime - targetTime) }
            }
        }
        cmd.present(drawable)
        cmd.commit()
        return true
    }

    /// Encode a job into an arbitrary render target (also used by the self-test).
    /// What the renderer is tuned for; set by the session.
    var content: ContentType = .games
    /// Use the neural model's motion when a frame has it (else the classic fields).
    var engine: Engine = .neural
    /// Anime uses the classic warp unless the model was fine-tuned on anime.
    var neuralForAnime = false

    func encode(_ job: Job, into target: MTLTexture, cmd: MTLCommandBuffer, debugFlow: Bool = false, debugMode: Int32? = nil) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setFragmentSamplerState(sampler, index: 0)

        switch job {
        case .single(let f):
            enc.setRenderPipelineState(blitPipeline)
            enc.setFragmentTexture(f.aux?.copy ?? f.texture, index: 0)
            // Keep the source frame (and its IOSurface) alive until the GPU is done with it.
            cmd.addCompletedHandler { _ in _ = f }
        // Anime keeps the classic warp (camera motion only; drawings snap) unless the model was
        // fine-tuned on anime.
        case .interpolate(let a, let b, let flow, let t)
            where engine == .neural && (content != .anime || neuralForAnime) && b.aux?.neural != nil:
            let nf = b.aux!.neural!
            enc.setRenderPipelineState(neuralPipeline)
            enc.setFragmentTexture(a.aux?.copy ?? a.texture, index: 0)
            enc.setFragmentTexture(b.aux?.copy ?? b.texture, index: 1)
            enc.setFragmentTexture(nf.flow, index: 2)
            enc.setFragmentTexture(nf.mask, index: 3)
            var globals = b.aux?.globalMotion ?? []
            let mask = b.aux?.changeMask
            enc.setFragmentTexture(mask ?? nf.mask, index: 4)
            enc.setFragmentTexture(flow.a, index: 5)
            enc.setFragmentTexture(flow.b, index: 6)
            var p = NeuralParams(
                t: t, debugFlow: debugMode ?? (debugFlow ? 1 : 0),
                scale: SIMD2(Float(a.texture.width) / Float(nf.flow.width * 4),
                             Float(a.texture.height) / Float(nf.flow.height * 4)),
                globalCount: Int32(globals.count),
                hasMask: mask == nil ? 0 : 1,
                content: content == .games ? 0 : (content == .video ? 1 : 2),
                tol: content.matchTolerance,
                fscale: SIMD2(Float(a.texture.width) / Float(flow.a.width), Float(a.texture.height) / Float(flow.a.height)))
            if globals.isEmpty { globals = [SIMD2(0, 0)] }
            enc.setFragmentBytes(&p, length: MemoryLayout<NeuralParams>.stride, index: 0)
            enc.setFragmentBytes(&globals, length: MemoryLayout<SIMD2<Float>>.stride * globals.count, index: 1)
            cmd.addCompletedHandler { _ in _ = (a, b) }
        case .interpolate(let a, let b, let flow, let t):
            enc.setRenderPipelineState(interpPipeline)
            enc.setFragmentTexture(a.aux?.copy ?? a.texture, index: 0)
            enc.setFragmentTexture(b.aux?.copy ?? b.texture, index: 1)
            enc.setFragmentTexture(flow.a, index: 2)
            enc.setFragmentTexture(flow.b, index: 3)
            var globals = b.aux?.globalMotion ?? []
            let mask = b.aux?.changeMask
            enc.setFragmentTexture(mask ?? flow.a, index: 4)
            var p = InterpParams(
                t: t, debugFlow: debugMode ?? (debugFlow ? 1 : 0),
                flowScale: SIMD2(Float(a.texture.width) / Float(flow.a.width),
                                 Float(a.texture.height) / Float(flow.a.height)),
                globalCount: Int32(globals.count),
                hasMask: mask == nil ? 0 : 1,
                content: content == .games ? 0 : (content == .video ? 1 : 2),
                tol: content.matchTolerance)
            if globals.isEmpty { globals = [SIMD2(0, 0)] }
            enc.setFragmentBytes(&p, length: MemoryLayout<InterpParams>.stride, index: 0)
            enc.setFragmentBytes(&globals, length: MemoryLayout<SIMD2<Float>>.stride * globals.count, index: 1)
            cmd.addCompletedHandler { _ in _ = (a, b) }
        }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    func makeCommandBuffer() -> MTLCommandBuffer? { queue.makeCommandBuffer() }
}
