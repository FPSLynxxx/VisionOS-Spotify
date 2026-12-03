#include <metal_stdlib>
using namespace metal;

// 20-byte tightly packed vertex matching Swift's `ParticleVertex` (no padding).
struct ParticleVertex {
    packed_float3 position;
    packed_float2 uv;
};

// 32-byte per-element deterministic seed & structural role attributes.
struct ParticleSeed {
    float4 a; // x: u1 [0..1], y: u2 [0..1], z: u3 [0..1], w: u4 [0..1]
    float4 b; // x: speedScale, y: sizeScale, z: phase, w: layerTag
};

// 176-byte 16-byte-aligned uniform block shared between Swift & Metal (11 × float4).
struct EdgeUniforms {
    float4 timeData;    // x: time, y: dt, z: beatEnvelope, w: morphT [0..1]
    float4 audioData;   // x: bass, y: mid, z: high, w: isPlaying (0 or 1)
    float4 modeData;    // x: fromMode (0..3), y: toMode (0..3), z: eyeHeight, w: ringRadius
    float4 coreCenter;  // xyz: 3D kinetic ring center, w: elementCount
    float4 color0;      // rgb: deep moody jewel base, w: smoothEnergy
    float4 color1;      // rgb: refined hero accent filament, w: ringSpinAccum
    float4 color2;      // rgb: ice-silver highlight core, w: distanceScale
    float4 viewPos;     // xyz: live ARKit eye position, w: poseValid (0 or 1)
    float4 viewForward; // xyz: live ARKit normalized forward dir, w: cullCosThreshold
    float4 shockRadii;  // xyz: 3 cascading beat shockwave normalized radii [0..1.4]
    float4 shockAlphas; // xyz: 3 cascading beat shockwave alphas [0..1]
};

// Structural layer boundaries inside the single 6,000-element opaque LowLevelMesh:
//   [0    .. 576)  : Main 72-sector × 8-tier 3D Kinetic Equalizer / Eclipse Monolith Ring
//   [576  .. 1116) : 3 Counter-Rotating 3D Gyroscopic Gimbal Arcs (3 × 180 segments)
//   [1116 .. 1596) : 3 Live Cascading Beat Shockwave Rings (3 × 160 arc segments)
//   [1596 .. 3756) : 24 Concentric × 90-node 360° Obsidian-Energy Geometric Floor Wave Grid
//   [3756 .. 6000) : 12 Coherent 360° Architectural Energy Streams & Overhead Cathedral Arches

constant uint kRingEnd   = 576u;
constant uint kGyroEnd   = 1116u;
constant uint kShockEnd  = 1596u;
constant uint kFloorEnd  = 3756u;

// MARK: - Math Helpers

static inline float3 rotX(float3 v, float a) {
    float c = cos(a), s = sin(a);
    return float3(v.x, v.y * c - v.z * s, v.y * s + v.z * c);
}

static inline float3 rotY(float3 v, float a) {
    float c = cos(a), s = sin(a);
    return float3(v.x * c + v.z * s, v.y, -v.x * s + v.z * c);
}

static inline float3 rotZ(float3 v, float a) {
    float c = cos(a), s = sin(a);
    return float3(v.x * c - v.y * s, v.x * s + v.y * c, v.z);
}

// Synthesized coherent multi-band spectrum response around angle `theta` [0..2π]
static inline float sampleRingSpectrum(float theta, float t, float bass, float mid, float high, float beat) {
    // Symmetric mirror across vertical axis for architectural balance
    float sym = abs(sin(theta));
    float lowBand  = pow(0.5 + 0.5 * cos(theta * 2.0 - t * 1.4), 1.6) * (0.45 + 0.85 * bass + 0.45 * beat);
    float midBand  = pow(0.5 + 0.5 * sin(theta * 5.0 + t * 2.6), 2.0) * (0.30 + 0.90 * mid);
    float highBand = pow(0.5 + 0.5 * cos(theta * 11.0 - t * 4.2), 3.0) * (0.18 + 0.95 * high) * (0.55 + 0.45 * sym);
    return clamp(lowBand * 0.62 + midBand * 0.48 + highBand * 0.42, 0.08, 1.85);
}

// Evaluates the strongest shockwave crest passing radius `normR` [0..1.4]
static inline float sampleShockCrest(float normR, float3 radii, float3 alphas, float sharpness) {
    float w0 = exp(-abs(normR - radii.x) * sharpness) * alphas.x;
    float w1 = exp(-abs(normR - radii.y) * sharpness) * alphas.y;
    float w2 = exp(-abs(normR - radii.z) * sharpness) * alphas.z;
    return max(w0, max(w1, w2));
}

