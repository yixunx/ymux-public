import AppKit
import SwiftUI
import XCTest
import YmuxCore
@testable import YmuxApp

/// The sidebar's top buttons, two to a row where they fit (#489).
final class SidebarNavGridTests: XCTestCase {
    func testEachRowTakesTwoButtonsWhenBothFit() {
        typealias L = SidebarNavLayout
        // Half of 300 less the spacing is 148.
        XCTAssertEqual(L.rows(width: 300, natural: [60, 148], spacing: 4), [[0, 1]])
        XCTAssertEqual(L.rows(width: 299, natural: [60, 148], spacing: 4), [[0], [1]])
        XCTAssertEqual(L.rows(width: 300, natural: [60, 147.2], spacing: 4), [[0, 1]])
        XCTAssertEqual(L.rows(width: 300, natural: [60, 148.2], spacing: 4), [[0], [1]])
        XCTAssertEqual(L.rows(width: 900, natural: [80], spacing: 4), [[0]], "one button takes the row")
        // Row by row: a wide button takes its own row, and the others still pair up.
        XCTAssertEqual(L.rows(width: 260, natural: [90, 90, 144, 90, 113, 161]), [[0, 1], [2], [3, 4], [5]])
        XCTAssertEqual(L.rows(width: 200, natural: [90, 90, 144, 90, 113, 161]), [[0, 1], [2], [3], [4], [5]])
        XCTAssertEqual(L.rows(width: 170, natural: [90, 90, 144, 90, 113, 161]), [[0], [1], [2], [3], [4], [5]])
        // An odd run leaves its widest button alone, so the 144 button keeps its own row
        // once it fits, instead of the buttons after it moving up a place.
        XCTAssertEqual(L.rows(width: 300, natural: [90, 90, 144, 90, 113, 161]), [[0, 1], [2], [3, 4], [5]])
        XCTAssertEqual(L.rows(width: 330, natural: [90, 90, 144, 90, 113, 161]), [[0, 1], [2, 3], [4, 5]])
        XCTAssertEqual(L.rows(width: .infinity, natural: [90, 90, 90, 113, 161]), [[0, 1], [2, 3], [4]], "the widest of an odd run is last here")
        XCTAssertEqual(L.rows(width: .infinity, natural: [80, 80, 80]), [[0, 1], [2]], "a tie leaves the last alone")
        XCTAssertEqual(L.rows(width: .infinity, natural: [150, 80, 80]), [[0], [1, 2]])

        // Wider never means more rows, and the arrangement is a function of the width alone,
        // so a drag goes through the same arrangements at the same widths each way.
        let natural: [CGFloat] = [89, 90, 144, 90, 113, 161]
        var last = Int.max, changes = 0, previous: [[Int]] = []
        for width in stride(from: CGFloat(150), through: 500, by: 0.5) {
            let rows = L.rows(width: width, natural: natural)
            XCTAssertLessThanOrEqual(rows.count, last, "width \(width)")
            if rows != previous { changes += 1 }
            last = rows.count; previous = rows
        }
        XCTAssertEqual(last, 3)
        XCTAssertEqual(changes, 4, "six rows, five, four, three: one change each")
    }

    func testFramesShareOrSpanTheRow() {
        typealias Slot = SidebarNavLayout.Slot
        let natural: [CGFloat] = [90, 90, 144, 90, 113]
        XCTAssertEqual(SidebarNavLayout.slots(width: 260, natural: natural), [Slot(row: 0, column: 0, span: 1), Slot(row: 0, column: 1, span: 1),
                                                                             Slot(row: 1, column: 0, span: 2),
                                                                             Slot(row: 2, column: 0, span: 1), Slot(row: 2, column: 1, span: 1)])
        XCTAssertEqual(SidebarNavLayout.height(rows: 4), 4 * 26 + 3 * 4)
        XCTAssertEqual(SidebarNavLayout.height(rows: 0), 0)

        // Whole points; the right button takes the odd point; a button alone spans the row.
        let frames = SidebarNavLayout.frames(width: 261, natural: natural)
        XCTAssertEqual(frames[0], CGRect(x: 0, y: 0, width: 128, height: 26))
        XCTAssertEqual(frames[1], CGRect(x: 132, y: 0, width: 129, height: 26))
        XCTAssertEqual(frames[2], CGRect(x: 0, y: 30, width: 261, height: 26))
        XCTAssertEqual(frames[4], CGRect(x: 132, y: 60, width: 129, height: 26))
    }

