#include <metal_stdlib>
using namespace metal;

// 20-byte tightly packed vertex matching Swift's `ParticleVertex` (no padding).
struct ParticleVertex {
    packed_float3 position;
    packed_float2 uv;
};

// 32-byte per-particle immutable random seed & attributes.
struct ParticleSeed {
    float4 a; // x: u1 [0..1], y: u2 [0..1], z: u3 [0..1], w: u4 [0..1]
    float4 b; // x: speedScale, y: sizeScale, z: phase, w: colorTile [0..3]
};

// 144-byte 16-byte-aligned uniform block shared between Swift & Metal.
struct EdgeUniforms {
    float4 timeData;    // x: time, y: dt, z: beatEnvelope, w: morphT [0..1]
    float4 audioData;   // x: bass, y: mid, z: high, w: isPlaying (0 or 1)
    float4 modeData;    // x: fromMode (0..3), y: toMode (0..3), z: eyeHeight, w: ringRadius
    float4 coreCenter;  // xyz: Fresnel core center, w: particleCount
    float4 color0;      // rgb: palette primary, w: shockwaveRadius
    float4 color1;      // rgb: palette secondary, w: shockwaveAlpha
    float4 color2;      // rgb: palette tertiary, w: coreScale
    float4 viewPos;     // xyz: live ARKit eye position, w: cullEnabled (0 or 1)
    float4 viewForward; // xyz: live ARKit normalized forward direction, w: cullCosThreshold
};

// MARK: - Fast Procedural Helpers

