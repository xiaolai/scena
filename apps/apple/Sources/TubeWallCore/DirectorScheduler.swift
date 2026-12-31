import Foundation
import RatingsCore

/// Auto-director scheduling modes for TubeWall.
public enum DirectorMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case off
    case smartHeat
    case randomCruise

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .smartHeat: return "Smart Heat"
        case .randomCruise: return "Random"
        }
    }

    public var systemImage: String {
        switch self {
        case .off: return "hand.raised"
        case .smartHeat: return "waveform.path.ecg"
        case .randomCruise: return "shuffle"
        }
    }

    public static func parse(_ raw: String) -> DirectorMode? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "off", "manual": return .off
        case "smartheat", "smart-heat", "smart_heat", "smart", "activity": return .smartHeat
        case "randomcruise", "random-cruise", "random_cruise", "random": return .randomCruise
        default: return nil
        }
    }
}

/// Pure normalized timeline activity curve passed to `DirectorScheduler`.
public struct ActivityCurveSample: Codable, Sendable, Equatable {
    public let points: [Double]
    public let peakTimes: [Double]

    public init(points: [Double], peakTimes: [Double] = []) {
        self.points = points
        self.peakTimes = peakTimes
    }
}

/// Candidate tile evaluated by `DirectorScheduler`.
public struct DirectorCandidate: Sendable, Equatable {
    public let id: String
    public let duration: Double
    public let curve: ActivityCurveSample?
    public let bookmarkTimes: [Double]
    public let tasteScore: Double

    public init(
        id: String,
        duration: Double,
        curve: ActivityCurveSample? = nil,
        bookmarkTimes: [Double] = [],
        tasteScore: Double = 0
    ) {
        self.id = id
        self.duration = duration
        self.curve = curve
        self.bookmarkTimes = bookmarkTimes
        self.tasteScore = tasteScore
    }
}

/// Tunable Director timing and heuristic thresholds.
public struct DirectorConfig: Codable, Sendable, Equatable {
    public var mode: DirectorMode
    public var minHoldSec: Double
    public var maxHoldSec: Double
    public var cooldownSec: Double
    public var lookaheadMinSec: Double
    public var lookaheadMaxSec: Double
    public var intensityHoldThreshold: Double
    public var randomIntervalSec: Double
    public var manualPauseSec: Double
    public var preCueEnabled: Bool
    public var preCueLeadSec: Double
    public var anticipationWindowSec: Double
    public var styleDriftEnabled: Bool

    public init(
        mode: DirectorMode = .smartHeat,
        minHoldSec: Double = 12,
        maxHoldSec: Double = 35,
        cooldownSec: Double = 35,
        lookaheadMinSec: Double = 3,
        lookaheadMaxSec: Double = 5,
        intensityHoldThreshold: Double = 0.70,
        randomIntervalSec: Double = 18,
        manualPauseSec: Double = 20,
        preCueEnabled: Bool = true,
        preCueLeadSec: Double = 5,
        anticipationWindowSec: Double = 4,
        styleDriftEnabled: Bool = false
    ) {
        self.mode = mode
        self.minHoldSec = max(4, minHoldSec)
        self.maxHoldSec = max(self.minHoldSec, maxHoldSec)
        self.cooldownSec = max(0, cooldownSec)
        self.lookaheadMinSec = max(0, lookaheadMinSec)
        self.lookaheadMaxSec = max(self.lookaheadMinSec, lookaheadMaxSec)
        self.intensityHoldThreshold = max(0.1, min(1.0, intensityHoldThreshold))
        self.randomIntervalSec = max(5, randomIntervalSec)
        self.manualPauseSec = max(0, manualPauseSec)
        self.preCueEnabled = preCueEnabled
        self.preCueLeadSec = max(0, preCueLeadSec)
        self.anticipationWindowSec = max(0, anticipationWindowSec)
        self.styleDriftEnabled = styleDriftEnabled
    }
}

/// Incoming Hero transition cue displayed as an amber breathing rim and chip.
public struct AnticipationCue: Codable, Sendable, Equatable {
    public let upcomingHeroID: String
    public let countdownSeconds: Double