    /// The reserve covers a semibold label and a one-digit count where applicable.
    @MainActor func testButtonsKeepRoomForTheirMarks() {
        _ = NSApplication.shared
        for nav in SidebarNav.allCases {
            let badge: SidebarNavBadge? = nav.showsCount ? .count(8, .unread, help: nil) : nil
            let emphasized = nav.emphasizable
            for (emphasis, mark) in [(emphasized, badge), (false, nil)] {
                let host = NSHostingView(rootView: SidebarNavButtonFace(title: nav.label, symbol: nav.symbol, emphasized: emphasis, badge: mark,
                    appearance: SidebarNavAppearance(theme: .classic, selected: false, state: .rest)).environment(\.workspaceTheme, .classic))
                XCTAssertLessThanOrEqual(host.fittingSize.width, nav.reservedWidth + 0.01, "\(nav) \(emphasis)")
            }
            let full = NSHostingView(rootView: SidebarNavButtonFace(title: nav.label, symbol: nav.symbol, emphasized: emphasized, badge: badge,
                appearance: SidebarNavAppearance(theme: .classic, selected: false, state: .rest)).environment(\.workspaceTheme, .classic))
            XCTAssertGreaterThan(full.fittingSize.width, nav.reservedWidth - 2, "\(nav): the reserve follows the face's metrics")
        }
        let widths = SidebarNav.allCases.map(\.reservedWidth)
        XCTAssertEqual(SidebarNavLayout.rows(width: 260, natural: widths), [[0, 1], [2, 3]])
        XCTAssertEqual(SidebarNavLayout.rows(width: 200, natural: widths), [[0, 1], [2], [3]])
        XCTAssertEqual(SidebarNav.scheduled.label, "Scheduled")
        XCTAssertEqual(SidebarNav.scheduled.title, "Scheduled goals", "VoiceOver and tooltips keep the full title")
    }

