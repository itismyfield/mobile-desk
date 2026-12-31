import SwiftUI

struct CatchUpPixelDissolveOverlay: View {
    let action: CatchUpSwipeAction
    let progress: CGFloat
    var fingerY: CGFloat = 0.5
    var animationTime: TimeInterval? = nil
    let reduceMotion: Bool
    @Environment(\.colorScheme) private var scheme

    private struct RGB {
        let r: Double
        let g: Double
        let b: Double

        func mix(with other: RGB, t: Double) -> RGB {
            let k = max(0, min(1, t))
            return RGB(
                r: r + (other.r - r) * k,
                g: g + (other.g - g) * k,
                b: b + (other.b - b) * k
            )
        }

        func color(opacity: Double = 1.0) -> Color {
            Color(red: r, green: g, blue: b, opacity: opacity)
        }
    }

    private struct SurfaceColors {
        let deep: RGB
        let mid: RGB
        let light: RGB
        let pale: RGB
        let shimmer: RGB
    }

    private var surfaceColors: SurfaceColors {
        switch action.tint {
        case .positive:
            if scheme == .dark {
                return SurfaceColors(
                    deep: RGB(r: 0.05, g: 0.32, b: 0.17),
                    mid: RGB(r: 0.12, g: 0.48, b: 0.28),
                    light: RGB(r: 0.30, g: 0.70, b: 0.46),
                    pale: RGB(r: 0.62, g: 0.88, b: 0.71),
                    shimmer: RGB(r: 0.52, g: 0.85, b: 0.64)
                )
            }
            return SurfaceColors(
                deep: RGB(r: 0.04, g: 0.31, b: 0.16),
                mid: RGB(r: 0.13, g: 0.54, b: 0.30),
                light: RGB(r: 0.38, g: 0.78, b: 0.53),
                pale: RGB(r: 0.78, g: 0.94, b: 0.84),
                shimmer: RGB(r: 0.62, g: 0.92, b: 0.72)
            )
        case .caution:
            if scheme == .dark {
                return SurfaceColors(
                    deep: RGB(r: 0.54, g: 0.17, b: 0.08),
                    mid: RGB(r: 0.75, g: 0.32, b: 0.17),
                    light: RGB(r: 0.90, g: 0.54, b: 0.36),
                    pale: RGB(r: 0.97, g: 0.79, b: 0.68),
                    shimmer: RGB(r: 0.97, g: 0.72, b: 0.56)
                )
            }
            return SurfaceColors(
                deep: RGB(r: 0.58, g: 0.18, b: 0.08),
                mid: RGB(r: 0.80, g: 0.36, b: 0.19),
                light: RGB(r: 0.94, g: 0.60, b: 0.42),
                pale: RGB(r: 0.99, g: 0.86, b: 0.78),
                shimmer: RGB(r: 0.99, g: 0.77, b: 0.62)
            )
        case .deferNeutral:
            return SurfaceColors(
                deep: RGB(r: 0.10, g: 0.27, b: 0.49),
                mid: RGB(r: 0.18, g: 0.44, b: 0.71),
                light: RGB(r: 0.39, g: 0.65, b: 0.89),
                pale: RGB(r: 0.78, g: 0.90, b: 0.99),
                shimmer: RGB(r: 0.66, g: 0.85, b: 0.99)
            )
        }
    }

