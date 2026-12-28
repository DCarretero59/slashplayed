// Pure status formatting, threshold, and refresh-scheduling logic for the start screen's readiness
// indicators (spstartscreen.swift): connected controller and battery, LocalDevVPN readiness, and
// signing-profile expiry countdown. Foundation only (no UIKit, SwiftUI, or GameController) so
// apps/companion/Tests compiles and tests this exact file on macOS.
import Foundation

enum SPStatusTone: Equatable {
    case neutral
    case positive
    case warning
    case urgent
}

// ---- Connected controller and battery

enum SPBatteryState: Equatable {
    case unknown
    case discharging
    case charging
    case full
}

struct SPControllerSnapshot: Equatable {
    let vendorName: String?
    let productCategory: String?
    let batteryState: SPBatteryState
    // Raw GCDeviceBattery.batteryLevel (0.0...1.0 when known; negative or non-finite when unknown).
    let batteryLevel: Float?
    let extraControllerCount: Int

    init(vendorName: String?, productCategory: String? = nil,
         batteryState: SPBatteryState = .unknown, batteryLevel: Float? = nil,
         extraControllerCount: Int = 0) {
        self.vendorName = vendorName
        self.productCategory = productCategory
        self.batteryState = batteryState
        self.batteryLevel = batteryLevel
        self.extraControllerCount = max(0, extraControllerCount)
    }
}

struct SPControllerStatusDisplay: Equatable {
    let name: String
    // Name with "(+N)" appended when additional controllers are connected.
    let displayName: String
    let extraCount: Int
    // Formatted battery reading (e.g. "85%", "62% · Charging", "Charging", "Full"), or nil when unknown.
    let batteryText: String?
    // Clamped integer percentage (0...100) when available and batteryState != .unknown.
    let batteryPercent: Int?
    let isCharging: Bool
    let isLowBattery: Bool
    // SF Symbol name for the battery indicator, or nil when battery info is omitted.
    let batterySymbol: String?
    let tone: SPStatusTone
    // Concise summary (e.g. "DualSense Wireless Controller · 85%").
    let summaryText: String
    let accessibilityLabel: String
}

// ---- LocalDevVPN readiness

enum SPVPNReadiness: Equatable {
    case unknown
    case ready
    case off
    // ECONNREFUSED: LocalDevVPN is routing, but the default port refused (either cellular data or
    // RemotePairing listening on another port, which sp_vpn_wait resolves at game launch).
    case serviceRefused
}

enum SPVPNOpenState: Equatable {
    case idle
    case opening
    // openURL returned false (LocalDevVPN isn't installed or the system open prompt was cancelled).
    case unavailable
}

struct SPVPNStatusDisplay: Equatable {
    let readiness: SPVPNReadiness
    let title: String
    let detail: String?
    let actionTitle: String?
    let symbolName: String
    let tone: SPStatusTone
    let accessibilityLabel: String
    let accessibilityHint: String?
}

// ---- Signing-profile expiry countdown

enum SPSigningTeamKind: Equatable {
    // Short-lived provisioning profile (Personal Team, typically 7 days).
    case free
    // Annual provisioning profile (Apple Developer Program, typically 365 days).
    case paid
    // Profile TTL metadata unavailable; uses a single monotonic threshold so the badge never flickers.
    case unknown
}

enum SPSigningUrgency: Equatable {
    case ok
    case soon
    case urgent
    case expired
}

enum SPSigningRenewalOutcome: Equatable {
    // Signing has already expired (<= 0 s remaining). Only Slashplayed Companion can sign it again.
    case expired
    // Signing certificate ends on or before profile expiry; profile renewal cannot extend it.
    case certificateLimited
    // Saved Apple token is valid through the next 5-day renewal window and not refused, but the last renewal failed.
    case retryAfterFailure
    // Saved Apple token is valid through the next 5-day renewal window, not refused, and no failure is recorded.
    case autoRenews
    // Saved Apple token exists, but Apple refused it (Library/sprenew.txt == "signin").
    case tokenRefused
    // Saved Apple token exists, but its stated expiry has already passed.
    case tokenExpired
    // Saved Apple token exists and isn't expired yet, but expires before the 5-day renewal window begins.
    case tokenExpiresBeforeWindow
    // No saved Apple token on this device.
    case noToken
}