// MARK: - Kernel 1: Crisp Architectural HDR Material Strip (256×64 rgba16Float, updated ONLY on album change)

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

    // Tack-sharp architectural profile: clean solid edge-to-edge body + crisp tight inner hairline
    // (eliminates soft/blurry grazing-angle Gaussian smearing on floor rails & 3D ring segments!)
    float dCenter = abs(uCoord - 0.5) * 2.0; // 0 at center, 1 at edge
    float body = 1.0 - smoothstep(0.72, 0.98, dCenter) * 0.25;
    float hairline = 1.0 - smoothstep(0.0, 0.22, dCenter);

    float3 col;
    if (lane == 0u) {
        // Lane 0: Deep moody monolith jewel tone (crisp solid body + subtle bright inner spine)
        float3 base = u.color0.rgb;
        col = base * (0.78 * body + 0.42 * hairline);
    } else if (lane == 1u) {
        // Lane 1: Refined hero accent filament
        float3 acc = u.color1.rgb;
        col = mix(acc * (0.85 * body), u.color2.rgb * 1.35, hairline * 0.48);
    } else if (lane == 2u) {
        // Lane 2: Razor-hot ice-silver beat/shockwave crest highlight
        col = mix(u.color1.rgb * 0.95, u.color2.rgb * 1.72, 0.45 + 0.55 * hairline);
    } else {
        // Lane 3: Crisp dark obsidian-slate architectural grid line (clean metallic contrast against 0,0,0 black)
        float3 obsidian = mix(float3(0.085, 0.105, 0.145), u.color0.rgb * 0.40, 0.42);
        col = obsidian * (0.72 * body + 0.55 * hairline);
    }

    outStrip.write(half4(half3(col), half(1.0)), gid);
}

// MARK: - Geometric Element Output Helper

struct GeomQuad {
    float3 center;
    float3 halfAxisA; // length / tangent half-vector
    float3 halfAxisB; // width / side half-vector
    float laneV;      // 0.125 (jewel), 0.375 (hero accent), 0.625 (ice-white crest), 0.875 (obsidian)
    bool isDiamond;   // true = sharp crystalline diamond/blade, false = clean rectangular arc bar
};

