import Foundation

/// Themes kept as JSON files in the data folder's `themes` folder (#207), so an
/// agent can write and revise a theme with its ordinary file tools while the user
/// watches it in ymux. ymux reloads the folder about once a second, writes a
/// README with the format for agents, examples of the built-in themes, and a
/// status file saying whether each file loaded.
public struct ThemeFiles: Equatable, Sendable {
    public var folder: URL
    /// Loaded themes, by title.
    public var themes: [WorkspaceTheme] = []
    /// Problems by file name.
    public var errors: [String: String] = [:]
    /// Files with a problem whose last version that loaded is still in use, so a
    /// mistake while revising doesn't switch the app to another theme.
    public var kept: Set<String> = []
    public init(folder: URL) { self.folder = folder }

    public static let folderName = "themes"
    public static let idPrefix = "file-"
    /// Theme file names: `<name>.json` with letters, digits, `-` and `_`.
    public static let maxNameLength = 40
    public static let maxFileBytes = 64 * 1024
    public static let maxFiles = 50
    static let baseKeys = ["background", "canvas", "terminal", "surface", "raised", "accent", "code", "foreground"]
    static let requiredKeys = ["background", "surface", "raised", "accent", "code", "foreground"]
    static let allowedKeys = Set(baseKeys + ["title", "terminalPalette", "roles", "syntax"])

    /// The themes the last load found, for `Settings.workspaceThemes`. Set on the main thread.
    nonisolated(unsafe) public internal(set) static var loaded: [WorkspaceTheme] = []

    public var readme: URL { folder.appendingPathComponent("README.md") }
    public var status: URL { folder.appendingPathComponent("status.txt") }
    public var examples: URL { folder.appendingPathComponent("examples") }

