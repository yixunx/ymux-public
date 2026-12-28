import Foundation
import YmuxPrompts

/// How to write a guided review (#188). `ymux_review_diff` returns this with the
/// change units, so an agent reads it each time it writes or revises a guide,
/// whatever its provider. The text is prompts/guides/review-writing.md; the soft warnings in
/// `ReviewGuides.warnings` follow the same rules.
public enum ReviewWritingGuide {
    public static let text = Prompt.reviewWritingGuide.text(["media_count": "\(ReviewMedia.countLimit)", "media_mb": "\(ReviewMedia.versionLimit / 1024 / 1024)",
                                                             "picture_mb": "\(ReviewMedia.imageLimit / 1024 / 1024)", "video_mb": "\(ReviewMedia.videoLimit / 1024 / 1024)"])
}