// Evaluates Layer 1: Main 72-sector × 8-tier 3D Kinetic Equalizer / Eclipse Ring
static inline GeomQuad evalMainRing(
    int mode,
    uint localIdx,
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
    uint sector = localIdx / 8u;     // 0..71 around ring
    uint tier = localIdx % 8u;       // 0..7 radial/depth tiers per sector
    float fSector = float(sector);
    float fTier = float(tier) / 7.0; // 0 = inner edge, 1 = outer crown

    float baseAngle = (fSector / 72.0) * 6.2831853;
    float spec = sampleRingSpectrum(baseAngle + t * 0.35, t, bass, mid, high, beat);
    float tierFade = 1.0 - fTier;

    float3 localPos;
    float3 tangent;
    float3 radialDir;
    float halfLen;
    float halfWid;
    float laneV = 0.125; // jewel base
    bool isDiamond = false;

    if (mode == 0) {
        // MODE 0: "THE EDGE" — Articulated 3D Eclipse Monolith Ring with dynamic radial frequency blades
        float a = baseAngle + spin * 0.22;
        float ca = cos(a), sa = sin(a);
        radialDir = float3(ca, sa, 0.0);
        tangent = float3(-sa, ca, 0.0);

        float baseR = (1.38 + fTier * (0.28 + 0.58 * spec) + beat * 0.14) * scale;
        // 3D depth wave: alternating tiers step forward/backward like architectural louvered fins
        float zOffset = ((tier & 1u) == 0u ? 1.0 : -1.0) * (0.04 + 0.16 * fTier * spec)
                      + sin(baseAngle * 3.0 - t * 1.9) * (0.12 + 0.18 * mid);
        localPos = float3(ca * baseR, sa * baseR, zOffset * scale);

        // Subtle dynamic 3D yaw/pitch breathing of the whole monolith ring
        localPos = rotY(localPos, sin(t * 0.32) * (0.14 + 0.12 * mid));
        localPos = rotX(localPos, cos(t * 0.25) * (0.08 + 0.08 * bass));

        halfLen = (0.052 + 0.045 * spec) * scale * (0.65 + 0.55 * fTier);
        halfWid = (0.011 + 0.014 * tierFade + 0.008 * beat) * scale;
        if (tier >= 6u) {
            // Outer crown blades flare radially like sharp monolith needles
            float3 tmp = tangent;
            tangent = radialDir;
            radialDir = tmp;
            halfLen = (0.075 + 0.18 * spec * (0.5 + high)) * scale;
            halfWid = (0.009 + 0.006 * beat) * scale;
            isDiamond = true;
            laneV = (spec > 0.92 || beat > 0.55) ? 0.625 : 0.375;
        } else if (tier <= 1u) {
            laneV = (beat > 0.45) ? 0.625 : 0.375;
        } else {
            laneV = (tier == 3u || tier == 4u) ? 0.875 : 0.125;
        }
    } else if (mode == 1) {
        // MODE 1: "RIBBONS" — Ring uncoils into 4 sweeping 3D harmonic wave curtains
        uint ribbonId = tier / 2u; // 0..3
        float rPhase = float(ribbonId) * 1.5707963;
        float a = baseAngle + spin * (0.30 + 0.08 * float(ribbonId)) * ((ribbonId & 1u) == 0u ? 1.0 : -1.0);
        float wave = sin(baseAngle * 3.0 + rPhase - t * (1.8 + 1.1 * mid));
        float r = (1.52 + 0.48 * wave * (0.5 + bass) + 0.28 * spec) * scale;
        float z = (cos(baseAngle * 2.0 + rPhase + t * 1.3) * (0.48 + 0.32 * mid) + (float(tier & 1u) - 0.5) * 0.09) * scale;
        localPos = float3(cos(a) * r, sin(a) * r, z);
        tangent = normalize(float3(-sin(a), cos(a), -sin(baseAngle * 2.0 + rPhase + t * 1.3) * 0.45));
        radialDir = normalize(cross(tangent, float3(0.0, 0.0, 1.0)) + float3(0.001));
        halfLen = (0.095 + 0.045 * spec) * scale;
        halfWid = (0.015 + 0.012 * energy) * scale;
        laneV = (ribbonId == 0u) ? 0.375 : ((ribbonId == 2u && spec > 0.85) ? 0.625 : 0.125);
    } else if (mode == 2) {
        // MODE 2: "SUPERNOVA" — Tilted Event Horizon accretion disc with relativistic orbital shear
        float shear = spin * (0.55 - 0.32 * fTier);
        float a = baseAngle + shear;
        float r = (1.18 + fTier * (0.85 + 0.55 * bass) + 0.32 * spec) * scale;
        float twist = sin(a * 4.0 - t * 2.5) * 0.14 * (0.4 + high);
        float3 p = float3(cos(a) * r, twist * scale, sin(a) * r);
        // Tilt accretion disc dramatically so user sees the glowing event horizon face-on at an angle
        p = rotX(p, 1.12 + 0.18 * sin(t * 0.35));
        p = rotZ(p, 0.22 * cos(t * 0.28));
        localPos = p;
        tangent = normalize(rotZ(rotX(float3(-sin(a), 0.0, cos(a)), 1.12 + 0.18 * sin(t * 0.35)), 0.22 * cos(t * 0.28)));
        radialDir = normalize(cross(tangent, float3(0.0, 1.0, 0.0)) + float3(0.001));
        halfLen = (0.085 + 0.09 * spec) * scale;
        halfWid = (0.012 + 0.010 * tierFade) * scale;
        isDiamond = (tier >= 5u);
        laneV = (tier <= 1u) ? 0.625 : ((tier <= 4u) ? 0.375 : 0.125);
    } else {
        // MODE 3: "MANDALA" — 3D Sacred-Geometry Cathedral Astrolabe with harmonic petals
        float a = baseAngle + spin * 0.18 * ((tier & 1u) == 0u ? 1.0 : -1.0);
        float petalFreq = 4.0 + 2.0 * floor(0.5 + 0.5 * sin(t * 0.18));
        float petal = abs(cos(a * petalFreq + t * 0.65));
        float r = (1.28 + petal * (0.62 + 0.45 * bass + 0.32 * beat) + fTier * 0.42 * spec) * scale;
        float z = sin(a * petalFreq * 2.0 - t * 1.1) * (0.28 + 0.20 * mid) * scale;
        float3 p = float3(cos(a) * r, sin(a) * r, z);
        p = rotY(p, sin(t * 0.28) * 0.25);
        localPos = p;
        tangent = float3(-sin(a), cos(a), 0.0);
        radialDir = float3(cos(a), sin(a), 0.0);
        halfLen = (0.068 + 0.045 * petal) * scale;
        halfWid = (0.012 + 0.010 * spec) * scale;
        isDiamond = (tier == 0u || tier == 7u);
        laneV = (petal > 0.82 && beat > 0.35) ? 0.625 : ((tier & 1u) == 0u ? 0.375 : 0.125);
    }

    GeomQuad q;
    q.center = coreCenter + localPos;
    q.halfAxisA = tangent * halfLen;
    q.halfAxisB = radialDir * halfWid;
    q.laneV = laneV;
    q.isDiamond = isDiamond;
    return q;
}

