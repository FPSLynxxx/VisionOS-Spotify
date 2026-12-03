#include <metal_stdlib>
using namespace metal;

// 20-byte tightly packed vertex matching Swift's `ParticleVertex` (no padding).
struct ParticleVertex {
    packed_float3 position;
    packed_float2 uv;
};

// 32-byte per-element immutable deterministic seed.
struct ParticleSeed {
    float4 a; // x: u1 [0..1], y: u2 [0..1], z: u3 [0..1], w: u4 [0..1]
    float4 b; // x: speedScale, y: sizeScale, z: phase [0..2π], w: variant [0..1]
};

// 176-byte 16-byte-aligned uniform block shared between Swift & Metal (11 × float4).
struct EdgeUniforms {
    float4 timeData;    // x: time, y: dt, z: beatEnvelope, w: morphT [0..1]
    float4 audioData;   // x: bass, y: mid, z: high, w: isPlaying (0 or 1)
    float4 modeData;    // x: fromChapter (0..3), y: toChapter (0..3), z: eyeHeight, w: ringRadius
    float4 coreCenter;  // xyz: centerpiece ring/singularity center, w: elementCount (6400)
    float4 color0;      // rgb: monochrome deep hue, w: smoothEnergy
    float4 color1;      // rgb: monochrome luminous filament hue, w: spinPhase
    float4 color2;      // rgb: pure blazing white-tinted tip, w: distanceScale
    float4 viewPos;     // xyz: live ARKit eye position, w: poseValid (0 or 1)
    float4 viewForward; // xyz: live ARKit normalized forward dir, w: cullCosThreshold
    float4 shockRadii;  // xyz: 3 cascading beat shockwave normalized radii [0..1.4]
    float4 shockAlphas; // xyz: 3 cascading beat shockwave alphas [0..1]
};

// Unified 6,400-element pure `.opaque` LowLevelMesh (1 single draw call, 0 alpha-discard, 100% M2 Early-Z HSR):
//   [0    .. 3520) : Pool A — 220 continuous 16-segment curved 3D ribbon trails (lines, firework tails, spiral filaments)
//   [3520 .. 6400) : Pool B — 2,880 razor-crisp camera-facing micro-dots (floor ocean ripples, stardust ring, sparks)
//
// Chapters (cycled organically in Auto mode or locked individually):
//   0 = Lines     (parabolic floor arc threads + rising curl-noise tendrils with glowing white head tips)
//   1 = Dots      (concentric rippling micro-dot floor ocean + shimmering granular stardust ring in pure 0,0,0 void)
//   2 = Fireworks (staggered 3D gravity-drooping trailing firework blooms + glitter sparks + dark pinpoint floor)
//   3 = Vortex    (monochrome black-eye spiral vortex that coils tight when calm and unfolds 360° on bass/drops)

constant uint kRibbonCount = 220u;
constant uint kRibbonSegs  = 16u;
constant uint kRibbonEnd   = 3520u; // 220 * 16

// MARK: - Helpers

static inline float hash11(float p) {
    p = fract(p * 0.1031);
    p *= p + 33.33;
    p *= p + p;
    return fract(p);
}

static inline float3 rotX(float3 v, float a) {
    float c = cos(a), s = sin(a);
    return float3(v.x, v.y * c - v.z * s, v.y * s + v.z * c);
}

static inline float3 rotZ(float3 v, float a) {
    float c = cos(a), s = sin(a);
    return float3(v.x * c - v.y * s, v.x * s + v.y * c, v.z);
}

static inline float sampleShockCrest(float normR, float3 radii, float3 alphas, float sharpness) {
    float w0 = exp(-abs(normR - radii.x) * sharpness) * alphas.x;
    float w1 = exp(-abs(normR - radii.y) * sharpness) * alphas.y;
    float w2 = exp(-abs(normR - radii.z) * sharpness) * alphas.z;
    return max(w0, max(w1, w2));
}

// Smooth organic 3D curl-like displacement for rising tendrils & flowing filaments
static inline float3 curlOffset(float3 p, float t, float phase) {
    float wx = sin(p.y * 1.15 + t * 1.35 + phase) * 0.24 + cos(p.z * 0.85 - t * 0.95 + phase * 1.7) * 0.14;
    float wz = cos(p.y * 1.05 - t * 1.20 + phase * 1.3) * 0.24 + sin(p.x * 0.90 + t * 1.05 + phase) * 0.14;
    float wy = sin(p.x * 0.70 + p.z * 0.70 + t * 0.80 + phase) * 0.08;
    return float3(wx, wy, wz);
}

