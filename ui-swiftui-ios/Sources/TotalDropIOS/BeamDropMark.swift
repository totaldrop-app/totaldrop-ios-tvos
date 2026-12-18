// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Exact geometry, Monochrome Ink colour palette, and Beam Pulse motion math
/// for the TotalDrop **Beam Drop** mark (ADR 0030).
public enum BeamDropMarkSpec {
    /// Logical square canvas size (`112 × 112`).
    public static let canvasSize: Double = 112.0
    /// Circular belly centre X coordinate on the 112-unit canvas.
    public static let centerX: Double = 56.0
    /// Circular belly centre Y coordinate on the 112-unit canvas.
    public static let centerY: Double = 62.5
    /// Circular belly radius on the 112-unit canvas.
    public static let radius: Double = 35.0
    /// Droplet apex X coordinate (`56.0`).
    public static let apexX: Double = 56.0
    /// Droplet apex Y coordinate (`13.0`).
    public static let apexY: Double = 13.0
    /// Diagonal transfer beam perpendicular width (`9.5` units along `x + y = 118.5`).
    public static let beamWidth: Double = 9.5
    /// Done check mark stroke width on the 112-unit canvas.
    public static let doneStrokeWidth: Double = 9.0
    /// Full Beam Pulse cycle duration in seconds (`2.4 s`: `0.8 s` open, `0.8 s` close, `0.8 s` rest).
    public static let cycleSeconds: Double = 2.4
    /// Single Beam Pulse phase duration in seconds (`0.8 s`).
    public static let phaseSeconds: Double = 0.8
    /// Peak diagonal translation per axis during Beam Pulse (`2.0` units on the 112-unit canvas).
    public static let maxPulseOffset: Double = 2.0

    /// Obsidian Ink `#14161D` mark fill on light surfaces (ADR 0030).
    public static var lightColor: Color {
        Color(
            red: Double(0x14) / 255.0,
            green: Double(0x16) / 255.0,
            blue: Double(0x1D) / 255.0
        )
    }

    /// Chalk White `#F2F4F8` mark fill on dark surfaces (ADR 0030).
    public static var darkColor: Color {
        Color(
            red: Double(0xF2) / 255.0,
            green: Double(0xF4) / 255.0,
            blue: Double(0xF8) / 255.0
        )
    }

    /// Done check colour on light surfaces (inverse Chalk White `#F2F4F8`).
    public static var doneLightStroke: Color {
        darkColor
    }

    /// Done check colour on dark surfaces (inverse Obsidian Ink `#14161D`).
    public static var doneDarkStroke: Color {
        lightColor
    }

    /// Evaluates CSS `cubic-bezier(0.65, 0, 0.35, 1)` (`easeInOutCubic`) for `x in [0, 1]`.
    public static func easeInOutCubicBezier(_ x: Double) -> Double {
        let clampedX = min(max(x, 0.0), 1.0)
        if clampedX <= 0.0 { return 0.0 }
        if clampedX >= 1.0 { return 1.0 }
        let p1x = 0.65
        let p2x = 0.35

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
        let u = 1.0 - t
        return 3.0 * u * t * t + t * t * t
    }

    /// Returns the diagonal half-separation offset (`0...2.0` canvas units per axis)
    /// at elapsed `seconds` along the 2.4-second Beam Pulse cycle (ADR 0030):
    /// `0.0–0.8 s` open (`0 -> 2.0`), `0.8–1.6 s` close (`2.0 -> 0`), `1.6–2.4 s` rest (`0`).
    public static func pulseOffset(at elapsedSeconds: Double) -> Double {
        guard elapsedSeconds.isFinite else { return 0.0 }
        let cyclePos = elapsedSeconds.truncatingRemainder(dividingBy: cycleSeconds)
        let positivePos = cyclePos < 0.0 ? cyclePos + cycleSeconds : cyclePos
        if positivePos < phaseSeconds {
            return easeInOutCubicBezier(positivePos / phaseSeconds) * maxPulseOffset
        } else if positivePos < phaseSeconds * 2.0 {
            let closing = (positivePos - phaseSeconds) / phaseSeconds
            return (1.0 - easeInOutCubicBezier(closing)) * maxPulseOffset
        } else {
            return 0.0
        }
    }
}