// Evaluates Layer 2: 3 Counter-Rotating 3D Gyroscopic Gimbal Arcs
static inline GeomQuad evalGyroRings(
    int mode,
    uint localIdx,
    float t,
    float spin,
    float bass,
    float mid,
    float high,
    float beat,
    float3 coreCenter,
    float scale
) {
    uint ringId = localIdx / 180u;  // 0, 1, 2
    uint seg = localIdx % 180u;     // 0..179
    float uSeg = float(seg) / 180.0;
    float a = uSeg * 6.2831853;

    // Deliberate architectural breaks (3 segmented arcs per gyro ring, not plain solid circles)
    float arcMask = sin(a * (3.0 + float(ringId)) + spin * (0.4 + 0.2 * float(ringId)));
    float segScale = smoothstep(-0.35, 0.15, arcMask);

    float baseR = (1.68 + float(ringId) * 0.36 + bass * 0.16 + beat * 0.10) * scale;
    float wave = sin(a * 6.0 - t * (2.0 + float(ringId))) * (0.03 + 0.05 * high) * scale;
    float r = baseR + wave;

    float3 p = float3(cos(a) * r, sin(a) * r, 0.0);
    float3 tang = float3(-sin(a), cos(a), 0.0);
    float3 rad = float3(cos(a), sin(a), 0.0);

    // Distinct 3D gimbal precession per gyro ring (locks tighter in Mandala, wider in Supernova)
    float tiltGain = (mode == 2) ? 1.35 : ((mode == 3) ? 0.95 : 1.0);
    float ax = (0.38 + 0.42 * float(ringId) + sin(t * 0.32 + float(ringId) * 2.1) * (0.32 + 0.22 * mid)) * tiltGain;
    float ay = (spin * (0.36 - 0.14 * float(ringId)) * ((ringId == 1u) ? -1.0 : 1.0));
    float az = (t * (0.18 + 0.10 * float(ringId)) * ((ringId == 2u) ? -1.0 : 1.0));

    p = rotZ(rotY(rotX(p, ax), ay), az);
    tang = rotZ(rotY(rotX(tang, ax), ay), az);
    rad = rotZ(rotY(rotX(rad, ax), ay), az);

    GeomQuad q;
    q.center = coreCenter + p;
    q.halfAxisA = tang * (0.042 * scale * segScale);
    q.halfAxisB = rad * ((0.008 + 0.006 * beat) * scale * segScale);
    q.laneV = (ringId == 0u) ? 0.625 : ((ringId == 1u) ? 0.375 : 0.125);
    q.isDiamond = false;
    return q;
}

// Evaluates Layer 3: 3 Live Expanding 3D Beat Shockwave Rings
static inline GeomQuad evalShockRings(
    uint localIdx,
    float t,
    float3 shockRadii,
    float3 shockAlphas,
    float3 coreCenter,
    float scale
) {
    uint waveId = localIdx / 160u; // 0, 1, 2
    uint seg = localIdx % 160u;
    float normR = (waveId == 0u) ? shockRadii.x : ((waveId == 1u) ? shockRadii.y : shockRadii.z);
    float alpha = (waveId == 0u) ? shockAlphas.x : ((waveId == 1u) ? shockAlphas.y : shockAlphas.z);

    float a = (float(seg) / 160.0) * 6.2831853 + t * 0.25 * (waveId == 1u ? -1.0 : 1.0);
    // Wave 0 & 2 expand radially out from the centerpiece ring; Wave 1 sweeps horizontally across the room!
    float3 p;
    float3 tang;
    float3 rad;
    if (waveId == 1u) {
        float floorR = (0.9 + normR * 8.8);
        p = float3(sin(a) * floorR, 0.06 + alpha * 0.18, -cos(a) * floorR);
        tang = float3(cos(a), 0.0, sin(a));
        rad = float3(0.0, 1.0, 0.0);
    } else {
        float ringR = (1.25 + normR * 3.85) * scale;
        float zPush = normR * 1.15 * scale;
        p = coreCenter + float3(cos(a) * ringR, sin(a) * ringR, zPush);
        tang = float3(-sin(a), cos(a), 0.0);
        rad = float3(cos(a), sin(a), 0.0);
    }

    float vis = smoothstep(0.04, 0.22, alpha);
    float segLen = (waveId == 1u ? (0.045 + normR * 0.16) : (0.032 + normR * 0.095) * scale) * vis;
    float segWid = (0.008 + 0.014 * alpha) * vis;

    GeomQuad q;
    q.center = p;
    q.halfAxisA = tang * segLen;
    q.halfAxisB = rad * segWid;
    q.laneV = (alpha > 0.55) ? 0.625 : 0.375;
    q.isDiamond = false;
    return q;
}

