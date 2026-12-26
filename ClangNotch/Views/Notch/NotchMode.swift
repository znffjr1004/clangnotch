import SwiftUI

enum NotchMode: String, CaseIterable, Identifiable {
    case ai, clipboard, volume, sidecar, keyboardLock, battery, speed, tray

    var id: String { rawValue }

    var expandedSize: CGSize { [.ai, .clipboard, .tray].contains(self) ? sessionDetailNotchSize : openNotchSize }

    var label: String {
        switch self {
        case .ai:           return "Agents"
        case .clipboard:    return "Clipboard"
        case .volume:       return "Volume"
        case .sidecar:      return "Sidecar"
        case .keyboardLock: return "Keyboard"
        case .battery:      return "Battery"
        case .speed:        return "Network"
        case .tray:         return "Tray"
        }
    }

    static func order(from stored: String) -> [NotchMode] {
        let saved = stored.split(separator: ",").compactMap { NotchMode(rawValue: String($0)) }
        return saved + allCases.filter { !saved.contains($0) }
    }

    /// Kept behind the bar's ⋯. Agents always has its tab, and so has the unlock control while the
    /// keyboard is blocked.
    static func hidden(from stored: String, keyboardLocked: Bool = false) -> Set<NotchMode> {
        Set(stored.split(separator: ",").compactMap { NotchMode(rawValue: String($0)) })
            .subtracting(keyboardLocked ? [.ai, .keyboardLock] : [.ai])
    }

    /// The bar's tabs: the hidden ones come last, while ⋯ is open. The one on screen always has its tab.
    static func bar(_ modes: [NotchMode], hidden: Set<NotchMode>, open: Bool, active: NotchMode) -> [NotchMode] {
        modes.filter { !hidden.contains($0) } + modes.filter { hidden.contains($0) && (open || $0 == active) }
    }
}
