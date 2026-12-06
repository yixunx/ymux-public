import Foundation
import YmuxProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

extension HostService {
    /// Scope every chunk to the goal's current text. Historical copies of actions
    /// in ledger metadata (including quoted/completed actions) confer no access.
    func linkedFile(_ query: HostAPI.AttachmentQuery) throws -> HostAPI.AttachmentChunk {
        let missing = HostAPI.Failure(.notFound, "This goal has no accessible file at that link")
        guard let url = LedgerMarkdown.linkURL(query.path), let authoredPath = LedgerMarkdown.fileLinkPath(url),
              let path = LedgerMarkdown.normalizedFileLinkPath(authoredPath),
              let goal = model.state.goals?.first(where: { $0.id == query.goalID }) else { throw missing }
        let actions = goal.status == "done" ? [] : goal.humanActions
        let texts = [goal.detail] + (goal.ledgerEntries ?? []).filter { $0.deletedAt == nil }.map(\.body) + actions
        guard texts.contains(where: { text in
            LedgerMarkdown.linkedFilePaths(in: text).contains { $0.utf8.elementsEqual(path.utf8) }
        }), let handle = Self.openLinkedFile(path) else { throw missing }
        defer { try? handle.close() }
        let offset = query.offset ?? 0
        let length = min(query.length ?? HostAPI.AttachmentChunk.maximumLength, HostAPI.AttachmentChunk.maximumLength)
        guard offset >= 0, length > 0 else { throw HostAPI.Failure(.badRequest, "offset must be 0 or more and length more than 0") }
        do {
            return try chunk(from: handle, goalID: goal.id, path: path, offset: offset, length: length)
        } catch let error as HostAPI.Failure {
            throw error
        } catch {
            throw missing
        }
    }

    /// Walk from a directory descriptor with O_NOFOLLOW at every step. A
    /// separate check followed by reopening the path could race a symlink swap.
    private static func openLinkedFile(_ path: String) -> FileHandle? {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return nil }
        var parent = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        for part in parts.dropLast() {
            let child = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { return nil }
            close(parent)
            parent = child
        }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
