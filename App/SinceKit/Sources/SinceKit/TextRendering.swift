import Foundation

/// Register before creating any window; preserve an explicit user preference.
public enum TextRendering {
    public static func configure(defaults: UserDefaults = .standard) {
        defaults.register(defaults: ["AppleFontSmoothing": 0])
    }
}