    var body: some View {
        let clamped = max(0, min(1, progress))
        if clamped > 0.01 {
            ZStack {
                if reduceMotion {
                    surfaceColors.mid.color(opacity: Double(clamped) * 0.94)
                } else if clamped >= 0.995 {
                    solidFullFillLayer(fingerPos: action.direction == .up ? 0.5 : max(0.08, min(0.92, fingerY)))
                } else if let animationTime {
                    let shimmerPhase = CGFloat((animationTime * 0.30).truncatingRemainder(dividingBy: 1.0))
                    Canvas { context, size in
                        drawDissolveWave(
                            in: &context,
                            size: size,
                            progress: clamped,
                            shimmerPhase: shimmerPhase
                        )
                    }
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                        let seconds = timeline.date.timeIntervalSinceReferenceDate
                        let shimmerPhase = CGFloat((seconds * 0.30).truncatingRemainder(dividingBy: 1.0))
                        Canvas { context, size in
                            drawDissolveWave(
                                in: &context,
                                size: size,
                                progress: clamped,
                                shimmerPhase: shimmerPhase
                            )
                        }
                    }
                }
                badgeOverlay(progress: clamped)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func solidFullFillLayer(fingerPos: CGFloat) -> some View {
        let colors = surfaceColors
        let startUnit: UnitPoint
        let endUnit: UnitPoint
        let glowCenter: UnitPoint
        switch action.direction {
        case .right:
            startUnit = .leading
            endUnit = .trailing
            glowCenter = UnitPoint(x: 0.68, y: fingerPos)
        case .left:
            startUnit = .trailing
            endUnit = .leading
            glowCenter = UnitPoint(x: 0.32, y: fingerPos)
        case .up:
            startUnit = .bottom
            endUnit = .top
            glowCenter = UnitPoint(x: 0.5, y: 0.35)
        }

        return ZStack {
            LinearGradient(
                stops: [
                    .init(color: colors.mid.color(), location: 0.0),
                    .init(color: colors.deep.mix(with: colors.mid, t: 0.25).color(), location: 0.42),
                    .init(color: colors.deep.color(), location: 0.72),
                    .init(color: colors.mid.color(), location: 1.0)
                ],
                startPoint: startUnit,
                endPoint: endUnit
            )
            RadialGradient(
                stops: [
                    .init(color: colors.light.color(opacity: 0.28), location: 0.0),
                    .init(color: colors.mid.color(opacity: 0.04), location: 0.52),
                    .init(color: colors.light.color(opacity: 0.18), location: 1.0)
                ],
                center: glowCenter,
                startRadius: 12,
                endRadius: 340
            )
        }
    }

    private func parabolicShift(crossPos: CGFloat, fingerPos: CGFloat) -> CGFloat {
        let dy = (crossPos - fingerPos) / 0.55
        let arch = max(-0.55, 1.0 - dy * dy)
        return 0.11 * arch
    }

    private func organicWave(crossPos: CGFloat) -> CGFloat {
        sin(crossPos * .pi * 2.4 + 0.6) * 0.014
            + cos(crossPos * .pi * 5.2 - 0.5) * 0.007
    }

    private func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        guard edge1 != edge0 else { return x >= edge1 ? 1 : 0 }
        let t = max(0, min(1, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }

    private func sampleSurfaceRGB(
        axisPos: CGFloat,
        crossPos: CGFloat,
        fingerPos: CGFloat,
        solidEnd: CGFloat,
        shimmerCenter: CGFloat,
        colors: SurfaceColors
    ) -> RGB {
        let shift = parabolicShift(crossPos: crossPos, fingerPos: fingerPos)
        let curvedAxis = axisPos - shift
        let clampedSolid = min(0.82, solidEnd)
        let coreCenter = max(0.05, clampedSolid - 0.10)
        let distCore = (curvedAxis - coreCenter) / 0.22
        let coreBell = exp(-(distCore * distCore))

        let dy = (crossPos - fingerPos) / 0.58
        let edgeGlow = min(0.55, dy * dy * 0.34)

        let distRim = max(0, 1.0 - abs(curvedAxis - clampedSolid) / 0.18)
        let rimLift = distRim * distRim * 0.30

        var rgb = colors.mid.mix(with: colors.light, t: Double(edgeGlow + rimLift))
        let deepStrength = Double(coreBell) * (0.86 - Double(edgeGlow) * 0.42)
        rgb = rgb.mix(with: colors.deep, t: deepStrength)

        let distShimmer = (curvedAxis + crossPos * 0.18 - shimmerCenter) / 0.15
        let shimmerStrength = exp(-(distShimmer * distShimmer)) * 0.24
        rgb = rgb.mix(with: colors.shimmer, t: Double(shimmerStrength))
        return rgb
    }

    private func drawDissolveWave(
        in context: inout GraphicsContext,
        size: CGSize,
        progress: CGFloat,
        shimmerPhase: CGFloat
    ) {
        let colors = surfaceColors
        let bandWidth: CGFloat = 0.33
        let solidEnd = progress * 1.54 - 0.40
        let shimmerCenter = -0.15 + shimmerPhase * 1.45
        let fingerPos: CGFloat = action.direction == .up ? 0.5 : max(0.08, min(0.92, fingerY))

        if progress >= 0.995 {
            drawSolidFullSurface(
                in: &context,
                size: size,
                fingerPos: fingerPos,
                shimmerCenter: shimmerCenter,
                colors: colors
            )
            return
        }

        drawCurvedSmoothBody(
            in: &context,
            size: size,
            solidEnd: solidEnd,
            bandWidth: bandWidth,
            fingerPos: fingerPos,
            shimmerCenter: shimmerCenter,
            colors: colors
        )

        drawMultiToneScatterFrontier(
            in: &context,
            size: size,
            solidEnd: solidEnd,
            bandWidth: bandWidth,
            fingerPos: fingerPos,
            shimmerCenter: shimmerCenter,
            colors: colors
        )
    }

    private func drawSolidFullSurface(
        in context: inout GraphicsContext,
        size: CGSize,
        fingerPos: CGFloat,
        shimmerCenter: CGFloat,
        colors: SurfaceColors
    ) {
        let fullRect = CGRect(origin: .zero, size: size)
        let startPt: CGPoint
        let endPt: CGPoint
        let glowCenter: CGPoint

        switch action.direction {
        case .right:
            startPt = CGPoint(x: 0, y: size.height * 0.5)
            endPt = CGPoint(x: size.width, y: size.height * 0.5)
            glowCenter = CGPoint(x: size.width * 0.68, y: size.height * fingerPos)
        case .left:
            startPt = CGPoint(x: size.width, y: size.height * 0.5)
            endPt = CGPoint(x: 0, y: size.height * 0.5)
            glowCenter = CGPoint(x: size.width * 0.32, y: size.height * fingerPos)
        case .up:
            startPt = CGPoint(x: size.width * 0.5, y: size.height)
            endPt = CGPoint(x: size.width * 0.5, y: 0)
            glowCenter = CGPoint(x: size.width * 0.5, y: size.height * 0.35)
        }

        let baseGradient = Gradient(stops: [
            .init(color: colors.mid.color(), location: 0.0),
            .init(color: colors.deep.mix(with: colors.mid, t: 0.25).color(), location: 0.42),
            .init(color: colors.deep.color(), location: 0.72),
            .init(color: colors.mid.color(), location: 1.0)
        ])
        context.fill(
            Path(fullRect),
            with: .linearGradient(baseGradient, startPoint: startPt, endPoint: endPt)
        )

        let outerGlowRadius = max(size.width, size.height) * 0.78
        let fingerGlow = Gradient(stops: [
            .init(color: colors.light.color(opacity: 0.26), location: 0.0),
            .init(color: colors.mid.color(opacity: 0.06), location: 0.48),
            .init(color: colors.light.color(opacity: 0.20), location: 1.0)
        ])
        context.fill(
            Path(fullRect),
            with: .radialGradient(fingerGlow, center: glowCenter, startRadius: 8, endRadius: outerGlowRadius)
        )

        let sLoc = max(0.05, min(0.95, Double(shimmerCenter)))
        let shimmerGrad = Gradient(stops: [
            .init(color: colors.shimmer.color(opacity: 0.0), location: max(0, sLoc - 0.22)),
            .init(color: colors.shimmer.color(opacity: 0.20), location: sLoc),
            .init(color: colors.shimmer.color(opacity: 0.0), location: min(1, sLoc + 0.22))
        ])
        context.fill(
            Path(fullRect),
            with: .linearGradient(
                shimmerGrad,
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: size.width, y: size.height * 0.35)
            )
        )
    }

    private func drawCurvedSmoothBody(
        in context: inout GraphicsContext,
        size: CGSize,
        solidEnd: CGFloat,
        bandWidth: CGFloat,
        fingerPos: CGFloat,
        shimmerCenter: CGFloat,
        colors: SurfaceColors
    ) {
        let stripStep: CGFloat = 10.0
        let sampleCount = 5
        let isVertical = action.direction == .up
        let crossLength = isVertical ? size.width : size.height
        let stripCount = max(1, Int(ceil(crossLength / stripStep)))

        for i in 0..<stripCount {
            let offset = CGFloat(i) * stripStep
            let crossPos = (offset + stripStep * 0.5) / max(1, crossLength)
            let curvedSolid = solidEnd + parabolicShift(crossPos: crossPos, fingerPos: fingerPos)
            let featherStart = curvedSolid - 0.05
            let featherEnd = curvedSolid + bandWidth * 0.24
            guard featherEnd > 0.0 else { continue }

            let drawExtent = min(1.0, featherEnd)
            var stops: [Gradient.Stop] = []
            stops.reserveCapacity(sampleCount + 1)

            for s in 0...sampleCount {
                let frac = CGFloat(s) / CGFloat(sampleCount)
                let axisPos = frac * drawExtent
                let rgb = sampleSurfaceRGB(
                    axisPos: axisPos,
                    crossPos: crossPos,
                    fingerPos: fingerPos,
                    solidEnd: solidEnd,
                    shimmerCenter: shimmerCenter,
                    colors: colors
                )
                let fade = 1.0 - smoothstep(featherStart, featherEnd, axisPos)
                let opacity = Double(fade) * 0.99
                stops.append(.init(color: rgb.color(opacity: opacity), location: Double(frac)))
            }

            let rect: CGRect
            let startPt: CGPoint
            let endPt: CGPoint
            switch action.direction {
            case .right:
                let w = size.width * drawExtent
                rect = CGRect(x: 0, y: offset, width: w, height: stripStep)
                startPt = CGPoint(x: 0, y: offset)
                endPt = CGPoint(x: w, y: offset)
            case .left:
                let w = size.width * drawExtent
                let x0 = size.width - w
                rect = CGRect(x: x0, y: offset, width: w, height: stripStep)
                startPt = CGPoint(x: size.width, y: offset)
                endPt = CGPoint(x: x0, y: offset)
            case .up:
                let h = size.height * drawExtent
                let y0 = size.height - h
                rect = CGRect(x: offset, y: y0, width: stripStep, height: h)
                startPt = CGPoint(x: offset, y: size.height)
                endPt = CGPoint(x: offset, y: y0)
            }

            context.fill(
                Path(rect),
                with: .linearGradient(Gradient(stops: stops), startPoint: startPt, endPoint: endPt)
            )
        }
    }

    private func drawMultiToneScatterFrontier(
        in context: inout GraphicsContext,
        size: CGSize,
        solidEnd: CGFloat,
        bandWidth: CGFloat,
        fingerPos: CGFloat,
        shimmerCenter: CGFloat,
        colors: SurfaceColors
    ) {
        let cell: CGFloat = 5.8
        let cols = max(1, Int(ceil(size.width / cell)))
        let rows = max(1, Int(ceil(size.height / cell)))

        let frontierStart = max(0, solidEnd - 0.14)
        let frontierStop = min(1, solidEnd + bandWidth + 0.16)
        guard frontierStart < frontierStop else { return }

        let colStart: Int
        let colEnd: Int
        let rowStart: Int
        let rowEnd: Int

        switch action.direction {
        case .right:
            colStart = max(0, Int(floor(frontierStart * size.width / cell)))
            colEnd = min(cols - 1, Int(ceil(frontierStop * size.width / cell)))
            rowStart = 0
            rowEnd = rows - 1
        case .left:
            let xLeft = 1.0 - frontierStop
            let xRight = 1.0 - frontierStart
            colStart = max(0, Int(floor(xLeft * size.width / cell)))
            colEnd = min(cols - 1, Int(ceil(xRight * size.width / cell)))
            rowStart = 0
            rowEnd = rows - 1
        case .up:
            colStart = 0
            colEnd = cols - 1
            let yTop = 1.0 - frontierStop
            let yBottom = 1.0 - frontierStart
            rowStart = max(0, Int(floor(yTop * size.height / cell)))
            rowEnd = min(rows - 1, Int(ceil(yBottom * size.height / cell)))
        }

        guard colStart <= colEnd, rowStart <= rowEnd else { return }

        let fadeTarget = scheme == .dark ? colors.pale : RGB(r: 0.97, g: 0.99, b: 0.98)

        for row in rowStart...rowEnd {
            let ny = (CGFloat(row) + 0.5) / CGFloat(rows)
            for col in colStart...colEnd {
                let nx = (CGFloat(col) + 0.5) / CGFloat(cols)
                let axisPos: CGFloat
                let crossPos: CGFloat
                switch action.direction {
                case .right:
                    axisPos = nx
                    crossPos = ny
                case .left:
                    axisPos = 1 - nx
                    crossPos = ny
                case .up:
                    axisPos = 1 - ny
                    crossPos = nx
                }

                let curvedSolid = solidEnd + parabolicShift(crossPos: crossPos, fingerPos: fingerPos) + organicWave(crossPos: crossPos)
                let rawT = (axisPos - curvedSolid) / bandWidth
                guard rawT >= -0.05 && rawT < 1.0 else { continue }

                let h1 = cellHash(col: col, row: row)
                let density: CGFloat = rawT <= 0 ? 0.96 : pow(1.0 - rawT, 1.38)
                guard h1 < density else { continue }

                let h2 = cellHash(col: col &+ 37, row: row &+ 71)
                let t = max(0, min(1, rawT + (h2 - 0.5) * 0.14))
                let baseRGB = sampleSurfaceRGB(
                    axisPos: axisPos,
                    crossPos: crossPos,
                    fingerPos: fingerPos,
                    solidEnd: solidEnd,
                    shimmerCenter: shimmerCenter,
                    colors: colors
                )

                let cellRGB: RGB
                let alpha: Double
                let scale: CGFloat

                if t < 0.25 {
                    let u = Double(t / 0.25)
                    cellRGB = baseRGB.mix(with: colors.mid, t: u * 0.30)
                    alpha = 0.96 - u * 0.06
                    scale = 1.04
                } else if t < 0.52 {
                    let u = Double((t - 0.25) / 0.27)
                    cellRGB = baseRGB.mix(with: colors.mid, t: 0.30).mix(with: colors.light, t: u * 0.82)
                    alpha = 0.90 - u * 0.16
                    scale = 0.98 - CGFloat(u) * 0.08
                } else if t < 0.78 {
                    let u = Double((t - 0.52) / 0.26)
                    cellRGB = colors.light.mix(with: colors.pale, t: u * 0.82)
                    alpha = 0.74 - u * 0.24
                    scale = 0.88 - CGFloat(u) * 0.14
                } else {
                    let u = Double((t - 0.78) / 0.22)
                    cellRGB = colors.pale.mix(with: fadeTarget, t: u * 0.70)
                    alpha = (scheme == .dark ? 0.42 : 0.50) * (1.0 - u * 0.68)
                    scale = 0.74 - CGFloat(u) * 0.24
                }

                let side = cell * scale
                let inset = (cell - side) * 0.5
                let rect = CGRect(
                    x: CGFloat(col) * cell + inset,
                    y: CGFloat(row) * cell + inset,
                    width: side,
                    height: side
                )
                context.fill(Path(rect), with: .color(cellRGB.color(opacity: alpha)))
            }
        }
    }

    private func cellHash(col: Int, row: Int) -> CGFloat {
        var h = UInt32(truncatingIfNeeded: col &* 374761393 &+ row &* 668265263)
        h = (h ^ (h >> 13)) &* 1274126177
        h = h ^ (h >> 16)
        return CGFloat(h & 0xFFFF) / 65535.0
    }

    private var badgeAlignment: Alignment {
        switch action.direction {
        case .right: .topLeading
        case .left: .topTrailing
        case .up: .bottom
        }
    }

    private var textAlignment: HorizontalAlignment {
        switch action.direction {
        case .right: .leading
        case .left: .trailing
        case .up: .center
        }
    }

    @ViewBuilder
    private func badgeOverlay(progress: CGFloat) -> some View {
        let opacity = Double(max(0, min(1, (progress - 0.22) / 0.22)))
        let scale = 0.92 + 0.08 * min(1, max(0, (progress - 0.18) / 0.32))
        VStack(alignment: textAlignment, spacing: 10) {
            PixelActionGlyph(action: action)
            Text(verbatim: action.badgeTitle)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(textAlignment == .center ? .center : (textAlignment == .leading ? .leading : .trailing))
                .shadow(color: Color.black.opacity(0.24), radius: 3, y: 1)
            if let detail = action.badgeDetail {
                Text(verbatim: detail)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.white.opacity(0.95))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.20), in: Capsule())
            }
        }
        .frame(maxWidth: 210, alignment: Alignment(horizontal: textAlignment, vertical: .top))
        .padding(.horizontal, 22)
        .padding(.vertical, 24)
        .scaleEffect(reduceMotion ? 1 : scale)
        .opacity(opacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: badgeAlignment)
    }
}