    public init(upcomingHeroID: String, countdownSeconds: Double) {
        self.upcomingHeroID = upcomingHeroID
        self.countdownSeconds = countdownSeconds
    }

    public var displaySeconds: Int {
        max(1, Int(ceil(countdownSeconds)))
    }
}

/// Output of one deterministic `DirectorScheduler` tick.
public struct DirectorDecision: Sendable, Equatable {
    public let promotedHeroID: String?
    public let anticipation: AnticipationCue?
    public let preCueTargets: [String: Double]
    public let suggestedStyle: WallLayoutStyle?
    public let isPausedByManualOverride: Bool

    public init(
        promotedHeroID: String? = nil,
        anticipation: AnticipationCue? = nil,
        preCueTargets: [String: Double] = [:],
        suggestedStyle: WallLayoutStyle? = nil,
        isPausedByManualOverride: Bool = false
    ) {
        self.promotedHeroID = promotedHeroID
        self.anticipation = anticipation
        self.preCueTargets = preCueTargets
        self.suggestedStyle = suggestedStyle
        self.isPausedByManualOverride = isPausedByManualOverride
    }
}

/// Deterministic auto-director engine with lookahead scoring, smart holds, cooldowns, pre-cueing, and manual override pause.
public final class DirectorScheduler {
    public var config: DirectorConfig
    private let rng: () -> Double

    private var heroSince: Double?
    private var lastTrackedHeroID: String?
    private var cooldownUntil: [String: Double] = [:]
    private var pendingHeroID: String?
    private var pendingSwitchAt: Double?
    private var manualPauseUntil: Double = -.infinity
    private var preCuedTiles: Set<String> = []
    private var cutCounter: Int = 0

    public init(config: DirectorConfig = DirectorConfig(), rng: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.config = config
        self.rng = rng
    }

    public func reset() {
        heroSince = nil
        lastTrackedHeroID = nil
        cooldownUntil.removeAll()
        pendingHeroID = nil
        pendingSwitchAt = nil
        manualPauseUntil = -.infinity
        preCuedTiles.removeAll()
        cutCounter = 0
    }

    /// Pauses automatic hero promotions for `config.manualPauseSec` (default 20s).
    public func noteManualInteraction(now: Double) {
        manualPauseUntil = now + config.manualPauseSec
        pendingHeroID = nil
        pendingSwitchAt = nil
    }

    public func isManuallyPaused(now: Double) -> Bool {
        now < manualPauseUntil
    }

    public func noteHeroChanged(_ heroID: String, now: Double) {
        if let prev = lastTrackedHeroID, prev != heroID {
            cooldownUntil[prev] = now + config.cooldownSec
        }
        lastTrackedHeroID = heroID
        heroSince = now
        pendingHeroID = nil
        pendingSwitchAt = nil
    }