    func testAppearanceFollowsEveryTheme() {
        for theme in WorkspaceTheme.allCases {
            let sidebar = theme.color(.sidebar) as String
            let looks = SidebarNavAppearance.State.allCases.map { SidebarNavAppearance(theme: theme, selected: false, state: $0) }
            XCTAssertEqual(Set(looks.map(\.fill)).count, 3, "\(theme.rawValue): rest, hover and press differ")
            XCTAssertFalse(looks.contains { $0.fill == sidebar }, "\(theme.rawValue): a button stands out from the sidebar")
            XCTAssertEqual(looks[0].stroke, SidebarNavAppearance.border(theme), theme.rawValue)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(looks[0].stroke, sidebar), SidebarNavAppearance.minimumBorderContrast, "\(theme.rawValue): the border shows")
            if WorkspaceTheme.contrast(theme.color(.border), sidebar) >= SidebarNavAppearance.minimumBorderContrast {
                XCTAssertEqual(looks[0].stroke, theme.color(.border) as String, "\(theme.rawValue): the theme's own border")
            }
            let selected = SidebarNavAppearance(theme: theme, selected: true, state: .rest)
            XCTAssertEqual(selected.fill, theme.color(.selection) as String, "\(theme.rawValue): the current page looks like a selected row")
            XCTAssertNotEqual(selected, looks[0], theme.rawValue)
            XCTAssertNotEqual(SidebarNavAppearance(theme: theme, selected: true, state: .pressed).fill, selected.fill, theme.rawValue)
        }
    }

    @MainActor func testCountsDoNotMoveButtonsAtTheBreakpoint() {
        _ = NSApplication.shared
        let width = 2 * SidebarNav.scheduled.reservedWidth + SidebarNavLayout.spacing
        for count in [0, 1, 12, 100] {
            let grid = SidebarNavGridLayout {
                ForEach(SidebarNav.allCases, id: \.self) { nav in
                    SidebarNavButtonFace(title: nav.label, symbol: nav.symbol, emphasized: nav.emphasizable && count > 0,
                        badge: nav.showsCount && count > 0 ? .count(count, .unread, help: nil) : nil,
                        appearance: SidebarNavAppearance(theme: .classic, selected: false, state: .rest))
                        .layoutValue(key: SidebarNavReservedWidth.self, value: nav.reservedWidth)
                }
            }
            let host = NSHostingController(rootView: grid)
            XCTAssertEqual(host.sizeThatFits(in: CGSize(width: width, height: 500)).height, SidebarNavLayout.height(rows: 2))
            XCTAssertEqual(host.sizeThatFits(in: CGSize(width: width - 1, height: 500)).height, SidebarNavLayout.height(rows: 3))
        }
    }

    func testSpecSelectsOnlyItsOwnPages() {
        XCTAssertEqual(SidebarNavSpec(selected: .newGoal).selected, .newGoal)
        XCTAssertEqual(SidebarNavSpec(selected: .scheduledGoals).selected, .scheduled)
        XCTAssertNil(SidebarNavSpec(selected: .goal("g")).selected)
        XCTAssertNil(SidebarNavSpec(selected: nil).selected)
        XCTAssertNil(SidebarNavSpec(selected: .manager).selected)
        XCTAssertNil(SidebarNavSpec(selected: .quickChat).selected)
        XCTAssertEqual(SidebarNavSpec(selected: nil).destinations, [.overview, .newGoal, .scheduledGoals])
        XCTAssertNil(SidebarRow.navigation(SidebarNavSpec(selected: .overview)).destination)
    }

    @MainActor func testRowFollowsTheSidebarsWidth() throws {
        let fixture = try Fixture(selected: .overview, manager: true)
        defer { fixture.close() }
        let outline = fixture.controller.outline
        let item = try XCTUnwrap(outline.item(atRow: 0) as? SidebarOutlineItem)
        guard case .navigation(let spec) = item.row else { return XCTFail("row 0 is \(item.row)") }
        XCTAssertEqual(spec.items, [.inbox, .overview, .newGoal, .scheduled])
        XCTAssertEqual(spec.selected, .overview)
        XCTAssertEqual(outline.selectedRow, -1, "a button's page selects no row")
        XCTAssertEqual(outline.frameOfCell(atColumn: 0, row: 0), outline.rect(ofRow: 0).insetBy(dx: 10, dy: 0))
        let cell = try XCTUnwrap(outline.view(atColumn: 0, row: 0, makeIfNecessary: false) as? SidebarCellView)
        XCTAssertEqual(cell.frame.minX, 10)
        XCTAssertEqual(cell.frame.width, outline.bounds.width - 20)

        for width: CGFloat in [420, 280, 220, 280, 420] {
            fixture.resize(width: width)
            // Use the actual section gap in this outline as the reference, including after a resize.
            let groupGap = outline.rect(ofRow: 3).minY - outline.rect(ofRow: 2).maxY
            XCTAssertGreaterThan(groupGap, 0)
            let buttons = SidebarNavLayout.height(rows: width == 220 ? 3 : 2)
            let lastButtonBottom = outline.rect(ofRow: 0).minY + buttons
            XCTAssertEqual(outline.rect(ofRow: 1).minY - lastButtonBottom, groupGap)
            XCTAssertEqual(outline.rect(ofRow: 1).height, 30)
            XCTAssertEqual(outline.rect(ofRow: 2).height, 30)
            XCTAssertEqual(outline.rect(ofRow: 2).maxY - outline.rect(ofRow: 0).minY, buttons + groupGap + 60)
            XCTAssertEqual((outline.item(atRow: 1) as? SidebarOutlineItem)?.row, .manager)
            XCTAssertEqual((outline.item(atRow: 2) as? SidebarOutlineItem)?.row, .quickChat)
            guard case .header = (outline.item(atRow: 3) as? SidebarOutlineItem)?.row else { return XCTFail("expected section") }
        }
    }

    /// Drive the outline itself so the boundary between button navigation and native selection
    /// is exercised in both directions, including a workspace without a manager.
    @MainActor func testArrowsStepThroughButtonsDiscussionsAndGoals() throws {
        for manager in [true, false] {
            let fixture = try Fixture(selected: .overview, manager: manager)
            defer { fixture.close() }
            let outline = fixture.controller.outline
            func press(_ down: Bool, expecting destination: Destination) throws {
                let key = down ? "\u{f701}" : "\u{f700}"
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                    timestamp: 0, windowNumber: fixture.window.windowNumber, context: nil, characters: key,
                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: down ? 125 : 126))
                outline.keyDown(with: event)
                fixture.reconfigure()
                XCTAssertEqual(fixture.destination, destination)
                let selected = (outline.item(atRow: outline.selectedRow) as? SidebarOutlineItem)?.row.destination
                XCTAssertEqual(selected, SidebarNavSpec(selected: destination).selected == nil ? destination : nil)
            }
            var path: [Destination] = [.overview, .newGoal, .scheduledGoals]
            if manager { path.append(.manager) }
            path += [.quickChat, .goal(fixture.goal.id)]
            try press(false, expecting: .overview)
            for page in path.dropFirst() { try press(true, expecting: page) }
            for page in path.dropLast().reversed() { try press(false, expecting: page) }
        }
    }

    @MainActor func testDiscussionRunningMarkStaysOnTheIcon() throws {
        _ = NSApplication.shared
        for description in [nil, "What's going on here?"] {
            func row(running: Bool) -> some View {
                DiscussionNavRow(title: "Goal manager", symbol: "sparkles", running: running, unseen: false,
                                 description: description)
            }
            // A trailing spinner takes space away from the title. An overlay doesn't.
            let idle = NSHostingView(rootView: row(running: false))
            let working = NSHostingView(rootView: row(running: true))
            XCTAssertEqual(working.fittingSize, idle.fittingSize)

            for running in [false, true] {
                let renderer = ImageRenderer(content: row(running: running).frame(width: 300, height: 30))
                renderer.scale = 2
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                // Only the play badge extends past the sparkles into the gap before the title.
                let iconEnd = Int(NextGoalRow.iconWidth * renderer.scale)
                let titleStart = Int(NextGoalRow.titleInset * renderer.scale)
                let hasBadge = (iconEnd..<titleStart).contains { x in
                    (0..<(image.pixelsHigh / 2)).contains { y in (image.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }
                }
                XCTAssertEqual(hasBadge, running, description ?? "single manager")
            }
        }
    }

    @MainActor func testClickDiscussionSelectsItsRow() throws {
        let fixture = try Fixture(selected: .newGoal, manager: true)
        defer { fixture.close() }
        let outline = fixture.controller.outline
        for (row, page) in [(1, Destination.manager), (2, .quickChat)] {
            let item = try XCTUnwrap(outline.item(atRow: row) as? SidebarOutlineItem)
            fixture.controller.clicked(item)
            fixture.reconfigure()
            XCTAssertEqual(fixture.destination, page)
            XCTAssertEqual(outline.selectedRow, row)
            XCTAssertTrue(fixture.window.firstResponder === outline)
        }
    }

    /// A click on a button goes to its page and gives the sidebar the keys, as a row's click does.
    @MainActor func testButtonSelectsItsPage() throws {
        let fixture = try Fixture(selected: .overview)
        defer { fixture.close() }
        fixture.controller.select(.scheduledGoals)
        XCTAssertEqual(fixture.destination, .scheduledGoals)
        XCTAssertTrue(fixture.window.firstResponder === fixture.controller.outline)
        fixture.reconfigure()
        guard case .navigation(let spec)? = (fixture.controller.outline.item(atRow: 0) as? SidebarOutlineItem)?.row else { return XCTFail("no buttons") }
        XCTAssertEqual(spec.selected, .scheduled)
    }

    /// Renders every button state in a few themes, for the report's screenshots, when
    /// YMUX_NAV_GALLERY names a folder. Without it, the faces are still laid out.
    @MainActor func testGallery() throws {
        _ = NSApplication.shared
        let out = ProcessInfo.processInfo.environment["YMUX_NAV_GALLERY"].map { URL(fileURLWithPath: $0) }
        let themes = ["classic", "github-light", "monokai", "switchboard", "lantern", "overcast", "everforest-light", "midnight"]
        for id in themes {
            let theme = WorkspaceTheme.resolve(id)
            func face(_ nav: SidebarNav, _ selected: Bool, _ state: SidebarNavAppearance.State, badge: SidebarNavBadge? = nil) -> some View {
                SidebarNavButtonFace(title: nav.label, symbol: nav.symbol, emphasized: badge != nil, badge: badge,
                                     appearance: SidebarNavAppearance(theme: theme, selected: selected, state: state))
            }
            let view = VStack(alignment: .leading, spacing: 10) {
                Text("\(theme.title): rest · hover · pressed · selected · selected pressed").font(.caption).foregroundStyle(theme.secondaryTextColor)
                HStack(spacing: 6) {
                    face(.overview, false, .rest); face(.overview, false, .hovered); face(.overview, false, .pressed)
                    face(.overview, true, .rest); face(.overview, true, .pressed)
                }.frame(width: 640, height: 26)
                Text("Badges, a working agent, and a narrow button").font(.caption).foregroundStyle(theme.secondaryTextColor)
                HStack(spacing: 6) {
                    face(.inbox, false, .rest, badge: .count(54, .attention, help: nil))
                    DiscussionNavRow(title: "Goal manager", symbol: "sparkles", running: true, unseen: true, inboxCount: 3)
                    DiscussionNavRow(title: "Quick chat", symbol: "bubble.left.and.text.bubble.right", running: false, unseen: true)
                    face(.scheduled, false, .rest, badge: .count(120, .unread, help: nil))
                }.frame(width: 640, height: 26)
                HStack(spacing: 6) {
                    face(.scheduled, false, .rest, badge: .count(2, .unread, help: nil)).frame(width: 110)
                    face(.inbox, false, .rest, badge: .count(7, .attention, help: nil)).frame(width: 70)
                }.frame(height: 26)
            }
            .padding(14)
            .frame(width: 668, alignment: .leading)
            .background(theme.sidebarColor)
            .environment(\.workspaceTheme, theme)
            .environment(\.colorScheme, theme.colorScheme)
            let host = NSHostingView(rootView: view)
            host.appearance = theme.appearance
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 100, id)
            guard let out, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent("states-\(id).png"))
        }
    }
}

