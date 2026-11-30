import Foundation

/// The code one read writes to the log as `outcome=`.
///
/// The first ten are the states a read can end in. The last four are outcomes of the read itself that leave the
/// state as it was: a read that a newer session overtook, a read the owner replaced, and two failed cache writes.
/// A test pins this list and checks that the README's table names every code.
enum ReadLogCode: String, CaseIterable {
    case ready
    case noSignIn = "no_sign_in"
    case signInExpired = "sign_in_expired"
    case permissionNeeded = "permission_needed"
    case chromeDataBlocked = "chrome_data_blocked"
    case differentAccount = "different_account"
    case formatChanged = "format_changed"
    case unavailable
    case offline
    case unexpected
    case superseded
    case cancelled
    case cacheWriteFailed = "cache_write_failed"
    case cacheMarkerUnavailable = "cache_marker_unavailable"
}

/// How a state draws the last verified reading.
enum ReadingPresentation {
    /// With its retrieval date, as usual.
    case shown
    /// With its retrieval date and dimmed, because the last read could not replace it: that read needs the owner, or
    /// ended in an unexpected error.
    case dimmed
    /// Not at all.
    case hidden
}

/// The one button a state offers besides Refresh.
enum UsageAction {
    /// Reads Chrome's cookie store with the Keychain prompt allowed.
    case useChromeSignIn
    /// Opens CodeRabbit's sign-in page in Google Chrome and waits for the new session.
    case signIn
    /// Opens CodeRabbit in Google Chrome so the owner can switch account or organization.
    case openCodeRabbit
    /// Opens the Files & Folders pane of System Settings, where the owner lets MyUsage into Chrome's data.
    case openSystemSettings
}

/// What the popover shows. `UsageModel` publishes one value and `PopoverView` switches on it.
///
/// A read in progress is not a state of its own: the model publishes `busy` beside it, so the last reading stays
/// on screen while the read runs.
enum UsageState: Equatable {
    /// The owner has not completed Use Chrome Sign-In in this version.
    case firstLaunch
    /// A verified reading exists.
    case ready
    /// Chrome holds no usable CodeRabbit sign-in and no owner is bound.
    case noSignIn
    /// The stored session ended and Chrome holds no newer one.
    case signInExpired
    /// macOS did not release the Chrome Safe Storage key, or would have had to ask.
    case permissionNeeded
    /// macOS refused the read of Chrome's data folder. It does so without asking (macOS 27), until the owner turns on
    /// MyUsage's Google Chrome switch under Files & Folders in System Settings.
    case chromeDataBlocked
    /// A valid session belongs to another account, or has another organization selected. The mismatch says which,
    /// and is `nil` while the state is only remembered from before this launch. `chromeDataBlocked` says that macOS
    /// also kept MyUsage out of Chrome's data, so it could not look there for a session that passes.
    case differentAccount(AccountMismatch?, chromeDataBlocked: Bool = false)
    /// A response broke the validation rule named here.
    case formatChanged(rule: String)
    /// The server refused or was busy.
    case unavailable(status: String)
    /// The request did not reach the server in time.
    case offline
    /// Chrome's store or MyUsage's Keychain item could not be read or written.
    case unexpected(code: String)

    /// The log code of a read that ended in this state. First launch is never the end of a read.
    var logCode: ReadLogCode? {
        switch self {
        case .firstLaunch: return nil
        case .ready: return .ready
        case .noSignIn: return .noSignIn
        case .signInExpired: return .signInExpired
        case .permissionNeeded: return .permissionNeeded
        case .chromeDataBlocked: return .chromeDataBlocked
        case .differentAccount: return .differentAccount
        case .formatChanged: return .formatChanged
        case .unavailable: return .unavailable
        case .offline: return .offline
        case .unexpected: return .unexpected
        }
    }

    /// The extra log field of the three states that name their cause, so it can be found without the source.
    var logDetail: String? {
        switch self {
        case .formatChanged(let rule): return "rule=\(rule)"
        case .unavailable(let status): return "status=\(status)"
        case .unexpected(let code): return "error=\(code)"
        default: return nil
        }
    }

    /// How the last verified reading is drawn.
    var reading: ReadingPresentation {
        switch self {
        case .ready, .unavailable, .offline:
            return .shown
        case .signInExpired, .permissionNeeded, .chromeDataBlocked, .formatChanged, .unexpected:
            // The sentence of an unexpected error says nothing of the numbers, so the dimming says they are old (#8).
            return .dimmed
        case .firstLaunch, .noSignIn, .differentAccount:
            // Expiry says nothing about whose data it is; another account does, so its reading is hidden.
            return .hidden
        }
    }

    /// The button this state offers.
    var action: UsageAction? {
        switch self {
        case .firstLaunch, .permissionNeeded: return .useChromeSignIn
        // No press in MyUsage gets past macOS: the way on is the switch in System Settings.
        case .chromeDataBlocked: return .openSystemSettings
        case .noSignIn, .signInExpired: return .signIn
        case .differentAccount: return .openCodeRabbit
        default: return nil
        }
    }