    public func advance(
        now: Double,
        candidates: [DirectorCandidate],
        currentHeroID: String?,
        playbackTimes: [String: Double],
        currentStyle: WallLayoutStyle
    ) -> DirectorDecision {
        guard !candidates.isEmpty else { return DirectorDecision() }
        let activeHero = currentHeroID.flatMap { id in candidates.contains(where: { $0.id == id }) ? id : nil }
            ?? candidates[0].id

        if lastTrackedHeroID != activeHero || heroSince == nil {
            lastTrackedHeroID = activeHero
            heroSince = now
            pendingHeroID = nil
            pendingSwitchAt = nil
        }

        // Clean expired cooldowns
        cooldownUntil = cooldownUntil.filter { $0.value > now }

        let preCues = computePreCues(
            candidates: candidates,
            activeHeroID: activeHero,
            playbackTimes: playbackTimes
        )

        if config.mode == .off {
            pendingHeroID = nil
            pendingSwitchAt = nil
            return DirectorDecision(preCueTargets: preCues)
        }

        if isManuallyPaused(now: now) {
            return DirectorDecision(preCueTargets: preCues, isPausedByManualOverride: true)
        }

        guard candidates.count > 1 else {
            return DirectorDecision(preCueTargets: preCues)
        }

        let elapsed = max(0, now - (heroSince ?? now))

        // If a cut is already queued, drive anticipation countdown or promote when due.
        if let queuedID = pendingHeroID, let switchAt = pendingSwitchAt {
            if !candidates.contains(where: { $0.id == queuedID }) || queuedID == activeHero {
                pendingHeroID = nil
                pendingSwitchAt = nil
            } else {
                let remaining = switchAt - now
                if remaining <= 0 {
                    return promote(heroID: queuedID, previousID: activeHero, now: now, currentStyle: currentStyle, preCues: preCues)
                }
                let cue = remaining <= config.anticipationWindowSec
                    ? AnticipationCue(upcomingHeroID: queuedID, countdownSeconds: remaining)
                    : nil
                return DirectorDecision(anticipation: cue, preCueTargets: preCues)
            }
        }

        switch config.mode {
        case .off:
            return DirectorDecision(preCueTargets: preCues)

        case .randomCruise:
            guard elapsed >= config.randomIntervalSec - config.anticipationWindowSec else {
                return DirectorDecision(preCueTargets: preCues)
            }
            guard let next = pickRandomCandidate(excluding: activeHero, candidates: candidates, now: now) else {
                return DirectorDecision(preCueTargets: preCues)
            }
            return queueOrPromote(nextID: next.id, activeHero: activeHero, now: now, currentStyle: currentStyle, preCues: preCues)

        case .smartHeat:
            guard elapsed >= config.minHoldSec else {
                return DirectorDecision(preCueTargets: preCues)
            }
            let currentCandidate = candidates.first(where: { $0.id == activeHero })
            let currentTime = playbackTimes[activeHero] ?? 0
            let currentIntensity = currentCandidate.map {
                Self.intensity(at: currentTime, duration: $0.duration, curve: $0.curve)
            } ?? 0

            // Smart hold extension up to maxHoldSec while the Hero stays intensely active.
            if currentIntensity > config.intensityHoldThreshold && elapsed < config.maxHoldSec {
                return DirectorDecision(preCueTargets: preCues)
            }

            guard let next = pickSmartHeatCandidate(
                excluding: activeHero,
                candidates: candidates,
                playbackTimes: playbackTimes,
                now: now
            ) else {
                return DirectorDecision(preCueTargets: preCues)
            }
            return queueOrPromote(nextID: next.id, activeHero: activeHero, now: now, currentStyle: currentStyle, preCues: preCues)
        }
    }

    public func forceNextCut(
        now: Double,
        candidates: [DirectorCandidate],
        currentHeroID: String?,
        playbackTimes: [String: Double],
        currentStyle: WallLayoutStyle
    ) -> DirectorDecision {
        guard candidates.count > 1 else { return DirectorDecision() }
        let activeHero = currentHeroID ?? candidates[0].id
        let next: DirectorCandidate?
        switch config.mode {
        case .smartHeat:
            next = pickSmartHeatCandidate(excluding: activeHero, candidates: candidates, playbackTimes: playbackTimes, now: now)
        case .off, .randomCruise:
            next = pickRandomCandidate(excluding: activeHero, candidates: candidates, now: now)
        }
        guard let target = next else { return DirectorDecision() }
        let preCues = computePreCues(candidates: candidates, activeHeroID: target.id, playbackTimes: playbackTimes)
        return promote(heroID: target.id, previousID: activeHero, now: now, currentStyle: currentStyle, preCues: preCues)
    }

    private func queueOrPromote(
        nextID: String,
        activeHero: String,
        now: Double,
        currentStyle: WallLayoutStyle,
        preCues: [String: Double]
    ) -> DirectorDecision {
        if config.anticipationWindowSec > 0 {
            pendingHeroID = nextID
            pendingSwitchAt = now + config.anticipationWindowSec
            return DirectorDecision(
                anticipation: AnticipationCue(upcomingHeroID: nextID, countdownSeconds: config.anticipationWindowSec),
                preCueTargets: preCues
            )
        }
        return promote(heroID: nextID, previousID: activeHero, now: now, currentStyle: currentStyle, preCues: preCues)
    }