/// Upper-left sender half of the Beam Drop mark:
/// `M56.00 13.00 L77.39 34.39 L28.12 83.66 A35.00 35.00 0 0 1 31.25 37.75 Z`.
public struct BeamDropUpperHalfShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(BeamDropMarkSpec.canvasSize)
        let ox = rect.minX + (rect.width - side) * 0.5
        let oy = rect.minY + (rect.height - side) * 0.5

        let cx = ox + CGFloat(BeamDropMarkSpec.centerX) * scale
        let cy = oy + CGFloat(BeamDropMarkSpec.centerY) * scale
        let r = CGFloat(BeamDropMarkSpec.radius) * scale
        let startAngle = Angle.radians(atan2(83.66 - 62.5, 28.12 - 56.0))
        let endAngle = Angle.degrees(225.0)

        var path = Path()
        path.move(to: CGPoint(x: ox + 56.00 * scale, y: oy + 13.00 * scale))
        path.addLine(to: CGPoint(x: ox + 77.39 * scale, y: oy + 34.39 * scale))
        path.addLine(to: CGPoint(x: ox + 28.12 * scale, y: oy + 83.66 * scale))
        path.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: r,
            startAngle: startAngle,
            endAngle: endAngle,
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// Lower-right receiver half of the Beam Drop mark:
/// `M83.88 41.34 A35.00 35.00 0 0 1 34.84 90.38 Z`.
public struct BeamDropLowerHalfShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(BeamDropMarkSpec.canvasSize)
        let ox = rect.minX + (rect.width - side) * 0.5
        let oy = rect.minY + (rect.height - side) * 0.5

        let cx = ox + CGFloat(BeamDropMarkSpec.centerX) * scale
        let cy = oy + CGFloat(BeamDropMarkSpec.centerY) * scale
        let r = CGFloat(BeamDropMarkSpec.radius) * scale
        let startAngle = Angle.radians(atan2(41.34 - 62.5, 83.88 - 56.0))
        let endAngle = Angle.radians(atan2(90.38 - 62.5, 34.84 - 56.0))

        var path = Path()
        path.move(to: CGPoint(x: ox + 83.88 * scale, y: oy + 41.34 * scale))
        path.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: r,
            startAngle: startAngle,
            endAngle: endAngle,
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// Intact united droplet used in the completed (`done`) state:
/// `M56.00 13.00 L80.75 37.75 A35.00 35.00 0 1 1 31.25 37.75 Z`.
public struct BeamDropIntactShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(BeamDropMarkSpec.canvasSize)
        let ox = rect.minX + (rect.width - side) * 0.5
        let oy = rect.minY + (rect.height - side) * 0.5

        let cx = ox + CGFloat(BeamDropMarkSpec.centerX) * scale
        let cy = oy + CGFloat(BeamDropMarkSpec.centerY) * scale
        let r = CGFloat(BeamDropMarkSpec.radius) * scale

        var path = Path()
        path.move(to: CGPoint(x: ox + 56.00 * scale, y: oy + 13.00 * scale))
        path.addLine(to: CGPoint(x: ox + 80.75 * scale, y: oy + 37.75 * scale))
        path.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: r,
            startAngle: .degrees(-45.0),
            endAngle: .degrees(225.0),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// Centred inverse check mark drawn inside the intact droplet when `isDone == true`
/// (`M41 63 L52 74 L72 52`, ADR 0030).
private struct BeamDropDoneCheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / CGFloat(BeamDropMarkSpec.canvasSize)
        let ox = rect.minX + (rect.width - side) * 0.5
        let oy = rect.minY + (rect.height - side) * 0.5

        var path = Path()
        path.move(to: CGPoint(x: ox + 41.0 * scale, y: oy + 63.0 * scale))
        path.addLine(to: CGPoint(x: ox + 52.0 * scale, y: oy + 74.0 * scale))
        path.addLine(to: CGPoint(x: ox + 72.0 * scale, y: oy + 52.0 * scale))
        return path
    }
}

/// Native SwiftUI Beam Drop brand mark view adhering to ADR 0030:
/// flat Monochrome Ink fill (`#14161D` / `#F2F4F8`, zero shadow or gradient),
/// never mirrored in RTL, calm 2.4 s diagonal Beam Pulse only while transferring,
/// united droplet + centred inverse check when done, and motionless under Reduce Motion.
public struct BeamDropMarkView: View {
    public let size: CGFloat
    public let isPulsing: Bool
    public let isDone: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animationStartDate: Date = .now

    public init(size: CGFloat = 48, isPulsing: Bool = false, isDone: Bool = false) {
        self.size = max(size, 16)
        self.isPulsing = isPulsing
        self.isDone = isDone
    }

    private var fillColor: Color {
        colorScheme == .dark ? BeamDropMarkSpec.darkColor : BeamDropMarkSpec.lightColor
    }

    private var doneStrokeColor: Color {
        colorScheme == .dark ? BeamDropMarkSpec.doneDarkStroke : BeamDropMarkSpec.doneLightStroke
    }

    private var shouldAnimate: Bool {
        isPulsing && !isDone && !reduceMotion
    }

    public var body: some View {
        Group {
            if isDone {
                ZStack {
                    BeamDropIntactShape()
                        .fill(fillColor)
                    BeamDropDoneCheckShape()
                        .stroke(
                            doneStrokeColor,
                            style: StrokeStyle(
                                lineWidth: CGFloat(BeamDropMarkSpec.doneStrokeWidth / BeamDropMarkSpec.canvasSize) * size,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )
                }
            } else if shouldAnimate {
                TimelineView(.animation) { context in
                    let elapsed = context.date.timeIntervalSince(animationStartDate)
                    let units = BeamDropMarkSpec.pulseOffset(at: elapsed)
                    let px = CGFloat(units / BeamDropMarkSpec.canvasSize) * size
                    ZStack {
                        BeamDropUpperHalfShape()
                            .fill(fillColor)
                            .offset(x: -px, y: -px)
                        BeamDropLowerHalfShape()
                            .fill(fillColor)
                            .offset(x: px, y: px)
                    }
                }
            } else {
                ZStack {
                    BeamDropUpperHalfShape()
                        .fill(fillColor)
                    BeamDropLowerHalfShape()
                        .fill(fillColor)
                }
            }
        }
        .frame(width: size, height: size)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
        .onChange(of: isPulsing) { _, newValue in
            if newValue {
                animationStartDate = .now
            }
        }
    }
}
