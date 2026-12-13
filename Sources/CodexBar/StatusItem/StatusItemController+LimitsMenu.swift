import AppKit
import CodexBarCore

extension StatusItemController {
    static let limitsSubmenuID = "limitsSubmenu"

    /// Shown only next to a visible Limit Reset Credits section, since the options act on those credits.
    @discardableResult
    func addLimitsMenuItemIfNeeded(to menu: NSMenu, provider: UsageProvider) -> Bool {
        guard SettingsStore.resetCreditProviders.contains(provider),
              self.store.menuCardModel(for: provider).limitResetCredits != nil
        else { return false }

        let submenu = NSMenu(title: L("limits_menu_title"))
        submenu.autoenablesItems = false
        for option in ResetCreditOption.allCases {
            let child = NSMenuItem(
                title: option.title,
                action: #selector(self.toggleResetCreditOption(_:)),
                keyEquivalent: "")
            child.target = self
            child.toolTip = option.subtitle
            child.state = self.settings.isResetCreditOptionEnabled(option, for: provider) ? .on : .off
            child.representedObject = [option.rawValue, provider.rawValue]
            submenu.addItem(child)
        }

        let item = NSMenuItem(title: L("limits_menu_title"), action: nil, keyEquivalent: "")
        item.representedObject = Self.limitsSubmenuID
        item.submenu = submenu
        menu.addItem(item)
        return true
    }

    @objc func toggleResetCreditOption(_ sender: NSMenuItem) {
        guard let represented = sender.representedObject as? [String], represented.count == 2,
              let option = ResetCreditOption(rawValue: represented[0]),
              let provider = UsageProvider(rawValue: represented[1])
        else { return }
        let enabled = !self.settings.isResetCreditOptionEnabled(option, for: provider)
        self.store.setResetCreditOption(option, enabled: enabled, for: provider)
        sender.state = enabled ? .on : .off
    }
}