/// A sidebar on a fresh coordinator with one goal and an optional manager.
@MainActor private final class Fixture {
    let directory: URL
    let model: Coordinator
    let goal: Goal
    let controller = SidebarOutlineController()
    let window: NSWindow
    var destination: Destination?

    init(selected: Destination, manager: Bool = false) throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model = try Coordinator(directory: directory)
        goal = Goal(managerID: "manager", title: "Trip")
        if manager { model.state.sessions = [Session(projectID: "meta", title: "Goal manager", workspace: "meta", manager: true)] }
        model.state.goals = [goal]
        model.projection.applyIfStale()
        destination = selected
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = controller.scroll
        reconfigure()
        settle()
    }

    func reconfigure() {
        let binding = Binding<Destination?>(get: { [unowned self] in self.destination }, set: { [unowned self] in self.destination = $0 })
        controller.configure(SidebarOutline(model: model, remotes: [], destination: binding, selected: destination,
            grouping: "status", sections: .init(collapsed: [], snoozed: false, done: false, background: false,
                                              closedRuns: false, doneLimit: 25, closedLimit: 25),
            memory: SidebarMemory(), theme: .classic, inbox: InboxController(), enterInbox: {},
            drag: GoalSidebarDrag(), reviewDrag: ReviewDrag(), setOpen: { _, _ in }, showMore: { _ in }))
    }

    /// Lays out, then lets the rows' measured heights land (they change on the next turn).
    func settle() {
        for _ in 0..<4 {
            controller.scroll.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    func resize(width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: 600))
        settle()
    }

    func close() {
        window.contentView = nil
        try? FileManager.default.removeItem(at: directory)
    }
}