    private func promote(
        heroID: String,
        previousID: String,
        now: Double,
        currentStyle: WallLayoutStyle,
        preCues: [String: Double]
    ) -> DirectorDecision {
        cooldownUntil[previousID] = now + config.cooldownSec
        lastTrackedHeroID = heroID
        heroSince = now
        pendingHeroID = nil
        pendingSwitchAt = nil
        preCuedTiles.remove(heroID)
        cutCounter += 1

        var suggestedStyle: WallLayoutStyle?
        if config.styleDriftEnabled && cutCounter % 3 == 0 {
            let driftPool: [WallLayoutStyle] = [.stageRail, .grid].filter { $0 != currentStyle }
            if !driftPool.isEmpty {
                let idx = Int(floor(clampedRandom() * Double(driftPool.count))) % driftPool.count
                suggestedStyle = driftPool[idx]
            }
        }

        return DirectorDecision(
            promotedHeroID: heroID,
            anticipation: nil,
            preCueTargets: preCues,
            suggestedStyle: suggestedStyle
        )
    }

    private func eligiblePool(excluding activeHero: String, candidates: [DirectorCandidate], now: Double) -> [DirectorCandidate] {
        let others = candidates.filter { $0.id != activeHero }
        guard !others.isEmpty else { return [] }
        let offCooldown = others.filter { (cooldownUntil[$0.id] ?? -.infinity) <= now }
        return offCooldown.isEmpty ? others : offCooldown
    }

    private func pickRandomCandidate(excluding activeHero: String, candidates: [DirectorCandidate], now: Double) -> DirectorCandidate? {
        let pool = eligiblePool(excluding: activeHero, candidates: candidates, now: now)
        guard !pool.isEmpty else { return nil }
        let index = min(pool.count - 1, max(0, Int(floor(clampedRandom() * Double(pool.count)))))
        return pool[index]
    }

    private func pickSmartHeatCandidate(
        excluding activeHero: String,
        candidates: [DirectorCandidate],
        playbackTimes: [String: Double],
        now: Double
    ) -> DirectorCandidate? {
        let pool = eligiblePool(excluding: activeHero, candidates: candidates, now: now)
        guard !pool.isEmpty else { return nil }

        let hasAnySignal = pool.contains {
            ($0.curve?.points.count ?? 0) >= 2 || !$0.bookmarkTimes.isEmpty || abs($0.tasteScore) > 0.001
        }
        guard hasAnySignal else {
            return pickRandomCandidate(excluding: activeHero, candidates: candidates, now: now)
        }

        var bestCandidate: DirectorCandidate?
        var bestScore = -Double.infinity
        for item in pool {
            let cur = playbackTimes[item.id] ?? 0
            let lookStart = cur + config.lookaheadMinSec
            let lookEnd = cur + config.lookaheadMaxSec
            let curveScore = Self.maxIntensity(from: lookStart, to: lookEnd, duration: item.duration, curve: item.curve)
            let bookmarkBonus: Double = item.bookmarkTimes.contains(where: { $0 >= cur && $0 <= lookEnd + 2.0 }) ? 0.45 : 0.0
            let tasteBonus = max(-0.25, min(0.50, item.tasteScore * 0.05))
            let jitter = clampedRandom() * 0.05
            let total = curveScore + bookmarkBonus + tasteBonus + jitter
            if total > bestScore {
                bestScore = total
                bestCandidate = item
            }
        }
        return bestCandidate
    }

    private func computePreCues(
        candidates: [DirectorCandidate],
        activeHeroID: String,
        playbackTimes: [String: Double]
    ) -> [String: Double] {
        guard config.preCueEnabled else { return [:] }
        var targets: [String: Double] = [:]
        for item in candidates where item.id != activeHeroID && !preCuedTiles.contains(item.id) {
            let cur = playbackTimes[item.id] ?? 0
            if let target = Self.preCueSeekTarget(
                currentTime: cur,
                duration: item.duration,
                curve: item.curve,
                bookmarkTimes: item.bookmarkTimes,
                leadSeconds: config.preCueLeadSec
            ) {
                targets[item.id] = target
                preCuedTiles.insert(item.id)
            }
        }
        return targets
    }

