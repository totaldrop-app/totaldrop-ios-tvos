// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Exact geometry, colour, and quarter-turn motion math for the TotalDrop
/// Köşe mark (`docs/tasarim.md` §2).
public enum KoseMarkSpec {
    /// Logical square canvas size (`112 × 112`).
    public static let canvasSize: Double = 112.0
    /// Circle centre X coordinate on the 112-unit canvas.
    public static let centerX: Double = 55.0
    /// Circle centre Y coordinate on the 112-unit canvas.
    public static let centerY: Double = 57.0
    /// Circle radius on the 112-unit canvas.
    public static let radius: Double = 42.0
    /// Top-right sharp square corner X coordinate (`centerX + radius = 97`).
    public static let cornerX: Double = 97.0
    /// Top-right sharp square corner Y coordinate (`centerY - radius = 15`).
    public static let cornerY: Double = 15.0
    /// Done check mark stroke width on the 112-unit canvas.
    public static let doneStrokeWidth: Double = 9.0
    /// Full 4-quarter rotation cycle duration in seconds (`3.2 s`).
    public static let cycleSeconds: Double = 3.2
    /// Single quarter duration in seconds (`0.8 s`: `0.6 s` turn + `0.2 s` pause).
    public static let quarterSeconds: Double = 0.8
    /// Active turn portion of each quarter in seconds (`0.6 s`).
    public static let turnSeconds: Double = 0.6

    /// Normalized rotation pivot point (`(55/112, 57/112)`).
    public static var rotationAnchor: UnitPoint {
        UnitPoint(
            x: centerX / canvasSize,
            y: centerY / canvasSize
        )
    }

    /// Brand mark purple on light surfaces (`#6D4AE0`).
    public static var lightColor: Color {
        Color(
            red: Double(0x6D) / 255.0,
            green: Double(0x4A) / 255.0,
            blue: Double(0xE0) / 255.0
        )
    }

    /// Brand mark bright purple on dark surfaces (`#A68BFF`).
    public static var darkColor: Color {
        Color(
            red: Double(0xA6) / 255.0,
            green: Double(0x8B) / 255.0,
            blue: Double(0xFF) / 255.0
        )
    }

    /// Done check colour on light backgrounds (paper `#F4F2FB`).
    public static var doneLightStroke: Color {
        Color(
            red: Double(0xF4) / 255.0,
            green: Double(0xF2) / 255.0,
            blue: Double(0xFB) / 255.0
        )
    }

    /// Done check colour on dark backgrounds (ink `#14121B`).
    public static var doneDarkStroke: Color {
        Color(
            red: Double(0x14) / 255.0,
            green: Double(0x12) / 255.0,
            blue: Double(0x1B) / 255.0
        )
    }

    /// Evaluates CSS `cubic-bezier(0.65, 0, 0.35, 1)` (`easeInOutCubic`) for `x in [0, 1]`.
    public static func easeInOutCubicBezier(_ x: Double) -> Double {
        let clampedX = min(max(x, 0.0), 1.0)
        if clampedX <= 0.0 { return 0.0 }
        if clampedX >= 1.0 { return 1.0 }
        let p1x = 0.65
        let p2x = 0.35

        // Solve x(t) = clampedX via Newton-Raphson with bisection safeguard.
        var lo = 0.0
        var hi = 1.0
        var t = clampedX
        for _ in 0..<12 {
            let u = 1.0 - t
            let bx = 3.0 * u * u * t * p1x + 3.0 * u * t * t * p2x + t * t * t
            let diff = bx - clampedX
            if abs(diff) < 1e-6 {
                break
            }
            if diff < 0.0 {
                lo = t
            } else {
                hi = t
            }
            let dx = 3.0 * u * u * p1x + 6.0 * u * t * (p2x - p1x) + 3.0 * t * t * (1.0 - p2x)
            if abs(dx) > 1e-6 {
                let candidate = t - diff / dx
                if candidate > lo && candidate < hi {
                    t = candidate
                    continue
                }
            }
            t = 0.5 * (lo + hi)
        }
        // p1y = 0, p2y = 1 => y(t) = 3*(1-t)*t^2 + t^3
        let u = 1.0 - t
        return 3.0 * u * t * t + t * t * t
    }