    /// Whether MyUsage keeps looking in Chrome for a new sign-in while in this state (session rule 5).
    var awaitsSignIn: Bool { self == .noSignIn || self == .signInExpired }

    /// The sentence the popover shows for this state.
    ///
    /// - Parameters:
    ///   - showsReading: Whether a saved reading is on screen below the sentence.
    ///   - savedThisSession: Whether that reading could not be written to disk, so it lasts only until MyUsage quits.
    ///   - enrolled: Whether the owner completed Use Chrome Sign-In. Until then Refresh is off, and the sentence
    ///     names Use Chrome Sign-In instead.
    /// - Returns: The text, or an empty string when the state needs none.
    func message(showsReading: Bool, savedThisSession: Bool = false, enrolled: Bool = true) -> String {
        switch self {
        case .ready:
            return ""
        case .firstLaunch:
            return "MyUsage reads your CodeRabbit sign-in from Google Chrome, so your usage appears here even when Chrome is closed."
        case .noSignIn:
            return "No CodeRabbit sign-in was found in Chrome."
        case .signInExpired:
            return "Your CodeRabbit sign-in has ended. Sign in again in Chrome."
        case .permissionNeeded:
            // Allow instead of Always Allow brings this state back at the next read; the README said why, now the
            // popover does too (#8).
            return "MyUsage needs your permission to read the CodeRabbit sign-in from Chrome. If you chose Allow before, that let it in for one read only."
        case .chromeDataBlocked:
            // Open System Settings opens Files & Folders itself, so the sentence starts there.
            return "macOS blocked MyUsage from Google Chrome’s data. In Files & Folders, turn on Google Chrome under MyUsage."
        case .differentAccount(let mismatch, let chromeDataBlocked):
            // Each case has its own step: one instruction for all three fitted only one of them (#8).
            let step: String
            switch mismatch {
            case .anotherAccount?:
                step = "Chrome is signed in to another CodeRabbit account. Sign in to your own account there, then press Refresh."
            case .anotherOrganization?:
                step = "CodeRabbit has another organization selected. Switch to laststance in CodeRabbit, then press Refresh."
            case .twoAccounts?:
                step = "Chrome is signed in to two CodeRabbit accounts, so MyUsage can’t tell which is yours. Sign out of the other one, then press Refresh."
            case nil:
                step = "When MyUsage last read it, CodeRabbit was signed in to another account or organization. Press Refresh to check again."
            }
            guard chromeDataBlocked else { return step }
            return step + " macOS also blocks MyUsage from Google Chrome’s data, so it can’t look there for another sign-in. In Files & Folders, turn on Google Chrome under MyUsage."

        case .formatChanged:
            return "CodeRabbit changed its usage data. MyUsage needs an update before it can read it."
        case .unavailable(let status) where status == Self.recordDateRule:
            // A lone `current_record_date`: the day totals and the events disagree for a moment (#8).
            guard showsReading else { return "CodeRabbit’s numbers are still being updated. MyUsage reads again in a minute." }
            return savedThisSession
                ? "CodeRabbit’s numbers are still being updated · Showing the last reading from this session. MyUsage reads again in a minute."
                : "CodeRabbit’s numbers are still being updated · Showing the last saved reading. MyUsage reads again in a minute."
        case .unavailable:
            guard showsReading else { return "Couldn’t read Personal Usage. Refresh to try again." }
            // A reading that could not be written to disk is not a saved one.
            return savedThisSession
                ? "Couldn’t refresh Personal Usage · Showing the last reading from this session. Refresh to retry."
                : "Couldn’t refresh Personal Usage · Showing the last saved reading. Refresh to retry."
        case .offline:
            guard showsReading else { return "Couldn’t reach CodeRabbit. Check your connection, then press Refresh." }
            return savedThisSession
                ? "Offline · Showing the last reading from this session. Refresh to retry."
                : "Offline · Showing the last saved reading. Refresh to retry."
        case .unexpected:
            // Before the first read got through, Refresh is off and Use Chrome Sign-In is the button that reads (#8).
            return enrolled
                ? "MyUsage hit an unexpected error. The log has the details. Press Refresh to try again."
                : "MyUsage hit an unexpected error. The log has the details. Press Use Chrome Sign-In to try again."
        }
    }

    /// The rule whose lone failure `UsageModel` shows as unavailable and reads again, because CodeRabbit's day
    /// totals can lag behind its event list for a moment. A second failure in a row is the format change (#8).
    static let recordDateRule = "current_record_date"
    /// Shown under Use Chrome Sign-In, so the macOS prompt is expected and answered in the way that lasts.
    static let keychainHint = "macOS will ask for your Mac login password to use “Chrome Safe Storage”. Choose Always Allow."
    /// Shown instead of a state's sentence while MyUsage looks for a new sign-in every few seconds.
    static let waitingText = "Waiting for your sign-in in Chrome…"
    /// Shown above Use Chrome Sign-In under Open System Settings, so the owner knows it is the step after the switch.
    static let chromeSignInRetryCue = "Already turned on Google Chrome?"
}
