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

// 112-byte 16-byte-aligned uniform block shared between Swift & Metal.
struct EdgeUniforms {
    float4 timeData;    // x: time, y: dt, z: beatEnvelope, w: morphT [0..1]
    float4 audioData;   // x: bass, y: mid, z: high, w: isPlaying (0 or 1)
    float4 modeData;    // x: fromMode (0..3), y: toMode (0..3), z: eyeHeight, w: ringRadius
    float4 coreCenter;  // xyz: Fresnel core center, w: particleCount
    float4 color0;      // rgb: palette primary, w: shockwaveRadius
    float4 color1;      // rgb: palette secondary, w: shockwaveAlpha
    float4 color2;      // rgb: palette tertiary, w: coreScale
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

    // HDR premultiplied additive bloom: RGB > alpha lets RealityKit UnlitMaterial glow additively on OLED!
    float3 rgb = (tint * (midGlow * 1.15 + outerHalo * 0.52) + float3(1.0) * (core * 2.1 + starSpike * 1.45)) * edgeMask;
    float alpha = saturate((core * 0.55 + midGlow * 0.16 + outerHalo * 0.04 + starSpike * 0.22) * edgeMask);

    outAtlas.write(half4(half3(rgb), half(alpha)), gid);
}

// MARK: - Kernel 2: Mochie "The Edge" Fresnel Plasma Energy Halo (512×512 rgba16Float)

kernel void renderFresnelCore(
    texture2d<half, access::write> outCore [[texture(0)]],
    constant EdgeUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outCore.get_width();
    uint h = outCore.get_height();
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

    // Breathing hollow Fresnel sphere radius
    float sphereR = 0.48 + bass * 0.055 + beat * 0.032;

    // Animated polar plasma turbulence along the rim
    float2 polarCoord = float2(cos(angle) * 2.2, sin(angle) * 2.2);
    float n1 = fbm2D(polarCoord + float2(t * 0.35, -t * 0.28));
    float n2 = fbm2D(polarCoord * 2.1 + float2(-t * 0.55, t * 0.42));
    float ripple = (n1 - 0.5) * (0.042 + 0.035 * mid) + (n2 - 0.5) * (0.022 + 0.02 * high);
    float d = r - (sphereR + ripple);

    // 1. Razor-sharp Fresnel rim (hollow dark interior, blazing outer lip — exact "The Edge" signature!)
    float innerRim = (r <= sphereR + ripple) ? pow(saturate(r / max(sphereR + ripple, 0.01)), 7.5) : 0.0;
    float rimLine = exp(-abs(d) * (36.0 - 10.0 * beat));
    float outerAura = (d > 0.0) ? exp(-d * (6.8 - 1.8 * bass)) : exp(d * 18.0) * 0.45;

    // 2. Subtle dark-matter nebula swirl inside the hollow sphere
    float interiorMask = smoothstep(sphereR + 0.02, sphereR - 0.14, r);
    float swirl = fbm2D(p * 3.4 + float2(sin(t * 0.3), cos(t * 0.25)) * 1.4);
    float interiorMist = interiorMask * pow(swirl, 2.4) * (0.20 + 0.28 * mid);

    // 3. Expanding volumetric beat shockwave ring blasting outward from the sphere
    float shockR = u.color0.w;
    float shockAlpha = u.color1.w;
    float shockDist = abs(r - shockR);
    float shockRing = exp(-shockDist * 42.0) * shockAlpha * (0.85 + 0.35 * n2);

    // 4. Outer boundary mask guarantees exact 0.0 at texture borders (zero quad edges)
    float borderFade = smoothstep(1.0, 0.72, r);

    // Chromatic angular palette blend around the Fresnel rim
    float blendA = 0.5 + 0.5 * sin(angle * 2.0 + t * 0.55 + n1 * 2.0);
    float blendB = 0.5 + 0.5 * cos(angle * 3.0 - t * 0.40 + n2 * 2.4);
    float3 rimColor = mix(u.color0.rgb, u.color1.rgb, blendA);
    rimColor = mix(rimColor, u.color2.rgb, blendB * 0.42);
    float3 hotWhite = mix(float3(0.92, 0.94, 1.0), rimColor, 0.22);

    float energy = 0.65 + 0.55 * playing + 0.60 * beat + 0.35 * bass;

    float3 rgb = float3(0.0);
    rgb += rimColor * (innerRim * 1.15 + outerAura * 0.85) * energy;
    rgb += hotWhite * rimLine * (1.75 + 0.85 * beat);
    rgb += mix(u.color0.rgb, u.color2.rgb, swirl) * interiorMist;
    rgb += mix(hotWhite, u.color1.rgb, 0.45) * shockRing * 1.55;
    rgb *= borderFade;

    // Premultiplied alpha: hollow OLED dark core stays softly opaque-dark while outer aura glows additively
    float rimGlowAlpha = saturate((rimLine * 0.62 + outerAura * 0.16 + shockRing * 0.28) * borderFade);
    float coreDarkAlpha = interiorMask * 0.55;
    float alpha = saturate(max(rimGlowAlpha, coreDarkAlpha));

    outCore.write(half4(half3(rgb), half(alpha)), gid);
}

