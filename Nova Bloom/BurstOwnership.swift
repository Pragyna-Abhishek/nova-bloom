import Foundation

/// Pure bookkeeping that decides which burst an asynchronous callback belongs to. Every burst gets a token
/// when it starts; timers, completion handlers and photo-delegate callbacks carry the token they were armed
/// with and act only while `owns` is true, so a callback of a stopped burst can never drive the next one.
/// Used on the camera session queue only.
struct BurstOwnership: Equatable {
    private(set) var current = 0
    private(set) var isActive = false

    /// A new burst starts: returns its token (tokens are never reused).
    mutating func begin() -> Int {
        current += 1
        isActive = true
        return current
    }

    /// The burst ended (finished or cancelled): its token stops being valid at once.
    mutating func end() { isActive = false }

    func owns(_ token: Int) -> Bool { isActive && token == current }
}

/// A frame that was handed to the photo output: which burst asked for it and which plan index it is.
struct PendingCapture: Equatable {
    let token: Int
    let index: Int
}

enum BurstStartDecision: Equatable {
    case start
    /// Refused with a message the user can read.
    case refuse(String)

    static let busySaving = "The previous burst is still being saved. Try again in a moment."
    static let busyCapturing = "A burst is already running. Stop it first."
    static let busyStopping = "The previous burst is still stopping. Try again in a moment."

    static func decide(isCapturing: Bool, isFinishing: Bool, stopRequested: Bool) -> BurstStartDecision {
        if !isCapturing { return .start }
        if isFinishing { return .refuse(busySaving) }
        if stopRequested { return .refuse(busyStopping) }
        return .refuse(busyCapturing)
    }
}

enum BurstStopDecision: Equatable {
    case ignore
    /// Graceful: the frame in flight finishes and is kept.
    case endEarly
    /// Second tap while stopping: abandon the frame in flight. Discards the burst when it has no frame yet.
    case force
    /// Calibration grids are useless when partial: drop.
    case discard

    static func decide(isCapturing: Bool, isFinishing: Bool, stopRequested: Bool, isCalibration: Bool) -> BurstStopDecision {
        guard isCapturing, !isFinishing else { return .ignore }
        if isCalibration { return .discard }
        return stopRequested ? .force : .endEarly
    }
}

enum CaptureErrorAttribution {
    /// A photo-delegate error cancels the burst only when the failing capture is one the current burst is
    /// waiting for. Dark-frame errors and errors of frames of an older burst (or of ones the watchdog already
    /// gave up on) are reported but change nothing.
    static func shouldCancelBurst(pending: PendingCapture?, ownership: BurstOwnership) -> Bool {
        guard let pending else { return false }
        return ownership.owns(pending.token)
    }
}

/// How the focus lock position was chosen.
enum FocusLockChoice: Equatable {
    case current          // lens settled: lock where it is
    case lastSettled      // lens was hunting: lock where it last sat still
    case currentUnsettled // hunting, no recent settled position: lock where it is now

    var source: String {
        switch self {
        case .current: return "af-settled"
        case .lastSettled: return "last-settled"
        case .currentUnsettled: return "af-hunting"
        }
    }

    /// `settledAge`: seconds since `lastSettled` was observed, nil when there is none.
    static func decide(isAdjusting: Bool, lastSettled: Float?, settledAge: Double?,
                       maxAge: Double = FocusLockChoice.maxSettledAge) -> FocusLockChoice {
        if !isAdjusting { return .current }
        if lastSettled != nil, let age = settledAge, age <= maxAge { return .lastSettled }
        return .currentUnsettled
    }

    static let maxSettledAge = 120.0
}