// Evaluates Layer 4: Tack-Sharp 24 Concentric × 90-Segment 360° Polar Architectural Floor Grid
static inline GeomQuad evalFloorGrid(
    uint localIdx,
    float t,
    float bass,
    float mid,
    float high,
    float beat,
    float3 shockRadii,
    float3 shockAlphas
) {
    uint ring = localIdx / 90u;  // 0..23 concentric rings
    uint spoke = localIdx % 90u; // 0..89 angular cells
    float fRing = float(ring) / 23.0;
    float normR = 0.05 + fRing * 1.05;
    float r = 0.75 + pow(fRing, 1.12) * 10.5;

    // Very subtle architectural drift so grid reads solid & grounded against pure 0,0,0 black
    float ringDrift = t * (0.022 + 0.015 * mid) * ((ring & 1u) == 0u ? 1.0 : -1.0);
    float a = (float(spoke) / 90.0) * 6.2831853 + ringDrift;

    // Coherent travelling radial bass ripple + sharp beat shockwave ridge
    float radialWave = sin(r * 1.15 - t * (2.6 + 1.8 * bass));
    float angularHarmonic = cos(a * 6.0 + r * 0.35 - t * 0.9);
    float shockCrest = sampleShockCrest(normR, shockRadii, shockAlphas, 13.0);

    float waveLift = max(0.0, (radialWave * 0.075 + angularHarmonic * 0.030) * (0.35 + 0.85 * bass))
                   + shockCrest * (0.28 + 0.22 * beat);
    float y = 0.015 + waveLift;

    float3 pos = float3(sin(a) * r, y, -cos(a) * r);
    float3 tang = float3(cos(a), 0.0, sin(a));
    float3 rad = float3(sin(a), 0.0, -cos(a));

    // Crisp architectural polar grid: every 5th node is a precision radial spoke tick;
    // all others form razor-sharp concentric segmented ring rails (0 blurry wide diamonds!)
    bool isRadialTick = (spoke % 5u == 0u);
    float arcStep = (6.2831853 * r) / 90.0;
    float railHalfLen = arcStep * 0.42;
    float tickHalfLen = (0.065 + fRing * 0.14) * (1.0 + 0.45 * shockCrest);
    // Razor-thin uniform architectural line thickness (4.5 mm near -> 9.5 mm far) stays tack-sharp at grazing angles
    float lineHalfWid = (0.0045 + fRing * 0.0050) * (1.0 + 0.55 * shockCrest);

    // Color discipline: clean dark metallic obsidian at rest -> deep jewel on bass -> hot accent/ice-white on beat crests
    float laneV = 0.875; // crisp dark obsidian-slate
    if (shockCrest > 0.50) {
        laneV = 0.625; // razor-hot ice-silver shockwave ridge
    } else if (shockCrest > 0.18 || (radialWave > 0.65 && bass > 0.42)) {
        laneV = 0.375; // hero accent filament
    } else if (radialWave > 0.18 || (isRadialTick && high > 0.35)) {
        laneV = 0.125; // deep atmospheric jewel
    }

    GeomQuad q;
    q.center = pos;
    if (isRadialTick) {
        q.halfAxisA = rad * tickHalfLen;
        q.halfAxisB = tang * lineHalfWid;
    } else {
        q.halfAxisA = tang * railHalfLen;
        q.halfAxisB = rad * lineHalfWid;
    }
    q.laneV = laneV;
    q.isDiamond = false;
    return q;
}