struct SPSigningStatusDisplay: Equatable {
    let teamKind: SPSigningTeamKind
    let urgency: SPSigningUrgency
    let outcome: SPSigningRenewalOutcome
    // True when the badge should appear on the start screen (<= 7 days free, <= 30 days paid/unknown, or expired).
    let showsBadge: Bool
    // Concise remaining-time wording (e.g. "Signing expired", "Signing: < 1 hour left", "Signing: 3 days left").
    let shortText: String
    // Start-screen badge text (includes "Auto-renews" only when an active renewal token handles renewal).
    let badgeText: String
    // Optional concise secondary guidance.
    let detailText: String?
    let symbolName: String
    let tone: SPStatusTone
    let accessibilityLabel: String
    let accessibilityHint: String
}

struct SPSigningSettingsDisplay: Equatable {
    let outcome: SPSigningRenewalOutcome
    // True when there's no usable Apple token (missing, refused, expired, or expiring before renewal).
    let showsSignInButton: Bool
    // True whenever a saved Apple token exists in the keychain, even if expired or refused.
    let showsForgetTokenButton: Bool
    let footerText: String
}

struct SPStartScreenRenewalNote: Equatable {
    let text: String?
    let offersSignIn: Bool
}

// ---- Formatting and policy

enum SPStartScreenStatus {
    static let lowBatteryThresholdPercent = 20
    static let freeTeamMaxTTLDays = 14
    static let freeTeamSoonThresholdDays = 7
    static let paidTeamSoonThresholdDays = 30
    // Renewal starts before the badge becomes urgent. Keep this in sync with spapple.m.
    static let renewalWindowDays = 5
    static let urgentThresholdDays = 3

    private static let secondsPerHour: TimeInterval = 3600
    private static let secondsPerDay: TimeInterval = 86_400

    static func formatController(_ snapshot: SPControllerSnapshot) -> SPControllerStatusDisplay {
        let baseName = normalizedName(snapshot.vendorName)
            ?? normalizedName(snapshot.productCategory)
            ?? "Controller"
        let displayName = snapshot.extraControllerCount > 0
            ? "\(baseName) (+\(snapshot.extraControllerCount))"
            : baseName

        let validPercent: Int?
        if let raw = snapshot.batteryLevel, raw.isFinite, raw >= 0 {
            validPercent = Int((min(raw, 1.0) * 100.0).rounded())
        } else {
            validPercent = nil
        }

        let batteryText: String?
        let batteryPercent: Int?
        let isCharging: Bool
        let isLowBattery: Bool
        let batterySymbol: String?
        let batteryVoiceOver: String?

        switch snapshot.batteryState {
        case .unknown:
            batteryText = nil
            batteryPercent = nil
            isCharging = false
            isLowBattery = false
            batterySymbol = nil
            batteryVoiceOver = nil
        case .discharging:
            if let pct = validPercent {
                batteryPercent = pct
                batteryText = "\(pct)%"
                isCharging = false
                isLowBattery = pct <= lowBatteryThresholdPercent
                batterySymbol = batterySymbolName(percent: pct, charging: false)
                batteryVoiceOver = isLowBattery ? "battery low, \(pct) percent" : "battery \(pct) percent"
            } else {
                batteryPercent = nil
                batteryText = nil
                isCharging = false
                isLowBattery = false
                batterySymbol = nil
                batteryVoiceOver = nil
            }
        case .charging:
            isCharging = true
            isLowBattery = false
            batterySymbol = "battery.100percent.bolt"
            if let pct = validPercent {
                batteryPercent = pct
                batteryText = "\(pct)% · Charging"
                batteryVoiceOver = "battery \(pct) percent, charging"
            } else {
                batteryPercent = nil
                batteryText = "Charging"
                batteryVoiceOver = "charging"
            }
        case .full:
            isCharging = false
            isLowBattery = false
            if let pct = validPercent {
                batteryPercent = pct
                batteryText = "\(pct)%"
                batterySymbol = batterySymbolName(percent: pct, charging: false)
                batteryVoiceOver = "battery full, \(pct) percent"
            } else {
                batteryPercent = nil
                batteryText = "Full"
                batterySymbol = "battery.100percent"
                batteryVoiceOver = "battery full"
            }
        }

        let tone: SPStatusTone = isLowBattery ? .urgent : (isCharging ? .positive : .neutral)
        let summary = batteryText.map { "\(displayName) · \($0)" } ?? displayName

        var a11yParts = ["Controller connected: \(baseName)"]
        if snapshot.extraControllerCount == 1 {
            a11yParts.append("plus 1 more controller")
        } else if snapshot.extraControllerCount > 1 {
            a11yParts.append("plus \(snapshot.extraControllerCount) more controllers")
        }
        if let batteryVoiceOver {
            a11yParts.append(batteryVoiceOver)
        }

        return SPControllerStatusDisplay(
            name: baseName,
            displayName: displayName,
            extraCount: snapshot.extraControllerCount,
            batteryText: batteryText,
            batteryPercent: batteryPercent,
            isCharging: isCharging,
            isLowBattery: isLowBattery,
            batterySymbol: batterySymbol,
            tone: tone,
            summaryText: summary,
            accessibilityLabel: a11yParts.joined(separator: ", ")
        )
    }