// MARK: - Formation Position Evaluators (4 Morphable VRChat-Style 3D Sculptures)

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
    float ringRadius
) {
    float u1 = s.a.x;
    float u2 = s.a.y;
    float u3 = s.a.z;
    float u4 = s.a.w;
    float speed = s.b.x;
    float phase = s.b.z;

    if (mode == 0) {
        // MODE 0: "THE EDGE" — Dense luminous shell around the Fresnel core + 360° surrounding stardust field
        float theta = u1 * 6.2831853 + t * speed * (0.28 + 0.35 * bass);
        float cosPhi = u2 * 2.0 - 1.0;
        float sinPhi = sqrt(max(0.0, 1.0 - cosPhi * cosPhi));
        float3 dir = float3(sinPhi * cos(theta), cosPhi, sinPhi * sin(theta));

        if (u4 < 0.62) {
            // Core halo swarm hugging and radiating off the Fresnel energy sphere (exact Mochie look!)
            float baseR = (1.15 + pow(u3, 1.8) * 1.85) * (ringRadius / 2.6);
            float pulse = 1.0 + 0.16 * bass + 0.14 * beat * exp(-abs(u3 - 0.25) * 4.0);
            float swirl = sin(theta * 3.0 + t * 0.9 + phase) * 0.14 * (0.5 + mid);
            float r = baseR * pulse + swirl;
            float3 pos = coreCenter + dir * r;
            // Subtle curl drift perpendicular to radius
            pos.y += sin(t * 0.7 + phase) * 0.12;
            return pos;
        } else {
            // 360° surrounding micro-OLED stardust dome wrapping around the listener
            float domeTheta = u1 * 6.2831853 + t * speed * 0.08;
            float domeElev = -0.15 + u2 * 1.55;
            float domeR = 2.6 + u3 * 5.8 + 0.35 * sin(t * 0.5 + phase);
            float ce = cos(domeElev);
            return float3(
                ce * sin(domeTheta) * domeR,
                max(0.20, 1.35 + sin(domeElev) * domeR + 0.15 * sin(t * 0.8 + phase) * high),
                -ce * cos(domeTheta) * domeR
            );
        }
    } else if (mode == 1) {
        // MODE 1: "RIBBONS" — 6 sweeping 360° Lissajous / Double-Helix orbital light streams
        int strand = int(idx % 6u);
        float strandPhase = float(strand) * 1.0471975;
        float p = u1 * 6.2831853 + t * (0.22 + 0.26 * bass) * ((strand & 1) == 0 ? 1.0 : -1.0);
        float rMain = 3.2 + 1.8 * sin(p * 2.0 + strandPhase + t * 0.35) + 0.55 * bass;
        float tubeAngle = u2 * 6.2831853 + t * 1.4 + p * 3.0;
        float tubeR = (0.08 + u3 * 0.34) * (1.0 + 0.45 * mid + 0.30 * beat);

        float3 spine = float3(
            sin(p + strandPhase) * rMain,
            1.65 + sin(p * 3.0 + strandPhase + t * 0.4) * (1.25 + 0.45 * mid) + cos(p * 2.0 - t * 0.25) * 0.55,
            -cos(p + strandPhase) * rMain
        );
        float3 radial = normalize(float3(spine.x, 0.0, spine.z) + float3(0.0001));
        float3 offset = radial * cos(tubeAngle) * tubeR + float3(0.0, sin(tubeAngle) * tubeR, 0.0);
        return spine + offset;
    } else if (mode == 2) {
        // MODE 2: "SUPERNOVA" — 360° stereo cosmic warp tunnel rushing past your eyes from the core
        float zProg = fract(u3 + t * (0.14 + 0.24 * bass + 0.12 * beat) * (0.65 + 0.7 * speed));
        float angle = u1 * 6.2831853 + zProg * 2.4 + t * 0.18 * ((idx & 1u) == 0u ? 1.0 : -1.0);
        // Funnel widens around the listener for dramatic stereo parallax
        float radius = mix(0.65, 5.4, pow(zProg, 0.75)) * (0.78 + 0.44 * u2) * (1.0 + 0.14 * beat);
        float z = mix(-ringRadius - 6.5, 3.2, zProg);
        float x = cos(angle) * radius;
        float y = coreCenter.y * (1.0 - zProg * 0.28) + sin(angle) * radius * 0.78;
        return float3(x, max(0.15, y), z);
    } else {
        // MODE 3: "MANDALA" — 3D Quantum Spherical Harmonics (Y_l^m) morphing around the stage
        float theta = u1 * 6.2831853 + t * 0.22 * (1.0 + 0.35 * bass);
        float phi = acos(clamp(u2 * 2.0 - 1.0, -0.999, 0.999));

        // Continuously morph harmonic petal frequencies over time
        float lFreq = 3.0 + 2.0 * sin(t * 0.19);
        float mFreq = 4.0 + 2.0 * cos(t * 0.14);
        float harmonic = sin(mFreq * theta + t * 0.6) * sin(lFreq * phi - t * 0.45);
        float petals = abs(harmonic);

        float scale = (ringRadius / 2.6);
        float r = (1.35 + petals * (1.95 + 0.75 * bass + 0.55 * beat) + (u3 - 0.5) * 0.22) * scale;
        float sp = sin(phi);
        float3 localPos = float3(sp * cos(theta), cos(phi), sp * sin(theta)) * r;

        // Gentle 3D gyroscopic tilt
        float tilt = t * 0.18;
        float ct = cos(tilt), st = sin(tilt);
        float3 rotated = float3(
            localPos.x,
            localPos.y * ct - localPos.z * st,
            localPos.y * st + localPos.z * ct
        );
        return coreCenter + rotated;
    }
}

