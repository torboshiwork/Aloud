import AppKit

/// Plain AppKit entry point. A SwiftUI `App` must declare a scene, and the empty `Settings`
/// scene it used here opened as a blank "Aloud Settings" window when launched from Finder.
@main
enum Aloud {
    private static let delegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.mainMenu = mainMenu()
        app.run()
    }

    /// Never on screen in menu-bar mode, but ⌘V and friends reach text fields through it:
    /// without it the API key can't be pasted into Settings.
    private static func mainMenu() -> NSMenu {
        func menu(_ title: String, _ items: [(String, Selector, String)]) -> NSMenuItem {
            let submenu = NSMenu(title: title)
            for (name, action, key) in items { submenu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            let parent = NSMenuItem()
            parent.submenu = submenu
            return parent
        }
        let main = NSMenu()
        main.addItem(menu("Aloud", [("Quit Aloud", #selector(NSApplication.terminate(_:)), "q")]))
        main.addItem(menu("File", [("Close", #selector(NSWindow.performClose(_:)), "w")]))
        main.addItem(menu("Edit", [
            ("Undo", Selector(("undo:")), "z"),
            ("Redo", Selector(("redo:")), "Z"),
            ("Cut", #selector(NSText.cut(_:)), "x"),
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]))
        return main
    }
}
