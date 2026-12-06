import Foundation

/// Which of the goal's open requests the composer's reply answers (#261), as on
/// the Mac (#228): an empty reply box opens answering the first open request, the
/// target stays while you type, and you can change it or reply to the discussion.
enum ReplyTarget {
    /// The target when an empty reply box gets focus: the current one while it's
    /// still open, otherwise the first request (nil when there are none).
    static func opening(current: String?, requests: [String]) -> String? {
        if let current, requests.contains(current) { return current }
        return requests.first
    }
    /// The target as sent: nil once the request is no longer open (done, or answered elsewhere).
    static func valid(_ current: String?, requests: [String]) -> String? {
        guard let current, requests.contains(current) else { return nil }
        return current
    }
}

/// How much of a goal's discussion the page lays out (#261). The page lays out its
/// posts eagerly so its height is exact and it opens on the newest post; a lazy stack
/// estimated the heights of long posts it hadn't drawn and opened on blank space. So
/// it shows the newest `page` posts and grows by a page when you scroll to the top,
/// first from the cache, then from the Mac.
enum DiscussionWindow {
    static let page = 30
    enum Step: Equatable { case none, grow(Int), load }
    /// What reaching the top does, with `shown` posts laid out of `cached`.
    static func step(shown: Int, cached: Int, hasOlder: Bool) -> Step {
        if cached > shown { return .grow(min(cached, shown + page)) }
        return hasOlder ? .load : .none
    }
}