// MARK: - Kernel 3: 24,000-Particle GPU Compute -> RealityKit LowLevelMesh (Zero CPU Loop!)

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

    float3 pos = evaluateFormation(toMode, gid, s, t, bass, mid, high, beat, coreCenter, ringRadius);
    if (morphT < 0.999 && fromMode != toMode) {
        float3 prevPos = evaluateFormation(fromMode, gid, s, t, bass, mid, high, beat, coreCenter, ringRadius);
        // Smooth S-curve morph with subtle swirl arc during transitions
        float smoothM = morphT * morphT * (3.0 - 2.0 * morphT);
        float arc = sin(smoothM * 3.14159265) * 0.65;
        float3 midPos = mix(prevPos, pos, smoothM);
        float3 radial = normalize(midPos - coreCenter + float3(0.0001));
        pos = midPos + radial * arc * (0.5 + 0.5 * s.a.z);
    }

    // Billboard quad facing the listener's eyes (0, eyeHeight, 0)
    float3 eyePos = float3(0.0, eyeHeight, 0.0);
    float3 toEye = eyePos - pos;
    float dist = max(length(toEye), 0.15);
    float3 forward = toEye / dist;
    float3 upRef = (abs(forward.y) > 0.96) ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
    float3 right = normalize(cross(upRef, forward));
    float3 up = cross(forward, right);

    // Subtle twinkle & beat pop (keeps micro-OLED stars crisp, never oversized blobs)
    float twinkle = 0.68 + 0.32 * sin(t * (2.6 + 2.5 * s.b.x) + s.b.z);
    float distScale = clamp(dist * 0.22, 0.55, 2.2);
    float baseSize = s.b.y * distScale * twinkle * (0.78 + 0.32 * playing + 0.38 * beat + 0.22 * high);

    // Stretch particles slightly along depth in Supernova warp mode for dramatic speed streaks!
    float stretch = (toMode == 2 && morphT > 0.5) ? (1.0 + 1.6 * bass + 1.2 * beat) : 1.0;
    float3 halfR = right * baseSize;
    float3 halfU = up * (baseSize * stretch);

    // Select sprite tile in 4×1 HDR atlas (0..3)
    float tileIdx = floor(s.b.w);
    // High-energy transients briefly spark extra particles into tile 3 (bright star diffraction!)
    if (high > 0.55 && s.a.w > 0.84) {
        tileIdx = 3.0;
    }
    float u0 = tileIdx * 0.25 + 0.004;
    float u1 = (tileIdx + 1.0) * 0.25 - 0.004;

    uint baseV = gid * 4u;
    outVertices[baseV + 0u].position = pos - halfR - halfU;
    outVertices[baseV + 0u].uv = float2(u0, 1.0);
    outVertices[baseV + 1u].position = pos + halfR - halfU;
    outVertices[baseV + 1u].uv = float2(u1, 1.0);
    outVertices[baseV + 2u].position = pos + halfR + halfU;
    outVertices[baseV + 2u].uv = float2(u1, 0.0);
    outVertices[baseV + 3u].position = pos - halfR + halfU;
    outVertices[baseV + 3u].uv = float2(u0, 0.0);
}
