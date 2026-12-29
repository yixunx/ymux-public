/// Built-in themes adapted from popular color schemes, plus originals. Their IDs are stable.
/// Each sets every role, its terminal palette and its own code colors.
///
/// Colors come from each scheme's official palette: Catppuccin's `palette.json`
/// (github.com/catppuccin/palette), Everforest's `autoload/everforest.vim` (github.com/sainnhe/everforest),
/// Flexoki's README (github.com/kepano/flexoki), Kanagawa's `colors.lua`, `themes.lua` and
/// `extras/ghostty` (github.com/rebelot/kanagawa.nvim), and Rosé Pine's `palette.lua`
/// (github.com/rose-pine/neovim) and Ghostty palettes (github.com/rose-pine/ghostty), and Solarized's
/// from ethanschoonover.com/solarized (added for #265).
/// Ayu Mirage uses `ayu-mirage.json` (github.com/ayu-theme/vscode-ayu); Gruvbox Material Light uses
/// the medium light backgrounds and mix colors in `autoload/gruvbox_material.vim` and the ANSI mapping
/// in `colors/gruvbox-material.vim` (github.com/sainnhe/gruvbox-material). Melange uses the two
/// `melange_*.json` palettes and `term/ghostty` colors (github.com/savq/melange-nvim).
/// VS Code Red uses `extensions/theme-red/themes/Red-color-theme.json` and the default dark terminal's
/// blue and cyan ANSI colors (github.com/microsoft/vscode).
/// In the themes added for #262, #265 and #465, a color that fails the contrast rules in the themes README
/// (text 7:1; warnings, errors and code comments 4.5:1; code and muted text 3:1; and on a light
/// theme, its ANSI colors 3:1) is darkened or lightened just enough, keeping its hue and saturation.
public extension WorkspaceTheme {
    /// Ayu Mirage's amber actions, orange Needs you, and blue-grey editor chrome.
    static let ayuMirage = Self(rawValue: "ayu-mirage", title: "Ayu Mirage", background: "242936", canvas: "242936", terminal: "242936", surface: "282e3b", raised: "2e3442", accent: "ffcc66", code: "1f2430", foreground: "e0dacc",
        terminalPalette: ["171b24", "f28273", "87d96c", "fcca60", "6acdff", "ddbbff", "93e2c8", "c7c7c7",
                          "727272", "f28779", "d5ff80", "ffcd66", "73d0ff", "dfbfff", "95e6cb", "ffffff"],
        roles: ["addedLine": "2f3d3e", "attention": "ffa659", "border": "171b24", "codeComment": "9ba5b2", "danger": "ff8383", "focus": "ffcc66", "link": "73d0ff", "mutedText": "7c899a", "needsYouBadge": "ffa659", "oldestNeedsYouBadge": "d9be98", "removedLine": "382e3c", "secondaryText": "d3e3fc", "selection": "2b3f58", "sidebar": "1f2430", "success": "87d96c", "unread": "f8e7ab", "text": "e0dacc", "working": "5ccfe6"],
        syntax: ["builtin": "95e6cb", "bullet": "5ccfe6", "constant": "dfbfff", "keyword": "ffa659", "string": "d5ff80", "tag": "f28779", "title": "ffcd66"])
    /// Catppuccin's light flavor: mantle for cards and the sidebar, crust for headers. Its text and
    /// accents are darkened just enough to read on the light base; mauve is the accent and marks unread.
    static let catppuccinLatte = Self(rawValue: "catppuccin-latte", title: "Catppuccin Latte", background: "eff1f5", canvas: "e6e9ef", terminal: "eff1f5", surface: "e6e9ef", raised: "dce0e8", accent: "8839ef", code: "e6e9ef", foreground: "404359",
        terminalPalette: ["5c5f77", "d20f39", "3f9e2a", "c27b19", "1e66f5", "e450bd", "179299", "6c6f85",
                          "7c7f93", "e64553", "3f9e2a", "c27b19", "1e97ac", "e450bd", "179299", "8c8fa1"],
        roles: ["addedLine": "dae7dd", "attention": "be4601", "border": "ccd0da", "codeComment": "5d6073", "danger": "d20f39", "focus": "7287fd", "link": "1761f5", "mutedText": "797c91", "needsYouBadge": "df8e1d", "oldestNeedsYouBadge": "ccd0da", "removedLine": "ecdae2", "secondaryText": "5c5f77", "selection": "dee2f6", "sidebar": "e6e9ef", "success": "3f9e2a", "text": "404359", "unread": "8839ef", "working": "1e66f5"],
        syntax: ["builtin": "c40e35", "bullet": "116c71", "constant": "aa3f01", "keyword": "7f2bee", "string": "2d701e", "tag": "0a54e8", "title": "0a54e8"])
    /// Catppuccin Latte on its surface0, with a cool grey workspace and mauve accent.
    static let catppuccinLatteDim = Self(rawValue: "catppuccin-latte-dim", title: "Catppuccin Latte Dim", background: "ccd0da", canvas: "c3c6d1", terminal: "ccd0da", surface: "d7dae5", raised: "bfc2cd", accent: "8839ef", code: "d4d8e2", foreground: "393b54",
        terminalPalette: ["5c5f77", "d20f39", "208500", "ad6000", "1e66f5", "b8489d", "008087", "6c6f85",
                          "6f7286", "dd283d", "158601", "ab6100", "3f66f6", "ba4799", "008089", "8c8fa1"],
        roles: ["addedLine": "bcd6bc", "attention": "784200", "border": "a9adb7", "codeComment": "52556c", "danger": "a40014", "focus": "1b63f1", "link": "0042d0", "mutedText": "626477", "needsYouBadge": "df8e1d", "oldestNeedsYouBadge": "a9a79f", "removedLine": "eac3c1", "secondaryText": "4c4e66", "selection": "e2dbf4", "sidebar": "c3c6d1", "success": "005e00", "text": "2f324a", "unread": "6f04cf", "working": "005770"],
        syntax: ["builtin": "b0001e", "bullet": "006068", "constant": "b00700", "keyword": "7518d7", "string": "006500", "tag": "0047d5", "title": "0047d5"])
    /// Catppuccin Frappé, mapped as Mocha is. Its base is lighter, so the selected row is a step
    /// darker than Mocha's and the text a step lighter, to keep 7:1.
    static let catppuccinFrappe = Self(rawValue: "catppuccin-frappe", title: "Catppuccin Frappé", background: "303446", canvas: "292c3c", terminal: "303446", surface: "373b4e", raised: "414559", accent: "ca9ee6", code: "292c3c", foreground: "c6d0f5",
        terminalPalette: ["51576d", "e78284", "a6d189", "e5c890", "8caaee", "f4b8e4", "81c8be", "a5adce",
                          "838ba7", "e78284", "a6d189", "e5c890", "8caaee", "f4b8e4", "81c8be", "b5bfe2"],
        roles: ["addedLine": "3c444d", "attention": "ef9f76", "border": "474c60", "codeComment": "a8b0d0", "danger": "e78284", "focus": "babbf1", "link": "85c1dc", "mutedText": "949cbb", "needsYouBadge": "ef9f76", "oldestNeedsYouBadge": "949cbb", "removedLine": "463d4d", "secondaryText": "a5adce", "selection": "3a3e51", "sidebar": "292c3c", "success": "a6d189", "text": "d5ddf8", "unread": "f2d5cf", "working": "8caaee"],
        syntax: ["builtin": "e78284", "bullet": "81c8be", "constant": "ef9f76", "keyword": "ca9ee6", "string": "a6d189", "tag": "8caaee", "title": "8caaee"])
    /// Catppuccin Macchiato, mapped as Mocha is, with the selected row a step darker to keep 7:1.
    static let catppuccinMacchiato = Self(rawValue: "catppuccin-macchiato", title: "Catppuccin Macchiato", background: "24273a", canvas: "1e2030", terminal: "24273a", surface: "2c2f43", raised: "363a4f", accent: "c6a0f6", code: "1e2030", foreground: "cad3f5",
        terminalPalette: ["494d64", "ed8796", "a6da95", "eed49f", "8aadf4", "f5bde6", "8bd5ca", "a5adcb",
                          "8087a2", "ed8796", "a6da95", "eed49f", "8aadf4", "f5bde6", "8bd5ca", "b8c0e0"],
        roles: ["addedLine": "313943", "attention": "f5a97f", "border": "3d4157", "codeComment": "9ca3bd", "danger": "ed8796", "focus": "b7bdf8", "link": "7dc4e4", "mutedText": "939ab7", "needsYouBadge": "f5a97f", "oldestNeedsYouBadge": "939ab7", "removedLine": "3c3345", "secondaryText": "a5adcb", "selection": "2f3247", "sidebar": "1e2030", "success": "a6da95", "text": "cad3f5", "unread": "f4dbd6", "working": "8aadf4"],
        syntax: ["builtin": "ed8796", "bullet": "8bd5ca", "constant": "f5a97f", "keyword": "c6a0f6", "string": "a6da95", "tag": "8aadf4", "title": "8aadf4"])
    /// Catppuccin Mocha with cool work in progress and warm colors kept for what needs you.
    static let catppuccinMocha = Self(rawValue: "catppuccin-mocha", title: "Catppuccin Mocha", background: "1e1e2e", canvas: "181825", terminal: "1e1e2e", surface: "262637", raised: "313244", accent: "cba6f7", code: "181825", foreground: "cdd6f4",
        terminalPalette: ["45475a", "f38ba8", "a6e3a1", "f9e2af", "89b4fa", "f5c2e7", "94e2d5", "a6adc8",
                          "7f849c", "f38ba8", "a6e3a1", "f9e2af", "89b4fa", "f5c2e7", "94e2d5", "bac2de"],
        roles: ["addedLine": "273331", "attention": "fab387", "border": "383a4d", "codeComment": "9399b2", "danger": "f38ba8", "focus": "b4befe", "link": "74c7ec", "mutedText": "7f849c", "needsYouBadge": "fab387", "oldestNeedsYouBadge": "9399b2", "removedLine": "382736", "secondaryText": "a6adc8", "selection": "3a3b50", "sidebar": "181825", "success": "a6e3a1", "text": "cdd6f4", "unread": "f5e0dc", "working": "89b4fa"],
        syntax: ["builtin": "f38ba8", "bullet": "94e2d5", "constant": "fab387", "keyword": "cba6f7", "string": "a6e3a1", "tag": "89b4fa", "title": "89b4fa"])
    /// Catppuccin Mocha (github.com/catppuccin/palette) on black, with lavender-grey surfaces and Subtext 1 for body text.
    static let catppuccinMochaBlack = Self(rawValue: "catppuccin-mocha-black", title: "Catppuccin Mocha Black", background: "000000", canvas: "000000", terminal: "000000", surface: "191827", raised: "20212f", accent: "cba6f7", code: "000000", foreground: "bac2de",
        terminalPalette: ["45475a", "f38ba8", "a6e3a1", "f9e2af", "89b4fa", "f5c2e7", "94e2d5", "a6adc8",
                          "7f849c", "f38ba8", "a6e3a1", "f9e2af", "89b4fa", "f5c2e7", "94e2d5", "bac2de"],
        roles: ["addedLine": "0f2715", "attention": "fab387", "border": "333443", "codeComment": "868ba3", "danger": "f38ba8", "focus": "b4befe", "link": "74c7ec", "mutedText": "7f849c", "needsYouBadge": "fab387", "oldestNeedsYouBadge": "a3877a", "removedLine": "38181b", "secondaryText": "9399b2", "selection": "2e2f44", "sidebar": "0f0f1c", "success": "a6e3a1", "text": "bac2de", "unread": "f5e0dc", "working": "89b4fa"],
        syntax: ["builtin": "f38ba8", "bullet": "94e2d5", "constant": "fab387", "keyword": "cba6f7", "string": "a6e3a1", "tag": "89b4fa", "title": "89b4fa"])
    /// Grey-green background and warm text, for long reading. Green marks progress, so the accent is purple.
    static let everforestDark = Self(rawValue: "everforest-dark", title: "Everforest Dark", background: "272e33", canvas: "272e33", terminal: "272e33", surface: "2e383c", raised: "343e42", accent: "d699b6", code: "232a2e", foreground: "e2d7bf",
        terminalPalette: ["343f44", "e67e80", "a7c080", "dbbc7f", "7fbbb3", "d699b6", "83c092", "d3c6aa",
                          "859289", "f08d8e", "b8cc98", "e5cd9e", "98cbc4", "e3b0c8", "9dcfa9", "e2d7bf"],
        roles: ["addedLine": "2d3831", "attention": "e6b57a", "border": "475258", "codeComment": "a6afa0", "danger": "f08d8e", "focus": "a9b9ad", "link": "8fc9c0", "mutedText": "9da9a0", "needsYouBadge": "e6b57a", "oldestNeedsYouBadge": "9b9486", "removedLine": "3b2d32", "secondaryText": "b6c0ad", "selection": "374145", "sidebar": "232a2e", "success": "a7c080", "text": "e2d7bf", "unread": "97b8dd", "working": "a7c080"],
        syntax: ["builtin": "a7c080", "bullet": "7fbbb3", "constant": "d699b6", "keyword": "e67e80", "string": "83c092", "tag": "e69875", "title": "a7c080"])
    /// Everforest (github.com/sainnhe/everforest) on black, with green-grey surfaces and blue-green for work in progress.
    static let everforestBlack = Self(rawValue: "everforest-black", title: "Everforest Black", background: "000000", canvas: "000000", terminal: "000000", surface: "101c1b", raised: "182423", accent: "d699b6", code: "000000", foreground: "d3c6aa",
        terminalPalette: ["343f44", "e67e80", "a7c080", "dbbc7f", "7fbbb3", "d699b6", "83c092", "d3c6aa",
                          "859289", "f08d8e", "b8cc98", "e5cd9e", "98cbc4", "e3b0c8", "9dcfa9", "e2d7bf"],
        roles: ["addedLine": "0f2715", "attention": "dbbc7f", "border": "293533", "codeComment": "8f9c93", "danger": "e67e80", "focus": "83c092", "link": "83c092", "mutedText": "859289", "needsYouBadge": "dbbc7f", "oldestNeedsYouBadge": "9b9486", "removedLine": "38181b", "secondaryText": "a6afa0", "selection": "213230", "sidebar": "071211", "success": "a7c080", "text": "d3c6aa", "unread": "97b8dd", "working": "7fbbb3"],
        syntax: ["builtin": "dbbc7f", "bullet": "7fbbb3", "constant": "d699b6", "keyword": "e67e80", "string": "83c092", "tag": "e69875", "title": "a7c080"])
    /// Everforest's medium light background and diff colors, with slightly darker ink for readability.
    /// A soft sage selection stands out against the sidebar where Everforest's bg_visual blends in.
    /// Green marks progress, so the accent is purple, as in Everforest Dark.
    static let everforestLight = Self(rawValue: "everforest-light", title: "Everforest Light", background: "fdf6e3", canvas: "fdf6e3", terminal: "fdf6e3", surface: "f4f0d9", raised: "efebd4", accent: "c92b97", code: "fffbef", foreground: "364045",
        terminalPalette: ["5c6a72", "f85552", "849701", "b98500", "3a94c5", "dd61b6", "339f76", "829181",
                          "849282", "f85552", "849701", "b98500", "3a94c5", "dd61b6", "339f76", "95a18e"],
        roles: ["addedLine": "f0f1d2", "attention": "b95309", "border": "e0dcc7", "codeComment": "5d695c", "danger": "e20d09", "focus": "3a94c5", "link": "2f78a0", "mutedText": "778776", "needsYouBadge": "dfa000", "oldestNeedsYouBadge": "bdc3af", "removedLine": "fde3da", "secondaryText": "4d5b62", "selection": "cfdcb9", "sidebar": "efebd4", "success": "849701", "text": "364045", "unread": "3a94c5", "working": "849701"],
        syntax: ["builtin": "257557", "bullet": "2b6f94", "constant": "ba288c", "keyword": "d10c08", "string": "257557", "tag": "ab4c08", "title": "616e01"])
    /// Everforest Light on the soft palette's dim background, with darker ink and accents.
    static let everforestLightDim = Self(rawValue: "everforest-light-dim", title: "Everforest Light Dim", background: "e5dfc5", canvas: "dcd5bd", terminal: "e5dfc5", surface: "f0e9d0", raised: "d8d1b9", accent: "c92b97", code: "eee7ce", foreground: "3d474d",
        terminalPalette: ["5c6a72", "e44141", "738600", "ad7100", "2885b5", "c652a3", "0c8f66", "738172",
                          "6b7a70", "e44141", "738600", "ad7100", "2885b5", "c652a3", "0c8f66", "939f91"],
        roles: ["addedLine": "cae5ca", "attention": "775300", "border": "c2bba3", "codeComment": "54626a", "danger": "b70016", "focus": "1f7faf", "link": "00618f", "mutedText": "657465", "needsYouBadge": "dfa000", "oldestNeedsYouBadge": "b9ae8c", "removedLine": "f9d2d0", "secondaryText": "4e5b63", "selection": "e7f2cc", "sidebar": "dcd5bd", "success": "006735", "text": "353f45", "unread": "793e9e", "working": "005f8d"],
        syntax: ["builtin": "006e47", "bullet": "006694", "constant": "a33183", "keyword": "bf1322", "string": "006e47", "tag": "ab3800", "title": "566700"])
    /// Everforest Light with an olive-grey workspace and a brighter code surface.
    static let everforestLightDimmer = Self(rawValue: "everforest-light-dimmer", title: "Everforest Light Dimmer", background: "d0cdb7", canvas: "c7c4ae", terminal: "d0cdb7", surface: "dbd7c1", raised: "c3bfa9", accent: "be1c8d", code: "d8d5be", foreground: "313c41",
        terminalPalette: ["5c6a72", "d43135", "677800", "9f6300", "1378a7", "b74496", "008159", "667465",
                          "65746a", "d43135", "677800", "9f6300", "1378a7", "b74496", "008159", "939f91"],
        roles: ["addedLine": "b8d2b8", "attention": "6a4600", "border": "adaa94", "codeComment": "48565d", "danger": "a00000", "focus": "0472a1", "link": "005583", "mutedText": "586758", "needsYouBadge": "dfa000", "oldestNeedsYouBadge": "b9ae8c", "removedLine": "e6bfbe", "secondaryText": "424f57", "selection": "d6e1bc", "sidebar": "c7c4ae", "success": "005a28", "text": "283238", "unread": "6d3191", "working": "00517e"],
        syntax: ["builtin": "00603a", "bullet": "005886", "constant": "952176", "keyword": "ac000f", "string": "00603a", "tag": "9d2a00", "title": "4b5a00"])
    /// Everforest Light on subdued olive paper, with deep grey ink for body text.
    static let everforestLightDusk = Self(rawValue: "everforest-light-dusk", title: "Everforest Light Dusk", background: "b9bea8", canvas: "afb59f", terminal: "b9bea8", surface: "c3c8b2", raised: "abb19b", accent: "af0080", code: "c0c6b0", foreground: "263035",
        terminalPalette: ["59676f", "c51e28", "5c6c00", "925700", "006b9a", "a93789", "00734c", "5a6859",
                          "59685e", "c51e28", "5c6c00", "925700", "006b9a", "a93789", "00734c", "939f91"],
        roles: ["addedLine": "a8c1a7", "attention": "5d3a00", "border": "969b86", "codeComment": "3d4a52", "danger": "8a0000", "focus": "006594", "link": "004875", "mutedText": "4d5b4d", "needsYouBadge": "dfa000", "oldestNeedsYouBadge": "b9ae8c", "removedLine": "d5afad", "secondaryText": "37444b", "selection": "c4d1b1", "sidebar": "afb59f", "success": "004d1c", "text": "1b252a", "unread": "612483", "working": "004571"],
        syntax: ["builtin": "00542f", "bullet": "004c79", "constant": "870f6a", "keyword": "970000", "string": "00542f", "tag": "8f1b00", "title": "404e00"])
    /// Flexoki's dark mode: its 950 base, black for the canvas, sidebar and code, its UI greys for cards
    /// and its 400 accents, with the 300 ones for errors and links.
    static let flexokiDark = Self(rawValue: "flexoki-dark", title: "Flexoki Dark", background: "1c1b1a", canvas: "100f0f", terminal: "1c1b1a", surface: "282726", raised: "343331", accent: "3aa99f", code: "100f0f", foreground: "cecdc3",
        terminalPalette: ["403e3c", "d14d41", "879a39", "d0a215", "4385be", "ce5d97", "3aa99f", "b7b5ac",
                          "6f6e69", "e8705f", "a0af54", "dfb431", "66a0c8", "e47da8", "5abdac", "dad8ce"],
        roles: ["addedLine": "292a1e", "attention": "d0a215", "border": "343331", "codeComment": "93928d", "danger": "e8705f", "focus": "4385be", "link": "66a0c8", "mutedText": "878580", "needsYouBadge": "d0a215", "oldestNeedsYouBadge": "6f6e69", "removedLine": "32211f", "secondaryText": "b7b5ac", "selection": "343331", "sidebar": "100f0f", "success": "879a39", "text": "cecdc3", "unread": "ce5d97", "working": "4385be"],
        syntax: ["builtin": "d36fa2", "bullet": "d0a215", "constant": "9387cc", "keyword": "879a39", "string": "3aa99f", "tag": "5c95c7", "title": "db7330"])
    /// Ink on paper. The background is a step darker than Flexoki's paper, which the cards use, to cut glare.
    static let flexokiLight = Self(rawValue: "flexoki-light", title: "Flexoki Light", background: "f2f0e5", canvas: "e6e4d9", terminal: "f7f5ea", surface: "fffcf0", raised: "e6e4d9", accent: "1c6c66", code: "f8f6eb", foreground: "282726",
        terminalPalette: ["282726", "af3029", "536907", "8e6b01", "205ea6", "a02f6f", "1c6c66", "6f6e69",
                          "878580", "c03e35", "66800b", "ad8301", "3171b2", "b74583", "24837b", "878580"],
        roles: ["addedLine": "edefd8", "attention": "8a6500", "border": "cecdc3", "codeComment": "63625d", "danger": "af3029", "focus": "205ea6", "link": "1a4f8c", "mutedText": "6f6e69", "needsYouBadge": "d0a215", "oldestNeedsYouBadge": "c4c2b6", "removedLine": "fbe9e0", "secondaryText": "575653", "selection": "d6d3c5", "sidebar": "e6e4d9", "success": "536907", "text": "282726", "unread": "a02f6f", "working": "3171b2"],
        syntax: ["builtin": "a02f6f", "bullet": "8e6b01", "constant": "5e409d", "keyword": "536907", "string": "1f766f", "tag": "205ea6", "title": "b04c12"])
    /// Flexoki on its base-200 paper grey, with ink and accents from the palette.
    static let flexokiLightDim = Self(rawValue: "flexoki-light-dim", title: "Flexoki Light Dim", background: "cecdc3", canvas: "c5c4ba", terminal: "cecdc3", surface: "d8d7ce", raised: "c1bfb6", accent: "08746c", code: "d6d5cb", foreground: "282726",
        terminalPalette: ["282726", "af3029", "607a00", "936a00", "205ea6", "a02f6f", "1d7e76", "6f6e69",
                          "575653", "c03e35", "607a00", "936a00", "205ea6", "a02f6f", "1d7e76", "878580"],
        roles: ["addedLine": "b9d2b8", "attention": "6b4500", "border": "abaaa0", "codeComment": "555451", "danger": "991715", "focus": "205ea6", "link": "0f5097", "mutedText": "64635e", "needsYouBadge": "d0a215", "oldestNeedsYouBadge": "aca793", "removedLine": "e7c0be", "secondaryText": "4e4d4a", "selection": "c9e1de", "sidebar": "c5c4ba", "success": "2f5700", "text": "282726", "unread": "593b97", "working": "005750"],
        syntax: ["builtin": "972668", "bullet": "744c00", "constant": "5e409d", "keyword": "455c00", "string": "005f58", "tag": "14549b", "title": "983100"])
    /// Gruvbox Material's medium light parchment and mix palette, with burnt-orange actions.
    static let gruvboxMaterialLight = Self(rawValue: "gruvbox-material-light", title: "Gruvbox Material Light", background: "fbf1c7", canvas: "f4e8be", terminal: "fbf1c7", surface: "f4e8be", raised: "f2e5bc", accent: "b94c07", code: "fbf1c7", foreground: "514036",
        terminalPalette: ["514036", "af2528", "72761e", "b4730e", "266b79", "924f79", "477a5b", "a78644",
                          "514036", "af2528", "72761e", "b4730e", "266b79", "924f79", "477a5b", "a78644"],
        roles: ["addedLine": "e6eabc", "attention": "7d500a", "border": "ddccab", "codeComment": "706357", "danger": "ab2427", "focus": "b94c07", "link": "23616e", "mutedText": "807265", "needsYouBadge": "e9b143", "oldestNeedsYouBadge": "ddccab", "removedLine": "f9e0bb", "secondaryText": "62574f", "selection": "f4cc5f", "sidebar": "f2e5bc", "success": "72761e", "unread": "924f79", "text": "4a3a31", "working": "266b79"],
        syntax: ["builtin": "6f721d", "bullet": "46785a", "constant": "924f79", "keyword": "af2528", "string": "6f721d", "tag": "b94c07", "title": "266b79"])
    /// Ink: nearly all grey on a warm near-black, with vivid color only on what needs you.
    static let kanagawaDragon = Self(rawValue: "kanagawa-dragon", title: "Kanagawa Dragon", background: "181616", canvas: "12120f", terminal: "181616", surface: "1f1d1c", raised: "282727", accent: "c4b28a", code: "12120f", foreground: "c5c9c5",
        terminalPalette: ["0d0c0c", "c4746e", "8a9a7b", "c4b28a", "8ba4b0", "a292a3", "8ea4a2", "c8c093",
                          "a6a69c", "e46876", "87a987", "e6c384", "7fb4ca", "938aa9", "7aa89f", "c5c9c5"],
        roles: ["addedLine": "2b3328", "attention": "ff9e3b", "border": "2f2d2b", "codeComment": "9e9b93", "danger": "e46876", "focus": "8ba4b0", "link": "7fb4ca", "mutedText": "7a8382", "needsYouBadge": "ff9e3b", "oldestNeedsYouBadge": "a89e8e", "removedLine": "2f2021", "secondaryText": "a6a69c", "selection": "2e2d2b", "sidebar": "12120f", "success": "87a987", "text": "c5c9c5", "unread": "dcd7ba", "working": "7e9cd8"],
        syntax: ["builtin": "8ea4a2", "bullet": "c4b28a", "constant": "b6927b", "keyword": "a292a3", "string": "8a9a7b", "tag": "c4746e", "title": "8ba4b0"])
    /// Kanagawa Dragon (github.com/rebelot/kanagawa.nvim) on Dragon's deepest ink, with warmer raised surfaces.
    static let kanagawaDragonBlack = Self(rawValue: "kanagawa-dragon-black", title: "Kanagawa Dragon Black", background: "0d0c0c", canvas: "0d0c0c", terminal: "0d0c0c", surface: "1e1b19", raised: "272522", accent: "c4b28a", code: "000000", foreground: "c5c9c5",
        terminalPalette: ["282727", "c4746e", "8a9a7b", "c4b28a", "8ba4b0", "a292a3", "8ea4a2", "c8c093",
                          "a6a69c", "e46876", "87a987", "e6c384", "7fb4ca", "938aa9", "7aa89f", "c5c9c5"],
        roles: ["addedLine": "142618", "attention": "ff9e3b", "border": "383432", "codeComment": "918f87", "danger": "e46876", "focus": "8ba4b0", "link": "7fb4ca", "mutedText": "828a89", "needsYouBadge": "ff9e3b", "oldestNeedsYouBadge": "a08a70", "removedLine": "341b1d", "secondaryText": "a6a69c", "selection": "34302c", "sidebar": "1a1815", "success": "87a987", "text": "c5c9c5", "unread": "dcd7ba", "working": "7e9cd8"],
        syntax: ["builtin": "8ea4a2", "bullet": "c4b28a", "constant": "b6927b", "keyword": "a292a3", "string": "8a9a7b", "tag": "c4746e", "title": "8ba4b0"])
    /// Blue-black ink with cream text, for long reviews.
    static let kanagawaWave = Self(rawValue: "kanagawa-wave", title: "Kanagawa Wave", background: "1f1f28", canvas: "1f1f28", terminal: "1f1f28", surface: "252530", raised: "2b2b37", accent: "7e9cd8", code: "1a1a22", foreground: "dcd7ba",
        terminalPalette: ["16161d", "e46876", "98bb6c", "e6c384", "7e9cd8", "b8a1d5", "7fb4ca", "dcd7ba",
                          "99988b", "ff8588", "b2ce91", "edd3a5", "a1b6e2", "c9b8df", "a0c8d8", "e8e3cb"],
        roles: ["addedLine": "293329", "attention": "e6c384", "border": "41414e", "codeComment": "a5a397", "danger": "e46876", "focus": "9cabca", "link": "7fb4ca", "mutedText": "9a988b", "needsYouBadge": "e6c384", "oldestNeedsYouBadge": "999287", "removedLine": "39262d", "secondaryText": "bdb89d", "selection": "2d3f52", "sidebar": "181820", "success": "98bb6c", "text": "dcd7ba", "unread": "b8a1d5", "working": "98bb6c"],
        syntax: ["builtin": "e6c384", "bullet": "7fb4ca", "constant": "d27e99", "keyword": "957fb8", "string": "98bb6c", "tag": "7aa89f", "title": "7e9cd8"])
    /// Kanagawa's light theme: ink on warm paper, with its ink and colors darkened enough to read as text.
    static let kanagawaLotus = Self(rawValue: "kanagawa-lotus", title: "Kanagawa Lotus", background: "f2ecbc", canvas: "f2ecbc", terminal: "f2ecbc", surface: "e5ddb0", raised: "d5cea3", accent: "4d699b", code: "e5ddb0", foreground: "3c3c47",
        terminalPalette: ["1f1f28", "c84053", "6f894e", "77713f", "4d699b", "b35b79", "597b75", "545464",
                          "88877d", "d7474b", "6d8f5e", "836f4a", "598aba", "624c83", "5e857a", "43436c"],
        roles: ["addedLine": "d7dfb6", "attention": "a15600", "border": "d5cea3", "codeComment": "5c5a4f", "danger": "bf374a", "focus": "6693bf", "link": "3e7081", "mutedText": "716e61", "needsYouBadge": "e98a00", "oldestNeedsYouBadge": "c9cbd1", "removedLine": "e8d0ac", "secondaryText": "545464", "selection": "d9d8c9", "sidebar": "dcd5ac", "success": "6f894e", "text": "3c3c47", "unread": "624c83", "working": "6f894e"],
        syntax: ["builtin": "615c34", "bullet": "366170", "constant": "8f425c", "keyword": "624c83", "string": "4e6037", "tag": "46605c", "title": "435b87"])
    /// Melange's warm charcoal and copper, with golden Needs you and misty blue links.
    static let melangeDark = Self(rawValue: "melange-dark", title: "Melange Dark", background: "292522", canvas: "292522", terminal: "292522", surface: "34302c", raised: "403a36", accent: "e49b5d", code: "292522", foreground: "ece1d7",
        terminalPalette: ["34302c", "bd8183", "78997a", "e49b5d", "7f91b2", "b380b0", "7b9695", "c1a78e",
                          "867462", "d47766", "85b695", "ebc06d", "a3a9ce", "cf9bc2", "89b3b6", "ece1d7"],
        roles: ["addedLine": "233524", "attention": "ebc06d", "border": "403a36", "codeComment": "a79786", "danger": "dc9284", "focus": "e49b5d", "link": "a3a9ce", "mutedText": "95826e", "needsYouBadge": "ebc06d", "oldestNeedsYouBadge": "c1a78e", "removedLine": "462b2b", "secondaryText": "c1a78e", "selection": "403a36", "sidebar": "292522", "success": "85b695", "unread": "cf9bc2", "text": "ece1d7", "working": "89b3b6"],
        syntax: ["builtin": "89b3b6", "bullet": "89b3b6", "constant": "cf9bc2", "keyword": "e49b5d", "string": "85b695", "tag": "d47766", "title": "a3a9ce"])
    /// Melange's warm panel colors with terracotta actions and a dusty rose selection.
    static let melangeLight = Self(rawValue: "melange-light", title: "Melange Light", background: "f3ece7", canvas: "f1eae5", terminal: "f1f1f1", surface: "e9e1db", raised: "d9d3ce", accent: "b65900", code: "f1f1f1", foreground: "54433a",
        terminalPalette: ["a5856d", "c47384", "68966c", "bc5c00", "718cba", "ba71b7", "6d9292", "7d6658",
                          "a58472", "bf0021", "3a684a", "a06d00", "465aa4", "904180", "3d6568", "54433a"],
        roles: ["addedLine": "d0e9d1", "attention": "765100", "border": "d9d3ce", "codeComment": "7b5f4f", "danger": "b3001f", "focus": "b65900", "link": "415498", "mutedText": "8c6c59", "needsYouBadge": "cca478", "oldestNeedsYouBadge": "d9d3ce", "removedLine": "f1dedf", "secondaryText": "675449", "selection": "e7c6c8", "sidebar": "e9e1db", "success": "3a684a", "unread": "904180", "text": "473931", "working": "3d6568"],
        syntax: ["builtin": "3d6568", "bullet": "3d6568", "constant": "904180", "keyword": "af5500", "string": "3a684a", "tag": "bf0021", "title": "465aa4"])
    /// Nord with Frost blue for controls and work in progress, Aurora for what needs you and Snow white for unread.
    static let nord = Self(rawValue: "nord", title: "Nord", background: "2e3440", canvas: "292e39", terminal: "2e3440", surface: "353b49", raised: "3b4252", accent: "88c0d0", code: "272c36", foreground: "d8dee9",
        terminalPalette: ["3b4252", "d0717a", "a3be8c", "ebcb8b", "81a1c1", "b48ead", "88c0d0", "e5e9f0",
                          "7b879c", "e68e94", "a3be8c", "ebcb8b", "81a1c1", "b48ead", "8fbcbb", "eceff4"],
        roles: ["addedLine": "2f3b35", "attention": "ebcb8b", "border": "434c5e", "codeComment": "97a2b6", "danger": "e68e94", "focus": "8fbcbb", "link": "a3c4dc", "mutedText": "8b95a8", "needsYouBadge": "ebcb8b", "oldestNeedsYouBadge": "a7aebb", "removedLine": "3f3038", "secondaryText": "b4bccb", "selection": "414a5c", "sidebar": "292e39", "success": "a3be8c", "text": "e5e9f0", "unread": "eceff4", "working": "64aee0"],
        syntax: ["builtin": "8fbcbb", "bullet": "81a1c1", "constant": "b48ead", "keyword": "81a1c1", "string": "a3be8c", "tag": "81a1c1", "title": "88c0d0"])
    /// Nord (github.com/nordtheme/nord) on near-black Polar Night, with soft Snow Storm text and Frost for work in progress.
    static let nordBlack = Self(rawValue: "nord-black", title: "Nord Black", background: "0d1015", canvas: "0d1015", terminal: "0d1015", surface: "161c25", raised: "1f252f", accent: "88c0d0", code: "000000", foreground: "ccd3df",
        terminalPalette: ["3b4252", "d0717a", "a3be8c", "ebcb8b", "81a1c1", "b48ead", "88c0d0", "e5e9f0",
                          "7b879c", "e68e94", "a3be8c", "ebcb8b", "81a1c1", "b48ead", "8fbcbb", "eceff4"],
        roles: ["addedLine": "0f2715", "attention": "ebcb8b", "border": "323742", "codeComment": "8792a6", "danger": "e68e94", "focus": "8fbcbb", "link": "88c0d0", "mutedText": "7f8a9e", "needsYouBadge": "ebcb8b", "oldestNeedsYouBadge": "9a8c70", "removedLine": "38181b", "secondaryText": "a3acbd", "selection": "2b3340", "sidebar": "000000", "success": "a3be8c", "text": "ccd3df", "unread": "eceff4", "working": "64aee0"],
        syntax: ["builtin": "8fbcbb", "bullet": "81a1c1", "constant": "b48ead", "keyword": "81a1c1", "string": "a3be8c", "tag": "81a1c1", "title": "88c0d0"])
    /// Rosé Pine's main variant on its near-black base: gold for what needs you, foam for work in
    /// progress, leaf for done and iris for unread. Pine keywords are lightened to read on the code.
    static let rosePine = Self(rawValue: "rose-pine", title: "Rosé Pine", background: "191724", canvas: "191724", terminal: "191724", surface: "1f1d2e", raised: "26233a", accent: "c4a7e7", code: "16141f", foreground: "e0def4",
        terminalPalette: ["26233a", "eb6f92", "31748f", "f6c177", "9ccfd8", "c4a7e7", "ebbcba", "e0def4",
                          "6e6a86", "eb6f92", "31748f", "f6c177", "9ccfd8", "c4a7e7", "ebbcba", "e0def4"],
        roles: ["addedLine": "282934", "attention": "f6c177", "border": "403d52", "codeComment": "938fac", "danger": "eb6f92", "focus": "c4a7e7", "link": "9ccfd8", "mutedText": "736f8c", "needsYouBadge": "f6c177", "oldestNeedsYouBadge": "6e6a86", "removedLine": "322231", "secondaryText": "908caa", "selection": "403d52", "sidebar": "16141f", "success": "95b1ac", "text": "e0def4", "unread": "c4a7e7", "working": "9ccfd8"],
        syntax: ["builtin": "9ccfd8", "bullet": "eb6f92", "constant": "c4a7e7", "keyword": "429abe", "string": "f6c177", "tag": "9ccfd8", "title": "ebbcba"])
    /// Rosé Pine (github.com/rose-pine/neovim) on near-black plum, with brighter pine marking work in progress.
    static let rosePineBlack = Self(rawValue: "rose-pine-black", title: "Rosé Pine Black", background: "110e19", canvas: "110e19", terminal: "110e19", surface: "1d1a26", raised: "26232f", accent: "c4a7e7", code: "000000", foreground: "cfcce4",
        terminalPalette: ["26233a", "eb6f92", "31748f", "f6c177", "9ccfd8", "c4a7e7", "ebbcba", "e0def4",
                          "6e6a86", "eb6f92", "31748f", "f6c177", "9ccfd8", "c4a7e7", "ebbcba", "e0def4"],
        roles: ["addedLine": "0f2715", "attention": "f6c177", "border": "3b3845", "codeComment": "908cab", "danger": "eb6f92", "focus": "c4a7e7", "link": "9ccfd8", "mutedText": "7f7b98", "needsYouBadge": "f6c177", "oldestNeedsYouBadge": "9c8468", "removedLine": "38181b", "secondaryText": "9a96b5", "selection": "332f41", "sidebar": "000000", "success": "95b1ac", "text": "cfcce4", "unread": "c4a7e7", "working": "429abe"],
        syntax: ["builtin": "9ccfd8", "bullet": "eb6f92", "constant": "c4a7e7", "keyword": "429abe", "string": "f6c177", "tag": "9ccfd8", "title": "ebbcba"])
    /// Rosé Pine Moon: the main variant's roles on Moon's lighter, bluer base.
    static let rosePineMoon = Self(rawValue: "rose-pine-moon", title: "Rosé Pine Moon", background: "232136", canvas: "232136", terminal: "232136", surface: "2a273f", raised: "393552", accent: "c4a7e7", code: "1f1d30", foreground: "e0def4",
        terminalPalette: ["393552", "eb6f92", "3e8fb0", "f6c177", "9ccfd8", "c4a7e7", "ea9a97", "e0def4",
                          "6e6a86", "eb6f92", "3e8fb0", "f6c177", "9ccfd8", "c4a7e7", "ea9a97", "e0def4"],
        roles: ["addedLine": "313244", "attention": "f6c177", "border": "44415a", "codeComment": "9e9bb5", "danger": "eb6f92", "focus": "c4a7e7", "link": "9ccfd8", "mutedText": "86829c", "needsYouBadge": "f6c177", "oldestNeedsYouBadge": "6e6a86", "removedLine": "3b2a41", "secondaryText": "908caa", "selection": "44415a", "sidebar": "1f1d30", "success": "95b1ac", "text": "e0def4", "unread": "c4a7e7", "working": "9ccfd8"],
        syntax: ["builtin": "9ccfd8", "bullet": "ec7697", "constant": "c4a7e7", "keyword": "58a5c4", "string": "f6c177", "tag": "9ccfd8", "title": "ea9a97"])
    /// Warm paper for daytime, with Dawn's colors darkened enough to read as text.
    static let rosePineDawn = Self(rawValue: "rose-pine-dawn", title: "Rosé Pine Dawn", background: "faf4ed", canvas: "faf4ed", terminal: "faf4ed", surface: "f3ece6", raised: "ebe3dd", accent: "76588d", code: "fffaf3", foreground: "464153",
        terminalPalette: ["464153", "a04463", "386846", "946316", "286983", "76588d", "387887", "6e687b",
                          "6b6575", "b04e6d", "477950", "a57120", "347b97", "87659e", "428594", "797593"],
        roles: ["addedLine": "e8f0e6", "attention": "946316", "border": "d8cec9", "codeComment": "6b6575", "danger": "a04463", "focus": "907aa9", "link": "286983", "mutedText": "797183", "needsYouBadge": "e2b45f", "oldestNeedsYouBadge": "e2d9d0", "removedLine": "f7e7e8", "secondaryText": "686173", "selection": "e5dbe8", "sidebar": "f3ece6", "success": "386846", "text": "464153", "unread": "6354a2", "working": "386846"],
        syntax: ["builtin": "387887", "bullet": "a04463", "constant": "76588d", "keyword": "286983", "string": "946316", "tag": "387887", "title": "a65756"])
    /// Solarized Dark on Ethan Schoonover's base03, with base02 for cards and its eight accents. Its
    /// text is base1 lightened to 7:1 (Solarized's own content colors are 4.7:1 and lower), and its
    /// red, orange and blue are lightened to read as text. The terminal palette is the standard
    /// Solarized one, except bright black, which is base01: base03 there hides text on the background.
    static let solarizedDark = Self(rawValue: "solarized-dark", title: "Solarized Dark", background: "002b36", canvas: "002b36", terminal: "002b36", surface: "073642", raised: "0b3d49", accent: "268bd2", code: "00212b", foreground: "c8cfcf",
        terminalPalette: ["073642", "dc322f", "859900", "b58900", "268bd2", "d33682", "2aa198", "eee8d5",
                          "586e75", "cb4b16", "586e75", "657b83", "839496", "6c71c4", "93a1a1", "fdf6e3"],
        roles: ["addedLine": "183f2c", "attention": "d67147", "border": "284952", "codeComment": "94a3a5", "danger": "e56563", "focus": "268bd2", "link": "3794d6", "mutedText": "7b8d94", "needsYouBadge": "d67147", "oldestNeedsYouBadge": "586e75", "removedLine": "2c2c35", "secondaryText": "9ba8a8", "selection": "084058", "sidebar": "00212b", "success": "859900", "text": "c8cfcf", "unread": "6c71c4", "working": "2aa198"],
        syntax: ["builtin": "ea8482", "bullet": "e482b2", "constant": "c19c29", "keyword": "99a929", "string": "4cb0a8", "tag": "de8c6a", "title": "5ca8dd"])
    /// Solarized Light on base3, with base2 for cards and the sidebar. Its text is base01 darkened
    /// to 7:1, and its green, yellow, cyan and the greys of its terminal palette are darkened until
    /// they read on the paper (3:1 in the terminal, 4.5:1 as text). Other than that it follows the
    /// standard Solarized palette. The orange Needs-you badge keeps Solarized's orange and a white label.
    static let solarizedLight = Self(rawValue: "solarized-light", title: "Solarized Light", background: "fdf6e3", canvas: "fdf6e3", terminal: "fdf6e3", surface: "eee8d5", raised: "e4ddc8", accent: "268bd2", code: "f7f1de", foreground: "334044",
        terminalPalette: ["073642", "dc322f", "829600", "b18600", "268bd2", "d33682", "299c93", "8f8b80",
                          "002b36", "cb4b16", "586e75", "657b83", "7f9092", "6c71c4", "838f8f", "fdf6e3"],
        roles: ["addedLine": "e7e5ba", "attention": "b54314", "border": "d3d4c9", "codeComment": "55676e", "danger": "c42c2a", "focus": "268bd2", "link": "1e6ca4", "mutedText": "60757c", "needsYouBadge": "cb4b16", "oldestNeedsYouBadge": "d9d3bd", "removedLine": "f9decd", "secondaryText": "4b5e63", "selection": "c6d5d4", "sidebar": "eee8d5", "success": "606e00", "text": "334044", "unread": "6c71c4", "working": "1e746d"],
        syntax: ["builtin": "bf2c29", "bullet": "b52e70", "constant": "7f6000", "keyword": "5d6b00", "string": "1d716a", "tag": "af4013", "title": "1d6aa0"])
    /// VS Code Red's oxblood panels and scarlet actions, with pale blush for error text.
    static let vsCodeRed = Self(rawValue: "vscode-red", title: "VS Code Red", background: "390000", canvas: "390000", terminal: "390000", surface: "490000", raised: "580000", accent: "d55656", code: "300000", foreground: "f8f8f8",
        terminalPalette: ["220000", "f12727", "41a83e", "fec758", "2472c8", "ec9799", "11a8cd", "e7c0c0",
                          "cc9999", "ff6262", "9df39f", "ffe862", "3b8eea", "eb939a", "29b8db", "f8f8f8"],
        roles: ["addedLine": "273323", "attention": "fec758", "border": "662222", "codeComment": "c78686", "danger": "ffeaea", "focus": "ff6262", "link": "ffd0aa", "mutedText": "cc9999", "needsYouBadge": "fb9a4b", "oldestNeedsYouBadge": "cd8d8d", "removedLine": "580000", "secondaryText": "e7c0c0", "selection": "750000", "sidebar": "330000", "success": "9df39f", "unread": "ec9799", "text": "f8f8f8", "working": "29b8db"],
        syntax: ["builtin": "fb9a4b", "bullet": "edef7d", "constant": "ec9799", "keyword": "ff6262", "string": "9df39f", "tag": "e7c0c0", "title": "fec758"])
    /// An original: a cool grey workspace with slate ink and blue accents.
    static let overcast = Self(rawValue: "overcast", title: "Overcast", background: "d0d2d3", canvas: "c6c9ca", terminal: "d0d2d3", surface: "daddde", raised: "c2c5c6", accent: "3a5a78", code: "d7dadb", foreground: "30343a",
        terminalPalette: ["30343a", "b52a2a", "2f7a3a", "9a6a00", "1f5f99", "8a3f8f", "1a6f86", "666b72",
                          "555a61", "c24040", "338440", "9a6c00", "2f74b5", "a04aa5", "287e96", "8a8f96"],
        roles: ["addedLine": "bed7be", "attention": "754700", "border": "acafb0", "codeComment": "4c5158", "danger": "a3121a", "focus": "1f5f99", "link": "145690", "mutedText": "62676e", "needsYouBadge": "e0a030", "oldestNeedsYouBadge": "aaa69c", "removedLine": "ecc5c3", "secondaryText": "4c5158", "selection": "d3e3eb", "sidebar": "c6c9ca", "success": "0a5e1f", "text": "30343a", "unread": "663a9b", "working": "00596f"],
        syntax: ["builtin": "006076", "bullet": "54585f", "constant": "864700", "keyword": "783d98", "string": "166526", "tag": "a12b3e", "title": "195a94"])
    /// An original: a warm grey frame where only signals have color. The accent is ivory, standing out by brightness.
    static let switchboard = Self(rawValue: "switchboard", title: "Switchboard", background: "1c1b19", canvas: "171614", terminal: "1c1b19", surface: "242320", raised: "2c2a27", accent: "e4dfd2", code: "161513", foreground: "dbd7cc",
        terminalPalette: ["2a2825", "d97b6c", "9dba85", "d8b56e", "7ea7c7", "b89ac0", "79b3aa", "c9c5b9",
                          "8b877c", "ec8a7b", "b0cc98", "e6c681", "97bcd9", "cbaed2", "8fc7be", "ede9dd"],
        roles: ["addedLine": "20291d", "attention": "ebaa3e", "border": "2e2c29", "codeComment": "918d82", "danger": "f0705f", "focus": "8fb0e0", "link": "9dbbe6", "mutedText": "7f7c72", "needsYouBadge": "ebaa3e", "oldestNeedsYouBadge": "9c9484", "removedLine": "2f1f1c", "secondaryText": "a8a498", "selection": "34322e", "sidebar": "161513", "success": "8fb77e", "text": "e2ded3", "unread": "f5f2e9", "working": "6fa3b8"],
        syntax: ["builtin": "8fb8ad", "bullet": "cfc09a", "constant": "c9a98b", "keyword": "b3a6c4", "string": "a7b98e", "tag": "bfa0b8", "title": "a9c0d4"])
    /// An original: soft parchment on black, with amber reserved for what needs you.
    static let lantern = Self(rawValue: "lantern", title: "Lantern", background: "000000", canvas: "000000", terminal: "000000", surface: "1d1913", raised: "25211c", accent: "d6cab4", code: "000000", foreground: "c9bfae",
        terminalPalette: ["2a2621", "d9705f", "8fb573", "d8b070", "6fa8c9", "b394c4", "74b0a4", "c9bfae",
                          "857c6f", "e8877a", "a6c98c", "e8c88a", "8cbfdb", "c8acd6", "8fc7bc", "ddd4c4"],
        roles: ["addedLine": "0f2715", "attention": "f0a848", "border": "36322c", "codeComment": "968d80", "danger": "e8776a", "focus": "b59a6a", "link": "86b5c4", "mutedText": "857c6f", "needsYouBadge": "f0a848", "oldestNeedsYouBadge": "9a8158", "removedLine": "38181b", "secondaryText": "a49b8d", "selection": "353028", "sidebar": "13100a", "success": "8fb573", "text": "c9bfae", "unread": "d9b8e0", "working": "6fa8c9"],
        syntax: ["builtin": "74b0a4", "bullet": "d8b070", "constant": "d99a6c", "keyword": "b394c4", "string": "8fb573", "tag": "d9705f", "title": "86b5c4"])
    /// In the order Settings lists them: dark ones, then light ones, each by family.
    static let adapted: [Self] = [.ayuMirage, .catppuccinFrappe, .catppuccinMacchiato, .catppuccinMocha, .catppuccinMochaBlack, .everforestDark, .everforestBlack,
                                 .flexokiDark, .kanagawaDragon, .kanagawaDragonBlack, .kanagawaWave, .melangeDark, .nord, .nordBlack,
                                 .rosePine, .rosePineBlack, .rosePineMoon, .solarizedDark, .vsCodeRed, .switchboard, .lantern,
                                 .catppuccinLatte, .catppuccinLatteDim, .everforestLight, .everforestLightDim, .everforestLightDimmer, .everforestLightDusk,
                                 .flexokiLight, .flexokiLightDim, .gruvboxMaterialLight, .kanagawaLotus, .melangeLight, .rosePineDawn, .solarizedLight, .overcast]
    /// IDs of built-in themes that were merged into another (0.171.0 shipped two versions of
    /// Catppuccin Mocha and Nord), so a saved choice keeps working.
    static let retiredIDs: [String: String] = ["catppuccin-mocha-gpt": "catppuccin-mocha", "catppuccin-mocha-opus": "catppuccin-mocha",
                                               "nord-gpt": "nord", "nord-opus": "nord"]
}