// 5 staggered 3D firework burst origins around the room (all well outside horizontal head comfort zone!)
static inline float3 fireworkOrigin(uint b, float3 coreCenter, float scale) {
    if (b == 0u) return coreCenter + float3(0.0, 0.55 * scale, -0.35 * scale);
    if (b == 1u) return coreCenter + float3(-2.85 * scale, 0.25 * scale, 0.45 * scale);
    if (b == 2u) return coreCenter + float3(2.85 * scale, 0.25 * scale, 0.45 * scale);
    if (b == 3u) return float3(-2.6, 3.6, 1.8);
    return float3(2.6, 3.8, 1.6);
}

// MARK: - Kernel 1: Monochrome Architectural HDR Material Strip (256×64 rgba16Float, updated ONLY on album change)

kernel void renderPaletteStrip(
    texture2d<half, access::write> outStrip [[texture(0)]],
    constant EdgeUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outStrip.get_width();
    uint h = outStrip.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float uCoord = (float(gid.x) + 0.5) / float(w);
    uint lane = min((gid.y * 4u) / h, 3u);

    // Crisp filament cross-section: clean core + razor-bright inner spine, zero muddy blur
    float dCenter = abs(uCoord - 0.5) * 2.0;
    float body = 1.0 - smoothstep(0.68, 0.98, dCenter) * 0.32;
    float spine = 1.0 - smoothstep(0.0, 0.28, dCenter);

    float3 col;
    if (lane == 0u) {
        // Lane 0: Deep twilight monochrome tail / trough
        col = u.color0.rgb * (0.58 * body + 0.48 * spine);
    } else if (lane == 1u) {
        // Lane 1: Luminous monochrome filament (Mochie signature lavender/album-tinted glow)
        col = mix(u.color1.rgb * (0.82 * body), u.color2.rgb * 1.25, spine * 0.45);
    } else if (lane == 2u) {
        // Lane 2: Blazing crisp white head spark / tip (exact Mochie bright `•` filament lead!)
        col = mix(u.color1.rgb * 1.15, u.color2.rgb * 1.78, 0.55 + 0.45 * spine);
    } else {
        // Lane 3: Ultra-faint distant starlight / tail fade into 0,0,0 black
        col = u.color0.rgb * (0.28 * body + 0.24 * spine);
    }

    outStrip.write(half4(half3(col), half(1.0)), gid);
}

// MARK: - Pool A: Continuous 16-Segment Curved 3D Ribbon Evaluators

struct RibbonSample {
    float3 pos;
    float width;
    float laneV;
    bool visible;
};

