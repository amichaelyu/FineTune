// FineTune/Models/DisplayableApp.swift
import AppKit
import UniformTypeIdentifiers

/// Represents an app that can be displayed in the UI, either active (currently playing audio)
/// or pinned but inactive (not currently running or producing audio).
enum DisplayableApp: Identifiable {
    case active(AudioApp)
    case pinnedInactive(PinnedAppInfo)

    var id: String {
        switch self {
        case .active(let app):
            return app.persistenceIdentifier
        case .pinnedInactive(let info):
            return info.persistenceIdentifier
        }
    }

    /// Whether this represents a pinned-but-inactive app.
    /// Note: Active apps may also be pinned - check the pinned list directly for that case.
    var isPinnedInactive: Bool {
        switch self {
        case .active:
            return false
        case .pinnedInactive:
            return true
        }
    }

    var isActive: Bool {
        switch self {
        case .active:
            return true
        case .pinnedInactive:
            return false
        }
    }

    var displayName: String {
        switch self {
        case .active(let app):
            return app.name
        case .pinnedInactive(let info):
            return info.displayName
        }
    }

    var icon: NSImage {
        switch self {
        case .active(let app):
            return app.icon
        case .pinnedInactive(let info):
            return Self.loadIcon(bundleID: info.bundleID)
        }
    }

    /// Loads the app icon from a bundle ID, or returns a generic placeholder.
    /// Cached: views call this from `body` for every pinned-inactive and ignored app,
    /// and each miss is a LaunchServices lookup plus an icon fetch.
    static func loadIcon(bundleID: String?) -> NSImage {
        let key = (bundleID ?? "") as NSString
        if let cached = iconCache.object(forKey: key) { return cached }
        if let bundleID,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            iconCache.setObject(icon, forKey: key)
            return icon
        }
        // Not installed (or no bundle ID): generic icon. Don't cache it under a real
        // bundle ID so the real icon shows up once the app is installed.
        let generic = NSWorkspace.shared.icon(for: .applicationBundle)
        if bundleID == nil { iconCache.setObject(generic, forKey: key) }
        return generic
    }

    /// NSCache is thread-safe and evicts under memory pressure.
    private nonisolated(unsafe) static let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()
}
