// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI

/// Visual state of the canonical TotalDrop Kose brand mark (`docs/tasarim.md`, ADR 0012).
public enum KoseMarkState: Equatable, Sendable {
    /// Resting mark with the square corner pointing top-right (`0` degrees).
    case resting
    /// Active transfer: quarter-turn clockwise motion (`3.2 s` cycle), respecting Reduce Motion.
    case active
    /// Transfer verified and completed: resting mark with the canonical done check mark.
    case done
}

/// Deterministic geometry and transfer-motion math for the canonical Kose mark.
///
/// Mirrors `docs/tasarim.md` Section 2 (`M55 15H97V57A42 42 0 1 1 55 15Z`,
/// `3.2 s` cycle = four `0.8 s` quarters of `0.6 s` cubic-bezier `(0.65, 0, 0.35, 1)`
/// turn + `0.2 s` pause around the circle center `(55, 57)` in a `112x112` canvas).
public enum KoseMarkMotion {
    public static let viewBox: Double = 112.0
    public static let circleCenterX: Double = 55.0
    public static let circleCenterY: Double = 57.0
    public static let circleRadius: Double = 42.0

    public static let cycleSeconds: Double = 3.2
    public static let quarterSeconds: Double = 0.8
    public static let turnSeconds: Double = 0.6
    public static let pauseSeconds: Double = 0.2

    /// Rotation pivot matching the circle center `(55, 57)` on the `112x112` canvas.
    public static var anchor: UnitPoint {
        UnitPoint(
            x: circleCenterX / viewBox,
            y: circleCenterY / viewBox
        )
    }

    /// Evaluates CSS `cubic-bezier(0.65, 0, 0.35, 1)` for normalized time `u` in `0...1`.
    public static func easeInOutTurn(_ u: Double) -> Double {
        let clamped = min(max(u, 0.0), 1.0)
        if clamped <= 0.0 { return 0.0 }
        if clamped >= 1.0 { return 1.0 }

        // Cubic Bezier control points: P0=(0,0), P1=(0.65,0), P2=(0.35,1), P3=(1,1).
        // x(s) = 3*(1-s)^2*s*0.65 + 3*(1-s)*s^2*0.35 + s^3
        // y(s) = 3*(1-s)*s^2 + s^3 = s^2 * (3 - 2*s)
        let p1x = 0.65
        let p2x = 0.35
        var s = clamped
        for _ in 0..<8 {
            let inv = 1.0 - s
            let x = (3.0 * inv * inv * s * p1x)
                + (3.0 * inv * s * s * p2x)
                + (s * s * s)
            let dx = (3.0 * inv * inv * p1x)
                + (6.0 * inv * s * (p2x - p1x))
                + (3.0 * s * s * (1.0 - p2x))
            if abs(dx) < 1e-9 {
                break
            }
            s = min(max(s - (x - clamped) / dx, 0.0), 1.0)
        }
        return s * s * (3.0 - 2.0 * s)
    }

    /// Computes clockwise rotation in degrees (`0..<360`) at `elapsedSeconds`.
    ///
    /// Always returns `0` when resting or when `reduceMotion` is enabled.
    public static func rotationDegrees(
        at elapsedSeconds: Double,
        isActive: Bool,
        reduceMotion: Bool
    ) -> Double {
        guard isActive, !reduceMotion, elapsedSeconds.isFinite else {
            return 0.0
        }
        let rawMod = elapsedSeconds.truncatingRemainder(dividingBy: cycleSeconds)
        let phase = rawMod < 0 ? rawMod + cycleSeconds : rawMod
        let quarterIndex = min(Int(floor(phase / quarterSeconds)), 3)
        let quarterLocal = phase - Double(quarterIndex) * quarterSeconds
        let turnProgress: Double
        if quarterLocal >= turnSeconds {
            turnProgress = 1.0
        } else {
            turnProgress = easeInOutTurn(quarterLocal / turnSeconds)
        }
        let degrees = (Double(quarterIndex) + turnProgress) * 90.0
        let normalized = degrees.truncatingRemainder(dividingBy: 360.0)
        return normalized < 0 ? normalized + 360.0 : normalized
    }
}