static inline float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static inline float noise2D(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

static inline float fbm2D(float2 p) {
    float value = 0.0;
    float amp = 0.5;
    for (int i = 0; i < 4; ++i) {
        value += amp * noise2D(p);
        p = float2(p.x * 1.62 - p.y * 1.18, p.x * 1.18 + p.y * 1.62) + float2(13.7, 7.3);
        amp *= 0.5;
    }
    return value;
}

// MARK: - Kernel 1: 4×1 HDR Additive Particle Sprite Atlas (256×64 rgba16Float)

kernel void renderParticleAtlas(
    texture2d<half, access::write> outAtlas [[texture(0)]],
    constant EdgeUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outAtlas.get_width();
    uint h = outAtlas.get_height();
    if (gid.x >= w || gid.y >= h) return;

    uint tileW = w / 4;
    uint tile = min(gid.x / tileW, 3u);
    float2 localUV = (float2(float(gid.x % tileW), float(gid.y)) + 0.5) / float2(float(tileW), float(h));
    float2 p = localUV * 2.0 - 1.0;
    float r2 = dot(p, p);
    float r = sqrt(r2);

    // Soft circular fade reaches exact 0 at quad edge so zero square borders ever appear.
    float edgeMask = smoothstep(1.0, 0.45, r);

    float3 tint;
    if (tile == 0u) {
        tint = u.color0.rgb;
    } else if (tile == 1u) {
        tint = u.color1.rgb;
    } else if (tile == 2u) {
        tint = u.color2.rgb;
    } else {
        // Pure luminous ice-violet-white star spark (Mochie highlight layer)
        tint = mix(float3(0.88, 0.92, 1.0), u.color0.rgb, 0.25);
    }

    float core = exp(-r2 * 42.0);
    float midGlow = exp(-r2 * 9.5);
    float outerHalo = exp(-r2 * 3.8) * edgeMask;

    float starSpike = 0.0;
    if (tile == 3u) {
        // 4-point diffraction star spikes for sparkling stardust
        float sx = exp(-abs(p.y) * 18.0) * exp(-abs(p.x) * 3.8);
        float sy = exp(-abs(p.x) * 18.0) * exp(-abs(p.y) * 3.8);
        starSpike = (sx + sy) * edgeMask * 0.95;
    }

    // Pure bright un-premultiplied HDR color (ZERO black pixels anywhere in RGB so edges NEVER darken!)
    float3 rgb = mix(tint * 1.35, float3(1.85), saturate(core * 1.15 + starSpike * 0.9));
    // Clean circular/star cutout alpha mask (hardware opacityThreshold discards empty corners -> 0 black boxes!)
    float alpha = saturate((core * 1.4 + midGlow * 0.85 + starSpike * 1.1) * edgeMask);

    outAtlas.write(half4(half3(rgb), half(alpha)), gid);
}

// MARK: - Kernel 2: Mochie "The Edge" Fresnel Plasma Energy Halo (256×256 @ 45Hz: Color + Dedicated R8 Alpha Mask)

static inline float fbm3(float2 p) {
    float value = 0.0;
    float amp = 0.5;
    for (int i = 0; i < 3; ++i) {
        value += amp * noise2D(p);
        p = float2(p.x * 1.62 - p.y * 1.18, p.x * 1.18 + p.y * 1.62) + float2(13.7, 7.3);
        amp *= 0.5;
    }
    return value;
}

kernel void renderFresnelCore(
    texture2d<half, access::write> outCoreColor [[texture(0)]],
    texture2d<half, access::write> outCoreAlpha [[texture(1)]],
    constant EdgeUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outCoreColor.get_width();
    uint h = outCoreColor.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 uv = (float2(gid) + 0.5) / float2(float(w), float(h));
    float2 p = uv * 2.0 - 1.0;
    float r = length(p);
    float angle = atan2(p.y, p.x);

    float t = u.timeData.x;
    float beat = u.timeData.z;
    float bass = u.audioData.x;
    float mid = u.audioData.y;
    float high = u.audioData.z;
    float playing = u.audioData.w;

    float sphereR = 0.48 + bass * 0.055 + beat * 0.032;

    float2 polarCoord = float2(cos(angle) * 2.2, sin(angle) * 2.2);
    float n1 = fbm3(polarCoord + float2(t * 0.35, -t * 0.28));
    float n2 = fbm3(polarCoord * 2.0 + float2(-t * 0.50, t * 0.38));
    float ripple = (n1 - 0.5) * (0.042 + 0.035 * mid) + (n2 - 0.5) * (0.022 + 0.02 * high);
    float d = r - (sphereR + ripple);

    // 1. Blazing Fresnel rim + soft outer aura
    float innerRim = (r <= sphereR + ripple) ? pow(saturate(r / max(sphereR + ripple, 0.01)), 7.0) : 0.0;
    float rimLine = exp(-abs(d) * (34.0 - 9.0 * beat));
    float outerAura = (d > 0.0) ? exp(-d * (6.5 - 1.6 * bass)) : exp(d * 16.0) * 0.42;

    // 2. Subtle dark nebula mist inside the hollow core
    float interiorMask = smoothstep(sphereR + 0.01, sphereR - 0.14, r);
    float swirl = fbm3(p * 3.0 + float2(sin(t * 0.3), cos(t * 0.25)) * 1.3);
    float interiorMist = interiorMask * pow(swirl, 2.2) * (0.22 + 0.28 * mid);

    // 3. Expanding volumetric beat shockwave ring
    float shockR = u.color0.w;
    float shockAlpha = u.color1.w;
    float shockRing = exp(-abs(r - shockR) * 38.0) * shockAlpha * (0.85 + 0.35 * n2);

    // 4. Clean border fade reaches exact 0.0 well inside quad edges (ZERO square edge!)
    float borderFade = smoothstep(0.98, 0.68, r);

    float blendA = 0.5 + 0.5 * sin(angle * 2.0 + t * 0.55 + n1 * 2.0);
    float blendB = 0.5 + 0.5 * cos(angle * 3.0 - t * 0.40 + n2 * 2.4);
    float3 rimColor = mix(u.color0.rgb, u.color1.rgb, blendA);
    rimColor = mix(rimColor, u.color2.rgb, blendB * 0.42);
    float3 hotWhite = mix(float3(0.95, 0.96, 1.0), rimColor, 0.18);

    // Pure vibrant straight RGB (alpha is carried separately in outCoreAlpha!)
    float energy = 0.75 + 0.45 * playing + 0.55 * beat + 0.30 * bass;
    float3 rgb = mix(rimColor * energy, hotWhite * 1.6, saturate(rimLine * 1.15 + shockRing * 0.8));
    rgb = mix(rgb, mix(u.color0.rgb, u.color2.rgb, swirl) * 0.35, interiorMask * (1.0 - innerRim));

    float alpha = saturate((rimLine * 0.95 + innerRim * 0.72 + outerAura * 0.48 + shockRing * 0.85 + interiorMist * 0.35) * borderFade);

    outCoreColor.write(half4(half3(rgb), half(1.0)), gid);
    outCoreAlpha.write(half4(half(alpha), half(alpha), half(alpha), half(1.0)), gid);
}

// MARK: - Formation Position Evaluators (Full 360° Room + Dynamic Floor Ocean + 4 Morphable Sculptures)

static inline float3 evaluateFloorOcean(
    ParticleSeed s,
    float t,
    float bass,
    float mid,
    float high,
    float beat,
    float shockR
) {
    // Full 360° dynamic floor particle sea with outward-travelling beat shockwave crests & rising embers
    float angle = s.a.x * 6.2831853 + t * s.b.x * (0.14 + 0.18 * bass);
    float r = 0.75 + pow(s.a.y, 0.78) * 9.2;
    // Travelling radial wave crest synced to music beat + harmonic cross-swell
    float radialWave = sin(r * 1.45 - t * (3.2 + 2.4 * bass) + s.b.z * 0.25);
    float crossWave = cos(angle * 4.0 + r * 0.65 - t * 1.6);
    float shockDist = abs((r / 9.5) - shockR);
    float shockLift = exp(-shockDist * 14.0) * (0.28 + 0.35 * beat);

    // Occasional rising luminous embers lifting off the floor wave crests into the room
    float emberCycle = fract(s.a.z + t * (0.08 + 0.06 * mid) * abs(s.b.x));
    float emberLift = (s.a.w > 0.22) ? 0.0 : (pow(emberCycle, 1.4) * (1.4 + 0.9 * high));

    float y = 0.03 + max(0.0, (radialWave * 0.14 + crossWave * 0.08) * (0.55 + 0.9 * bass + 0.5 * mid)) + shockLift + emberLift;
    return float3(sin(angle) * r, y, -cos(angle) * r);
}

static inline float3 evaluateFormation(
    int mode,
    uint idx,
    ParticleSeed s,
    float t,
    float bass,
    float mid,
    float high,
    float beat,
    float3 coreCenter,
    float ringRadius,
    float shockR
) {
    float u1 = s.a.x;
    float u2 = s.a.y;
    float u3 = s.a.z;
    float u4 = s.a.w;
    float speed = s.b.x;
    float phase = s.b.z;

    // 28% of particles ALWAYS form a living 360° bioluminescent floor wave ocean & rising embers
    if (u4 < 0.28) {
        return evaluateFloorOcean(s, t, bass, mid, high, beat, shockR);
    }

    // Re-normalize u4 into [0..1] for upper 360° & hero sculpture layers
    float w = (u4 - 0.28) / 0.72;

    if (mode == 0) {
        // MODE 0: "THE EDGE" — Dynamic kinetic shell around Fresnel core + full 360° swirling starfield
        if (w < 0.52) {
            float theta = u1 * 6.2831853 + t * speed * (0.38 + 0.52 * bass);
            float phiBase = acos(clamp(u2 * 2.0 - 1.0, -0.999, 0.999));
            float phi = phiBase + sin(theta * 2.0 + t * 0.9 + phase) * (0.14 + 0.14 * mid);
            float sp = sin(phi);
            float3 dir = float3(sp * cos(theta), cos(phi), sp * sin(theta));

            float baseR = (1.12 + pow(u3, 1.6) * 2.15) * (ringRadius / 2.6);
            // Kinetic elastic recoil on kick hits
            float burst = 1.0 + 0.22 * bass + 0.24 * beat * exp(-abs(u3 - 0.25) * 3.2);
            float curl = sin(theta * 3.0 - t * 1.4 + phase) * 0.22 * (0.5 + mid);
            float3 pos = coreCenter + dir * (baseR * burst + curl);
            pos.y += sin(t * 1.1 + phase) * (0.14 + 0.14 * high);
            return pos;
        } else {
            // Full 360° dynamic surrounding nebula dome (all directions + overhead zenith)
            float domeTheta = u1 * 6.2831853 + t * speed * (0.12 + 0.16 * bass);
            float domeElev = -0.05 + u2 * 1.52 + sin(t * 0.45 + phase) * 0.08;
            float domeR = 2.4 + u3 * 6.8 + sin(t * 0.9 + phase) * (0.45 + 0.35 * mid);
            float ce = cos(domeElev);
            return float3(
                ce * sin(domeTheta) * domeR,
                max(0.25, 1.25 + sin(domeElev) * domeR + cos(domeTheta * 3.0 + t) * 0.22 * high),
                -ce * cos(domeTheta) * domeR
            );
        }
    } else if (mode == 1) {
        // MODE 1: "RIBBONS" — 6 high-energy 360° Lissajous / Double-Helix orbital light streams
        int strand = int(idx % 6u);
        float strandPhase = float(strand) * 1.0471975;
        float p = u1 * 6.2831853 + t * (0.32 + 0.42 * bass) * ((strand & 1) == 0 ? 1.0 : -1.0);
        float rMain = 2.8 + 2.2 * sin(p * 2.0 + strandPhase + t * 0.45) + 0.75 * bass;
        float tubeAngle = u2 * 6.2831853 + t * 2.1 + p * 3.0;
        float tubeR = (0.09 + u3 * 0.42) * (1.0 + 0.55 * mid + 0.40 * beat);

        float3 spine = float3(
            sin(p + strandPhase) * rMain,
            1.75 + sin(p * 3.0 + strandPhase + t * 0.55) * (1.45 + 0.55 * mid) + cos(p * 2.0 - t * 0.35) * 0.65,
            -cos(p + strandPhase) * rMain
        );
        float3 radial = normalize(float3(spine.x, 0.0, spine.z) + float3(0.0001));
        float3 offset = radial * cos(tubeAngle) * tubeR + float3(0.0, sin(tubeAngle) * tubeR, 0.0);
        return spine + offset;
    } else if (mode == 2) {
        // MODE 2: "SUPERNOVA" — Full 360° stereo cosmic warp tunnel rushing past you in every direction
        float zProg = fract(u3 + t * (0.18 + 0.30 * bass + 0.16 * beat) * (0.65 + 0.7 * abs(speed)));
        float angle = u1 * 6.2831853 + zProg * 2.8 + t * 0.25 * ((idx & 1u) == 0u ? 1.0 : -1.0);
        float radius = mix(0.65, 6.2, pow(zProg, 0.72)) * (0.72 + 0.55 * u2) * (1.0 + 0.18 * beat);
        float z = mix(-ringRadius - 7.5, 4.5, zProg);
        float x = cos(angle) * radius;
        float y = coreCenter.y * (1.0 - zProg * 0.32) + sin(angle) * radius * 0.85;
        return float3(x, max(0.12, y), z);
    } else {
        // MODE 3: "MANDALA" — 3D Quantum Spherical Harmonics (Y_l^m) + full-room orbiting aura
        if (w < 0.65) {
            float theta = u1 * 6.2831853 + t * 0.30 * (1.0 + 0.45 * bass);
            float phi = acos(clamp(u2 * 2.0 - 1.0, -0.999, 0.999));

            float lFreq = 3.0 + 2.0 * sin(t * 0.24);
            float mFreq = 4.0 + 2.0 * cos(t * 0.18);
            float harmonic = sin(mFreq * theta + t * 0.8) * sin(lFreq * phi - t * 0.55);
            float petals = abs(harmonic);

            float scale = (ringRadius / 2.6);
            float r = (1.35 + petals * (2.25 + 0.95 * bass + 0.70 * beat) + (u3 - 0.5) * 0.24) * scale;
            float sp = sin(phi);
            float3 localPos = float3(sp * cos(theta), cos(phi), sp * sin(theta)) * r;

            float tilt = t * 0.24;
            float ct = cos(tilt), st = sin(tilt);
            float3 rotated = float3(
                localPos.x,
                localPos.y * ct - localPos.z * st,
                localPos.y * st + localPos.z * ct
            );
            return coreCenter + rotated;
        } else {
            // 360° orbiting sanctuary halo around the user
            float a = u1 * 6.2831853 + t * speed * 0.22;
            float elev = 0.05 + u2 * 1.4;
            float r = 3.2 + u3 * 5.2 + 0.45 * sin(a * 4.0 + t);
            float ce = cos(elev);
            return float3(ce * sin(a) * r, 0.6 + sin(elev) * r, -ce * cos(a) * r);
        }
    }
}

// MARK: - Kernel 3: Full 360° GPU Compute Particles with Live Head-Pose View Frustum Culling!

kernel void updateEdgeParticles(
    device const ParticleSeed* seeds [[buffer(0)]],
    device ParticleVertex* outVertices [[buffer(1)]],
    constant EdgeUniforms& u [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    uint count = uint(u.coreCenter.w);
    if (gid >= count) return;

    ParticleSeed s = seeds[gid];
    float t = u.timeData.x;
    float beat = u.timeData.z;
    float morphT = u.timeData.w;
    float bass = u.audioData.x;
    float mid = u.audioData.y;
    float high = u.audioData.z;
    float playing = u.audioData.w;

    int fromMode = int(u.modeData.x + 0.5);
    int toMode = int(u.modeData.y + 0.5);
    float eyeHeight = u.modeData.z;
    float ringRadius = u.modeData.w;
    float3 coreCenter = u.coreCenter.xyz;
    float shockR = u.color0.w;

    float3 pos = evaluateFormation(toMode, gid, s, t, bass, mid, high, beat, coreCenter, ringRadius, shockR);
    if (morphT < 0.999 && fromMode != toMode) {
        float3 prevPos = evaluateFormation(fromMode, gid, s, t, bass, mid, high, beat, coreCenter, ringRadius, shockR);
        float smoothM = morphT * morphT * (3.0 - 2.0 * morphT);
        float arc = sin(smoothM * 3.14159265) * 0.75;
        float3 midPos = mix(prevPos, pos, smoothM);
        float3 radial = normalize(midPos - coreCenter + float3(0.0001));
        pos = midPos + radial * arc * (0.5 + 0.5 * s.a.z);
    }

    // Live ARKit head-pose view-frustum culling: collapse particles behind the user's ~154° cone
    // into degenerate zero-area quads so M2 hardware discards ~60% of 360° triangles with 0 fragment cost!
    float3 eyePos = (u.viewPos.w > 0.5) ? u.viewPos.xyz : float3(0.0, eyeHeight, 0.0);
    float3 fromEye = pos - eyePos;
    float dist = max(length(fromEye), 0.15);
    float3 dirFromEye = fromEye / dist;
    uint baseV = gid * 4u;

    if (u.viewPos.w > 0.5 && dot(dirFromEye, u.viewForward.xyz) < u.viewForward.w) {
        outVertices[baseV + 0u].position = pos;
        outVertices[baseV + 0u].uv = float2(0.0, 0.0);
        outVertices[baseV + 1u].position = pos;
        outVertices[baseV + 1u].uv = float2(0.0, 0.0);
        outVertices[baseV + 2u].position = pos;
        outVertices[baseV + 2u].uv = float2(0.0, 0.0);
        outVertices[baseV + 3u].position = pos;
        outVertices[baseV + 3u].uv = float2(0.0, 0.0);
        return;
    }

    // Billboard quad facing the user's live eye position
    float3 forward = -dirFromEye;
    float3 upRef = (abs(forward.y) > 0.96) ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
    float3 right = normalize(cross(upRef, forward));
    float3 up = cross(forward, right);

    float twinkle = 0.65 + 0.35 * sin(t * (3.2 + 2.8 * abs(s.b.x)) + s.b.z);
    float distScale = clamp(dist * 0.22, 0.55, 2.2);
    float baseSize = s.b.y * distScale * twinkle * (0.78 + 0.36 * playing + 0.42 * beat + 0.25 * high);

    float stretch = (toMode == 2 && morphT > 0.5 && s.a.w >= 0.28) ? (1.0 + 1.8 * bass + 1.4 * beat) : 1.0;
    float3 halfR = right * baseSize;
    float3 halfU = up * (baseSize * stretch);

    float tileIdx = floor(s.b.w);
    if (high > 0.52 && s.a.w > 0.80) {
        tileIdx = 3.0;
    }
    float u0 = tileIdx * 0.25 + 0.004;
    float u1 = (tileIdx + 1.0) * 0.25 - 0.004;

    outVertices[baseV + 0u].position = pos - halfR - halfU;
    outVertices[baseV + 0u].uv = float2(u0, 1.0);
    outVertices[baseV + 1u].position = pos + halfR - halfU;
    outVertices[baseV + 1u].uv = float2(u1, 1.0);
    outVertices[baseV + 2u].position = pos + halfR + halfU;
    outVertices[baseV + 2u].uv = float2(u1, 0.0);
    outVertices[baseV + 3u].position = pos - halfR + halfU;
    outVertices[baseV + 3u].uv = float2(u0, 0.0);
}
