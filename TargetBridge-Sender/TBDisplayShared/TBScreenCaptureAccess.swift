import Foundation
import ScreenCaptureKit
import CoreGraphics

enum TBConsoleSession {
    static func screenLocked(in session: [String: Any]?) -> Bool {
        session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
    static func allowsCapture(in session: [String: Any]?) -> Bool {
        guard let session, !screenLocked(in: session) else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true &&
            session[kCGSessionLoginDoneKey as String] as? Bool == true
    }

    static var allowsCapture: Bool {
        allowsCapture(in: CGSessionCopyCurrentDictionary() as? [String: Any])
    }
}

/// A configured mirror can stay online without a running capture. Invalidate
/// the run before stopping it, including when startCapture is still awaiting.
struct TBCaptureLifecycle {
    enum Action: Equatable {
        case none, release, start(UUID)
    }

    private(set) var requested = false
    private(set) var generation: UUID?

    mutating func request() { requested = true }
    mutating func cancel() { self = Self() }

    mutating func update(consoleAvailable: Bool, sleeping: Bool, restart: Bool = false) -> Action {
        guard requested else { return .none }
        guard consoleAvailable && !sleeping else {
            guard generation != nil else { return .none }
            generation = nil
            return .release
        }
        guard generation == nil || restart else { return .none }
        let next = UUID()
        generation = next
        return .start(next)
    }
}

/// A failed CoreGraphics preflight is inconclusive for ScreenCaptureKit.
/// Only an explicit ScreenCaptureKit denial is reported as missing permission.
struct TBScreenCaptureAccess {
    private(set) var confirmed: Bool?

    func diagnosticPermission(preflight: Bool) -> Bool? {
        preflight ? true : confirmed
    }

    mutating func recordSuccess() { confirmed = true }

    mutating func recordFailure(_ error: Error) {
        if Self.isPermissionDenied(error) { confirmed = false }
    }

    static func isPermissionDenied(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == SCStreamError.errorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
    }
}
