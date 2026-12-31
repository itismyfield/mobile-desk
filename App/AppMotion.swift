import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

public enum AppMotion {
    #if canImport(SwiftUI)
    public static let appear: Animation = .spring(response: 0.34, dampingFraction: 0.94)
    public static let dismiss: Animation = dismiss(duration: SwipeChoreography.beat3ExitDuration)
    public static let morph: Animation = .spring(response: 0.32, dampingFraction: 1.0)
    public static let press: Animation = .spring(response: 0.18, dampingFraction: 0.88)
    public static let celebrate: Animation = .spring(response: 0.30, dampingFraction: 0.72)
    public static let reducedFade: Animation = .easeInOut(duration: 0.16)

    public static func dismiss(duration: Double) -> Animation {
        .timingCurve(0.36, 0.08, 0.78, 0.32, duration: max(0.12, duration))
    }

    public static func release(initialVelocity: Double = 0) -> Animation {
        let clamped = max(-12.0, min(12.0, initialVelocity))
        return .interpolatingSpring(duration: 0.32, bounce: 0.06, initialVelocity: clamped)
    }

    public static func linearProgress(duration: Double = 0.06) -> Animation {
        .linear(duration: max(0.01, duration))
    }

    public static func infiniteLoop(duration: Double) -> Animation {
        .linear(duration: max(0.1, duration)).repeatForever(autoreverses: false)
    }