    /// The theme in one file's JSON; its ID comes from the file name.
    public static func theme(_ data: Data, name: String) throws -> WorkspaceTheme {
        guard name.count <= maxNameLength, !name.isEmpty, name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" }) else {
            throw YmuxError.message("Name the file with up to \(maxNameLength) letters, digits, - or _, then .json")
        }
        guard data.count <= maxFileBytes else { throw YmuxError.message("The file is over \(maxFileBytes / 1024) KB") }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) } catch { throw YmuxError.message("Not valid JSON: \(error.localizedDescription)") }
        guard var fields = object as? [String: Any] else { throw YmuxError.message("The file must hold one JSON object") }
        let unknown = Set(fields.keys).subtracting(allowedKeys).sorted()
        guard unknown.isEmpty else { throw YmuxError.message("Unknown key \(unknown.joined(separator: ", ")); use \(allowedKeys.sorted().joined(separator: ", "))") }
        let missing = requiredKeys.filter { fields[$0] == nil }
        guard missing.isEmpty else { throw YmuxError.message("Missing \(missing.joined(separator: ", "))") }
        for key in baseKeys + ["title"] where fields[key] != nil && !(fields[key] is String) { throw YmuxError.message("\(key) must be a string") }
        if let roles = fields["roles"], !(roles is [String: String]) { throw YmuxError.message("roles must map role names to color strings") }
        if let syntax = fields["syntax"], !(syntax is [String: String]) { throw YmuxError.message("syntax must map token names to color strings") }
        if let palette = fields["terminalPalette"], !(palette is [String]) { throw YmuxError.message("terminalPalette must be a list of 16 color strings") }
        // The canvas and terminal follow the background unless set.
        fields["canvas"] = fields["canvas"] ?? fields["background"]
        fields["terminal"] = fields["terminal"] ?? fields["background"]
        fields["title"] = fields["title"] ?? name
        fields["rawValue"] = idPrefix + name
        let theme = try JSONDecoder().decode(WorkspaceTheme.self, from: JSONSerialization.data(withJSONObject: fields))
        return try theme.validatedColors()
    }

    /// Reads every `*.json` file directly in the folder (not `examples`).
    public static func load(_ folder: URL) -> ThemeFiles {
        var result = ThemeFiles(folder: folder)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
        for (index, file) in names.enumerated() {
            guard index < maxFiles else { result.errors[file] = "Not loaded: ymux reads the first \(maxFiles) theme files"; continue }
            let url = folder.appendingPathComponent(file)
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true else { throw YmuxError.message("Not a regular file") }
                guard (values.fileSize ?? 0) <= maxFileBytes else { throw YmuxError.message("The file is over \(maxFileBytes / 1024) KB") }
                result.themes.append(try theme(Data(contentsOf: url), name: String(file.dropLast(5))))
            } catch { result.errors[file] = error.localizedDescription }
        }
        result.themes.sort { ($0.title.localizedLowercase, $0.id) < ($1.title.localizedLowercase, $1.id) }
        return result
    }

    /// What changes a load: each file's name, size and modification time.
    static func signature(_ folder: URL) -> [String] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.sorted()
        return names.map { name in
            let values = try? folder.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(name)|\(values?.fileSize ?? -1)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
    }

    /// `status.txt`: one line per file, so an agent can check its file loaded.
    public var statusText: String {
        var lines = ["ymux theme files in \(folder.path)", "Updated whenever a file changes. One line per *.json file:", ""]
        let loaded = Dictionary(themes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let names = Set(themes.map { String($0.id.dropFirst(Self.idPrefix.count)) + ".json" }).union(errors.keys).sorted()
        for name in names {
            if let error = errors[name] { lines.append("ERROR \(name): \(error)" + (kept.contains(name) ? " (ymux keeps showing the last version that loaded)" : "")) }
            else if let theme = loaded[Self.idPrefix + name.dropLast(5)] { lines.append("OK    \(name): \"\(theme.title)\" (id \(theme.id)); choose it in Settings → Appearance → Theme") }
        }
        if names.isEmpty { lines.append("(no theme files yet)") }
        return lines.joined(separator: "\n") + "\n"
    }

    /// A built-in theme as a theme file, for `examples/` and for issues.
    public static func json(_ theme: WorkspaceTheme) -> String {
        var fields: [String: Any] = ["title": theme.title]
        for key in baseKeys { fields[key] = "#" + (WorkspaceTheme.normalizedHex(value(theme, key)) ?? value(theme, key)) }
        if let palette = theme.terminalPalette { fields["terminalPalette"] = palette.map { "#" + $0 } }
        if let roles = theme.roles, !roles.isEmpty { fields["roles"] = roles.mapValues { "#" + $0 } }
        if let syntax = theme.syntax, !syntax.isEmpty { fields["syntax"] = syntax.mapValues { "#" + $0 } }
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }
    static func value(_ theme: WorkspaceTheme, _ key: String) -> String {
        switch key {
        case "background": theme.background
        case "canvas": theme.canvas
        case "terminal": theme.terminal
        case "surface": theme.surface
        case "raised": theme.raised
        case "accent": theme.accent
        case "code": theme.code
        default: theme.foreground
        }
    }

    /// The instructions for agents, written as the folder's README.
    public static func instructions(folder: URL) -> String {
        let roles = WorkspaceTheme.Role.allCases.map { "- `\($0.rawValue)`: \($0.title)" }.joined(separator: "\n")
        let tokens = WorkspaceTheme.SyntaxToken.allCases.map { "- `\($0.rawValue)`: \($0.label)" }.joined(separator: "\n")
        let examples = WorkspaceTheme.allCases.map { "`examples/\($0.id).json` (\($0.title))" }.joined(separator: ", ")
        return """
        # ymux theme files

        ymux, the app, loads every `*.json` file in this folder as a theme:

            \(folder.path)

        It checks the folder about once a second. A new file shows up in **Settings → Appearance → Theme**. When the user has chosen a theme from a file, saving the file changes the app at once. Ask the user to choose it the first time.

        After each save, read `status.txt` in this folder. It has an `OK` or `ERROR` line for each file, and an error says what to fix.

        ymux rewrites this README and `examples/` every time it starts. Don't edit them; they are for reading.

        ## Making a theme

        1. Copy one of the examples to `<name>.json` in this folder, then edit it. Use letters, digits, `-` or `_` in the name. The theme's ID is `file-<name>`, so keep the name when revising a theme. Examples: \(examples).
        2. Colors are six hex digits, with or without `#`.
        3. Keys:
           - `title`: the name shown in Settings (defaults to the file name).
           - `background`: the workspace background (required).
           - `surface`: discussion cards and editors (required).
           - `raised`: discussion and file headers (required).
           - `accent`: buttons and primary actions such as Send (required).
           - `code`: code blocks and the review's code (required).
           - `foreground`: terminal text (required).
           - `canvas`: the canvas background (defaults to `background`).
           - `terminal`: the terminal background (defaults to `background`).
           - `terminalPalette`: optional, 16 ANSI colors in order (black, red, green, yellow, blue, magenta, cyan, white, then the bright ones). Without it, terminals keep Ghostty's default colors.
           - `roles`: optional interface colors. Each one not set is derived from the colors above:
        \(roles.split(separator: "\n").map { "     " + $0 }.joined(separator: "\n"))
             The optional `agentPanel` role overrides the Chat UI background. It follows the sidebar by default, about 3–5 CIE L* from the discussion. Keep the same light or dark appearance as `background`. Omit this role when sharing themes with older ymux versions that reject unknown roles.
           - `syntax`: optional colors for code in the review. A token not set uses the `terminalPalette` on a dark `code` background (keywords the red slot, names the green one, and so on), or a default set when there is no palette or `code` is light. Comments use the `codeComment` role.
        \(tokens.split(separator: "\n").map { "     " + $0 }.joined(separator: "\n"))
        4. A theme with a light `background` (weighted sRGB brightness over 0.55) gets ymux's light interface: native controls, scroll bars, menus and system text use their light versions; any other theme gets the dark one. Keep text readable by WCAG contrast ratio: `text` at least 7:1 on `background`, `surface`, `sidebar`, `selection`, `addedLine` and `removedLine`; `secondaryText` and `codeComment` at least 4.5:1; `mutedText` at least 3:1. Keep `surface` and `raised` close to `background` (about 1.1–1.4:1), or the workspace looks washed out. `attention` and `danger` are also used for warning and error text, so keep them at least 4.5:1 on `background`; labels on `attention` fills (Needs-you buttons and badges) are white, or near-black when white is under 4.5:1. Each `syntax` color needs more than 3:1 on `code`, `addedLine` and `removedLine`, and at least 4.5:1 on `code` reads better. Keep `unread`, `working`, `attention` and `danger` easy to tell apart, because they sit side by side in the sidebar.
        5. Unknown keys are errors, so a typo shows up in `status.txt`.

        Theme files stay on this Mac and aren't in ymux's database. The user can also duplicate one in Settings to edit it there.

        ## Making a theme part of ymux

        When the user is happy with a theme and wants ymux to ship it, open an issue in the ymux repository:

            gh issue create -R yixunx/ymux --title "Add built-in theme: <title>" --body-file <file>

        Put in the body:
        - the theme file's final JSON in a ```json block;
        - what the theme is for and what the user liked or asked for while you made it;
        - the contrast ratios you checked.

        ymux's issue runner then adds it as a built-in theme. A built-in theme has an ID without the `file-` prefix, so the user then chooses the built-in one and can delete the file.
        """ + "\n"
    }

    /// Creates the folder and writes the README and examples when they differ.
    public static func prepare(_ folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder.appendingPathComponent("examples"), withIntermediateDirectories: true)
        func write(_ text: String, _ url: URL) throws {
            if (try? String(contentsOf: url, encoding: .utf8)) != text { try Data(text.utf8).write(to: url, options: .atomic) }
        }
        try write(instructions(folder: folder), folder.appendingPathComponent("README.md"))
        for theme in WorkspaceTheme.allCases { try write(json(theme), folder.appendingPathComponent("examples/\(theme.id).json")) }
        for id in WorkspaceTheme.retiredIDs.keys { try? fm.removeItem(at: folder.appendingPathComponent("examples/\(id).json")) }
    }
}

