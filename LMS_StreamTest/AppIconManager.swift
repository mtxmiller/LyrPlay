//
//  AppIconManager.swift
//  LyrPlay
//
//  Created by Claude Code on 12/11/25.
//  Manages alternate app icon switching with IAP validation
//

import UIKit
import OSLog

/// Manages app icon switching functionality
/// Requires Icon Pack purchase ($2.99) to unlock alternate icons
class AppIconManager: ObservableObject {

    // MARK: - Singleton

    static let shared = AppIconManager()

    // MARK: - Icon Definitions

    enum AppIcon: String, CaseIterable, Identifiable {
        case `default` = "Default"
        case gradientShine = "AppIcon-Gradient"
        case hiFi = "AppIcon-HiFi"
        case monochrome = "AppIcon-Monochrome"
        case neon = "AppIcon-Neon"
        case outrun = "AppIcon-Outrun"
        case red = "AppIcon-Red"
        case retrowave = "AppIcon-Retro"
        // The file names are the other way round: AppIcon-White is white bars
        // on dark (reverse out), AppIcon-Reverse black bars on white.
        case reverseOut = "AppIcon-White"
        case white = "AppIcon-Reverse"
        case wordmarkWhite = "AppIcon-WordmarkWhite"
        case wordmark = "AppIcon-Wordmark"

        var id: String { rawValue }

        /// Display name shown in UI
        var displayName: String {
            switch self {
            case .default: return String(localized: "Default", comment: "App icon name")
            case .gradientShine: return String(localized: "Gradient Shine", comment: "App icon name")
            case .hiFi: return String(localized: "Hi-Fi", comment: "App icon name")
            case .monochrome: return String(localized: "Monochrome", comment: "App icon name")
            case .neon: return String(localized: "Neon", comment: "App icon name")
            case .outrun: return String(localized: "Outrun", comment: "App icon name") // Retro wave! 🌆
            case .red: return String(localized: "Red", comment: "App icon name")
            case .retrowave: return String(localized: "Retrowave", comment: "App icon name") // Retro wave! 🎵
            case .reverseOut: return String(localized: "Reverse Out", comment: "App icon name")
            case .white: return String(localized: "White", comment: "App icon name")
            case .wordmarkWhite: return String(localized: "Wordmark White", comment: "App icon name")
            case .wordmark: return String(localized: "Wordmark", comment: "App icon name")
            }
        }

        /// Description for the icon
        var description: String {
            switch self {
            case .default: return String(localized: "Classic LyrPlay icon")
            case .gradientShine: return String(localized: "Glossy gradient design")
            case .hiFi: return String(localized: "Audiophile inspired")
            case .monochrome: return String(localized: "Minimalist single color")
            case .neon: return String(localized: "Vibrant neon glow")
            case .outrun: return String(localized: "80s synthwave aesthetic")
            case .red: return String(localized: "Bold red theme")
            case .retrowave: return String(localized: "Retro wave fantasy")
            case .reverseOut: return String(localized: "Dark mode optimized")
            case .white: return String(localized: "Clean white design")
            case .wordmarkWhite: return String(localized: "White with LyrPlay text")
            case .wordmark: return String(localized: "Full wordmark logo")
            }
        }

        /// Preview image name (matches asset catalog name)
        var previewImageName: String {
            rawValue == "Default" ? "AppIconPreview" : "\(rawValue)Preview"
        }

        /// Value to pass to UIApplication.setAlternateIconName()
        var alternateIconName: String? {
            self == .default ? nil : rawValue
        }
    }

    // MARK: - Published State

    @Published private(set) var currentIcon: AppIcon = .default

    // MARK: - Properties

    private let logger = OSLog(subsystem: "com.lmsstream", category: "AppIconManager")
    private let selectedIconKey = "lyrplay_selected_app_icon"

    // MARK: - Initialization

    private init() {
        loadSelectedIcon()
    }

    // MARK: - Current Icon

    /// Get the currently active app icon
    private func loadSelectedIcon() {
        if let iconName = UIApplication.shared.alternateIconName {
            currentIcon = AppIcon.allCases.first { $0.rawValue == iconName } ?? .default
        } else {
            currentIcon = .default
        }

        os_log(.debug, log: logger, "📱 Current icon: %{public}s", currentIcon.rawValue)
    }

    // MARK: - Icon Switching

    /// Switch to a different app icon
    /// - Parameter icon: The icon to switch to
    /// - Throws: Error if icon switching fails or IAP not purchased
    func setIcon(_ icon: AppIcon) async throws {
        // Check if Icon Pack is unlocked (except for default icon)
        let hasIconPack = await PurchaseManager.shared.hasIconPack
        if icon != .default && !hasIconPack {
            os_log(.error, log: logger, "🔒 Icon Pack not purchased - cannot switch to %{public}s", icon.rawValue)
            throw AppIconError.iconPackNotPurchased
        }

        // Check if alternate icons are supported
        guard UIApplication.shared.supportsAlternateIcons else {
            os_log(.error, log: logger, "❌ Alternate icons not supported on this device")
            throw AppIconError.notSupported
        }

        // Switch icon
        do {
            try await UIApplication.shared.setAlternateIconName(icon.alternateIconName)

            // Update current icon
            await MainActor.run {
                self.currentIcon = icon
            }

            // Persist selection
            UserDefaults.standard.set(icon.rawValue, forKey: selectedIconKey)

            os_log(.info, log: logger, "✅ Switched to icon: %{public}s", icon.rawValue)

        } catch {
            os_log(.error, log: logger, "❌ Failed to switch icon: %{public}s", error.localizedDescription)
            throw AppIconError.switchFailed(error)
        }
    }

    /// Restore previously selected icon (call on app launch after purchase restore)
    func restoreSelectedIcon() async {
        let hasIconPack = await PurchaseManager.shared.hasIconPack
        guard hasIconPack else {
            os_log(.debug, log: logger, "ℹ️ Icon Pack not purchased - staying on default")
            return
        }

        if let savedIconRawValue = UserDefaults.standard.string(forKey: selectedIconKey),
           let savedIcon = AppIcon.allCases.first(where: { $0.rawValue == savedIconRawValue }),
           savedIcon != currentIcon {

            do {
                try await setIcon(savedIcon)
                os_log(.info, log: logger, "🔄 Restored icon: %{public}s", savedIcon.rawValue)
            } catch {
                os_log(.error, log: logger, "❌ Failed to restore icon: %{public}s", error.localizedDescription)
            }
        }
    }
}

// MARK: - Errors

enum AppIconError: LocalizedError {
    case iconPackNotPurchased
    case notSupported
    case switchFailed(Error)

    var errorDescription: String? {
        switch self {
        case .iconPackNotPurchased:
            return String(localized: "Icon Pack not purchased. Unlock premium icons for $2.99 to customize your app icon.")
        case .notSupported:
            return String(localized: "Alternate app icons are not supported on this device.")
        case .switchFailed(let error):
            return String(localized: "Failed to switch app icon: \(error.localizedDescription)")
        }
    }
}
