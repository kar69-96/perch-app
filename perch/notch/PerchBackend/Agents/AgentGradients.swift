//
//  AgentGradients.swift
//  Perch
//
//  Swift port of the @outpacelabs/avatars mesh-gradient engine
//  (github.com/outpacelabs/avatars, MIT). Every agent id deterministically
//  paints a unique soft mesh gradient — no stored images, no two orbs alike.
//  The port preserves the exact JS semantics (FNV-1a + avalanche hash,
//  mulberry32-style RNG, golden-angle base hue, color-harmony palettes) so a
//  given seed renders the same gradient here as on the reference site.
//

import SwiftUI

enum AgentGradientEngine {

    // MARK: - Seeding

    /// Stable string → 32-bit hash (FNV-1a over UTF-16 units + bit-mixing
    /// avalanche), mirroring the JS engine's `seedFromString`.
    static func seed(from input: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for unit in input.utf16 {
            hash ^= UInt32(unit)
            hash = hash &* 16_777_619
        }
        hash ^= hash >> 16
        hash = hash &* 0x7FEB_352D
        hash ^= hash >> 15
        hash = hash &* 0x846C_A68B
        hash ^= hash >> 16
        return hash
    }

    /// Mulberry32-style PRNG matching the JS engine bit-for-bit (JS `Math.imul`
    /// and `>>>` semantics map onto wrapping UInt32 arithmetic).
    struct SeededRandom {
        private var state: UInt32
        init(_ seed: UInt32) { state = seed }

        mutating func next() -> Double {
            state = state &+ 0x6D2B_79F5
            var t = state
            t = (t ^ (t >> 15)) &* (t | 1)
            t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
            return Double(t ^ (t >> 14)) / 4_294_967_296
        }
    }

    // MARK: - Palette

    private static let goldenAngle = 137.5

    private enum Harmony: CaseIterable {
        case analogous, triadic, splitComplementary, tetradic, complementary

        func hues(from baseHue: Double) -> [Double] {
            switch self {
            case .analogous:
                return [baseHue, baseHue + 30, baseHue + 60, baseHue - 30]
            case .triadic:
                return [baseHue, baseHue + 120, baseHue + 240]
            case .splitComplementary:
                return [baseHue, baseHue + 150, baseHue + 210]
            case .tetradic:
                return [baseHue, baseHue + 90, baseHue + 180, baseHue + 270]
            case .complementary:
                return [baseHue, baseHue + 180, baseHue + 20, baseHue + 200]
            }
        }
    }

    /// Derive the deterministic color palette for a seed. Call order of the RNG
    /// matches the JS engine exactly (harmony pick, then saturation/lightness
    /// per hue) so palettes agree across platforms.
    static func palette(for seedString: String) -> [Color] {
        let numericSeed = seed(from: seedString)
        var random = SeededRandom(numericSeed)
        let baseHue = (Double(numericSeed) * goldenAngle)
            .truncatingRemainder(dividingBy: 360)
        let harmonies = Harmony.allCases
        let harmony = harmonies[Int(random.next() * Double(harmonies.count))]
        return harmony.hues(from: baseHue).map { hue in
            let saturation = 75 + random.next() * 25
            let lightness = 50 + random.next() * 20
            return colorFromHSL(hue: hue, saturation: saturation, lightness: lightness)
        }
    }

    /// HSL → RGB, matching the JS engine's `hslToHex` (SwiftUI's `Color(hue:)`
    /// is HSB, not HSL, so this cannot use it).
    private static func colorFromHSL(hue: Double, saturation: Double, lightness: Double) -> Color {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360)
        let s = min(max(saturation, 0), 100) / 100
        let l = min(max(lightness, 0), 100) / 100

        let c = (1 - abs(2 * l - 1)) * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = l - c / 2