// Evaluates Layer 5: 12 Coherent 360° Architectural Energy Streams & Overhead Cathedral Arches
static inline GeomQuad evalStreams(
    int mode,
    uint localIdx,
    ParticleSeed s,
    float t,
    float spin,
    float bass,
    float mid,
    float high,
    float beat,
    float ringRadius
) {
    uint streamId = localIdx % 12u; // 12 coherent architectural streams around the 360° space
    uint slot = localIdx / 12u;     // 0..186 ordered nodes along each stream
    float u = float(slot) / 187.0;  // coherent progression along the stream!
    float fStream = float(streamId);
    float streamAngle = (fStream / 12.0) * 6.2831853;
    float dirSign = ((streamId & 1u) == 0u) ? 1.0 : -1.0;

    float3 pos;
    float3 tang;
    float halfLen;
    float halfWid;
    float laneV = 0.125;

    if (mode == 0) {
        // MODE 0 ("THE EDGE"): 6 high overhead cathedral arches + 6 sweeping 360° horizon energy tracks
        if (streamId < 6u) {
            // Overhead sweeping vault arches crossing high above the listener (vertically overhead is welcome!)
            float archAz = (fStream / 6.0) * 6.2831853 + spin * 0.06;
            float archProg = fract(u + t * (0.045 + 0.045 * bass) * dirSign);
            float archPhi = (archProg - 0.5) * 2.55; // spans horizon -> zenith -> opposite horizon
            float archR = 5.4 + 1.2 * sin(archProg * 6.2831853 + t * 0.5) + 0.45 * bass;
            float sp = sin(archPhi), cp = cos(archPhi);
            pos = float3(sin(archAz) * sp * archR, 0.9 + cp * archR * 0.82, -cos(archAz) * sp * archR);
            tang = normalize(float3(sin(archAz) * cp, -sp * 0.82, -cos(archAz) * cp) * dirSign);
            halfLen = 0.13 + 0.09 * mid + 0.06 * beat;
            halfWid = 0.011 + 0.006 * high;
            laneV = (abs(sin(archProg * 12.566 - t * 2.4)) > 0.88) ? 0.375 : 0.875;
        } else {
            // Disciplined 360° horizontal orbital horizon tracks well outside personal space (r = 5.2..8.5m)
            uint bandIdx = streamId - 6u;
            float band = float(bandIdx);
            float a = u * 6.2831853 + t * (0.14 + 0.16 * bass) * dirSign + band * 0.52;
            float r = 5.2 + band * 0.62 + sin(a * 3.0 - t * 1.1) * (0.35 + 0.30 * mid);
            float y = 0.75 + band * 0.48 + cos(a * 4.0 + t * 0.85) * (0.22 + 0.25 * bass);
            pos = float3(sin(a) * r, y, -cos(a) * r);
            tang = normalize(float3(cos(a), -sin(a * 4.0 + t * 0.85) * 0.12, sin(a)) * dirSign);
            halfLen = 0.14 + 0.10 * bass;
            halfWid = 0.010 + 0.006 * beat;
            laneV = (bandIdx == 0u || bandIdx == 3u) ? 0.375 : 0.125;
        }
    } else if (mode == 1) {
        // MODE 1 ("RIBBONS"): 12 coherent 360° sweeping silk aurora curtains
        float a = u * 6.2831853 + t * (0.20 + 0.22 * bass) * dirSign + streamAngle;
        float r = 3.8 + 1.8 * sin(a * 2.0 + streamAngle + t * 0.45) + 0.55 * bass;
        float y = 1.65 + sin(a * 3.0 + streamAngle - t * 0.75) * (1.25 + 0.45 * mid)
                + cos(streamAngle * 2.0 + t * 0.35) * 0.55;
        pos = float3(sin(a) * r, max(0.35, y), -cos(a) * r);
        tang = normalize(float3(cos(a) * r, cos(a * 3.0 + streamAngle - t * 0.75) * 1.8, sin(a) * r) * dirSign);
        halfLen = 0.16 + 0.11 * mid + 0.06 * beat;
        halfWid = 0.014 + 0.008 * bass;
        laneV = (streamId % 3u == 0u) ? 0.375 : ((streamId % 3u == 1u) ? 0.125 : 0.875);
    } else if (mode == 2) {
        // MODE 2 ("SUPERNOVA"): Relativistic peripheral warp rails rushing cleanly outside comfort cylinder
        float zProg = fract(u + t * (0.16 + 0.24 * bass + 0.12 * beat));
        float a = streamAngle + zProg * 1.15 * dirSign + spin * 0.14;
        float r = 2.6 + (1.0 - zProg * 0.25) * (2.2 + 1.6 * sin(streamAngle * 2.0)) + 0.45 * beat;
        float z = mix(-ringRadius - 7.5, 4.8, zProg);
        pos = float3(cos(a) * r, 1.55 + sin(a) * r * 0.75, z);
        tang = normalize(float3(-sin(a) * 0.25, cos(a) * 0.20, 1.0));
        halfLen = 0.20 + 0.28 * bass + 0.16 * beat;
        halfWid = 0.009 + 0.006 * high;
        laneV = (zProg > 0.72 || beat > 0.55) ? 0.625 : ((streamId & 1u) == 0u ? 0.375 : 0.125);
    } else {
        // MODE 3 ("MANDALA"): 12 cathedral dome ribs converging at zenith above the listener
        float ribAz = streamAngle + spin * 0.08 * dirSign;
        float elev = 0.08 + u * 1.44; // horizon up to zenith
        float r = 4.6 + 1.4 * sin(elev * 4.0 - t * 1.1) * (0.4 + bass) + 0.35 * beat;
        float ce = cos(elev), se = sin(elev);
        pos = float3(ce * sin(ribAz) * r, 0.35 + se * r * 0.92, -ce * cos(ribAz) * r);
        tang = normalize(float3(-se * sin(ribAz), ce * 0.92, se * cos(ribAz)));
        halfLen = 0.12 + 0.07 * mid;
        halfWid = 0.011 + 0.007 * beat;
        laneV = ((slot % 10u) == 0u) ? 0.625 : ((streamId & 1u) == 0u ? 0.375 : 0.125);
    }

    // Subtle coherent pulse wave travelling down each stream (NOT noisy random flicker)
    float pulse = 0.72 + 0.28 * sin(u * 12.56637 - t * 2.8 + s.b.z * 0.15);
    float3 side = normalize(cross(tang, float3(0.0, 1.0, 0.0)) + float3(0.001, 0.0, 0.001));

    GeomQuad q;
    q.center = pos;
    q.halfAxisA = tang * (halfLen * pulse);
    q.halfAxisB = side * (halfWid * pulse);
    q.laneV = laneV;
    q.isDiamond = true;
    return q;
}