static inline RibbonSample evalRibbonPoint(
    int chapter,
    uint strand,
    float segT, // 0.0 = leading head tip, 1.0 = trailing tail end
    ParticleSeed s,
    float t,
    float spin,
    float bass,
    float mid,
    float high,
    float beat,
    float energy,
    float3 coreCenter,
    float scale
) {
    float u1 = s.a.x;
    float u2 = s.a.y;
    float u3 = s.a.z;
    float speed = abs(s.b.x);
    float phase = s.b.z;

    RibbonSample out;
    out.visible = true;

    if (chapter == 0) {
        // CHAPTER 0: "LINES" — Parabolic glowing floor arcs + slender rising curl-noise tendrils!
        if (strand < 110u) {
            // 110 graceful parabolic arcs sweeping across the 360° floor (like Ref Image 1 & 2 foreground!)
            float cycleRate = (0.18 + 0.14 * bass) * (0.75 + 0.55 * speed);
            float headLife = fract(u3 + t * cycleRate);
            float life = max(0.0, headLife - segT * 0.34);

            float az = u1 * 6.2831853 + sin(phase + t * 0.08) * 0.15;
            float arcSpan = 2.6 + u2 * 7.8;
            float rStart = 0.75 + fract(u2 * 3.7) * 2.4;
            float r = rStart + life * arcSpan;

            // Graceful parabolic arch rising from floor and curving back down cleanly
            float archCurve = sin(life * 3.14159265);
            float peakH = (0.22 + 0.62 * u2) * (0.85 + 0.45 * bass + 0.25 * beat);
            float lateralBend = sin(life * 3.14159 + phase) * 0.42;
            float ca = cos(az), sa = sin(az);
            float3 radial = float3(sa, 0.0, -ca);
            float3 tang = float3(ca, 0.0, sa);

            out.pos = radial * r + tang * lateralBend + float3(0.0, 0.02 + archCurve * peakH, 0.0);
            float env = smoothstep(0.0, 0.08, headLife) * (1.0 - smoothstep(0.86, 1.0, headLife));
            float taper = (1.0 - segT * 0.85) * env;
            out.width = (0.0050 + 0.0025 * beat) * taper;
            out.laneV = (segT < 0.08) ? 0.625 : ((segT < 0.52) ? 0.375 : ((segT < 0.82) ? 0.125 : 0.875));
            out.visible = (env > 0.02 && life > 0.001);
        } else {
            // 110 slender rising curl-noise tendrils reaching up into the pitch-black sky (Ref Image 1 & 2!)
            float riseRate = (0.14 + 0.14 * mid + 0.08 * bass) * (0.65 + 0.65 * speed);
            float headLife = fract(u3 + t * riseRate);
            float life = max(0.0, headLife - segT * 0.30);

            float az = u1 * 6.2831853;
            float baseR = 3.0 + pow(u2, 0.85) * 6.8;
            float maxH = (2.8 + u2 * 4.4) * (0.85 + 0.35 * energy + 0.25 * beat);
            float y = 0.03 + pow(life, 0.92) * maxH;

            float3 basePos = float3(sin(az) * baseR, y, -cos(az) * baseR);
            // Smooth organic curl wiggle increases as the tendril climbs skyward
            float3 wiggle = curlOffset(basePos * 0.85, t * 0.85, phase) * (0.25 + 1.15 * life);
            out.pos = basePos + wiggle;

            float env = smoothstep(0.0, 0.07, headLife) * (1.0 - smoothstep(0.85, 1.0, headLife));
            float taper = (1.0 - segT * 0.86) * env;
            out.width = (0.0048 + 0.0028 * high) * taper;
            out.laneV = (segT < 0.09) ? 0.625 : ((segT < 0.50) ? 0.375 : ((segT < 0.82) ? 0.125 : 0.875));
            out.visible = (env > 0.02 && life > 0.001);
        }
    } else if (chapter == 1) {
        // CHAPTER 1: "DOTS" — Ribbons form ultra-fine shimmering orbital wisps embedded in the stardust ring!
        if (strand < 160u) {
            float a = u1 * 6.2831853 + spin * (0.35 + 0.25 * speed) * ((strand & 1u) == 0u ? 1.0 : -1.0);
            float trailAngle = a - segT * (0.18 + 0.12 * mid) * ((strand & 1u) == 0u ? 1.0 : -1.0);
            float ringJitter = (u2 - 0.5) * (0.26 + 0.14 * bass);
            float r = (1.38 + ringJitter + 0.10 * sin(trailAngle * 5.0 - t * 2.2) * (0.4 + mid) + 0.12 * beat) * scale;
            float z = (u3 - 0.5) * 0.18 * scale + sin(trailAngle * 3.0 + phase + t) * 0.06 * scale;
            out.pos = coreCenter + float3(cos(trailAngle) * r, sin(trailAngle) * r, z);
            float taper = (1.0 - segT * 0.88);
            out.width = (0.0032 + 0.0020 * beat) * scale * taper;
            out.laneV = (segT < 0.12) ? 0.625 : ((segT < 0.55) ? 0.375 : 0.125);
        } else {
            // 60 delicate distant orbital arcs high in the dark sky
            float a = u1 * 6.2831853 + t * (0.08 + 0.06 * mid) * ((strand & 1u) == 0u ? 1.0 : -1.0);
            float ta = a - segT * 0.12;
            float r = 4.2 + u2 * 5.5;
            float y = 2.8 + u3 * 4.5 + sin(ta * 2.0 + phase) * 0.35;
            out.pos = float3(sin(ta) * r, y, -cos(ta) * r);
            out.width = 0.0028 * (1.0 - segT * 0.9);
            out.laneV = (segT < 0.15) ? 0.375 : 0.875;
        }
    } else if (chapter == 2) {
        // CHAPTER 2: "FIREWORKS" — 5 staggered 3D gravity-drooping trailing firework blooms!
        uint burstId = strand % 5u;
        float burstOffset = float(burstId) * 0.20;
        float cycleRate = 0.22 + 0.10 * energy;
        float cycle = fract(t * cycleRate + burstOffset);

        float3 origin = fireworkOrigin(burstId, coreCenter, scale);
        // Spherical shell direction for this spark
        float theta = u1 * 6.2831853 + floor(t * cycleRate + burstOffset) * 2.39996;
        float phi = acos(clamp(u2 * 2.0 - 1.0, -0.999, 0.999));
        float sp = sin(phi);
        float3 dir = float3(sp * cos(theta), cos(phi), sp * sin(theta));

        // 0.00..0.18 = rising launch comet; 0.18..1.00 = spherical bloom with drag + graceful gravity droop
        if (cycle < 0.18) {
            // Only 2 threads per burst act as the tight launch rocket; others stay hidden until pop!
            if ((strand / 5u) < 2u) {
                float p = cycle / 0.18;
                float pTrail = max(0.0, p - segT * 0.22);
                float3 launchStart = float3(origin.x, 0.08, origin.z);
                out.pos = mix(launchStart, origin, pow(pTrail, 0.78));
                out.width = 0.0055 * (1.0 - segT * 0.85);
                out.laneV = (segT < 0.18) ? 0.625 : 0.375;
            } else {
                out.pos = origin;
                out.width = 0.0;
                out.laneV = 0.875;
                out.visible = false;
            }
        } else {
            float age = (cycle - 0.18) / 0.82; // 0..1 bloom lifetime
            float segAge = max(0.0, age - segT * 0.16);
            float shellSpeed = (1.65 + 1.35 * u3) * (0.85 + 0.45 * bass + 0.30 * beat);
            // Exponential air drag (fast crisp pop -> decelerating graceful bloom) + gravity droop!
            float distOut = shellSpeed * (1.0 - exp(-segAge * 3.2));
            float droop = -1.25 * segAge * segAge;
            // Subtle spiral curl on outer tips for painterly Mochie elegance
            float3 curl = curlOffset(dir * 2.0, t, phase) * (0.28 * segAge);

            out.pos = origin + dir * distOut + float3(0.0, droop, 0.0) + curl;
            float fade = smoothstep(0.0, 0.04, age) * (1.0 - smoothstep(0.68, 1.0, age));
            float taper = (1.0 - segT * 0.88) * fade;
            out.width = (0.0052 + 0.0028 * beat) * taper;
            out.laneV = (segT < 0.10 || age < 0.18) ? 0.625 : ((segT < 0.52) ? 0.375 : ((segT < 0.82) ? 0.125 : 0.875));
            out.visible = (fade > 0.02);
        }
    } else {
        // CHAPTER 3: "VORTEX" — Monochrome black-eye spiral vortex unfolding into 360° perspective rays on drops!
        float unfold = clamp(0.18 + 0.68 * bass + 0.42 * beat + 0.30 * energy, 0.18, 1.25);
        float a0 = u1 * 6.2831853 + spin * (0.55 + 0.45 * speed);
        float spiralDepth = u2; // 0 = inner eye rim, 1 = outer swirling shroud

        // As `segT` moves back along the trail, unwind angularly & pull slightly deeper into the vortex
        float segAngle = a0 - segT * (0.75 + 0.55 * (1.0 - spiralDepth));
        float eyeR = (0.62 + 0.12 * beat) * scale;
        float outerR = (1.85 + unfold * 3.65) * scale;
        float r = mix(eyeR, outerR, pow(spiralDepth, 0.88)) * (1.0 - segT * 0.08);

        // Perspective tunnel depth: surges smoothly forward past the viewer on drops (comfort cylinder keeps face clear!)
        float zTunnel = mix(-2.2, 4.2 * unfold, pow(spiralDepth, 1.35)) - segT * (0.45 + 0.65 * unfold);
        float3 local = float3(cos(segAngle) * r, sin(segAngle) * r, zTunnel);
        local = rotX(local, sin(t * 0.25) * 0.12);
        local = rotZ(local, cos(t * 0.18) * 0.08);
        // Add subtle organic curl near the inner core like Mochie's "The Edge" singularity!
        local += curlOffset(local * 0.7, t, phase) * (0.20 * (1.0 - spiralDepth) + 0.08 * high);

        out.pos = coreCenter + local;
        float taper = (1.0 - segT * 0.86);
        out.width = (0.0038 + 0.0028 * (1.0 - spiralDepth) + 0.0020 * beat) * taper;
        out.laneV = (segT < 0.09 || spiralDepth < 0.14) ? 0.625 : ((segT < 0.55) ? 0.375 : ((segT < 0.84) ? 0.125 : 0.875));
    }

    return out;
}

