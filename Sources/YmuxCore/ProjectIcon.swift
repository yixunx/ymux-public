import Foundation

public struct ProjectIcon: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let symbol: String
    private let keywords: [String]
    private let specificity: Int
    private let searchText: String
    private init(_ id: String, _ title: String, _ symbol: String, _ keywords: [String] = [], specificity: Int = 0) {
        self.id = id; self.title = title; self.symbol = symbol; self.keywords = keywords
        self.specificity = specificity
        self.searchText = Self.normalize(([id, title, symbol] + keywords).joined(separator: " "))
    }
    public static let choices: [ProjectIcon] = [
        .init("support", "Support", "lifepreserver", ["support", "issues", "bugs", "bug", "maintenance", "triage"]),
        .init("travel", "Travel", "airplane", ["travel", "trip", "vacation", "japan", "itinerary"]),
        .init("music", "Music", "music.note", ["music", "piano", "guitar", "song", "improvisation"]),
        .init("ai", "AI", "brain", ["ai", "llm", "machine learning", "deep learning", "deeplearning", "agents"]),
        .init("code", "Software", "chevron.left.forwardslash.chevron.right", ["code", "coding", "software", "app", "ios", "api", "programming", "terminal"]),
        .init("reading", "Reading", "book", ["read", "reading", "reader", "book", "literature"]),
        .init("learning", "Learning", "graduationcap", ["learn", "learning", "study", "course", "anki", "language", "math"]),
        .init("career", "Career", "briefcase", ["career", "job", "interview", "resume", "leetcode"]),
        .init("finance", "Finance", "banknote", ["finance", "wealth", "trading", "money", "bank", "budget", "tax"]),
        .init("health", "Health", "heart", ["health", "fitness", "exercise", "sleep", "medical"]),
        .init("family", "Family", "person.2", ["family", "child", "baby", "parenting"]),
        .init("home", "Home", "house", ["home", "house", "apartment"]),
        .init("car", "Car", "car", ["car", "vehicle", "driving"]),
        .init("food", "Food", "fork.knife", ["food", "cook", "cooking", "recipe"]),
        .init("design", "Design", "paintbrush", ["design", "art", "drawing", "creative"]),
        .init("research", "Research", "magnifyingglass", ["research", "investigate", "analysis"]),
        .init("planning", "Planning", "checklist", ["planning", "plan", "todo", "productivity", "tasks"]),
        .init("games", "Games", "gamecontroller", ["game", "games", "gaming", "poker"]),
        .init("writing", "Writing", "pencil", ["write", "writing", "blog", "essay"]),
        .init("network", "Network", "network", ["network", "server", "infrastructure"]),
        .init("nature", "Nature", "leaf", ["nature", "garden", "plants"]),
        .init("science", "Science", "atom", ["science", "physics", "chemistry"]),
        .init("tools", "Tools", "wrench.and.screwdriver", ["tools", "repair", "build"]),
        // Specific topics outrank broad categories within the same input.
        .init("photography", "Photography", "camera", ["photo", "photos", "photography", "camera"], specificity: 1),
        .init("video", "Video", "video", ["video", "videos", "filmmaking", "cinema", "film"], specificity: 1),
        .init("podcast", "Podcast", "mic", ["podcast", "podcasts", "microphone", "recording"], specificity: 1),
        .init("headphones", "Audio", "headphones", ["audio", "headphones", "listening"], specificity: 1),
        .init("piano", "Piano", "pianokeys", ["piano", "keyboard", "synthesizer"], specificity: 1),
        .init("guitar", "Guitar", "guitars", ["guitar", "guitars", "ukulele"], specificity: 1),
        .init("singing", "Singing", "music.mic", ["singing", "vocals", "karaoke", "choir"], specificity: 1),
        .init("sheetmusic", "Sheet music", "music.note.list", ["sheet music", "composition", "composing", "notation"], specificity: 1),
        .init("hiking", "Hiking", "figure.hiking", ["hike", "hiking", "trekking"], specificity: 1),
        .init("cycling", "Cycling", "bicycle", ["bike", "bicycle", "cycling", "biking"], specificity: 1),
        .init("running", "Running", "figure.run", ["run", "running", "jogging", "marathon"], specificity: 1),
        .init("swimming", "Swimming", "figure.pool.swim", ["swim", "swimming", "pool"], specificity: 1),
        .init("yoga", "Yoga", "figure.yoga", ["yoga", "stretching", "pilates"], specificity: 1),
        .init("strength", "Strength", "dumbbell", ["strength", "weights", "weightlifting", "gym"], specificity: 1),
        .init("football", "Football", "football", ["football", "rugby"], specificity: 1),
        .init("basketball", "Basketball", "basketball", ["basketball"], specificity: 1),
        .init("tennis", "Tennis", "tennis.racket", ["tennis", "badminton", "racket"], specificity: 1),
        .init("skiing", "Skiing", "figure.skiing.downhill", ["ski", "skiing", "snowboarding"], specificity: 1),
        .init("camping", "Camping", "tent", ["camp", "camping", "tent"], specificity: 1),
        .init("beach", "Beach", "beach.umbrella", ["beach", "seaside"], specificity: 1),
        .init("maps", "Maps", "map", ["map", "maps", "geography", "cartography"], specificity: 1),
        .init("train", "Rail travel", "tram", ["train", "trains", "railway", "rail"], specificity: 1),
        .init("sailing", "Sailing", "sailboat", ["sail", "sailing", "boat", "boating"], specificity: 1),
        .init("flight", "Flights", "airplane.departure", ["flight", "flights", "airport", "aviation"], specificity: 1),
        .init("hotel", "Accommodation", "bed.double", ["hotel", "hotels", "accommodation", "lodging"], specificity: 1),
        .init("security", "Security", "lock.shield", ["security", "privacy", "encryption", "cybersecurity"], specificity: 1),
        .init("database", "Databases", "externaldrive", ["database", "databases", "sql", "sqlite", "postgres", "postgresql", "mysql"], specificity: 1),
        .init("cloud", "Cloud", "cloud", ["cloud", "aws", "azure", "gcp"], specificity: 1),
        .init("web", "Web", "globe", ["web", "website", "websites", "browser", "html", "css"], specificity: 1),
        .init("mobile", "Mobile", "iphone", ["mobile", "iphone", "android", "swiftui"], specificity: 1),
        .init("desktop", "Desktop", "desktopcomputer", ["desktop", "macos", "workstation"], specificity: 1),
        .init("terminal", "Terminal", "terminal", ["terminal", "shell", "bash", "zsh", "cli"], specificity: 1),
        .init("git", "Version control", "arrow.triangle.branch", ["git", "github", "gitlab", "repository", "version control"], specificity: 1),
        .init("testing", "Testing", "checkmark.seal", ["test", "tests", "testing", "qa", "validation"], specificity: 1),
        .init("automation", "Automation", "gearshape.2", ["automation", "automate", "workflow", "workflows", "scripting"], specificity: 1),
        .init("data", "Data", "chart.bar.xaxis", ["data", "dataset", "datasets", "analytics", "statistics"], specificity: 1),
        .init("robotics", "Robotics", "cpu", ["robot", "robots", "robotics", "hardware", "embedded"], specificity: 1),
        .init("networking", "Wi-Fi", "wifi", ["wifi", "wireless", "router", "routers"], specificity: 1),
        .init("servers", "Servers", "server.rack", ["server", "servers", "hosting", "infrastructure"], specificity: 1),
        .init("language", "Languages", "character.bubble", ["language", "languages", "linguistics", "translation", "translate"], specificity: 1),
        .init("flashcards", "Flashcards", "rectangle.on.rectangle", ["anki", "flashcard", "flashcards", "memorization"], specificity: 1),
        .init("math", "Mathematics", "function", ["math", "maths", "mathematics", "algebra", "calculus", "geometry"], specificity: 1),
        .init("physics", "Physics", "waveform.path", ["physics", "quantum", "mechanics"], specificity: 1),
        .init("chemistry", "Chemistry", "flask", ["chemistry", "chemical", "chemicals", "laboratory"], specificity: 1),
        .init("biology", "Biology", "microbe", ["biology", "biological", "microbiology", "genetics"], specificity: 1),
        .init("astronomy", "Astronomy", "moon.stars", ["astronomy", "telescope", "stars", "stargazing", "space"], specificity: 1),
        .init("history", "History", "building.columns", ["history", "historical", "archaeology"], specificity: 1),
        .init("graduation", "Education", "studentdesk", ["school", "university", "college", "classroom", "education"], specificity: 1),
        .init("notes", "Notes", "note.text", ["notes", "notebook", "note taking"], specificity: 1),
        .init("library", "Library", "books.vertical", ["library", "libraries", "bookshelf", "bibliography"], specificity: 1),
        .init("journal", "Journal", "book.closed", ["journal", "journaling", "diary", "diaries"], specificity: 1),
        .init("news", "News", "newspaper", ["news", "newspaper", "journalism"], specificity: 1),
        .init("presentation", "Presentations", "rectangle.on.rectangle.angled", ["presentation", "presentations", "slides", "keynote", "powerpoint"], specificity: 1),
        .init("mail", "Email", "envelope", ["email", "mail", "inbox", "newsletter"], specificity: 1),
        .init("chat", "Chat", "bubble.left.and.bubble.right", ["chat", "messaging", "conversation", "conversations"], specificity: 1),
        .init("calendar", "Calendar", "calendar", ["calendar", "schedule", "scheduling", "appointments"], specificity: 1),
        .init("time", "Time", "clock", ["time", "timing", "timer", "timekeeping"], specificity: 1),
        .init("goals", "Goals", "target", ["goal", "goals", "objectives", "milestones"], specificity: 1),
        .init("shopping", "Shopping", "cart", ["shopping", "groceries", "purchases", "ecommerce"], specificity: 1),
        .init("investing", "Investing", "chart.line.uptrend.xyaxis", ["invest", "investing", "investment", "investments", "stocks", "equities"], specificity: 1),
        .init("savings", "Savings", "dollarsign.circle", ["saving", "savings", "retirement", "pension"], specificity: 1),
        .init("payments", "Payments", "creditcard", ["payment", "payments", "creditcard", "billing", "invoices"], specificity: 1),
        .init("legal", "Legal", "scalemass", ["legal", "law", "lawyer", "contracts"], specificity: 1),
        .init("medicine", "Medicine", "cross.case", ["medicine", "medical", "healthcare", "hospital", "doctor"], specificity: 1),
        .init("sleep", "Sleep", "powersleep", ["sleep", "sleeping", "bedtime", "insomnia"], specificity: 1),
        .init("nutrition", "Nutrition", "carrot", ["nutrition", "diet", "diets", "vegetables"], specificity: 1),
        .init("coffee", "Coffee", "cup.and.saucer", ["coffee", "tea", "cafe", "espresso"], specificity: 1),
        .init("baking", "Baking", "birthday.cake", ["bake", "baking", "cake", "cakes", "pastry"], specificity: 1),
        .init("wine", "Wine", "wineglass", ["wine", "wines", "tasting"], specificity: 1),
        .init("gardening", "Gardening", "tree", ["garden", "gardening", "trees", "horticulture"], specificity: 1),
        .init("pets", "Pets", "pawprint", ["pet", "pets", "dog", "dogs", "cat", "cats"], specificity: 1),
        .init("weather", "Weather", "cloud.sun", ["weather", "forecast", "climate"], specificity: 1),
        .init("sustainability", "Sustainability", "arrow.3.trianglepath", ["sustainability", "recycling", "recycle", "environment"], specificity: 1),
        .init("electricity", "Electricity", "bolt", ["electricity", "electrical", "electronics", "circuits"], specificity: 1),
        .init("furniture", "Furniture", "chair.lounge", ["furniture", "interior", "decorating", "decor"], specificity: 1),
        .init("sewing", "Sewing", "scissors", ["sewing", "knitting", "crafts", "crochet"], specificity: 1),
        .init("folder", "General", "folder")
    ]
    public static func named(_ id: String?) -> ProjectIcon? { choices.first { $0.id == id } }
    private static func normalize(_ input: String) -> String {
        input.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// Picker search accepts partial words, titles, aliases and SF Symbol names.
    public static func matching(_ query: String) -> [ProjectIcon] {
        let terms = normalize(query).split(separator: " ").map(String.init)
        return choices.filter { icon in terms.allSatisfy { icon.searchText.contains($0) } }
    }
    // Sidebar rows suggest icons on every render; matching is pure, so remember results.
    private nonisolated(unsafe) static var suggestions: [String: ProjectIcon] = [:]
    private static let suggestionsLock = NSLock()
    public static func suggest(name: String, description: String = "") -> ProjectIcon {
        let key = name + "\u{0}" + description
        if let icon = suggestionsLock.withLock({ suggestions[key] }) { return icon }
        let icon = computeSuggestion(name: name, description: description)
        suggestionsLock.withLock { if suggestions.count > 4096 { suggestions.removeAll() }; suggestions[key] = icon }
        return icon
    }
    private static func computeSuggestion(name: String, description: String) -> ProjectIcon {
        for input in [name, description] {
            let text = " " + normalize(input) + " "
            var best: ProjectIcon?
            for icon in choices where icon.keywords.contains(where: { text.contains(" " + $0 + " ") }) {
                // Keep catalog order as a deterministic tie-breaker; name still precedes description.
                if best == nil || icon.specificity > best!.specificity { best = icon }
            }
            if let best { return best }
        }
        return named("folder")!
    }
    static func suggestion(name: String, projectDirectory: URL) -> ProjectIcon {
        suggest(name: name, description: ProjectNotes.read(projectDirectory)?.goal ?? "")
    }
}