// MARK: - Kernel 2: Single-Pass Opaque 3D Architecture & Particle Compute (6,000 elements, 0 alpha-discard!)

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

    int fromMode = int(u.modeData.x + 0.5);
    int toMode = int(u.modeData.y + 0.5);
    float eyeHeight = u.modeData.z;
    float ringRadius = u.modeData.w;
    float3 coreCenter = u.coreCenter.xyz;

    GeomQuad q;
    if (gid < kRingEnd) {
        q = evalMainRing(toMode, gid, t, spin, bass, mid, high, beat, energy, coreCenter, scale);
        if (morphT < 0.999 && fromMode != toMode) {
            GeomQuad prev = evalMainRing(fromMode, gid, t, spin, bass, mid, high, beat, energy, coreCenter, scale);
            float sm = morphT * morphT * (3.0 - 2.0 * morphT);
            q.center = mix(prev.center, q.center, sm);
            q.halfAxisA = mix(prev.halfAxisA, q.halfAxisA, sm);
            q.halfAxisB = mix(prev.halfAxisB, q.halfAxisB, sm);
        }
    } else if (gid < kGyroEnd) {
        uint localIdx = gid - kRingEnd;
        q = evalGyroRings(toMode, localIdx, t, spin, bass, mid, high, beat, coreCenter, scale);
        if (morphT < 0.999 && fromMode != toMode) {
            GeomQuad prev = evalGyroRings(fromMode, localIdx, t, spin, bass, mid, high, beat, coreCenter, scale);
            float sm = morphT * morphT * (3.0 - 2.0 * morphT);
            q.center = mix(prev.center, q.center, sm);
            q.halfAxisA = mix(prev.halfAxisA, q.halfAxisA, sm);
            q.halfAxisB = mix(prev.halfAxisB, q.halfAxisB, sm);
        }
    } else if (gid < kShockEnd) {
        q = evalShockRings(gid - kGyroEnd, t, u.shockRadii.xyz, u.shockAlphas.xyz, coreCenter, scale);
    } else if (gid < kFloorEnd) {
        q = evalFloorGrid(gid - kShockEnd, t, bass, mid, high, beat, u.shockRadii.xyz, u.shockAlphas.xyz);
    } else {
        uint localIdx = gid - kFloorEnd;
        ParticleSeed s = seeds[gid];
        q = evalStreams(toMode, localIdx, s, t, spin, bass, mid, high, beat, ringRadius);
        if (morphT < 0.999 && fromMode != toMode) {
            GeomQuad prev = evalStreams(fromMode, localIdx, s, t, spin, bass, mid, high, beat, ringRadius);
            float sm = morphT * morphT * (3.0 - 2.0 * morphT);
            q.center = mix(prev.center, q.center, sm);
            q.halfAxisA = mix(prev.halfAxisA, q.halfAxisA, sm);
            q.halfAxisB = mix(prev.halfAxisB, q.halfAxisB, sm);
        }
    }

    uint baseV = gid * 4u;
    float3 eyePos = (u.viewPos.w > 0.5) ? u.viewPos.xyz : float3(0.0, eyeHeight, 0.0);
    float3 fromEye = q.center - eyePos;
    float dist = max(length(fromEye), 0.05);
    float3 dirFromEye = fromEye / dist;

    // 1. HORIZONTAL HEAD COMFORT CYLINDER:
    //    Keep a clean 1.50 m horizontal personal-space buffer around eye height (-0.55 m .. +0.65 m)
    //    so zero particles ever fly through your head/face, while floor below & arches above remain intact!
    float horizDist = length(fromEye.xz);
    float dy = fromEye.y;
    bool inHeadBand = (dy > -0.55 && dy < 0.65);
    if (inHeadBand && horizDist < 1.50) {
        outVertices[baseV + 0u].position = q.center; outVertices[baseV + 0u].uv = float2(0.5, q.laneV);
        outVertices[baseV + 1u].position = q.center; outVertices[baseV + 1u].uv = float2(0.5, q.laneV);
        outVertices[baseV + 2u].position = q.center; outVertices[baseV + 2u].uv = float2(0.5, q.laneV);
        outVertices[baseV + 3u].position = q.center; outVertices[baseV + 3u].uv = float2(0.5, q.laneV);
        return;
    }
    float comfortFade = inHeadBand ? smoothstep(1.50, 2.05, horizDist) : 1.0;

    // 2. LIVE ARKIT GPU VIEW-FRUSTUM CULLING:
    //    Collapse elements behind the user's ~154° cone into zero-area degenerate triangles (0 fragment cost!).
    if (u.viewPos.w > 0.5 && dist > 0.65 && dot(dirFromEye, u.viewForward.xyz) < u.viewForward.w) {
        outVertices[baseV + 0u].position = q.center; outVertices[baseV + 0u].uv = float2(0.5, q.laneV);
        outVertices[baseV + 1u].position = q.center; outVertices[baseV + 1u].uv = float2(0.5, q.laneV);
        outVertices[baseV + 2u].position = q.center; outVertices[baseV + 2u].uv = float2(0.5, q.laneV);
        outVertices[baseV + 3u].position = q.center; outVertices[baseV + 3u].uv = float2(0.5, q.laneV);
        return;
    }

    float3 aVec = q.halfAxisA * comfortFade;
    float3 bVec = q.halfAxisB * comfortFade;
    float vCoord = q.laneV;

    if (q.isDiamond) {
        // Sharp crystalline diamond / light-blade silhouette (ZERO empty corners -> 100% opaque Early-Z HSR!)
        outVertices[baseV + 0u].position = q.center - aVec;
        outVertices[baseV + 0u].uv = float2(0.05, vCoord);
        outVertices[baseV + 1u].position = q.center - bVec;
        outVertices[baseV + 1u].uv = float2(0.50, vCoord);
        outVertices[baseV + 2u].position = q.center + aVec;
        outVertices[baseV + 2u].uv = float2(0.95, vCoord);
        outVertices[baseV + 3u].position = q.center + bVec;
        outVertices[baseV + 3u].uv = float2(0.50, vCoord);
    } else {
        // Sculpted oriented rectangular bar / ribbon segment (beveled glow across width, 100% opaque HSR!)
        outVertices[baseV + 0u].position = q.center - aVec - bVec;
        outVertices[baseV + 0u].uv = float2(0.06, vCoord);
        outVertices[baseV + 1u].position = q.center + aVec - bVec;
        outVertices[baseV + 1u].uv = float2(0.06, vCoord);
        outVertices[baseV + 2u].position = q.center + aVec + bVec;
        outVertices[baseV + 2u].uv = float2(0.94, vCoord);
        outVertices[baseV + 3u].position = q.center - aVec + bVec;
        outVertices[baseV + 3u].uv = float2(0.94, vCoord);
    }
}
