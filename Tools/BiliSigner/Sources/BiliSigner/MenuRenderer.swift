import AppKit
import BiliSignerCore

/// The entry a menu item was made from: read back when the item is clicked, and compared with the new entry when
/// the menu is drawn again.
final class EntryBox: NSObject {
    let entry: MenuEntry

    init(_ entry: MenuEntry) { self.entry = entry }
}

/// Draws `MenuModel`'s entries as menu items, and the status item's image.
@MainActor
enum MenuRenderer {
    /// Makes `menu` show `entries`; items that act send `action` to `target`, and carry their entry in an `EntryBox`
    /// as their represented object.
    ///
    /// While the lines stay of the same kinds, only the items whose entry changed are touched: a menu that is open
    /// does not flicker, and the submenu the pointer is in stays open. Otherwise all items are made anew.
    static func show(_ entries: [MenuEntry], in menu: NSMenu, target: AnyObject, action: Selector) {
        let items = menu.items
        let shown = items.map { ($0.representedObject as? EntryBox)?.entry }
        let sameLayout = shown.count == entries.count
            && zip(shown, entries).allSatisfy { old, new in old.map { sameKind($0, new) } ?? false }
        if sameLayout {
            for (index, entry) in entries.enumerated() where shown[index] != entry {
                configure(items[index], entry, target: target, action: action)
            }
            return
        }
        menu.removeAllItems()
        for entry in entries {
            let item: NSMenuItem
            if case .separator = entry.kind {
                item = .separator()
            } else {
                item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
            }
            configure(item, entry, target: target, action: action)
            menu.addItem(item)
        }
    }

    private static func sameKind(_ old: MenuEntry, _ new: MenuEntry) -> Bool {
        switch (old.kind, new.kind) {
        case (.info, .info), (.warning, .warning), (.action, .action), (.toggle, .toggle), (.submenu, .submenu),
             (.separator, .separator):
            return true
        default:
            return false
        }
    }

    private static func configure(_ item: NSMenuItem, _ entry: MenuEntry, target: AnyObject, action: Selector) {
        item.representedObject = EntryBox(entry)
        if case .separator = entry.kind { return }
        // An item is only ever drawn again as the kind it already is, so what one kind sets (the target and action of
        // a line that acts, and the action AppKit itself gives a line with a submenu) never has to be taken back.
        item.title = entry.title
        item.attributedTitle = nil
        item.state = .off
        item.isEnabled = entry.enabled
        switch entry.kind {
        case .info:
            item.isEnabled = false
        case .warning:
            // A line to read, like the others, but in the colour of ordinary text and a little heavier, so that it
            // stands out from the grey lines around it in a light menu and in a dark one.
            item.isEnabled = false
            let size = NSFont.menuFont(ofSize: 0).pointSize
            item.attributedTitle = NSAttributedString(string: entry.title, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium),
                .foregroundColor: NSColor.labelColor,
            ])
        case .action:
            item.target = target
            item.action = action
        case .toggle(_, let on):
            item.target = target
            item.action = action
            item.state = on ? .on : .off
        case .submenu(let children):
            let submenu: NSMenu
            if let existing = item.submenu {
                submenu = existing
            } else {
                submenu = NSMenu(title: entry.title)
                submenu.autoenablesItems = false
                item.submenu = submenu
            }
            show(children, in: submenu, target: target, action: action)
        case .separator:
            break
        }
    }

    /// The status item's picture: a template image, so the menu bar colours it.
    static func image(for icon: StatusIcon) -> NSImage? {
        let symbol: String
        let description: String
        switch icon {
        case .normal:
            symbol = "checkmark.seal"
            description = Program.displayName
        case .working:
            symbol = "arrow.triangle.2.circlepath"
            description = Program.displayName + "：正在工作"
        case .attention:
            symbol = "exclamationmark.triangle"
            description = Program.displayName + "：需要你处理"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
        image?.isTemplate = true
        return image
    }
}
