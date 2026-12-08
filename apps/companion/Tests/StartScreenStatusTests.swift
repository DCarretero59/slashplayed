import XCTest

/// Tests the start screen's pure status formatting, threshold, and refresh-scheduling rules
/// (apps/client/spstartstatus.swift): connected controller and battery formatting, signing-profile expiry
/// countdowns and free/paid/unknown thresholds, and LocalDevVPN readiness state formatting.
final class StartScreenStatusTests: XCTestCase {

    // MARK: - Controller & Battery Formatting

    func testControllerDischargingShowsVendorNameAndPercent() {
        let display = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "DualSense Wireless Controller",
                                 productCategory: "DualSense",
                                 batteryState: .discharging,
                                 batteryLevel: 0.85)
        )
        XCTAssertEqual(display.name, "DualSense Wireless Controller")
        XCTAssertEqual(display.displayName, "DualSense Wireless Controller")
        XCTAssertEqual(display.batteryPercent, 85)
        XCTAssertEqual(display.batteryText, "85%")
        XCTAssertFalse(display.isCharging)
        XCTAssertFalse(display.isLowBattery)
        XCTAssertEqual(display.batterySymbol, "battery.75percent")
        XCTAssertEqual(display.tone, .neutral)
        XCTAssertEqual(display.summaryText, "DualSense Wireless Controller · 85%")
        XCTAssertEqual(display.accessibilityLabel,
                       "Controller connected: DualSense Wireless Controller, battery 85 percent")
    }

    func testControllerChargingShowsChargingIndicator() {
        let display = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "Xbox Wireless Controller",
                                 batteryState: .charging,
                                 batteryLevel: 0.62)
        )
        XCTAssertEqual(display.batteryPercent, 62)
        XCTAssertEqual(display.batteryText, "62% · Charging")
        XCTAssertTrue(display.isCharging)
        XCTAssertFalse(display.isLowBattery)
        XCTAssertEqual(display.batterySymbol, "battery.100percent.bolt")
        XCTAssertEqual(display.tone, .positive)
        XCTAssertEqual(display.summaryText, "Xbox Wireless Controller · 62% · Charging")
        XCTAssertTrue(display.accessibilityLabel.contains("62 percent, charging"))
    }

    func testControllerChargingAtLowLevelIsNotFlaggedLow() {
        let display = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "DualSense Wireless Controller",
                                 batteryState: .charging,
                                 batteryLevel: 0.10)
        )
        XCTAssertEqual(display.batteryPercent, 10)
        XCTAssertEqual(display.batteryText, "10% · Charging")
        XCTAssertTrue(display.isCharging)
        XCTAssertFalse(display.isLowBattery)
        XCTAssertEqual(display.tone, .positive)
    }

    func testControllerChargingWithoutNumericLevelShowsChargingText() {
        for level: Float? in [nil, -1.0, .nan] {
            let display = SPStartScreenStatus.formatController(
                SPControllerSnapshot(vendorName: "DualSense Wireless Controller",
                                     batteryState: .charging,
                                     batteryLevel: level)
            )
            XCTAssertNil(display.batteryPercent)
            XCTAssertEqual(display.batteryText, "Charging")
            XCTAssertTrue(display.isCharging)
            XCTAssertEqual(display.batterySymbol, "battery.100percent.bolt")
            XCTAssertEqual(display.summaryText, "DualSense Wireless Controller · Charging")
        }
    }

    func testControllerFullBatteryFormatting() {
        let withLevel = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "DualSense Wireless Controller",
                                 batteryState: .full,
                                 batteryLevel: 1.0)
        )
        XCTAssertEqual(withLevel.batteryPercent, 100)
        XCTAssertEqual(withLevel.batteryText, "100%")
        XCTAssertFalse(withLevel.isCharging)
        XCTAssertFalse(withLevel.isLowBattery)
        XCTAssertEqual(withLevel.batterySymbol, "battery.100percent")
        XCTAssertTrue(withLevel.accessibilityLabel.contains("battery full, 100 percent"))

        let withoutLevel = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "DualSense Wireless Controller",
                                 batteryState: .full,
                                 batteryLevel: -1.0)
        )
        XCTAssertNil(withoutLevel.batteryPercent)
        XCTAssertEqual(withoutLevel.batteryText, "Full")
        XCTAssertEqual(withoutLevel.batterySymbol, "battery.100percent")
        XCTAssertTrue(withoutLevel.accessibilityLabel.contains("battery full"))
    }

    func testControllerLowBatteryThresholdAndSymbols() {
        let ok = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "Gamepad", batteryState: .discharging, batteryLevel: 0.21)
        )
        XCTAssertFalse(ok.isLowBattery)
        XCTAssertEqual(ok.tone, .neutral)
        XCTAssertEqual(ok.batterySymbol, "battery.25percent")

        let boundary = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "Gamepad", batteryState: .discharging, batteryLevel: 0.20)
        )
        XCTAssertTrue(boundary.isLowBattery)
        XCTAssertEqual(boundary.tone, .urgent)
        XCTAssertEqual(boundary.batteryText, "20%")
        XCTAssertTrue(boundary.accessibilityLabel.contains("battery low, 20 percent"))

        let empty = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "Gamepad", batteryState: .discharging, batteryLevel: 0.0)
        )
        XCTAssertTrue(empty.isLowBattery)
        XCTAssertEqual(empty.batteryPercent, 0)
        XCTAssertEqual(empty.batterySymbol, "battery.0percent")

        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 100, charging: false), "battery.100percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 88, charging: false), "battery.100percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 87, charging: false), "battery.75percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 63, charging: false), "battery.75percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 62, charging: false), "battery.50percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 38, charging: false), "battery.50percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 37, charging: false), "battery.25percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 13, charging: false), "battery.25percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 12, charging: false), "battery.0percent")
        XCTAssertEqual(SPStartScreenStatus.batterySymbolName(percent: 12, charging: true), "battery.100percent.bolt")
    }

    func testControllerUnknownOrInvalidBatteryOmitsBatteryInfo() {
        let unknownState = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "Backbone One", batteryState: .unknown, batteryLevel: 0.75)
        )
        XCTAssertNil(unknownState.batteryText)
        XCTAssertNil(unknownState.batteryPercent)
        XCTAssertNil(unknownState.batterySymbol)
        XCTAssertFalse(unknownState.isCharging)
        XCTAssertFalse(unknownState.isLowBattery)
        XCTAssertEqual(unknownState.summaryText, "Backbone One")
        XCTAssertEqual(unknownState.accessibilityLabel, "Controller connected: Backbone One")

        for invalid: Float? in [nil, -1.0, -0.01, .nan, .infinity, -.infinity] {
            let display = SPStartScreenStatus.formatController(
                SPControllerSnapshot(vendorName: "Wired Controller", batteryState: .discharging, batteryLevel: invalid)
            )
            XCTAssertNil(display.batteryText, "Expected nil batteryText for level \(String(describing: invalid))")
            XCTAssertNil(display.batteryPercent)
            XCTAssertNil(display.batterySymbol)
            XCTAssertEqual(display.summaryText, "Wired Controller")
        }

        let clamped = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "Gamepad", batteryState: .discharging, batteryLevel: 1.25)
        )
        XCTAssertEqual(clamped.batteryPercent, 100)
        XCTAssertEqual(clamped.batteryText, "100%")
    }

    func testControllerNameFallbacksWhitespaceAndExtraCount() {
        let fromCategory = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "   \n ", productCategory: "  Xbox   Controller\t")
        )
        XCTAssertEqual(fromCategory.name, "Xbox Controller")
        XCTAssertEqual(fromCategory.displayName, "Xbox Controller")

        let generic = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: nil, productCategory: "  ")
        )
        XCTAssertEqual(generic.name, "Controller")
        XCTAssertEqual(generic.displayName, "Controller")
        XCTAssertEqual(generic.summaryText, "Controller")

        let twoControllers = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "DualSense Wireless Controller",
                                 batteryState: .discharging,
                                 batteryLevel: 0.80,
                                 extraControllerCount: 1)
        )
        XCTAssertEqual(twoControllers.displayName, "DualSense Wireless Controller (+1)")
        XCTAssertEqual(twoControllers.summaryText, "DualSense Wireless Controller (+1) · 80%")
        XCTAssertEqual(twoControllers.accessibilityLabel,
                       "Controller connected: DualSense Wireless Controller, plus 1 more controller, battery 80 percent")

        let threeControllers = SPStartScreenStatus.formatController(
            SPControllerSnapshot(vendorName: "DualSense Wireless Controller", extraControllerCount: 2)
        )
        XCTAssertEqual(threeControllers.displayName, "DualSense Wireless Controller (+2)")
        XCTAssertEqual(threeControllers.summaryText, "DualSense Wireless Controller (+2)")
        XCTAssertTrue(threeControllers.accessibilityLabel.contains("plus 2 more controllers"))
    }

    // MARK: - Signing-Profile Expiry Countdown & Thresholds

    func testSigningExpiredWordingAndUrgency() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for offset: TimeInterval in [0, -1, -3 * 86_400] {
            let status = SPStartScreenStatus.formatSigning(
                expiry: now.addingTimeInterval(offset),
                now: now,
                profileTTLDays: 7,
                appleTokenExpiry: now.addingTimeInterval(30 * 86_400)
            )
            XCTAssertEqual(status.urgency, .expired)
            XCTAssertTrue(status.showsBadge)
            XCTAssertEqual(status.shortText, "Signing expired")
            XCTAssertEqual(status.badgeText, "Signing expired")
            XCTAssertEqual(status.detailText, "Re-sign with Slashplayed Companion")
            XCTAssertEqual(status.tone, .urgent)
        }
    }

    func testSigningUnder24HoursWording() {
        let underOneHour = SPStartScreenStatus.formatSigning(remainingSeconds: 45 * 60, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(underOneHour.urgency, .urgent)
        XCTAssertTrue(underOneHour.showsBadge)
        XCTAssertEqual(underOneHour.shortText, "Signing: < 1 hour left")
        XCTAssertEqual(underOneHour.tone, .urgent)

        let oneSecond = SPStartScreenStatus.formatSigning(remainingSeconds: 1, teamKind: .paid, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(oneSecond.shortText, "Signing: < 1 hour left")

        let oneHour = SPStartScreenStatus.formatSigning(remainingSeconds: 3600, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(oneHour.shortText, "Signing: 1 hour left")
        XCTAssertEqual(oneHour.urgency, .urgent)

        let twelveHours = SPStartScreenStatus.formatSigning(remainingSeconds: 12 * 3600, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(twelveHours.shortText, "Signing: 12 hours left")
        XCTAssertEqual(twelveHours.urgency, .urgent)

        let twentyThreeHours59Min = SPStartScreenStatus.formatSigning(remainingSeconds: 23 * 3600 + 59 * 60, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(twentyThreeHours59Min.shortText, "Signing: 23 hours left")
        XCTAssertEqual(twentyThreeHours59Min.urgency, .urgent)
    }

    func testSigningOneDayAndThreeDaysWordingAndRenewalTokenStates() {
        let oneDay = SPStartScreenStatus.formatSigning(remainingSeconds: 86_400, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(oneDay.shortText, "Signing: 1 day left")
        XCTAssertEqual(oneDay.urgency, .urgent)
        XCTAssertTrue(oneDay.showsBadge)

        let thirtySixHours = SPStartScreenStatus.formatSigning(remainingSeconds: 36 * 3600, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(thirtySixHours.shortText, "Signing: 1 day left")

        let threeDaysNoToken = SPStartScreenStatus.formatSigning(
            remainingSeconds: 3 * 86_400,
            teamKind: .free,
            appleTokenRemainingSeconds: nil
        )
        XCTAssertEqual(threeDaysNoToken.urgency, .urgent)
        XCTAssertTrue(threeDaysNoToken.showsBadge)
        XCTAssertEqual(threeDaysNoToken.shortText, "Signing: 3 days left")
        XCTAssertEqual(threeDaysNoToken.badgeText, "Signing: 3 days left")
        XCTAssertEqual(threeDaysNoToken.detailText, "Manage in Settings")
        XCTAssertEqual(threeDaysNoToken.tone, .urgent)

        let threeDaysWithToken = SPStartScreenStatus.formatSigning(
            remainingSeconds: 3 * 86_400,
            teamKind: .free,
            appleTokenRemainingSeconds: 30 * 86_400,
            needsAppleSignIn: false
        )
        XCTAssertEqual(threeDaysWithToken.urgency, .urgent)
        XCTAssertTrue(threeDaysWithToken.showsBadge)
        XCTAssertEqual(threeDaysWithToken.shortText, "Signing: 3 days left")
        XCTAssertEqual(threeDaysWithToken.badgeText, "Signing: 3 days left · Auto-renews")
        XCTAssertEqual(threeDaysWithToken.detailText, "Renews on next game launch")
        XCTAssertEqual(threeDaysWithToken.tone, .neutral)

        // An expired Apple token must never promise auto-renewal or downgrade urgency to neutral.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredToken = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(2 * 86_400),
            now: now,
            profileTTLDays: 7,
            appleTokenExpiry: now.addingTimeInterval(-60)
        )
        XCTAssertEqual(expiredToken.urgency, .urgent)
        XCTAssertEqual(expiredToken.badgeText, "Signing: 2 days left")
        XCTAssertFalse(expiredToken.badgeText.contains("Auto-renews"))
        XCTAssertEqual(expiredToken.detailText, "Manage in Settings")
        XCTAssertEqual(expiredToken.tone, .urgent)

        // A token that expires before the 3-day renewal window begins must not promise auto-renewal.
        let tokenExpiresBeforeWindow = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(5 * 86_400),
            now: now,
            profileTTLDays: 7,
            appleTokenExpiry: now.addingTimeInterval(1 * 86_400)
        )
        XCTAssertEqual(tokenExpiresBeforeWindow.badgeText, "Signing: 5 days left")
        XCTAssertFalse(tokenExpiresBeforeWindow.badgeText.contains("Auto-renews"))

        // A token that remains valid past the 3-day window opening does show auto-renewal.
        let tokenValidPastWindow = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(5 * 86_400),
            now: now,
            profileTTLDays: 7,
            appleTokenExpiry: now.addingTimeInterval(10 * 86_400)
        )
        XCTAssertEqual(tokenValidPastWindow.badgeText, "Signing: 5 days left · Auto-renews")
        XCTAssertEqual(tokenValidPastWindow.tone, .neutral)

        let threeDaysRenewFailed = SPStartScreenStatus.formatSigning(
            remainingSeconds: 3 * 86_400,
            teamKind: .free,
            appleTokenRemainingSeconds: 30 * 86_400,
            needsAppleSignIn: false,
            lastRenewalFailed: true
        )
        XCTAssertEqual(threeDaysRenewFailed.badgeText, "Signing: 3 days left")
        XCTAssertFalse(threeDaysRenewFailed.badgeText.contains("Auto-renews"))
        XCTAssertEqual(threeDaysRenewFailed.detailText, "Last renewal failed; retries online on launch")
        XCTAssertEqual(threeDaysRenewFailed.tone, .urgent)

        let threeDaysNeedsSignIn = SPStartScreenStatus.formatSigning(
            remainingSeconds: 3 * 86_400,
            teamKind: .free,
            appleTokenRemainingSeconds: 30 * 86_400,
            needsAppleSignIn: true
        )
        XCTAssertEqual(threeDaysNeedsSignIn.badgeText, "Signing: 3 days left")
        XCTAssertEqual(threeDaysNeedsSignIn.detailText, "Sign in to Apple or re-sign")
        XCTAssertEqual(threeDaysNeedsSignIn.tone, .urgent)

        let threeDaysCertLimited = SPStartScreenStatus.formatSigning(
            remainingSeconds: 3 * 86_400,
            teamKind: .free,
            appleTokenRemainingSeconds: 30 * 86_400,
            needsAppleSignIn: false,
            certificateLimitsExpiry: true
        )
        XCTAssertEqual(threeDaysCertLimited.badgeText, "Signing: 3 days left")
        XCTAssertEqual(threeDaysCertLimited.detailText, "Re-sign with Slashplayed Companion")
        XCTAssertEqual(threeDaysCertLimited.tone, .urgent)
    }

    func testAppleTokenValidityForRenewalMatchesStartScreenAndSettings() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Missing expiry is never valid for renewal (even when signingExpiry is nil).
        XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingExpiry: now.addingTimeInterval(2 * 86_400), now: now, appleTokenExpiry: nil
        ))
        XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingExpiry: nil, now: now, appleTokenExpiry: nil
        ))

        // Already-expired or boundary-expired token is invalid regardless of signing expiry.
        for tokenOffset: TimeInterval in [-86_400, -1, 0] {
            XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
                signingExpiry: now.addingTimeInterval(2 * 86_400),
                now: now,
                appleTokenExpiry: now.addingTimeInterval(tokenOffset)
            ))
            XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
                signingExpiry: now.addingTimeInterval(5 * 86_400),
                now: now,
                appleTokenExpiry: now.addingTimeInterval(tokenOffset)
            ))
            XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
                signingExpiry: nil,
                now: now,
                appleTokenExpiry: now.addingTimeInterval(tokenOffset)
            ))
        }

        // Within 3 days (or unknown signing expiry), any strictly future token is valid.
        XCTAssertTrue(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingExpiry: now.addingTimeInterval(2 * 86_400),
            now: now,
            appleTokenExpiry: now.addingTimeInterval(1)
        ))
        XCTAssertTrue(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingExpiry: nil,
            now: now,
            appleTokenExpiry: now.addingTimeInterval(60)
        ))

        // Beyond 3 days (5 days remaining -> 3-day renewal window opens in 2 days): must outlast 2 days.
        let fiveDays = now.addingTimeInterval(5 * 86_400)
        XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingExpiry: fiveDays, now: now, appleTokenExpiry: now.addingTimeInterval(2 * 86_400)
        ))
        XCTAssertTrue(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingExpiry: fiveDays, now: now, appleTokenExpiry: now.addingTimeInterval(2 * 86_400 + 1)
        ))

        // Non-finite intervals always fail closed.
        XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingRemainingSeconds: 2 * 86_400, appleTokenRemainingSeconds: .nan
        ))
        XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingRemainingSeconds: 2 * 86_400, appleTokenRemainingSeconds: .infinity
        ))
        XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingRemainingSeconds: .nan, appleTokenRemainingSeconds: 30 * 86_400
        ))
        XCTAssertFalse(SPStartScreenStatus.isAppleTokenValidForRenewal(
            signingRemainingSeconds: .infinity, appleTokenRemainingSeconds: 30 * 86_400
        ))
    }

    func testSigningSettingsMatchesStartScreenOutcomeAcrossAllStates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let twoDays = now.addingTimeInterval(2 * 86_400)
        let fiveDays = now.addingTimeInterval(5 * 86_400)
        let validToken = now.addingTimeInterval(30 * 86_400)
        let expiredToken = now.addingTimeInterval(-60)

        // 1. Valid token, healthy renewal: both promise auto-renewal; Forget stays available, Sign In hidden.
        let badgeAuto = SPStartScreenStatus.formatSigning(expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: validToken)
        let settingsAuto = SPStartScreenStatus.formatSigningSettings(signingExpiry: twoDays, now: now, appleTokenExpiry: validToken)
        XCTAssertEqual(badgeAuto.outcome, .autoRenews)
        XCTAssertEqual(settingsAuto.outcome, .autoRenews)
        XCTAssertFalse(settingsAuto.showsSignInButton)
        XCTAssertTrue(settingsAuto.showsForgetTokenButton)
        XCTAssertTrue(settingsAuto.footerText.contains("renews its signing itself"))

        // 2. Certificate limits expiry with a valid token: neither screen promises auto-renewal; both direct
        // to Slashplayed Companion, while keeping token management tied to token validity.
        let badgeCertValid = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 365, appleTokenExpiry: validToken, certificateLimitsExpiry: true
        )
        let settingsCertValid = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: twoDays, now: now, appleTokenExpiry: validToken, certificateLimitsExpiry: true
        )
        XCTAssertEqual(badgeCertValid.outcome, .certificateLimited)
        XCTAssertEqual(settingsCertValid.outcome, .certificateLimited)
        XCTAssertEqual(badgeCertValid.detailText, "Re-sign with Slashplayed Companion")
        XCTAssertFalse(settingsCertValid.footerText.contains("renews its signing itself"))
        XCTAssertTrue(settingsCertValid.footerText.contains("signing certificate ends then"))
        XCTAssertTrue(settingsCertValid.footerText.contains("Slashplayed Companion"))
        XCTAssertFalse(settingsCertValid.footerText.contains("only renews profiles after you re-sign"))
        XCTAssertFalse(settingsCertValid.showsSignInButton)
        XCTAssertTrue(settingsCertValid.showsForgetTokenButton)

        // Certificate limits expiry with an expired token or no token keeps Sign In available, Forget tied to
        // presence, and clarifies that signing in only helps after the next re-sign.
        let settingsCertExpiredToken = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: twoDays, now: now, appleTokenExpiry: expiredToken, certificateLimitsExpiry: true
        )
        XCTAssertEqual(settingsCertExpiredToken.outcome, .certificateLimited)
        XCTAssertTrue(settingsCertExpiredToken.showsSignInButton)
        XCTAssertTrue(settingsCertExpiredToken.showsForgetTokenButton)
        XCTAssertTrue(settingsCertExpiredToken.footerText.contains("only renews profiles after you re-sign"))

        let settingsCertNoToken = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: twoDays, now: now, appleTokenExpiry: nil, certificateLimitsExpiry: true
        )
        XCTAssertEqual(settingsCertNoToken.outcome, .certificateLimited)
        XCTAssertTrue(settingsCertNoToken.showsSignInButton)
        XCTAssertFalse(settingsCertNoToken.showsForgetTokenButton)
        XCTAssertTrue(settingsCertNoToken.footerText.contains("only renews profiles after you re-sign"))

        // 3. Recorded renewal failure with a valid token: neither screen promises healthy auto-renewal; both
        // note that the last renewal failed and retries online on next launch.
        let badgeFailed = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: validToken, lastRenewalFailed: true
        )
        let settingsFailed = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: twoDays, now: now, appleTokenExpiry: validToken, lastRenewalFailed: true
        )
        XCTAssertEqual(badgeFailed.outcome, .retryAfterFailure)
        XCTAssertEqual(settingsFailed.outcome, .retryAfterFailure)
        XCTAssertEqual(badgeFailed.detailText, "Last renewal failed; retries online on launch")
        XCTAssertTrue(settingsFailed.footerText.contains("last automatic renewal failed"))
        XCTAssertFalse(settingsFailed.showsSignInButton)
        XCTAssertTrue(settingsFailed.showsForgetTokenButton)

        // Recorded renewal failure after the token subsequently expired: both report tokenExpired (no false retry promise).
        let badgeFailedExpired = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: expiredToken, lastRenewalFailed: true
        )
        let settingsFailedExpired = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: twoDays, now: now, appleTokenExpiry: expiredToken, lastRenewalFailed: true
        )
        XCTAssertEqual(badgeFailedExpired.outcome, .tokenExpired)
        XCTAssertEqual(settingsFailedExpired.outcome, .tokenExpired)
        XCTAssertEqual(badgeFailedExpired.detailText, "Manage in Settings")
        XCTAssertTrue(settingsFailedExpired.showsSignInButton)
        XCTAssertTrue(settingsFailedExpired.showsForgetTokenButton)
        XCTAssertTrue(settingsFailedExpired.footerText.contains("Apple token has expired"))

        // 4. Already-expired signing with a valid token: neither screen promises auto-renewal.
        let pastSigning = now.addingTimeInterval(-3600)
        let badgeExpired = SPStartScreenStatus.formatSigning(
            expiry: pastSigning, now: now, profileTTLDays: 7, appleTokenExpiry: validToken
        )
        let settingsExpired = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: pastSigning, now: now, appleTokenExpiry: validToken
        )
        XCTAssertEqual(badgeExpired.outcome, .expired)
        XCTAssertEqual(settingsExpired.outcome, .expired)
        XCTAssertTrue(settingsExpired.footerText.contains("signing has expired"))
        XCTAssertFalse(settingsExpired.showsSignInButton)
        XCTAssertTrue(settingsExpired.showsForgetTokenButton)

        // 5. Refused token, expired token, expiring-before-window token, and missing token.
        let settingsRefused = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: twoDays, now: now, appleTokenExpiry: validToken, needsAppleSignIn: true
        )
        XCTAssertEqual(settingsRefused.outcome, .tokenRefused)
        XCTAssertTrue(settingsRefused.showsSignInButton)
        XCTAssertTrue(settingsRefused.showsForgetTokenButton)
        XCTAssertTrue(settingsRefused.footerText.contains("Apple no longer takes"))

        let settingsBeforeWindow = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: fiveDays, now: now, appleTokenExpiry: now.addingTimeInterval(86_400)
        )
        XCTAssertEqual(settingsBeforeWindow.outcome, .tokenExpiresBeforeWindow)
        XCTAssertTrue(settingsBeforeWindow.showsSignInButton)
        XCTAssertTrue(settingsBeforeWindow.showsForgetTokenButton)
        XCTAssertTrue(settingsBeforeWindow.footerText.contains("expires before Slashplayed’s next renewal window"))

        let settingsNoToken = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: fiveDays, now: now, appleTokenExpiry: nil
        )
        XCTAssertEqual(settingsNoToken.outcome, .noToken)
        XCTAssertTrue(settingsNoToken.showsSignInButton)
        XCTAssertFalse(settingsNoToken.showsForgetTokenButton)

        // 6. Unknown signingExpiry: still enforces token expiry.
        let settingsUnknownExpiryExpiredToken = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: nil, now: now, appleTokenExpiry: expiredToken
        )
        XCTAssertEqual(settingsUnknownExpiryExpiredToken.outcome, .tokenExpired)
        XCTAssertTrue(settingsUnknownExpiryExpiredToken.showsSignInButton)
        XCTAssertTrue(settingsUnknownExpiryExpiredToken.showsForgetTokenButton)

        let settingsUnknownExpiryValidToken = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: nil, now: now, appleTokenExpiry: validToken
        )
        XCTAssertEqual(settingsUnknownExpiryValidToken.outcome, .autoRenews)
        XCTAssertFalse(settingsUnknownExpiryValidToken.showsSignInButton)
        XCTAssertTrue(settingsUnknownExpiryValidToken.showsForgetTokenButton)
    }

    func testStartScreenRenewalNoteReconcilesWithSharedOutcome() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let twoDays = now.addingTimeInterval(2 * 86_400)
        let fiveDays = now.addingTimeInterval(5 * 86_400)
        let validToken = now.addingTimeInterval(30 * 86_400)
        let expiredToken = now.addingTimeInterval(-60)

        let legacyFailedNote = "Slashplayed couldn’t renew its signing. It tries again the next time a game starts online, and stops opening soon if it can’t."
        let legacySignedInNote = "You’re signed in to Apple. Slashplayed renews its signing the next time a game starts."
        let legacyResignNote = "Slashplayed’s signing certificate runs out, so it stops opening soon. Before then, run Slashplayed Companion again on the computer you set it up with."
        let legacySignInNote = "Slashplayed can’t renew its signing on its own, so it stops opening soon. Before then, run Slashplayed Companion again on the computer you set it up with, or sign in to Apple here."

        // No legacy note stays empty.
        let badgeValid = SPStartScreenStatus.formatSigning(expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: validToken)
        XCTAssertEqual(
            SPStartScreenStatus.resolveStartScreenNote(legacyNote: nil, legacyOffersSignIn: false, lastRenewalFailed: false, signing: badgeValid),
            SPStartScreenRenewalNote(text: nil, offersSignIn: false)
        )

        // Recorded failure + valid token: keeps legacy retry note and no Sign In action.
        let badgeRetry = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: validToken, lastRenewalFailed: true
        )
        let resolvedRetry = SPStartScreenStatus.resolveStartScreenNote(
            legacyNote: legacyFailedNote, legacyOffersSignIn: false, lastRenewalFailed: true, signing: badgeRetry
        )
        XCTAssertEqual(resolvedRetry.text, legacyFailedNote)
        XCTAssertFalse(resolvedRetry.offersSignIn)

        // Recorded failure + subsequently expired token: overrides stale retry note with expired-token note and offers Sign In.
        let badgeFailedExpired = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: expiredToken, lastRenewalFailed: true
        )
        let resolvedFailedExpired = SPStartScreenStatus.resolveStartScreenNote(
            legacyNote: legacyFailedNote, legacyOffersSignIn: false, lastRenewalFailed: true, signing: badgeFailedExpired
        )
        XCTAssertNotEqual(resolvedFailedExpired.text, legacyFailedNote)
        XCTAssertTrue(resolvedFailedExpired.text?.contains("Apple token has expired") == true)
        XCTAssertTrue(resolvedFailedExpired.offersSignIn)

        // Recorded failure + token expires before renewal window: overrides stale retry note and offers Sign In.
        let badgeFailedBeforeWindow = SPStartScreenStatus.formatSigning(
            expiry: fiveDays, now: now, profileTTLDays: 7, appleTokenExpiry: now.addingTimeInterval(86_400), lastRenewalFailed: true
        )
        let resolvedFailedBeforeWindow = SPStartScreenStatus.resolveStartScreenNote(
            legacyNote: legacyFailedNote, legacyOffersSignIn: false, lastRenewalFailed: true, signing: badgeFailedBeforeWindow
        )
        XCTAssertTrue(resolvedFailedBeforeWindow.text?.contains("expires before Slashplayed’s next renewal window") == true)
        XCTAssertTrue(resolvedFailedBeforeWindow.offersSignIn)

        // Recorded failure + forgotten token: overrides stale retry note and offers Sign In.
        let badgeFailedNoToken = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: nil, lastRenewalFailed: true
        )
        let resolvedFailedNoToken = SPStartScreenStatus.resolveStartScreenNote(
            legacyNote: legacyFailedNote, legacyOffersSignIn: false, lastRenewalFailed: true, signing: badgeFailedNoToken
        )
        XCTAssertTrue(resolvedFailedNoToken.text?.contains("no Apple token") == true)
        XCTAssertTrue(resolvedFailedNoToken.offersSignIn)

        // Legacy "signedin" note + expired token: never promises next-launch renewal.
        let badgeSignedInExpired = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: expiredToken
        )
        let resolvedSignedInExpired = SPStartScreenStatus.resolveStartScreenNote(
            legacyNote: legacySignedInNote, legacyOffersSignIn: false, lastRenewalFailed: false, signing: badgeSignedInExpired
        )
        XCTAssertTrue(resolvedSignedInExpired.text?.contains("Apple token has expired") == true)
        XCTAssertTrue(resolvedSignedInExpired.offersSignIn)

        // Expired signing suppresses stale future-tense/retry notes so the badge's own detail is visible.
        let badgeExpired = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(-60), now: now, profileTTLDays: 7, appleTokenExpiry: validToken, lastRenewalFailed: true
        )
        let resolvedExpired = SPStartScreenStatus.resolveStartScreenNote(
            legacyNote: legacyFailedNote, legacyOffersSignIn: false, lastRenewalFailed: true, signing: badgeExpired
        )
        XCTAssertNil(resolvedExpired.text)
        XCTAssertFalse(resolvedExpired.offersSignIn)

        // Certificate-limited keeps the resign note without Sign In, and drops stale retry/signedin notes.
        let badgeCert = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 365, appleTokenExpiry: validToken, certificateLimitsExpiry: true
        )
        XCTAssertEqual(
            SPStartScreenStatus.resolveStartScreenNote(legacyNote: legacyResignNote, legacyOffersSignIn: false, lastRenewalFailed: false, signing: badgeCert),
            SPStartScreenRenewalNote(text: legacyResignNote, offersSignIn: false)
        )
        XCTAssertEqual(
            SPStartScreenStatus.resolveStartScreenNote(legacyNote: legacyFailedNote, legacyOffersSignIn: false, lastRenewalFailed: true, signing: badgeCert),
            SPStartScreenRenewalNote(text: nil, offersSignIn: false)
        )
        XCTAssertEqual(
            SPStartScreenStatus.resolveStartScreenNote(legacyNote: legacySignedInNote, legacyOffersSignIn: false, lastRenewalFailed: false, signing: badgeCert),
            SPStartScreenRenewalNote(text: nil, offersSignIn: false)
        )

        // Refused token keeps legacy Sign In note and action.
        let badgeRefused = SPStartScreenStatus.formatSigning(
            expiry: twoDays, now: now, profileTTLDays: 7, appleTokenExpiry: validToken, needsAppleSignIn: true
        )
        XCTAssertEqual(
            SPStartScreenStatus.resolveStartScreenNote(legacyNote: legacySignInNote, legacyOffersSignIn: true, lastRenewalFailed: false, signing: badgeRefused),
            SPStartScreenRenewalNote(text: legacySignInNote, offersSignIn: true)
        )
    }

    func testSigningSettingsNextRefreshDelaySchedulesEarliestExpiry() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Both nil or already expired -> no timer.
        XCTAssertNil(SPStartScreenStatus.nextSigningSettingsRefreshDelay(signingExpiry: nil, now: now, appleTokenExpiry: nil))
        XCTAssertNil(SPStartScreenStatus.nextSigningSettingsRefreshDelay(
            signingExpiry: now.addingTimeInterval(-60), now: now, appleTokenExpiry: now.addingTimeInterval(-10)
        ))

        // Token expires sooner than signing -> wakes 1 s after token expiry.
        let tokenFirst = SPStartScreenStatus.nextSigningSettingsRefreshDelay(
            signingExpiry: now.addingTimeInterval(2 * 86_400),
            now: now,
            appleTokenExpiry: now.addingTimeInterval(300)
        )
        XCTAssertEqual(tokenFirst ?? -1, 301, accuracy: 0.01)

        // Unknown signing expiry with future token -> wakes 1 s after token expiry.
        let nilSigningFutureToken = SPStartScreenStatus.nextSigningSettingsRefreshDelay(
            signingExpiry: nil,
            now: now,
            appleTokenExpiry: now.addingTimeInterval(120)
        )
        XCTAssertEqual(nilSigningFutureToken ?? -1, 121, accuracy: 0.01)

        // Signing expires sooner than token -> wakes 1 s after signing expiry.
        let signingFirst = SPStartScreenStatus.nextSigningSettingsRefreshDelay(
            signingExpiry: now.addingTimeInterval(600),
            now: now,
            appleTokenExpiry: now.addingTimeInterval(10 * 86_400)
        )
        XCTAssertEqual(signingFirst ?? -1, 601, accuracy: 0.01)

        // Far future -> capped at 24 h per tick.
        let farFuture = SPStartScreenStatus.nextSigningSettingsRefreshDelay(
            signingExpiry: now.addingTimeInterval(60 * 86_400),
            now: now,
            appleTokenExpiry: now.addingTimeInterval(90 * 86_400)
        )
        XCTAssertEqual(farFuture ?? -1, 86_400, accuracy: 0.01)
    }

    func testSigningFreeAndPaidTeamThresholds30DaysAnd365Days() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Free team: <= 7 days shows a calm neutral badge (escalating to urgent within 3 days); > 7 days hides it.
        let freeSevenDays = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(7 * 86_400),
            now: now,
            profileTTLDays: 7,
            appleTokenExpiry: nil
        )
        XCTAssertEqual(freeSevenDays.teamKind, .free)
        XCTAssertEqual(freeSevenDays.urgency, .soon)
        XCTAssertTrue(freeSevenDays.showsBadge)
        XCTAssertEqual(freeSevenDays.shortText, "Signing: 7 days left")
        XCTAssertEqual(freeSevenDays.tone, .neutral)

        let freeFiveDaysAutoRenew = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(5 * 86_400),
            now: now,
            profileTTLDays: 7,
            appleTokenExpiry: now.addingTimeInterval(30 * 86_400)
        )
        XCTAssertEqual(freeFiveDaysAutoRenew.urgency, .soon)
        XCTAssertTrue(freeFiveDaysAutoRenew.showsBadge)
        XCTAssertEqual(freeFiveDaysAutoRenew.badgeText, "Signing: 5 days left · Auto-renews")
        XCTAssertEqual(freeFiveDaysAutoRenew.detailText, "Auto-renews when under 3 days remain")
        XCTAssertEqual(freeFiveDaysAutoRenew.tone, .neutral)

        let freeFiveDaysRenewFailed = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(5 * 86_400),
            now: now,
            profileTTLDays: 7,
            appleTokenExpiry: now.addingTimeInterval(30 * 86_400),
            lastRenewalFailed: true
        )
        XCTAssertEqual(freeFiveDaysRenewFailed.badgeText, "Signing: 5 days left")
        XCTAssertEqual(freeFiveDaysRenewFailed.detailText, "Last renewal failed; retries online on launch")
        XCTAssertEqual(freeFiveDaysRenewFailed.tone, .warning)

        let freeOverSevenDays = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(7 * 86_400 + 1),
            now: now,
            profileTTLDays: 7,
            appleTokenExpiry: nil
        )
        XCTAssertEqual(freeOverSevenDays.teamKind, .free)
        XCTAssertEqual(freeOverSevenDays.urgency, .ok)
        XCTAssertFalse(freeOverSevenDays.showsBadge)

        // Paid team: <= 30 days shows warning badge, > 30 days (including 365 days) hides badge but formats cleanly.
        let paidThirtyDays = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(30 * 86_400),
            now: now,
            profileTTLDays: 365,
            appleTokenExpiry: nil
        )
        XCTAssertEqual(paidThirtyDays.teamKind, .paid)
        XCTAssertEqual(paidThirtyDays.urgency, .soon)
        XCTAssertTrue(paidThirtyDays.showsBadge)
        XCTAssertEqual(paidThirtyDays.shortText, "Signing: 30 days left")
        XCTAssertEqual(paidThirtyDays.badgeText, "Signing: 30 days left")
        XCTAssertEqual(paidThirtyDays.tone, .warning)

        let paidSoonCertLimited = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(15 * 86_400),
            now: now,
            profileTTLDays: 365,
            appleTokenExpiry: now.addingTimeInterval(30 * 86_400),
            certificateLimitsExpiry: true
        )
        XCTAssertEqual(paidSoonCertLimited.urgency, .soon)
        XCTAssertTrue(paidSoonCertLimited.showsBadge)
        XCTAssertEqual(paidSoonCertLimited.badgeText, "Signing: 15 days left")
        XCTAssertEqual(paidSoonCertLimited.detailText, "Re-sign with Slashplayed Companion")
        XCTAssertEqual(paidSoonCertLimited.tone, .warning)

        let paidThirtyOneDays = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(31 * 86_400),
            now: now,
            profileTTLDays: 365,
            appleTokenExpiry: nil
        )
        XCTAssertEqual(paidThirtyOneDays.teamKind, .paid)
        XCTAssertEqual(paidThirtyOneDays.urgency, .ok)
        XCTAssertFalse(paidThirtyOneDays.showsBadge)
        XCTAssertEqual(paidThirtyOneDays.shortText, "Signing: 31 days left")

        let paidYear = SPStartScreenStatus.formatSigning(
            expiry: now.addingTimeInterval(365 * 86_400),
            now: now,
            profileTTLDays: 365,
            appleTokenExpiry: nil
        )
        XCTAssertEqual(paidYear.teamKind, .paid)
        XCTAssertEqual(paidYear.urgency, .ok)
        XCTAssertFalse(paidYear.showsBadge)
        XCTAssertEqual(paidYear.shortText, "Signing: 365 days left")
        XCTAssertEqual(paidYear.badgeText, "Signing: 365 days left")
        XCTAssertEqual(paidYear.tone, .neutral)
    }

    func testSigningTTLBoundariesMonotonicUnknownFallbackAndExtremeIntervals() {
        XCTAssertEqual(SPStartScreenStatus.inferTeamKind(profileTTLDays: 0), .unknown)
        XCTAssertEqual(SPStartScreenStatus.inferTeamKind(profileTTLDays: -1), .unknown)
        XCTAssertEqual(SPStartScreenStatus.inferTeamKind(profileTTLDays: 14), .free)
        XCTAssertEqual(SPStartScreenStatus.inferTeamKind(profileTTLDays: 15), .paid)

        // With unknown TTL, badge visibility must stay strictly monotonic as expiry approaches (never
        // appear at 15 days, vanish at 14..8 days, then reappear at 7 days).
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let descendingDays = [365, 31, 30, 15, 14, 8, 7, 3, 1, 0]
        var hasShown = false
        for days in descendingDays {
            let status = SPStartScreenStatus.formatSigning(
                expiry: now.addingTimeInterval(TimeInterval(days) * 86_400),
                now: now,
                profileTTLDays: 0,
                appleTokenExpiry: nil
            )
            XCTAssertEqual(status.teamKind, .unknown)
            if hasShown {
                XCTAssertTrue(status.showsBadge, "Badge disappeared at \(days) days with unknown TTL")
            }
            if status.showsBadge { hasShown = true }
            XCTAssertEqual(status.showsBadge, days <= 30)
        }

        let distant = SPStartScreenStatus.formatSigning(expiry: .distantFuture, now: now, profileTTLDays: 365, appleTokenExpiry: nil)
        XCTAssertEqual(distant.urgency, .ok)
        XCTAssertFalse(distant.showsBadge)

        let negInf = SPStartScreenStatus.formatSigning(remainingSeconds: -.infinity, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(negInf.urgency, .expired)
        XCTAssertEqual(negInf.shortText, "Signing expired")

        let posInf = SPStartScreenStatus.formatSigning(remainingSeconds: .infinity, teamKind: .paid, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(posInf.urgency, .ok)
        XCTAssertFalse(posInf.showsBadge)
        XCTAssertEqual(posInf.shortText, "Signing: > 1 year left")

        let nan = SPStartScreenStatus.formatSigning(remainingSeconds: .nan, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(nan.urgency, .expired)
        XCTAssertTrue(nan.showsBadge)
        XCTAssertEqual(nan.shortText, "Signing expired")
    }

    func testSigningNextRefreshDelaySchedulesExactBoundaries() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(SPStartScreenStatus.nextSigningRefreshDelay(expiry: now, now: now))
        XCTAssertNil(SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(-60), now: now))

        // Far future (> 30 days): wakes up at most once per day so a continuously open screen still enters
        // the 30-day badge window on time.
        let sixtyDays = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(60 * 86_400), now: now)
        XCTAssertEqual(sixtyDays ?? -1, 86_400, accuracy: 0.01)

        // Just above the 30-day threshold: schedules directly across the 30-day badge appearance boundary.
        let thirtyAndHalfDays = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(30 * 86_400 + 43_200), now: now)
        XCTAssertEqual(thirtyAndHalfDays ?? -1, 43_201, accuracy: 0.01)

        let justOverThirtyDays = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(30 * 86_400 + 1), now: now)
        XCTAssertEqual(justOverThirtyDays ?? -1, 2, accuracy: 0.01)

        // Exact 24-hour boundary: floor() transitions from "1 day left" to "23 hours left" 1 second later.
        let exactOneDay = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(86_400), now: now)
        XCTAssertEqual(exactOneDay ?? -1, 1, accuracy: 0.01)

        // Exact 1-hour boundary: floor() transitions from "1 hour left" to "< 1 hour left" 1 second later.
        let exactOneHour = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(3600), now: now)
        XCTAssertEqual(exactOneHour ?? -1, 1, accuracy: 0.01)

        // Under 1 hour: ticks right after expiry.
        let halfHour = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(1800), now: now)
        XCTAssertEqual(halfHour ?? -1, 1801, accuracy: 0.01)

        // Between 1 h and 24 h: ticks at next whole-hour boundary.
        let twoHoursTenMin = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(2 * 3600 + 600), now: now)
        XCTAssertEqual(twoHoursTenMin ?? -1, 601, accuracy: 0.01)

        // Above 24 h (inside 30-day window): ticks at next whole-day boundary.
        let threeDaysTwoHours = SPStartScreenStatus.nextSigningRefreshDelay(expiry: now.addingTimeInterval(3 * 86_400 + 7200), now: now)
        XCTAssertEqual(threeDaysTwoHours ?? -1, 7201, accuracy: 0.01)

        // When the Apple token expires sooner than the next countdown boundary, wake 1 s after token expiry.
        let tokenExpiringSoon = SPStartScreenStatus.nextSigningRefreshDelay(
            expiry: now.addingTimeInterval(2 * 86_400 + 7200),
            now: now,
            appleTokenExpiry: now.addingTimeInterval(300)
        )
        XCTAssertEqual(tokenExpiringSoon ?? -1, 301, accuracy: 0.01)
    }

    func testSigningAccessibilityLabelAndHintSeparation() {
        let status = SPStartScreenStatus.formatSigning(remainingSeconds: 3 * 86_400, teamKind: .free, appleTokenRemainingSeconds: nil)
        XCTAssertEqual(status.accessibilityLabel, "Signing: 3 days left. Manage in Settings.")
        XCTAssertEqual(status.accessibilityHint, "Opens Signing settings.")
        XCTAssertFalse(status.accessibilityLabel.contains("Open Signing settings"))
    }

    // MARK: - LocalDevVPN Readiness State Formatting

    func testVPNErrnoMapping() {
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: 0), .ready)
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: ECONNREFUSED), .serviceRefused)
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: ETIMEDOUT), .off)
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: ENETUNREACH), .off)
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: EHOSTUNREACH), .off)
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: EHOSTDOWN), .off)
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: ENETDOWN), .off)
        XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: EADDRNOTAVAIL), .off)

        // Local socket/resource/cancel errors never falsely claim LocalDevVPN is off.
        for err in [ECANCELED, EMFILE, ENFILE, ENOMEM, ENOBUFS, EBADF, EINVAL] {
            XCTAssertEqual(SPStartScreenStatus.vpnReadiness(fromErrno: err), .unknown,
                           "Expected .unknown for local errno \(err)")
        }
    }

    func testVPNReadinessDisplayStates() {
        XCTAssertNil(SPStartScreenStatus.formatVPN(readiness: .unknown))

        let ready = SPStartScreenStatus.formatVPN(readiness: .ready)
        XCTAssertEqual(ready?.title, "LocalDevVPN Ready")
        XCTAssertNil(ready?.detail)
        XCTAssertNil(ready?.actionTitle)
        XCTAssertNil(ready?.accessibilityHint)
        XCTAssertEqual(ready?.tone, .positive)

        let offShortcut = SPStartScreenStatus.formatVPN(readiness: .off, openState: .idle, allowShortcut: true)
        XCTAssertEqual(offShortcut?.title, "LocalDevVPN Off")
        XCTAssertNil(offShortcut?.detail)
        XCTAssertEqual(offShortcut?.actionTitle, "Open LocalDevVPN")
        XCTAssertEqual(offShortcut?.accessibilityLabel, "LocalDevVPN is off.")
        XCTAssertEqual(offShortcut?.accessibilityHint, "Opens LocalDevVPN to turn it on.")
        XCTAssertEqual(offShortcut?.tone, .warning)

        let offNoShortcut = SPStartScreenStatus.formatVPN(readiness: .off, openState: .idle, allowShortcut: false)
        XCTAssertEqual(offNoShortcut?.title, "LocalDevVPN Off")
        XCTAssertNotNil(offNoShortcut?.detail)
        XCTAssertNil(offNoShortcut?.actionTitle)
        XCTAssertNil(offNoShortcut?.accessibilityHint)
        XCTAssertEqual(offNoShortcut?.tone, .warning)

        let opening = SPStartScreenStatus.formatVPN(readiness: .off, openState: .opening, allowShortcut: true)
        XCTAssertEqual(opening?.title, "Opening LocalDevVPN…")
        XCTAssertNil(opening?.actionTitle)
        XCTAssertNil(opening?.accessibilityHint)
        XCTAssertEqual(opening?.tone, .neutral)

        let unavailable = SPStartScreenStatus.formatVPN(readiness: .off, openState: .unavailable, allowShortcut: true)
        XCTAssertEqual(unavailable?.title, "Couldn’t Open LocalDevVPN")
        XCTAssertEqual(unavailable?.detail, "Open LocalDevVPN to turn it on, or get it free from the App Store if it isn’t installed.")
        XCTAssertEqual(unavailable?.actionTitle, "Try Again")
        XCTAssertEqual(unavailable?.accessibilityHint, "Tries opening LocalDevVPN again.")
        XCTAssertEqual(unavailable?.tone, .warning)

        let unavailableNoShortcut = SPStartScreenStatus.formatVPN(readiness: .off, openState: .unavailable, allowShortcut: false)
        XCTAssertNil(unavailableNoShortcut?.actionTitle)
        XCTAssertNil(unavailableNoShortcut?.accessibilityHint)

        let serviceRefused = SPStartScreenStatus.formatVPN(readiness: .serviceRefused, openState: .idle, allowShortcut: true)
        XCTAssertEqual(serviceRefused?.title, "LocalDevVPN On")
        XCTAssertEqual(serviceRefused?.detail,
                       "Developer services didn’t answer yet. Join Wi-Fi if on cellular; starting a game checks other ports.")
        XCTAssertNil(serviceRefused?.actionTitle)
        XCTAssertNil(serviceRefused?.accessibilityHint)
        XCTAssertEqual(serviceRefused?.tone, .neutral)
    }
}