private struct PixelActionGlyph: View {
    let action: CatchUpSwipeAction

    private var grid: [[Int]] {
        switch action.tint {
        case .positive:
            return [
                [0, 0, 0, 0, 1],
                [0, 0, 0, 1, 1],
                [1, 0, 1, 1, 0],
                [1, 1, 1, 0, 0],
                [0, 1, 0, 0, 0]
            ]
        case .caution:
            if action.isRejectAction {
                return [
                    [1, 0, 0, 0, 1],
                    [0, 1, 0, 1, 0],
                    [0, 0, 1, 0, 0],
                    [0, 1, 0, 1, 0],
                    [1, 0, 0, 0, 1]
                ]
            }
            if action.isDecisionSubmission {
                return [
                    [0, 0, 1, 0, 0],
                    [0, 1, 1, 0, 0],
                    [1, 1, 1, 1, 1],
                    [0, 1, 1, 0, 0],
                    [0, 0, 1, 0, 0]
                ]
            }
            return [
                [0, 1, 1, 1, 0],
                [1, 1, 1, 1, 1],
                [1, 1, 1, 1, 1],
                [1, 1, 1, 1, 1],
                [0, 1, 1, 1, 0]
            ]
        case .deferNeutral:
            return [
                [0, 0, 1, 0, 0],
                [0, 1, 1, 1, 0],
                [1, 0, 1, 0, 1],
                [0, 0, 1, 0, 0],
                [0, 0, 1, 0, 0]
            ]
        }
    }

    var body: some View {
        VStack(spacing: 2) {
            ForEach(0..<grid.count, id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(0..<grid[row].count, id: \.self) { col in
                        RoundedRectangle(cornerRadius: 0.8, style: .continuous)
                            .fill(grid[row][col] == 1 ? Color.white : Color.clear)
                            .frame(width: 5, height: 5)
                    }
                }
            }
        }
    }
}
