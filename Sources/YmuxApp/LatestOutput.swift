import SwiftUI
import YmuxCore

/// A session's latest output, refreshed while its turn streams without re-rendering the window.
struct LatestOutput<Content: View>: View {
    @ObservedObject var output: LiveOutput
    let session: Session
    @ViewBuilder let content: (String) -> Content
    var body: some View { content(output.text[session.id] ?? session.latestOutput) }
}