    /// Returns the clockwise rotation in degrees (`0..<360`) at elapsed `seconds`
    /// along the 3.2-second quarter-turn-and-pause cycle.
    public static func rotationDegrees(at elapsedSeconds: Double) -> Double {
        guard elapsedSeconds.isFinite else { return 0.0 }
        let cyclePos = elapsedSeconds.truncatingRemainder(dividingBy: cycleSeconds)
        let positivePos = cyclePos < 0.0 ? cyclePos + cycleSeconds : cyclePos
        let quarterIndex = min(Int(floor(positivePos / quarterSeconds)), 3)
        let withinQuarter = positivePos - Double(quarterIndex) * quarterSeconds
        let turnFraction: Double
        if withinQuarter >= turnSeconds {
            turnFraction = 1.0
        } else {
            turnFraction = easeInOutCubicBezier(withinQuarter / turnSeconds)
        }
        let degrees = (Double(quarterIndex) + turnFraction) * 90.0
        return degrees >= 360.0 ? degrees.truncatingRemainder(dividingBy: 360.0) : degrees
    }
}

/// Vector shape matching `M55 15 H97 V57 A42 42 0 1 1 55 15 Z` on a `112×112` canvas.
public struct KoseMarkShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(KoseMarkSpec.canvasSize)
        let originX = rect.minX + (rect.width - side) * 0.5
        let originY = rect.minY + (rect.height - side) * 0.5

        let cx = originX + CGFloat(KoseMarkSpec.centerX) * scale
        let cy = originY + CGFloat(KoseMarkSpec.centerY) * scale
        let r = CGFloat(KoseMarkSpec.radius) * scale
        let topX = cx
        let topY = originY + CGFloat(KoseMarkSpec.cornerY) * scale
        let cornerX = originX + CGFloat(KoseMarkSpec.cornerX) * scale

        var path = Path()
        path.move(to: CGPoint(x: topX, y: topY))
        path.addLine(to: CGPoint(x: cornerX, y: topY))
        path.addLine(to: CGPoint(x: cornerX, y: cy))
        // In SwiftUI's Y-down coordinates, `clockwise: false` sweeps increasing angles
        // (0° right -> 90° bottom -> 180° left -> 270° top), matching SVG `A42 42 0 1 1`.
        path.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: r,
            startAngle: .degrees(0),
            endAngle: .degrees(270),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// Done check mark drawn on top of the resting Köşe circle (`strokeWidth = 9` on 112-unit canvas).
private struct KoseDoneCheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(KoseMarkSpec.canvasSize)
        let originX = rect.minX + (rect.width - side) * 0.5
        let originY = rect.minY + (rect.height - side) * 0.5

        var path = Path()
        path.move(to: CGPoint(x: originX + 36.0 * scale, y: originY + 59.0 * scale))
        path.addLine(to: CGPoint(x: originX + 49.0 * scale, y: originY + 72.0 * scale))
        path.addLine(to: CGPoint(x: originX + 74.0 * scale, y: originY + 44.0 * scale))
        return path
    }
}

/// Native SwiftUI Köşe brand mark view adhering to `docs/tasarim.md` §2:
/// flat single colour (no shadow, gradient, or frame), never mirrored in RTL,
/// quarter-turn clockwise animation only while transferring, and static under Reduce Motion.
public struct KoseMarkView: View {
    public let size: CGFloat
    public let isSpinning: Bool
    public let isDone: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animationStartDate: Date = .now

    public init(size: CGFloat = 48, isSpinning: Bool = false, isDone: Bool = false) {
        self.size = max(size, 16)
        self.isSpinning = isSpinning
        self.isDone = isDone
    }

    private var fillColor: Color {
        colorScheme == .dark ? KoseMarkSpec.darkColor : KoseMarkSpec.lightColor
    }

    private var doneStrokeColor: Color {
        colorScheme == .dark ? KoseMarkSpec.doneDarkStroke : KoseMarkSpec.doneLightStroke
    }

    private var shouldAnimate: Bool {
        isSpinning && !isDone && !reduceMotion
    }

    public var body: some View {
        Group {
            if shouldAnimate {
                TimelineView(.animation) { context in
                    let elapsed = context.date.timeIntervalSince(animationStartDate)
                    let angle = KoseMarkSpec.rotationDegrees(at: elapsed)
                    KoseMarkShape()
                        .fill(fillColor)
                        .rotationEffect(.degrees(angle), anchor: KoseMarkSpec.rotationAnchor)
                }
            } else {
                ZStack {
                    KoseMarkShape()
                        .fill(fillColor)
                    if isDone {
                        KoseDoneCheckShape()
                            .stroke(
                                doneStrokeColor,
                                style: StrokeStyle(
                                    lineWidth: CGFloat(KoseMarkSpec.doneStrokeWidth / KoseMarkSpec.canvasSize) * size,
                                    lineCap: .round,
                                    lineJoin: .round
                                )
                            )
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
        .onChange(of: isSpinning) { _, newValue in
            if newValue {
                animationStartDate = .now
            }
        }
    }
}