    public static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? reducedFade : animation
    }
    #endif

    public enum SwipeBeatPhase: String, Sendable, Equatable {
        case beat1Push
        case beat2Hold
        case beat3Exit
        case completed
    }

    public struct SwipeSample: Sendable, Equatable {
        public let offsetX: Double
        public let offsetY: Double
        public let fillProgress: Double
        public let phase: SwipeBeatPhase

        public init(
            offsetX: Double,
            offsetY: Double,
            fillProgress: Double,
            phase: SwipeBeatPhase
        ) {
            self.offsetX = offsetX
            self.offsetY = offsetY
            self.fillProgress = fillProgress
            self.phase = phase
        }
    }

    public enum SwipeChoreography {
        public static let thresholdFraction: Double = 0.22
        public static let fillCompletionFraction: Double = 0.215
        public static let microDriftFraction: Double = 0.025
        public static let exitTargetFraction: Double = 1.08
        public static let verticalOffsetScale: Double = 0.45
        public static let verticalThreshold: Double = 120.0
        public static let verticalMicroDrift: Double = 12.0
        public static let verticalExitTarget: Double = 520.0
        public static let verticalExitClearance: Double = 64.0

        public static let beat1DemoDuration: Double = 0.28
        public static let beat2NormalDuration: Double = 0.16
        public static let beat2DemoDuration: Double = 0.17
        public static let beat2FastFlickDuration: Double = 0.10
        public static let beat3ExitDuration: Double = 0.20
        public static let maxPostReleaseDuration: Double = 0.50

        public static let fastFlickBoostLow: Double = 70.0
        public static let fastFlickBoostHigh: Double = 140.0

        public static func thresholdDistance(referenceWidth: Double) -> Double {
            max(64.0, referenceWidth * thresholdFraction)
        }

        public static func stickyHorizontalOffset(rawTranslation: Double, referenceWidth: Double) -> Double {
            let threshold = thresholdDistance(referenceWidth: referenceWidth)
            guard threshold > 0 else { return rawTranslation }
            let sign: Double = rawTranslation >= 0 ? 1.0 : -1.0
            let u = abs(rawTranslation) / threshold
            let knee = 0.78
            if u <= knee {
                return rawTranslation
            }
            let excess = u - knee
            let mappedU = knee + 0.50 * excess + 0.50 * 0.28 * atan(excess / 0.28)
            return sign * mappedU * threshold
        }

        public static func fillProgress(horizontalOffset: Double, referenceWidth: Double) -> Double {
            let span = max(60.0, referenceWidth * fillCompletionFraction)
            return clamp01(abs(horizontalOffset) / span)
        }

        public static func verticalFillProgress(verticalOffset: Double) -> Double {
            clamp01(max(0.0, -verticalOffset) / verticalThreshold)
        }

        public static func verticalExitOffset(screenHeight: Double) -> Double {
            let visualTravel = max(screenHeight, verticalExitTarget) + verticalExitClearance
            return visualTravel / verticalOffsetScale
        }

        public static func beat2Duration(flickBoost: Double) -> Double {
            let boost = abs(flickBoost)
            if boost >= fastFlickBoostHigh { return beat2FastFlickDuration }
            if boost <= fastFlickBoostLow { return beat2NormalDuration }
            let t = (boost - fastFlickBoostLow) / (fastFlickBoostHigh - fastFlickBoostLow)
            return beat2NormalDuration + (beat2FastFlickDuration - beat2NormalDuration) * t
        }

        public static func beat1EaseOut(_ u: Double) -> Double {
            let t = clamp01(u)
            return 1.0 - pow(1.0 - t, 2.1)
        }

        public static func beat3EaseIn(_ u: Double) -> Double {
            let t = clamp01(u)
            return 0.16 * t + 0.84 * pow(t, 2.5)
        }

        public static func horizontalHoldEndpoints(
            startX: Double,
            sign: Double,
            referenceWidth: Double
        ) -> (holdStart: Double, holdEnd: Double) {
            let threshold = thresholdDistance(referenceWidth: referenceWidth)
            let drift = referenceWidth * microDriftFraction
            let baseMagnitude = max(abs(startX), threshold)
            return (sign * baseMagnitude, sign * (baseMagnitude + drift))
        }

        public static func evaluateHorizontal(
            elapsed: Double,
            sign: Double,
            referenceWidth: Double,
            startX: Double,
            startY: Double,
            beat1Duration: Double,
            beat2Duration: Double,
            beat3Duration: Double = beat3ExitDuration
        ) -> SwipeSample {
            let threshold = thresholdDistance(referenceWidth: referenceWidth)
            let drift = referenceWidth * microDriftFraction
            let exitTarget = sign * referenceWidth * exitTargetFraction

            if beat1Duration > 0 && elapsed < beat1Duration {
                let u = clamp01(elapsed / beat1Duration)
                let eased = beat1EaseOut(u)
                let targetX = sign * threshold
                let x = startX + (targetX - startX) * eased
                let y = startY + 5.0 * sin(u * .pi)
                let fill = fillProgress(horizontalOffset: x, referenceWidth: referenceWidth)
                return SwipeSample(offsetX: x, offsetY: y, fillProgress: fill, phase: .beat1Push)
            }

            let tAfterBeat1 = max(0.0, elapsed - beat1Duration)
            let holdStartX: Double
            let holdEndX: Double
            if beat1Duration > 0 {
                holdStartX = sign * threshold
                holdEndX = sign * (threshold + drift)
            } else {
                let settledBase = max(abs(startX), threshold)
                holdStartX = startX
                holdEndX = sign * (settledBase + drift)
            }

            if beat2Duration > 0 && tAfterBeat1 < beat2Duration {
                let u = clamp01(tAfterBeat1 / beat2Duration)
                let x: Double
                let fill: Double
                if beat1Duration == 0 && abs(startX) < threshold {
                    let settle = beat1EaseOut(min(1.0, u * 2.2))
                    let settledX = startX + (sign * threshold - startX) * settle
                    x = settledX + sign * drift * u
                    fill = max(fillProgress(horizontalOffset: x, referenceWidth: referenceWidth), min(1.0, 0.5 + u * 1.2))
                } else {
                    x = holdStartX + (holdEndX - holdStartX) * u
                    fill = 1.0
                }
                let y = startY + 4.0 * u
                return SwipeSample(offsetX: x, offsetY: y, fillProgress: clamp01(fill), phase: .beat2Hold)
            }

            let tAfterBeat2 = max(0.0, tAfterBeat1 - beat2Duration)
            if beat3Duration > 0 && tAfterBeat2 < beat3Duration {
                let u = clamp01(tAfterBeat2 / beat3Duration)
                let eased = beat3EaseIn(u)
                let x = holdEndX + (exitTarget - holdEndX) * eased
                let y = startY + 4.0 + 18.0 * eased
                return SwipeSample(offsetX: x, offsetY: y, fillProgress: 1.0, phase: .beat3Exit)
            }

            return SwipeSample(offsetX: exitTarget, offsetY: startY + 22.0, fillProgress: 1.0, phase: .completed)
        }

        public static func evaluateVerticalUp(
            elapsed: Double,
            startX: Double,
            startY: Double,
            beat1Duration: Double,
            beat2Duration: Double,
            beat3Duration: Double = beat3ExitDuration,
            screenHeight: Double = verticalExitTarget
        ) -> SwipeSample {
            let exitOffset = verticalExitOffset(screenHeight: screenHeight)
            if beat1Duration > 0 && elapsed < beat1Duration {
                let u = clamp01(elapsed / beat1Duration)
                let eased = beat1EaseOut(u)
                let y = startY + (-verticalThreshold - startY) * eased
                return SwipeSample(
                    offsetX: startX * (1.0 - eased),
                    offsetY: y,
                    fillProgress: verticalFillProgress(verticalOffset: y),
                    phase: .beat1Push
                )
            }

            let tAfterBeat1 = max(0.0, elapsed - beat1Duration)
            let baseY = min(startY, -verticalThreshold)
            let holdStartY = beat1Duration > 0 ? -verticalThreshold : startY
            let holdEndY = baseY - verticalMicroDrift

            if beat2Duration > 0 && tAfterBeat1 < beat2Duration {
                let u = clamp01(tAfterBeat1 / beat2Duration)
                let y = holdStartY + (holdEndY - holdStartY) * u
                return SwipeSample(
                    offsetX: startX * (1.0 - u),
                    offsetY: y,
                    fillProgress: 1.0,
                    phase: .beat2Hold
                )
            }

            let tAfterBeat2 = max(0.0, tAfterBeat1 - beat2Duration)
            if beat3Duration > 0 && tAfterBeat2 < beat3Duration {
                let u = clamp01(tAfterBeat2 / beat3Duration)
                let eased = beat3EaseIn(u)
                let y = holdEndY + (-exitOffset - holdEndY) * eased
                return SwipeSample(offsetX: 0, offsetY: y, fillProgress: 1.0, phase: .beat3Exit)
            }

            return SwipeSample(offsetX: 0, offsetY: -exitOffset, fillProgress: 1.0, phase: .completed)
        }

        public static func evaluatePullBack(
            elapsed: Double,
            peakX: Double,
            outDuration: Double = 0.34,
            holdDuration: Double = 0.18,
            backDuration: Double = 0.32
        ) -> (offsetX: Double, offsetY: Double, done: Bool) {
            if elapsed < outDuration {
                let u = clamp01(elapsed / outDuration)
                let eased = 1.0 - pow(1.0 - u, 1.9)
                return (peakX * eased, 4.0 * sin(u * .pi), false)
            }
            let tHold = elapsed - outDuration
            if tHold < holdDuration {
                return (peakX, 0, false)
            }
            let tBack = tHold - holdDuration
            if tBack < backDuration {
                let u = clamp01(tBack / backDuration)
                let eased = 1.0 - pow(1.0 - u, 2.2)
                return (peakX * (1.0 - eased), 0, false)
            }
            return (0, 0, true)
        }

        private static func clamp01(_ value: Double) -> Double {
            max(0.0, min(1.0, value))
        }
    }
}