// MARK: - Pool B: Crisp Camera-Facing Micro-Dot Evaluators (2,880 pinpoints)

struct DotSample {
    float3 pos;
    float size;
    float laneV;
    bool visible;
};

static inline DotSample evalDotPoint(
    int chapter,
    uint dotIdx,
    ParticleSeed s,
    float t,
    float spin,
    float bass,
    float mid,
    float high,
    float beat,
    float energy,
    float3 coreCenter,
    float scale,
    float3 shockRadii,
    float3 shockAlphas
) {
    float u1 = s.a.x;
    float u2 = s.a.y;
    float u3 = s.a.z;
    float phase = s.b.z;

    DotSample out;
    out.visible = true;

    if (chapter == 1) {
        // CHAPTER 1: "DOTS" — Ref Image 5 (concentric rippling ocean floor) + Ref Image 4 (shimmering stardust ring)!
        if (dotIdx < 1920u) {
            // 32 concentric undulating ocean wave rings of crisp pinpoint dots stretching to horizon
            uint ring = dotIdx / 60u; // 0..31
            uint slot = dotIdx % 60u;
            float fRing = float(ring) / 31.0;
            // Subtle organic radial & angular jitter so it reads as living stardust waves, NOT rigid CAD grid
            float r = 0.65 + pow(fRing, 1.18) * 12.8 + (u2 - 0.5) * (0.14 + fRing * 0.32);
            float a = (float(slot) / 60.0) * 6.2831853 + (u1 - 0.5) * 0.09 + t * (0.025 + 0.015 * mid) * ((ring & 1u) == 0u ? 1.0 : -1.0);

            float normR = r / 12.0;
            float oceanWave = sin(r * 1.35 - t * (2.2 + 1.6 * bass) + cos(a * 3.0) * 0.45);
            float shockCrest = sampleShockCrest(normR, shockRadii, shockAlphas, 11.0);
            float y = 0.02 + max(0.0, oceanWave * (0.065 + 0.085 * bass)) + shockCrest * (0.20 + 0.16 * beat);

            out.pos = float3(sin(a) * r, y, -cos(a) * r);
            float shimmer = 0.72 + 0.28 * sin(t * 3.5 + phase);
            out.size = (0.0042 + fRing * 0.0048) * shimmer * (1.0 + 0.65 * shockCrest);
            if (shockCrest > 0.48 || (oceanWave > 0.85 && bass > 0.45)) {
                out.laneV = 0.625; // crisp white wave crest sparkle
            } else if (oceanWave > 0.15) {
                out.laneV = 0.375; // luminous mono ripple
            } else {
                out.laneV = (u3 > 0.55) ? 0.125 : 0.875; // deep twilight trough
            }
        } else if (dotIdx < 2680u) {
            // 760 dense shimmering micro-sparks forming the hollow glowing Stardust Ring (Ref Image 4!)
            float a = u1 * 6.2831853 + spin * (0.28 + 0.35 * (u3 - 0.5));
            // Gaussian-like ring thickness around pure 0,0,0 hollow black interior
            float spread = (u2 + s.b.w - 1.0) * (0.24 + 0.14 * bass + 0.10 * beat);
            float ripple = sin(a * 6.0 - t * 2.4) * (0.05 + 0.09 * mid) + cos(a * 11.0 + t * 3.5) * 0.04 * high;
            float r = (1.38 + spread + ripple + 0.14 * beat) * scale;
            float z = (u3 - 0.5) * 0.22 * scale;
            out.pos = coreCenter + float3(cos(a) * r, sin(a) * r, z);
            float twinkle = 0.65 + 0.35 * sin(t * 5.2 + phase);
            out.size = (0.0042 + 0.0045 * (1.0 - abs(spread) * 2.5)) * scale * twinkle;
            out.laneV = (abs(spread) < 0.06 || twinkle > 0.92) ? 0.625 : ((abs(spread) < 0.15) ? 0.375 : 0.125);
        } else {
            // 200 ultra-sparse quiet pinpoint stars floating high in pure black sky
            float a = u1 * 6.2831853 + t * 0.012;
            float elev = 0.25 + u2 * 1.25;
            float r = 7.0 + u3 * 8.0;
            float ce = cos(elev);
            out.pos = float3(ce * sin(a) * r, 1.8 + sin(elev) * r, -ce * cos(a) * r);
            out.size = 0.0065 * (0.65 + 0.35 * sin(t * 2.0 + phase));
            out.laneV = (u3 > 0.78) ? 0.375 : 0.875;
        }
    } else if (chapter == 0) {
        // CHAPTER 0: "LINES" — Bright white head caps + quiet horizon dust & distant black-void stars
        if (dotIdx < 1600u) {
            // Quiet dark pinpoint floor plane grounding the rising tendrils
            float r = 0.8 + pow(u2, 0.75) * 12.2;
            float a = u1 * 6.2831853 + t * 0.015;
            float wave = sin(r * 1.1 - t * 1.8) * 0.04 * bass;
            out.pos = float3(sin(a) * r, 0.015 + max(0.0, wave), -cos(a) * r);
            out.size = (0.0034 + u3 * 0.0032);
            out.laneV = (u3 > 0.82) ? 0.375 : 0.875;
        } else {
            // Sparse faint sparks drifting upward among the tendrils
            float a = u1 * 6.2831853;
            float r = 3.2 + u2 * 8.5;
            float y = fract(u3 + t * (0.06 + 0.05 * high)) * 7.2 + 0.15;
            out.pos = float3(sin(a) * r, y, -cos(a) * r);
            float twinkle = 0.55 + 0.45 * sin(t * 4.5 + phase);
            out.size = 0.0046 * twinkle;
            out.laneV = (twinkle > 0.88) ? 0.625 : 0.125;
        }
    } else if (chapter == 2) {
        // CHAPTER 2: "FIREWORKS" — Shimmering spherical glitter sparks + calm pinpoint horizon floor
        if (dotIdx < 1480u) {
            uint burstId = dotIdx % 5u;
            float burstOffset = float(burstId) * 0.20;
            float cycleRate = 0.22 + 0.10 * energy;
            float cycle = fract(t * cycleRate + burstOffset);
            if (cycle < 0.20) {
                out.pos = fireworkOrigin(burstId, coreCenter, scale);
                out.size = 0.0;
                out.laneV = 0.875;
                out.visible = false;
            } else {
                float age = (cycle - 0.20) / 0.80;
                float3 origin = fireworkOrigin(burstId, coreCenter, scale);
                float theta = u1 * 6.2831853 + floor(t * cycleRate + burstOffset) * 1.61803;
                float phi = acos(clamp(u2 * 2.0 - 1.0, -0.999, 0.999));
                float sp = sin(phi);
                float3 dir = float3(sp * cos(theta), cos(phi), sp * sin(theta));
                float r = (1.1 + 2.2 * u3) * (1.0 - exp(-age * 2.8)) * (0.85 + 0.40 * bass);
                float droop = -1.35 * age * age;
                out.pos = origin + dir * r + float3(0.0, droop, 0.0);
                float fade = smoothstep(0.0, 0.06, age) * (1.0 - smoothstep(0.62, 1.0, age));
                float glitter = 0.5 + 0.5 * sin(t * 14.0 + phase);
                out.size = (0.0045 + 0.0035 * glitter) * fade;
                out.laneV = (glitter > 0.72 || age < 0.25) ? 0.625 : ((age < 0.55) ? 0.375 : 0.125);
                out.visible = (fade > 0.02);
            }
        } else {
            // Quiet reflective pinpoint horizon floor beneath the fireworks
            float r = 0.75 + pow(u2, 0.75) * 12.5;
            float a = u1 * 6.2831853;
            float shockCrest = sampleShockCrest(r / 11.5, shockRadii, shockAlphas, 10.0);
            out.pos = float3(sin(a) * r, 0.015 + shockCrest * 0.12, -cos(a) * r);
            out.size = (0.0036 + 0.0032 * shockCrest);
            out.laneV = (shockCrest > 0.42) ? 0.375 : 0.875;
        }
    } else {
        // CHAPTER 3: "VORTEX" — Event-horizon orbiting stardust + dark pinpoint floor
        if (dotIdx < 1440u) {
            float unfold = clamp(0.18 + 0.68 * bass + 0.42 * beat + 0.30 * energy, 0.18, 1.25);
            float a = u1 * 6.2831853 + spin * (0.45 + 0.55 * (1.0 - u2));
            float r = mix(0.68, 2.2 + 3.4 * unfold, pow(u2, 0.9)) * scale;
            float z = mix(-2.0, 3.6 * unfold, pow(u2, 1.25)) + (u3 - 0.5) * 0.6;
            out.pos = coreCenter + float3(cos(a) * r, sin(a) * r, z);
            out.size = (0.0038 + 0.0035 * (1.0 - u2)) * (0.75 + 0.25 * sin(t * 6.0 + phase));
            out.laneV = (u2 < 0.18) ? 0.625 : ((u2 < 0.58) ? 0.375 : 0.125);
        } else {
            float r = 0.75 + pow(u2, 0.78) * 12.5;
            float a = u1 * 6.2831853 + t * 0.03;
            float shockCrest = sampleShockCrest(r / 11.5, shockRadii, shockAlphas, 11.0);
            out.pos = float3(sin(a) * r, 0.015 + shockCrest * 0.15, -cos(a) * r);
            out.size = 0.0036 + 0.0035 * shockCrest;
            out.laneV = (shockCrest > 0.45) ? 0.625 : 0.875;
        }
    }

    return out;
}

