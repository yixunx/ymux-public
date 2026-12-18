import SwiftUI
import XCTest
import YmuxProtocol
@testable import ymux

@MainActor final class DiscussionPositionTests: XCTestCase {
    private class History: ObservableObject {
        @Published var shown = 30
        let entries = (1...90).map { n in
            HostAPI.Entry(id: "\(n)", author: "Observer", authorID: "lead", kind: "message",
                          markdown: "Report \(n)", actions: [], createdAt: Date(), revision: 1)
        }
    }

    private struct Page: View {
        @ObservedObject var history: History
        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Header").frame(height: 130)
                        if history.shown < 90 { Button("Show earlier posts") { history.shown += 30 } }
                        DiscussionEntries(entries: history.entries.suffix(history.shown)) { entry in
                            Text(entry.markdown).frame(height: 100)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }.padding(16)
                }
                .defaultScrollAnchor(.bottom)
                // Programmatic scrolling has no interacting phase. Disable the initial
                // follow-to-bottom in the discussion's regular scrolling modifier.
                .modifier(DiscussionScrolling(proxy: proxy, hasOlder: history.shown < 90,
                                              key: [history.shown, 90], keepPlace: true) { history.shown += 30 })
            }
        }
    }

    func testPrependingAPageKeepsExistingPostsInPlaceEvenWhenTheButtonDisappears() async throws {
        let history = History()
        let host = UIHostingController(rootView: Page(history: history))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func findScroll(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.compactMap(findScroll).first
        }
        try await Task.sleep(for: .milliseconds(300))
        let scroll = try XCTUnwrap(findScroll(host.view))
        for y in [0.0, 360.0] {
            scroll.contentOffset.y = y - scroll.adjustedContentInset.top
            // Give SwiftUI a layout pass to observe that we left the initial bottom anchor.
            try await Task.sleep(for: .milliseconds(200))
            // The distance from each old row to the bottom of the content is unchanged.
            let before = scroll.contentSize.height - scroll.contentOffset.y
            history.shown += 30
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(scroll.contentSize.height - scroll.contentOffset.y, before, accuracy: 1)
            XCTAssertGreaterThan(scroll.contentOffset.y, 2_000)
        }
    }
}