    static func batterySymbolName(percent: Int, charging: Bool) -> String {
        if charging { return "battery.100percent.bolt" }
        switch percent {
        case 88...: return "battery.100percent"
        case 63..<88: return "battery.75percent"
        case 38..<63: return "battery.50percent"
        case 13..<38: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    private static func normalizedName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    static func vpnReadiness(fromErrno err: Int32) -> SPVPNReadiness {
        if err == 0 { return .ready }
        if err == ECONNREFUSED { return .serviceRefused }
        switch err {
        case ETIMEDOUT, ENETUNREACH, EHOSTUNREACH, EHOSTDOWN, ENETDOWN,
             EADDRNOTAVAIL, ECONNRESET, ECONNABORTED, EPIPE, EPERM, EACCES:
            return .off
        default:
            // Local resource or cancellation errors (ECANCELED, EMFILE, ENOMEM, ENOBUFS, etc.) don't
            // prove LocalDevVPN is off, so omit the pill rather than showing a false warning.
            return .unknown
        }
    }

    static func formatVPN(readiness: SPVPNReadiness, openState: SPVPNOpenState = .idle,
                          allowShortcut: Bool = true) -> SPVPNStatusDisplay? {
        switch readiness {
        case .unknown:
            return nil
        case .ready:
            return SPVPNStatusDisplay(
                readiness: .ready,
                title: "LocalDevVPN Ready",
                detail: nil,
                actionTitle: nil,
                symbolName: "checkmark.shield.fill",
                tone: .positive,
                accessibilityLabel: "LocalDevVPN is on and ready.",
                accessibilityHint: nil
            )
        case .serviceRefused:
            // ECONNREFUSED proves LocalDevVPN is routing, so never offer to open it again or claim the
            // device is off Wi-Fi: RemotePairing may simply listen on another port (spvpn.m checks via
            // Bonjour when a game starts).
            let detail = "Developer services didn’t answer yet. Join Wi-Fi if on cellular; starting a game checks other ports."
            return SPVPNStatusDisplay(
                readiness: .serviceRefused,
                title: "LocalDevVPN On",
                detail: detail,
                actionTitle: nil,
                symbolName: "checkmark.shield",
                tone: .neutral,
                accessibilityLabel: "LocalDevVPN is on. \(detail)",
                accessibilityHint: nil
            )
        case .off:
            switch openState {
            case .idle:
                let detail = allowShortcut ? nil : "Open LocalDevVPN and turn it on before starting a game."
                return SPVPNStatusDisplay(
                    readiness: .off,
                    title: "LocalDevVPN Off",
                    detail: detail,
                    actionTitle: allowShortcut ? "Open LocalDevVPN" : nil,
                    symbolName: "exclamationmark.triangle.fill",
                    tone: .warning,
                    accessibilityLabel: allowShortcut
                        ? "LocalDevVPN is off."
                        : "LocalDevVPN is off. Open LocalDevVPN and turn it on before starting a game.",
                    accessibilityHint: allowShortcut ? "Opens LocalDevVPN to turn it on." : nil
                )
            case .opening:
                return SPVPNStatusDisplay(
                    readiness: .off,
                    title: "Opening LocalDevVPN…",
                    detail: nil,
                    actionTitle: nil,
                    symbolName: "arrow.up.forward.app",
                    tone: .neutral,
                    accessibilityLabel: "Opening LocalDevVPN.",
                    accessibilityHint: nil
                )
            case .unavailable:
                let detail = "Open LocalDevVPN to turn it on, or get it free from the App Store if it isn’t installed."
                return SPVPNStatusDisplay(
                    readiness: .off,
                    title: "Couldn’t Open LocalDevVPN",
                    detail: detail,
                    actionTitle: allowShortcut ? "Try Again" : nil,
                    symbolName: "exclamationmark.triangle.fill",
                    tone: .warning,
                    accessibilityLabel: "Couldn’t open LocalDevVPN. \(detail)",
                    accessibilityHint: allowShortcut ? "Tries opening LocalDevVPN again." : nil
                )
            }
        }
    }

    // Determines team kind from profile TTL alone (never from remaining time), so an unknown TTL keeps a
    // single monotonic warning threshold instead of disappearing mid-countdown.
    static func inferTeamKind(profileTTLDays: Int) -> SPSigningTeamKind {
        guard profileTTLDays > 0 else { return .unknown }
        return profileTTLDays <= freeTeamMaxTTLDays ? .free : .paid
    }

    // Whether a saved Apple token with stated `appleTokenExpiry` stays valid through the start of the next
    // 5-day renewal window (now when already within 5 days or when `signingExpiry` is nil, else
    // `signingExpiry - 5 days`). Requires an explicit expiry date: nil or non-finite returns false.
    static func isAppleTokenValidForRenewal(signingExpiry: Date?, now: Date = Date(),
                                            appleTokenExpiry: Date?) -> Bool {
        guard let tokenExpiry = appleTokenExpiry else { return false }
        let tokenRemaining = tokenExpiry.timeIntervalSince(now)
        let signingRemaining = signingExpiry?.timeIntervalSince(now) ?? 0
        return isAppleTokenValidForRenewal(signingRemainingSeconds: signingRemaining,
                                           appleTokenRemainingSeconds: tokenRemaining)
    }

    static func isAppleTokenValidForRenewal(signingRemainingSeconds: TimeInterval,
                                            appleTokenRemainingSeconds: TimeInterval?) -> Bool {
        guard let tokenRemaining = appleTokenRemainingSeconds, tokenRemaining.isFinite,
              signingRemainingSeconds.isFinite else { return false }
        let nextRenewalWait = max(0, signingRemainingSeconds - TimeInterval(renewalWindowDays) * secondsPerDay)
        return tokenRemaining > nextRenewalWait
    }

    // Shared signing renewal outcome used by both the start-screen badge and Settings > Signing so both
    // screens always agree on whether renewal is automatic, retrying, certificate-limited, or needs sign-in.
    static func signingRenewalOutcome(signingRemainingSeconds: TimeInterval?,
                                      appleTokenRemainingSeconds: TimeInterval?,
                                      needsAppleSignIn: Bool = false,
                                      lastRenewalFailed: Bool = false,
                                      certificateLimitsExpiry: Bool = false) -> SPSigningRenewalOutcome {
        if let remaining = signingRemainingSeconds, remaining.isNaN || remaining <= 0 {
            return .expired
        }
        if certificateLimitsExpiry {
            return .certificateLimited
        }
        let hasToken = appleTokenRemainingSeconds != nil
        if needsAppleSignIn && hasToken {
            return .tokenRefused
        }
        guard let tokenRemaining = appleTokenRemainingSeconds else {
            return .noToken
        }
        if !tokenRemaining.isFinite || tokenRemaining <= 0 {
            return .tokenExpired
        }
        let validForRenewal = isAppleTokenValidForRenewal(
            signingRemainingSeconds: signingRemainingSeconds ?? 0,
            appleTokenRemainingSeconds: tokenRemaining
        )
        if !validForRenewal {
            return .tokenExpiresBeforeWindow
        }
        if lastRenewalFailed {
            return .retryAfterFailure
        }
        return .autoRenews
    }

    static func formatSigning(expiry: Date, now: Date = Date(), profileTTLDays: Int = 0,
                              appleTokenExpiry: Date?,
                              needsAppleSignIn: Bool = false, lastRenewalFailed: Bool = false,
                              certificateLimitsExpiry: Bool = false) -> SPSigningStatusDisplay {
        let remaining = expiry.timeIntervalSince(now)
        let teamKind = inferTeamKind(profileTTLDays: profileTTLDays)
        return formatSigning(
            remainingSeconds: remaining,
            teamKind: teamKind,
            appleTokenRemainingSeconds: appleTokenExpiry?.timeIntervalSince(now),
            needsAppleSignIn: needsAppleSignIn,
            lastRenewalFailed: lastRenewalFailed,
            certificateLimitsExpiry: certificateLimitsExpiry
        )
    }

    static func formatSigning(remainingSeconds: TimeInterval, teamKind: SPSigningTeamKind,
                              appleTokenRemainingSeconds: TimeInterval?,
                              needsAppleSignIn: Bool = false, lastRenewalFailed: Bool = false,
                              certificateLimitsExpiry: Bool = false) -> SPSigningStatusDisplay {
        let soonThresholdDays = teamKind == .free ? freeTeamSoonThresholdDays : paidTeamSoonThresholdDays
        let soonThresholdSeconds = TimeInterval(soonThresholdDays) * secondsPerDay
        let urgentThresholdSeconds = TimeInterval(urgentThresholdDays) * secondsPerDay

        let safeRemaining: TimeInterval
        if remainingSeconds.isNaN {
            safeRemaining = 0
        } else if remainingSeconds.isFinite {
            safeRemaining = remainingSeconds
        } else {
            safeRemaining = remainingSeconds.sign == .minus ? -1 : .infinity
        }

        let urgency: SPSigningUrgency
        if safeRemaining <= 0 {
            urgency = .expired
        } else if safeRemaining <= urgentThresholdSeconds {
            urgency = .urgent
        } else if safeRemaining <= soonThresholdSeconds {
            urgency = .soon
        } else {
            urgency = .ok
        }

        let shortText = formatSigningCountdown(remainingSeconds: safeRemaining)
        let showsBadge = urgency != .ok
        let outcome = signingRenewalOutcome(
            signingRemainingSeconds: safeRemaining,
            appleTokenRemainingSeconds: appleTokenRemainingSeconds,
            needsAppleSignIn: needsAppleSignIn,
            lastRenewalFailed: lastRenewalFailed,
            certificateLimitsExpiry: certificateLimitsExpiry
        )

        let badgeText: String
        let detailText: String?
        let symbolName: String
        let tone: SPStatusTone

        switch urgency {
        case .expired:
            badgeText = shortText
            detailText = "Re-sign with Slashplayed Companion"
            symbolName = "exclamationmark.circle.fill"
            tone = .urgent
        case .urgent:
            switch outcome {
            case .expired, .certificateLimited:
                badgeText = shortText
                detailText = "Re-sign with Slashplayed Companion"
                symbolName = "clock.badge.exclamationmark"
                tone = .urgent
            case .retryAfterFailure:
                badgeText = shortText
                detailText = "Last renewal failed; retries online on launch"
                symbolName = "clock.badge.exclamationmark"
                tone = .urgent
            case .autoRenews:
                badgeText = "\(shortText) · Auto-renews"
                detailText = "Renews on next game launch"
                symbolName = "arrow.triangle.2.circlepath"
                tone = .neutral
            case .tokenRefused, .tokenExpired, .tokenExpiresBeforeWindow, .noToken:
                badgeText = shortText
                detailText = needsAppleSignIn ? "Sign in to Apple or re-sign" : "Manage in Settings"
                symbolName = "clock.badge.exclamationmark"
                tone = .urgent
            }
        case .soon:
            switch outcome {
            case .expired, .certificateLimited:
                badgeText = shortText
                detailText = "Re-sign with Slashplayed Companion"
                symbolName = "clock"
                tone = .warning
            case .retryAfterFailure:
                badgeText = shortText
                detailText = "Last renewal failed; retries online on launch"
                symbolName = "clock.badge.exclamationmark"
                tone = .warning
            case .autoRenews:
                badgeText = "\(shortText) · Auto-renews"
                detailText = safeRemaining <= TimeInterval(renewalWindowDays) * secondsPerDay
                    ? "Renews on next game launch" : "Auto-renews in the last 5 days"
                symbolName = "checkmark.seal"
                tone = .neutral
            case .tokenRefused, .tokenExpired, .tokenExpiresBeforeWindow, .noToken:
                badgeText = shortText
                detailText = nil
                symbolName = "clock"
                // Free-team profiles only last 7 days, so keep days 4–7 calm and escalate within 3 days.
                tone = teamKind == .free ? .neutral : .warning
            }
        case .ok:
            badgeText = shortText
            detailText = nil
            symbolName = "checkmark.seal"
            tone = .neutral
        }

        let accessibilityLabel: String
        if let detailText {
            accessibilityLabel = "\(shortText). \(detailText)."
        } else {
            accessibilityLabel = "\(shortText)."
        }

        return SPSigningStatusDisplay(
            teamKind: teamKind,
            urgency: urgency,
            outcome: outcome,
            showsBadge: showsBadge,
            shortText: shortText,
            badgeText: badgeText,
            detailText: detailText,
            symbolName: symbolName,
            tone: tone,
            accessibilityLabel: accessibilityLabel,
            accessibilityHint: "Opens Signing settings."
        )
    }

    // Settings > Signing guidance and token actions, sharing `signingRenewalOutcome` with the start screen's
    // signing badge while keeping Sign In to Apple… and Forget Apple Token tied to token presence and validity.
    static func formatSigningSettings(signingExpiry: Date?, now: Date = Date(),
                                      appleTokenExpiry: Date?,
                                      needsAppleSignIn: Bool = false,
                                      lastRenewalFailed: Bool = false,
                                      certificateLimitsExpiry: Bool = false) -> SPSigningSettingsDisplay {
        let signingRemaining = signingExpiry?.timeIntervalSince(now)
        let tokenRemaining = appleTokenExpiry?.timeIntervalSince(now)
        let outcome = signingRenewalOutcome(
            signingRemainingSeconds: signingRemaining,
            appleTokenRemainingSeconds: tokenRemaining,
            needsAppleSignIn: needsAppleSignIn,
            lastRenewalFailed: lastRenewalFailed,
            certificateLimitsExpiry: certificateLimitsExpiry
        )
        let hasToken = appleTokenExpiry != nil
        let tokenUsable = hasToken && !needsAppleSignIn && isAppleTokenValidForRenewal(
            signingExpiry: signingExpiry,
            now: now,
            appleTokenExpiry: appleTokenExpiry
        )
        let footerText: String
        switch outcome {
        case .expired:
            footerText = "Slashplayed’s signing has expired. Run Slashplayed Companion on a computer to sign it again."
        case .certificateLimited:
            if tokenUsable {
                footerText = "The signing certificate ends then; only Slashplayed Companion on a computer can sign it again."
            } else {
                footerText = "The signing certificate ends then; only Slashplayed Companion on a computer can sign it again. Signing in to Apple here only renews profiles after you re-sign."
            }
        case .retryAfterFailure:
            footerText = "The last automatic renewal failed. Slashplayed tries again online the next time a game starts, or run Slashplayed Companion before then."
        case .autoRenews:
            footerText = "Slashplayed renews its signing itself in the last 5 days, when a game starts, with an Apple token kept on this device. It isn’t your Apple ID password."
        case .tokenRefused:
            footerText = "Apple no longer takes this device’s Apple token. Sign in to Apple again, or run Slashplayed Companion before then, to keep Slashplayed opening."
        case .tokenExpired:
            footerText = "This device’s Apple token has expired. Sign in to Apple again, or run Slashplayed Companion before then, to keep Slashplayed opening."
        case .tokenExpiresBeforeWindow:
            footerText = "This device’s Apple token expires before Slashplayed’s next renewal window. Sign in to Apple again, or run Slashplayed Companion before then, to keep Slashplayed opening."
        case .noToken:
            footerText = "Run Slashplayed Companion again before then to keep Slashplayed opening. Or sign in to Apple here, optionally, so Slashplayed renews its signing itself: a second sign-in to your Apple ID, through a third-party server."
        }
        return SPSigningSettingsDisplay(
            outcome: outcome,
            showsSignInButton: !tokenUsable,
            showsForgetTokenButton: hasToken,
            footerText: footerText
        )
    }

    // Reconciles the legacy sp_profiles_note() text and Sign In action with the shared signing renewal
    // outcome so a stale "failed" or "signedin" note from Library/sprenew.txt never overrides an expired
    // signing profile, certificate limit, or subsequently expired/removed Apple token on the start screen.
    static func resolveStartScreenNote(legacyNote: String?, legacyOffersSignIn: Bool,
                                       lastRenewalFailed: Bool,
                                       signing: SPSigningStatusDisplay?) -> SPStartScreenRenewalNote {
        guard let legacyNote else {
            return SPStartScreenRenewalNote(text: nil, offersSignIn: false)
        }
        guard let signing else {
            return SPStartScreenRenewalNote(text: legacyNote, offersSignIn: legacyOffersSignIn)
        }
        switch signing.outcome {
        case .expired:
            // Suppress any stale future-tense or retry note; the signing badge states that signing expired.
            return SPStartScreenRenewalNote(text: nil, offersSignIn: false)
        case .certificateLimited:
            if legacyOffersSignIn || lastRenewalFailed || legacyNote.contains("renews its signing") {
                return SPStartScreenRenewalNote(text: nil, offersSignIn: false)
            }
            return SPStartScreenRenewalNote(text: legacyNote, offersSignIn: false)
        case .retryAfterFailure, .autoRenews:
            return SPStartScreenRenewalNote(text: legacyNote, offersSignIn: false)
        case .tokenRefused:
            return SPStartScreenRenewalNote(text: legacyNote, offersSignIn: true)
        case .tokenExpired:
            return SPStartScreenRenewalNote(
                text: "This device’s Apple token has expired. Sign in to Apple again, or run Slashplayed Companion, to keep Slashplayed opening.",
                offersSignIn: true
            )
        case .tokenExpiresBeforeWindow:
            return SPStartScreenRenewalNote(
                text: "This device’s Apple token expires before Slashplayed’s next renewal window. Sign in to Apple again, or run Slashplayed Companion, to keep Slashplayed opening.",
                offersSignIn: true
            )
        case .noToken:
            if legacyOffersSignIn {
                return SPStartScreenRenewalNote(text: legacyNote, offersSignIn: true)
            }
            return SPStartScreenRenewalNote(
                text: "Slashplayed has no Apple token to renew its signing on its own. Sign in to Apple here, or run Slashplayed Companion, to keep Slashplayed opening.",
                offersSignIn: true
            )
        }
    }

    // Seconds until Settings > Signing's renewal outcome next changes while the sheet stays open in the
    // foreground (at signing expiry or Apple token expiry, whichever comes first, capped at 24 hours).
    static func nextSigningSettingsRefreshDelay(signingExpiry: Date?, now: Date = Date(),
                                                appleTokenExpiry: Date?) -> TimeInterval? {
        var earliest: TimeInterval?
        if let signingExpiry {
            let remaining = signingExpiry.timeIntervalSince(now)
            if remaining.isFinite, remaining > 0 {
                earliest = remaining + 1
            }
        }
        if let tokenExpiry = appleTokenExpiry {
            let tokenRemaining = tokenExpiry.timeIntervalSince(now)
            if tokenRemaining.isFinite, tokenRemaining > 0 {
                let candidate = tokenRemaining + 1
                earliest = earliest.map { min($0, candidate) } ?? candidate
            }
        }
        return earliest.map { min($0, secondsPerDay) }
    }

    // Seconds until the displayed signing countdown, badge visibility, or Apple token validity next changes,
    // so a long-idle start screen transitions across the 30-day badge threshold, day boundaries, hour
    // boundaries, token expiry, and signing expiry with one-shot timers and zero disk/keychain reads.
    // Returns nil once expired or non-finite.
    static func nextSigningRefreshDelay(expiry: Date, now: Date = Date(),
                                        appleTokenExpiry: Date? = nil) -> TimeInterval? {
        let remaining = expiry.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0 else { return nil }
        let maxBadgeThreshold = TimeInterval(paidTeamSoonThresholdDays) * secondsPerDay
        var delay: TimeInterval
        if remaining > maxBadgeThreshold {
            // Wake cleanly when crossing into the 30-day badge window (capped at 24 h per tick).
            delay = min(remaining - maxBadgeThreshold + 1, secondsPerDay)
        } else if remaining < secondsPerHour {
            delay = remaining + 1
        } else if remaining < secondsPerDay {
            // At an exact hour multiple (e.g. 3600 s), floor() drops 1 second later, so delay is 1 s.
            delay = remaining.truncatingRemainder(dividingBy: secondsPerHour) + 1
        } else {
            // At an exact day multiple (e.g. 86_400 s -> 23 hours left), floor() drops 1 second later.
            delay = remaining.truncatingRemainder(dividingBy: secondsPerDay) + 1
        }
        if remaining <= TimeInterval(renewalWindowDays) * secondsPerDay, let tokenExpiry = appleTokenExpiry {
            let tokenRemaining = tokenExpiry.timeIntervalSince(now)
            if tokenRemaining.isFinite, tokenRemaining > 0 {
                delay = min(delay, tokenRemaining + 1)
            }
        }
        return delay
    }

    private static func formatSigningCountdown(remainingSeconds: TimeInterval) -> String {
        if remainingSeconds.isNaN || remainingSeconds <= 0 {
            return "Signing expired"
        }
        if !remainingSeconds.isFinite {
            return "Signing: > 1 year left"
        }
        if remainingSeconds < secondsPerHour {
            return "Signing: < 1 hour left"
        }
        if remainingSeconds < secondsPerDay {
            let hours = max(1, Int(floor(remainingSeconds / secondsPerHour)))
            return hours == 1 ? "Signing: 1 hour left" : "Signing: \(hours) hours left"
        }
        let maxDisplayDays = Double(Int.max / 2)
        let days = max(1, Int(min(floor(remainingSeconds / secondsPerDay), maxDisplayDays)))
        return days == 1 ? "Signing: 1 day left" : "Signing: \(days) days left"
    }
}