/// Canonical Kose mark vector shape (`M55 15H97V57A42 42 0 1 1 55 15Z`).
///
/// Constructed as the exact non-zero union of the circle centered at `(55, 57)`
/// with radius `42` and the top-right square `[55..97] x [15..57]` inside the
/// `112x112` canvas.
public struct KoseMarkShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(KoseMarkMotion.viewBox)
        let originX = rect.midX - side * 0.5
        let originY = rect.midY - side * 0.5

        let circleRect = CGRect(
            x: originX + 13.0 * scale,
            y: originY + 15.0 * scale,
            width: 84.0 * scale,
            height: 84.0 * scale
        )
        let cornerRect = CGRect(
            x: originX + 55.0 * scale,
            y: originY + 15.0 * scale,
            width: 42.0 * scale,
            height: 42.0 * scale
        )

        var path = Path()
        path.addEllipse(in: circleRect)
        path.addRect(cornerRect)
        return path
    }
}

/// Done check mark overlaid on the circle center `(55, 57)` of the resting Kose mark.
private struct KoseDoneCheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(KoseMarkMotion.viewBox)
        let originX = rect.midX - side * 0.5
        let originY = rect.midY - side * 0.5

        var path = Path()
        path.move(to: CGPoint(x: originX + 36.0 * scale, y: originY + 58.0 * scale))
        path.addLine(to: CGPoint(x: originX + 49.0 * scale, y: originY + 71.0 * scale))
        path.addLine(to: CGPoint(x: originX + 75.0 * scale, y: originY + 45.0 * scale))
        return path
    }
}

/// Renders the flat, unmirrored Kose mark in TotalDrop violet (`#6D4AE0` light, `#A68BFF` dark)
/// with `reduceMotion`-aware quarter-turn transfer animation (`docs/tasarim.md`).
public struct KoseMarkView: View {
    public let state: KoseMarkState
    public let size: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motionStartDate = Date()

    public init(state: KoseMarkState = .resting, size: CGFloat = 36) {
        self.state = state
        self.size = max(size, 16)
    }

    private var markColor: Color {
        if colorScheme == .dark {
            return Color(red: 0xA6 / 255.0, green: 0x8B / 255.0, blue: 0xFF / 255.0)
        }
        return Color(red: 0x6D / 255.0, green: 0x4A / 255.0, blue: 0xE0 / 255.0)
    }

    private var doneCheckColor: Color {
        if colorScheme == .dark {
            return Color(red: 0x17 / 255.0, green: 0x15 / 255.0, blue: 0x20 / 255.0)
        }
        return Color(red: 0xF4 / 255.0, green: 0xF2 / 255.0, blue: 0xFB / 255.0)
    }

    public var body: some View {
        TimelineView(.animation(paused: state != .active || reduceMotion)) { context in
            let degrees = KoseMarkMotion.rotationDegrees(
                at: context.date.timeIntervalSince(motionStartDate),
                isActive: state == .active,
                reduceMotion: reduceMotion
            )
            ZStack {
                KoseMarkShape()
                    .fill(markColor, style: FillStyle(eoFill: false))
                    .rotationEffect(.degrees(degrees), anchor: KoseMarkMotion.anchor)

                if state == .done {
                    KoseDoneCheckShape()
                        .stroke(
                            doneCheckColor,
                            style: StrokeStyle(
                                lineWidth: size * (9.0 / CGFloat(KoseMarkMotion.viewBox)),
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )
                }
            }
            .frame(width: size, height: size)
        }
        .onChange(of: state) { _, newState in
            if newState == .active {
                motionStartDate = Date()
            }
        }
        // The Kose mark is never mirrored in RTL languages (`docs/tasarim.md`).
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }
}