// MARK: - Kernel 2: Unified Single-Pass Compute (6,400 Pure Opaque Elements, Comfort Cylinder + Frustum Culling)

static inline void emitDegenerate(device ParticleVertex* outVertices, uint baseV, float3 p) {
    outVertices[baseV + 0u].position = p; outVertices[baseV + 0u].uv = float2(0.5, 0.875);
    outVertices[baseV + 1u].position = p; outVertices[baseV + 1u].uv = float2(0.5, 0.875);
    outVertices[baseV + 2u].position = p; outVertices[baseV + 2u].uv = float2(0.5, 0.875);
    outVertices[baseV + 3u].position = p; outVertices[baseV + 3u].uv = float2(0.5, 0.875);
}

kernel void updateEdgeParticles(
    device const ParticleSeed* seeds [[buffer(0)]],
    device ParticleVertex* outVertices [[buffer(1)]],
    constant EdgeUniforms& u [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    uint count = uint(u.coreCenter.w);
    if (gid >= count) return;

    float t = u.timeData.x;
    float beat = u.timeData.z;
    float morphT = u.timeData.w;
    float bass = u.audioData.x;
    float mid = u.audioData.y;
    float high = u.audioData.z;
    float energy = u.color0.w;
    float spin = u.color1.w;
    float scale = u.color2.w;

    int fromChap = int(u.modeData.x + 0.5);
    int toChap = int(u.modeData.y + 0.5);
    float eyeHeight = u.modeData.z;
    float3 coreCenter = u.coreCenter.xyz;

    float3 eyePos = (u.viewPos.w > 0.5) ? u.viewPos.xyz : float3(0.0, eyeHeight, 0.0);
    uint baseV = gid * 4u;

    if (gid < kRibbonEnd) {
        // POOL A: Continuous 16-segment curved 3D ribbon trail
        uint strand = gid / kRibbonSegs;
        uint seg = gid % kRibbonSegs;
        float t0 = float(seg) / float(kRibbonSegs);
        float t1 = float(seg + 1u) / float(kRibbonSegs);

        ParticleSeed s = seeds[strand]; // Every segment of a strand shares its strand's seed!
        RibbonSample r0 = evalRibbonPoint(toChap, strand, t0, s, t, spin, bass, mid, high, beat, energy, coreCenter, scale);
        RibbonSample r1 = evalRibbonPoint(toChap, strand, t1, s, t, spin, bass, mid, high, beat, energy, coreCenter, scale);

        if (morphT < 0.999 && fromChap != toChap) {
            RibbonSample p0 = evalRibbonPoint(fromChap, strand, t0, s, t, spin, bass, mid, high, beat, energy, coreCenter, scale);
            RibbonSample p1 = evalRibbonPoint(fromChap, strand, t1, s, t, spin, bass, mid, high, beat, energy, coreCenter, scale);
            float sm = morphT * morphT * (3.0 - 2.0 * morphT);
            r0.pos = mix(p0.pos, r0.pos, sm);
            r1.pos = mix(p1.pos, r1.pos, sm);
            r0.width = mix(p0.visible ? p0.width : 0.0, r0.visible ? r0.width : 0.0, sm);
            r1.width = mix(p1.visible ? p1.width : 0.0, r1.visible ? r1.width : 0.0, sm);
            r0.visible = (r0.width > 0.0004 || r1.width > 0.0004);
            r1.visible = r0.visible;
        }

        float3 midPos = (r0.pos + r1.pos) * 0.5;
        if (!r0.visible || !r1.visible || (r0.width < 0.0003 && r1.width < 0.0003)) {
            emitDegenerate(outVertices, baseV, midPos);
            return;
        }

        float3 fromEye = midPos - eyePos;
        float dist = max(length(fromEye), 0.05);
        float3 dirFromEye = fromEye / dist;

        // Horizontal head comfort cylinder (clear 1.50 m horizontally around head height; floor & zenith intact!)
        float horizDist = length(fromEye.xz);
        float dy = fromEye.y;
        bool inHeadBand = (dy > -0.55 && dy < 0.65);
        if (inHeadBand && horizDist < 1.50) {
            emitDegenerate(outVertices, baseV, midPos);
            return;
        }
        float comfortFade = inHeadBand ? smoothstep(1.50, 2.05, horizDist) : 1.0;

        // Live ARKit GPU view-frustum culling (~154° view cone)
        if (u.viewPos.w > 0.5 && dist > 0.65 && dot(dirFromEye, u.viewForward.xyz) < u.viewForward.w) {
            emitDegenerate(outVertices, baseV, midPos);
            return;
        }

        // Camera-facing ribbon cross-section (hair-thin lines never disappear edge-on!)
        float3 segVec = r1.pos - r0.pos;
        float segLen = length(segVec);
        if (segLen < 0.0005 || segLen > 2.2) {
            emitDegenerate(outVertices, baseV, midPos);
            return;
        }
        float3 side = cross(segVec / segLen, dirFromEye);
        float sideLen = length(side);
        side = (sideLen > 0.0001) ? (side / sideLen) : float3(1.0, 0.0, 0.0);

        // Gentle perspective floor so distant ribbons stay razor-crisp (~1.5 px) without sub-pixel sparkle
        float distBoost = clamp(dist * 0.22, 0.75, 2.2);
        float3 w0 = side * (r0.width * distBoost * comfortFade);
        float3 w1 = side * (r1.width * distBoost * comfortFade);
        float vCoord = r0.laneV;

        outVertices[baseV + 0u].position = r0.pos - w0;
        outVertices[baseV + 0u].uv = float2(0.06, vCoord);
        outVertices[baseV + 1u].position = r1.pos - w1;
        outVertices[baseV + 1u].uv = float2(0.06, vCoord);
        outVertices[baseV + 2u].position = r1.pos + w1;
        outVertices[baseV + 2u].uv = float2(0.94, vCoord);
        outVertices[baseV + 3u].position = r0.pos + w0;
        outVertices[baseV + 3u].uv = float2(0.94, vCoord);
    } else {
        // POOL B: Razor-crisp camera-facing micro-dot / spark diamond
        uint dotIdx = gid - kRibbonEnd;
        ParticleSeed s = seeds[gid];
        DotSample d = evalDotPoint(toChap, dotIdx, s, t, spin, bass, mid, high, beat, energy, coreCenter, scale, u.shockRadii.xyz, u.shockAlphas.xyz);

        if (morphT < 0.999 && fromChap != toChap) {
            DotSample prev = evalDotPoint(fromChap, dotIdx, s, t, spin, bass, mid, high, beat, energy, coreCenter, scale, u.shockRadii.xyz, u.shockAlphas.xyz);
            float sm = morphT * morphT * (3.0 - 2.0 * morphT);
            d.pos = mix(prev.pos, d.pos, sm);
            d.size = mix(prev.visible ? prev.size : 0.0, d.visible ? d.size : 0.0, sm);
            d.visible = (d.size > 0.0004);
        }

        if (!d.visible || d.size < 0.0004) {
            emitDegenerate(outVertices, baseV, d.pos);
            return;
        }

        float3 fromEye = d.pos - eyePos;
        float dist = max(length(fromEye), 0.05);
        float3 dirFromEye = fromEye / dist;

        // Horizontal head comfort cylinder
        float horizDist = length(fromEye.xz);
        float dy = fromEye.y;
        bool inHeadBand = (dy > -0.55 && dy < 0.65);
        if (inHeadBand && horizDist < 1.50) {
            emitDegenerate(outVertices, baseV, d.pos);
            return;
        }
        float comfortFade = inHeadBand ? smoothstep(1.50, 2.05, horizDist) : 1.0;

        // Live ARKit GPU view-frustum culling
        if (u.viewPos.w > 0.5 && dist > 0.65 && dot(dirFromEye, u.viewForward.xyz) < u.viewForward.w) {
            emitDegenerate(outVertices, baseV, d.pos);
            return;
        }

        // Camera-facing crisp pinpoint diamond (never blurry at floor grazing angles!)
        float3 fwd = -dirFromEye;
        float3 upRef = (abs(fwd.y) > 0.96) ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
        float3 right = normalize(cross(upRef, fwd));
        float3 up = cross(fwd, right);

        float distBoost = clamp(dist * 0.24, 0.70, 2.5);
        float rSz = d.size * distBoost * comfortFade;
        float3 hR = right * rSz;
        float3 hU = up * rSz;
        float vCoord = d.laneV;

        outVertices[baseV + 0u].position = d.pos - hR;
        outVertices[baseV + 0u].uv = float2(0.08, vCoord);
        outVertices[baseV + 1u].position = d.pos - hU;
        outVertices[baseV + 1u].uv = float2(0.50, vCoord);
        outVertices[baseV + 2u].position = d.pos + hR;
        outVertices[baseV + 2u].uv = float2(0.92, vCoord);
        outVertices[baseV + 3u].position = d.pos + hU;
        outVertices[baseV + 3u].uv = float2(0.50, vCoord);
    }
}
