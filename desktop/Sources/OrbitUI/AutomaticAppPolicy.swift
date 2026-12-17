extension CommandApp {
    /// A terminal may expose command history and output as ordinary AX text.
    /// Match known bundle IDs before window lookup, never a title or a localized app name.
    nonisolated static func requiresExplicitSelection(_ bundle: String) -> Bool {
        switch bundle.lowercased() {
        case "com.apple.terminal", "com.googlecode.iterm2", "net.sourceforge.iterm",
            "com.mitchellh.ghostty", "com.github.wez.wezterm", "net.kovidgoyal.kitty",
            "org.alacritty", "io.alacritty", "dev.warp.warp-stable", "dev.warp.warp-preview",
            "co.zeit.hyper", "org.tabby", "com.github.eugeny.tabby", "com.cmuxterm.app":
            true
        default: false
        }
    }
}