@MainActor public extension Coordinator {
    var themeFolder: URL { directory.appendingPathComponent(ThemeFiles.folderName) }

    /// Loads the themes folder now and publishes what changed (also used by tests).
    func reloadThemeFiles() {
        apply(ThemeFiles.load(themeFolder))
    }
    internal func apply(_ loaded: ThemeFiles) {
        let before = themeFiles
        var files = loaded
        for name in files.errors.keys where name.hasSuffix(".json") {
            let id = ThemeFiles.idPrefix + name.dropLast(5)
            guard !files.themes.contains(where: { $0.id == id }), let last = before.themes.first(where: { $0.id == id }) else { continue }
            files.themes.append(last); files.kept.insert(name)
        }
        files.themes.sort { ($0.title.localizedLowercase, $0.id) < ($1.title.localizedLowercase, $1.id) }
        ThemeFiles.loaded = files.themes
        if before != files { themeFiles = files }
        if before != files || !FileManager.default.fileExists(atPath: files.status.path) {
            try? Data(files.statusText.utf8).write(to: files.status, options: .atomic)
        }
    }

    /// Prepares the folder and checks it for changes about once a second, off the main thread.
    func startThemeFiles() {
        guard themeWatcher == nil else { return }
        let folder = themeFolder
        do { try ThemeFiles.prepare(folder) } catch { themeFiles.errors["README.md"] = "ymux couldn't prepare \(folder.path): \(error.localizedDescription)" }
        reloadThemeFiles()
        var last = ThemeFiles.signature(folder)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ymux.theme-files", qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            let now = ThemeFiles.signature(folder)
            guard now != last else { return }
            last = now
            let files = ThemeFiles.load(folder)
            Task { @MainActor [weak self] in self?.apply(files) }
        }
        timer.resume()
        themeWatcher = timer
    }
    func stopThemeFiles() { themeWatcher?.cancel(); themeWatcher = nil }
}