@MainActor extension Coordinator {
    public func projectIcon(_ id: String) -> ProjectIcon { view.projectIcon(id) }
    public func goalIcon(_ goal: Goal) -> ProjectIcon { view.goalIcon(goal) }
    public func projectIconIsChosen(_ id: String) -> Bool { view.projectIconIsChosen(id) }
    /// Agents choose icons when they create projects, and can fill in projects that only have a keyword guess.
    func projectIconTool(_ name: String, args: Object) throws -> Any {
        let icon = string(args["icon"])
        let unknown = "Unknown icon \"\(icon)\"; choose an id from ymux_list_project_icons"
        switch name {
        case "ymux_list_project_icons":
            return ProjectIcon.choices.map { ["id": $0.id, "title": $0.title] as Object }
        case "ymux_set_project_icon":
            guard ProjectIcon.named(icon) != nil else { throw YmuxError.message(unknown) }
            let id = string(args["project_id"])
            try setProjectIcon(id, iconID: icon)
            return ["project_id": id, "icon": icon] as Object
        default:
            guard icon.isEmpty || ProjectIcon.named(icon) != nil else { throw YmuxError.message(unknown + ". Nothing was created.") }
            let project = try createProject(name: string(args["name"]), goal: string(args["goal"]))
            var value: Object = ["id": project.id, "name": project.name]
            if !icon.isEmpty {
                do { try setProjectIcon(project.id, iconID: icon) }
                catch { value["icon_warning"] = "Project created, but its icon was not saved (\(error.localizedDescription)); retry with ymux_set_project_icon" }
            }
            value["icon"] = projectIcon(project.id).id
            return value
        }
    }
    public func setProjectIcon(_ id: String, iconID: String?) throws {
        guard projects.contains(where: { $0.id == id }) else { throw YmuxError.message("Project is no longer in the catalog") }
        guard iconID == nil || ProjectIcon.named(iconID) != nil else { throw YmuxError.message("Choose an available project icon") }
        let before = state.projectIcons
        if state.projectIcons == nil { state.projectIcons = [:] }
        state.projectIcons?[id] = iconID
        do { try persist("project.icon_changed") } catch { state.projectIcons = before; throw error }
    }
}

extension WorkspaceView {
    public func projectIcon(_ id: String) -> ProjectIcon {
        if let icon = ProjectIcon.named(state.projectIcons?[id]) { return icon }
        if let project = projects.first(where: { $0.id == id }) {
            return ProjectIcon.named(project.suggestedIconID) ?? ProjectIcon.suggest(name: project.name)
        }
        return ProjectIcon.suggest(name: URL(fileURLWithPath: id).lastPathComponent)
    }
    public func goalIcon(_ goal: Goal) -> ProjectIcon {
        goalProjectIDs(goal).first.map { projectIcon($0) } ?? ProjectIcon.suggest(name: goal.title)
    }
    /// True when the user (or an agent through ymux_set_project_icon) picked the icon, rather than the keyword guess.
    public func projectIconIsChosen(_ id: String) -> Bool { ProjectIcon.named(state.projectIcons?[id]) != nil }
}