    private func clampedRandom() -> Double {
        let v = rng()
        guard v.isFinite else { return 0 }
        return max(0, min(0.999999, v))
    }

    /// Interpolates curve intensity `[0, 1]` at `time` seconds.
    public static func intensity(at time: Double, duration: Double, curve: ActivityCurveSample?) -> Double {
        guard let curve, curve.points.count >= 2, duration.isFinite, duration > 0, time.isFinite else {
            return 0
        }
        let fraction = max(0, min(1, time / duration))
        let scaled = fraction * Double(curve.points.count - 1)
        let low = Int(floor(scaled))
        let high = min(curve.points.count - 1, low + 1)
        let t = scaled - Double(low)
        let value = curve.points[low] * (1.0 - t) + curve.points[high] * t
        return value.isFinite ? max(0, min(1, value)) : 0
    }

    public static func maxIntensity(from startTime: Double, to endTime: Double, duration: Double, curve: ActivityCurveSample?) -> Double {
        guard let curve, curve.points.count >= 2, duration > 0 else { return 0 }
        let s = max(0, min(duration, startTime))
        let e = max(s, min(duration, endTime))
        let steps = 5
        var best = 0.0
        for i in 0...steps {
            let t = s + (e - s) * (Double(i) / Double(steps))
            best = max(best, intensity(at: t, duration: duration, curve: curve))
        }
        return best
    }

    /// Computes `max(0, nextPeak - leadSeconds)` for background pre-cueing.
    public static func preCueSeekTarget(
        currentTime: Double,
        duration: Double,
        curve: ActivityCurveSample?,
        bookmarkTimes: [Double],
        leadSeconds: Double = 5.0
    ) -> Double? {
        var peaks: [Double] = bookmarkTimes.filter { $0.isFinite && $0 >= 0 }
        if let curve {
            peaks.append(contentsOf: curve.peakTimes.filter { $0.isFinite && $0 >= 0 })
            if curve.peakTimes.isEmpty && curve.points.count >= 3 && duration > 0 {
                let denom = Double(curve.points.count - 1)
                for idx in 1..<(curve.points.count - 1) {
                    let prev = curve.points[idx - 1]
                    let val = curve.points[idx]
                    let next = curve.points[idx + 1]
                    if val >= prev && val >= next && val >= 0.70 {
                        peaks.append((Double(idx) / denom) * duration)
                    }
                }
            }
        }
        let sorted = peaks.sorted()
        guard let nextPeak = sorted.first(where: { $0 > currentTime + leadSeconds + 2.0 }) ?? sorted.first else {
            return nil
        }
        return max(0, nextPeak - max(0, leadSeconds))
    }

    /// Queries canonical Rust Director pacing timings (`calm`, `balanced`, `energetic`).
    public static func pacingTimings(for preset: String) -> (minHoldSec: Double, maxHoldSec: Double, cooldownSec: Double) {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "wall.director_decide",
            payload: ["action": "timings", "preset": preset]
        ),
        let minHold = (res["minHoldSec"] as? NSNumber)?.doubleValue,
        let maxHold = (res["maxHoldSec"] as? NSNumber)?.doubleValue,
        let cooldown = (res["cooldownSec"] as? NSNumber)?.doubleValue else {
            return (12.0, 35.0, 35.0)
        }
        return (minHold, maxHold, cooldown)
    }

    /// Evaluates a single Heat Director switch decision via Rust `wall.director_decide`.
    public static func evaluateSwitchDecision(
        mode: String,
        elapsedSeconds: Double,
        minHoldSeconds: Double,
        maxHoldSeconds: Double,
        currentHeat: Double,
        pickHeat: Double
    ) -> String {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "wall.director_decide",
            payload: [
                "action": "evaluate_switch",
                "mode": mode,
                "elapsedSeconds": elapsedSeconds,
                "minHoldSeconds": minHoldSeconds,
                "maxHoldSeconds": maxHoldSeconds,
                "currentHeat": currentHeat,
                "pickHeat": pickHeat
            ]
        ),
        let decision = res["decision"] as? String else {
            return "hold"
        }
        return decision
    }
}
