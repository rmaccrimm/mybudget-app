import AppKit
import SwiftUI

/// The app's appearance, chosen in Settings: follow the system, or always
/// light or dark.
enum Appearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    /// The user defaults key that stores the choice.
    static let key = "Appearance"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// The saved choice, or `.system` if there isn't one.
    static func saved(in defaults: UserDefaults = .standard) -> Appearance {
        defaults.string(forKey: key).flatMap(Appearance.init(rawValue:)) ?? .system
    }

    /// Applies the choice to every window, sheet, popover and menu. Unlike
    /// SwiftUI's `preferredColorScheme`, going back to `.system` takes
    /// effect without a relaunch.
    @MainActor func apply() {
        NSApp.appearance = switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// The Settings window (⌘,).
struct SettingsView: View {
    @AppStorage(Appearance.key) private var appearance: Appearance = .system

    var body: some View {
        Form {
            Picker("Appearance:", selection: $appearance) {
                ForEach(Appearance.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.radioGroup)
        }
        .padding(20)
        .frame(width: 320)
        .onChange(of: appearance) { appearance.apply() }
    }
}