        let (r, g, b): (Double, Double, Double)
        switch h {
        case ..<60: (r, g, b) = (c, x, 0)
        case ..<120: (r, g, b) = (x, c, 0)
        case ..<180: (r, g, b) = (0, c, x)
        case ..<240: (r, g, b) = (0, x, c)
        case ..<300: (r, g, b) = (x, 0, c)
        default: (r, g, b) = (c, 0, x)
        }
        return Color(red: r + m, green: g + m, blue: b + m)
    }

    // MARK: - Mesh spots

    struct MeshSpot {
        let center: CGPoint
        let radius: CGFloat
        let color: Color
    }

    /// The radial-gradient spots that compose a seed's mesh, in paint order
    /// (largest first, so small bright spots land on top). Positions/radii are
    /// fractions of a unit square scaled by `size`.
    static func meshSpots(for seedString: String, size: CGFloat) -> [MeshSpot] {
        let numericSeed = seed(from: seedString)
        let colors = palette(for: seedString)
        // JS: seededRandom(s * 12345) — the double product coerces mod 2^32.
        var random = SeededRandom(UInt32((UInt64(numericSeed) &* 12345) & 0xFFFF_FFFF))

        let spotCount = 8 + Int(random.next() * 5)
        var spots: [MeshSpot] = []
        for index in 0..<spotCount {
            let angle = random.next() * .pi * 2
            let distance = random.next() * size * 0.4
            let centerX = size / 2 + Foundation.cos(angle) * distance
            let centerY = size / 2 + Foundation.sin(angle) * distance
            let jitterX = (random.next() - 0.5) * size * 0.3
            let jitterY = (random.next() - 0.5) * size * 0.3
            let radius = size * (0.3 + random.next() * 0.4)
            spots.append(
                MeshSpot(
                    center: CGPoint(x: centerX + jitterX, y: centerY + jitterY),
                    radius: radius,
                    color: colors[index % colors.count]
                )
            )
        }
        return spots.sorted { $0.radius > $1.radius }
    }

    /// The deterministic white-highlight center (fraction of `size`).
    static func highlightCenter(for seedString: String, size: CGFloat, spotCount: Int) -> CGPoint {
        // Re-derive the RNG and burn the draws `meshSpots` consumed so the
        // highlight lands where the JS engine puts it.
        let numericSeed = seed(from: seedString)
        var random = SeededRandom(UInt32((UInt64(numericSeed) &* 12345) & 0xFFFF_FFFF))
        _ = random.next()  // spot count
        for _ in 0..<(spotCount * 5) { _ = random.next() }
        let x = size * 0.3 + random.next() * size * 0.2
        let y = size * 0.3 + random.next() * size * 0.2
        return CGPoint(x: x, y: y)
    }
}

/// A circular mesh-gradient avatar for one agent — the notch's agent identity
/// mark. Deterministic per `seed`: the same run id always paints the same orb.
struct AgentGradientOrb: View {
    let seed: String
    let size: CGFloat

    var body: some View {
        Canvas { context, canvasSize in
            let side = canvasSize.width
            let spots = AgentGradientEngine.meshSpots(for: seed, size: side)
            let bounds = CGRect(origin: .zero, size: canvasSize)

            if let baseColor = AgentGradientEngine.palette(for: seed).first {
                context.fill(Path(bounds), with: .color(baseColor))
            }

            for spot in spots {
                let gradient = Gradient(stops: [
                    .init(color: spot.color, location: 0),
                    .init(color: spot.color.opacity(0.87), location: 0.3),
                    .init(color: spot.color.opacity(0.53), location: 0.6),
                    .init(color: spot.color.opacity(0), location: 1),
                ])
                context.fill(
                    Path(bounds),
                    with: .radialGradient(
                        gradient,
                        center: spot.center,
                        startRadius: 0,
                        endRadius: spot.radius
                    )
                )
            }

            let highlightCenter = AgentGradientEngine.highlightCenter(
                for: seed, size: side, spotCount: spots.count
            )
            context.fill(
                Path(bounds),
                with: .radialGradient(
                    Gradient(stops: [
                        .init(color: .white.opacity(0.15), location: 0),
                        .init(color: .white.opacity(0), location: 1),
                    ]),
                    center: highlightCenter,
                    startRadius: 0,
                    endRadius: side * 0.3
                )
            )
        }
        .frame(width: size, height: size)
        // The engine's signature soft look: blur ~6% of the dimension, scaled up
        // slightly so the smeared edges fall outside the crop (no dark ring).
        .blur(radius: size * 0.06)
        .scaleEffect(1 + 0.06 * 4)
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    /// The orb's dominant color — used for glows, pager dots, and pills so an
    /// agent's chrome matches its orb.
    static func identityColor(for seed: String) -> Color {
        AgentGradientEngine.palette(for: seed).first ?? .white
    }

    /// A two-stop linear gradient of the palette's leading colors, for the
    /// pager's selected pill.
    static func identityGradient(for seed: String) -> LinearGradient {
        let colors = AgentGradientEngine.palette(for: seed)
        return LinearGradient(
            colors: Array(colors.prefix(2)),
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}
