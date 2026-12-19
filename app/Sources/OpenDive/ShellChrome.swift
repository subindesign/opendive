import Foundation

/// SH-5: the right-click status menu as data, so its order, dynamic update
/// title/enabled state and the rollback entry are testable. The update item
/// mirrors `UpdateController.phase`; a rollback item appears only while a
/// rollback is staged; Settings… (⌘,) and Quit follow.
enum ShellMenu {
    struct Item: Equatable {
        enum Kind: Equatable {
            case update, rollback, show, history, report, onboarding, settings, quit, separator
        }
        let kind: Kind
        let title: String
        let enabled: Bool
    }

    static func statusMenu(
        updateTitle: String, updateEnabled: Bool, rollbackTitle: String?,
        includeExtras: Bool = true
    ) -> [Item] {
        var items: [Item] = [
            Item(kind: .update, title: updateTitle, enabled: updateEnabled)
        ]
        if let rollbackTitle {
            items.append(Item(kind: .rollback, title: rollbackTitle, enabled: true))
        }
        items.append(Item(kind: .separator, title: "", enabled: false))
        if includeExtras {
            items.append(Item(kind: .show, title: "Show OpenDive", enabled: true))
            items.append(Item(kind: .history, title: "History…", enabled: true))
            items.append(Item(kind: .report, title: "Diagnostic Report…", enabled: true))
            items.append(Item(kind: .onboarding, title: "Run Onboarding Again…", enabled: true))
            items.append(Item(kind: .separator, title: "", enabled: false))
        }
        items.append(Item(kind: .settings, title: "Settings…", enabled: true))
        items.append(Item(kind: .quit, title: "Quit OpenDive", enabled: true))
        return items
    }
}

/// SH-8: the fixed hidden-titlebar windows AppDelegate builds (onboarding
/// 720×700, Settings 700×520, History 780×520). The spec carries the size and
/// frame-autosave name so the shell can be pinned by tests.
enum ShellWindow {
    struct Spec: Equatable {
        let width: CGFloat
        let height: CGFloat
        let autosaveName: String
        let hiddenTitlebar: Bool

        var size: NSSize { NSSize(width: width, height: height) }
    }

    static let onboarding = Spec(
        width: 720, height: 700, autosaveName: "OpenDiveOnboardingFrame", hiddenTitlebar: true)
    static let settings = Spec(
        width: 700, height: 520, autosaveName: "OpenDiveSettingsFrame", hiddenTitlebar: true)
    static let history = Spec(
        width: 780, height: 520, autosaveName: "OpenDiveHistoryFrame", hiddenTitlebar: true)

    static let fixed: [Spec] = [onboarding, settings, history]
}
