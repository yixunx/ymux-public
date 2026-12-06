import Foundation

/// Moving a goal between hosts (feature `goal.move`, protocol 2; docs/goal-handover.md).
/// The Mac drives every move, as its source or its target; the remote host answers.
/// Every method is idempotent by `moveID`, so the Mac repeats anything whose answer it
/// didn't get. A move's package is files, sent in chunks; `digest` is the SHA-256 of
/// its `manifest.json`, which ties the source's commit to what the target imported.
extension HostAPI {
    /// Where a goal stands in a move, on the goal itself (`Goal.move`, `WorkspaceGoal.move`).
    /// Its fields live in one immutable object, so a goal (copied often, and nil here for
    /// almost every goal) grows by a pointer, not by the mark's five fields.
    public struct MoveMark: Codable, Sendable, Equatable {
        public enum Stage: String, Codable, Sendable {
            /// On the source, between the start and the commit: frozen, nothing new starts.
            case leaving
            /// On the target, between the import and the activation: inert.
            case arriving
            /// On the source after the commit: a done stub; the goal lives on `peerName`.
            case moved
        }
        private final class Fields: Sendable {
            let moveID: String, stage: Stage, peerName: String, peerHostID: String, since: Date, status: String?
            init(moveID: String, stage: Stage, peerName: String, peerHostID: String, since: Date, status: String?) {
                self.moveID = moveID; self.stage = stage; self.peerName = peerName; self.peerHostID = peerHostID; self.since = since; self.status = status
            }
        }
        private var fields: Fields
        public var moveID: String { fields.moveID }
        public var stage: Stage { fields.stage }
        /// The other host: the target while leaving or moved, the source while arriving.
        public var peerName: String { fields.peerName }
        public var peerHostID: String { fields.peerHostID }
        public var since: Date { fields.since }
        /// What a leaving goal waits for, in the user's words ("Waiting for Lead to finish its turn").
        public var status: String? {
            get { fields.status }
            set { fields = Fields(moveID: moveID, stage: stage, peerName: peerName, peerHostID: peerHostID, since: since, status: newValue) }
        }
        public init(moveID: String, stage: Stage, peerName: String, peerHostID: String, since: Date = Date(), status: String? = nil) {
            fields = Fields(moveID: moveID, stage: stage, peerName: peerName, peerHostID: peerHostID, since: since, status: status)
        }
        private enum CodingKeys: String, CodingKey { case moveID, stage, peerName, peerHostID, since, status }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(moveID: try c.decode(String.self, forKey: .moveID), stage: try c.decode(Stage.self, forKey: .stage), peerName: try c.decode(String.self, forKey: .peerName),
                      peerHostID: try c.decode(String.self, forKey: .peerHostID), since: try c.decode(Date.self, forKey: .since), status: try c.decodeIfPresent(String.self, forKey: .status))
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(moveID, forKey: .moveID); try c.encode(stage, forKey: .stage); try c.encode(peerName, forKey: .peerName)
            try c.encode(peerHostID, forKey: .peerHostID); try c.encode(since, forKey: .since); try c.encodeIfPresent(status, forKey: .status)
        }
        public static func == (a: MoveMark, b: MoveMark) -> Bool {
            a.fields === b.fields || (a.moveID == b.moveID && a.stage == b.stage && a.peerName == b.peerName && a.peerHostID == b.peerHostID && a.since == b.since && a.status == b.status)
        }
    }

    /// A move's record on one host. Source: stopping → (needsDecision →) packed → committed,
    /// or cancelled. Target: receiving → imported → active, or discarded. `none`: unknown move.
    public enum MoveStage: String, Codable, Sendable, Equatable {
        case none, stopping, needsDecision, packed, committed, cancelled
        case receiving, imported, active, discarded
        /// The goal is (or stays) on this host for good: nothing more happens to this move here.
        public var isFinal: Bool { [.none, .committed, .cancelled, .active, .discarded].contains(self) }
    }

    public struct MoveFile: Codable, Sendable, Equatable {
        /// Relative to the package, `/`-separated, no `..`.
        public var path: String
        public var size: Int64
        public var sha256: String
        public init(path: String, size: Int64, sha256: String) { self.path = path; self.size = size; self.sha256 = sha256 }
        /// A package path the receiver may write: relative, plain components only.
        public static func isSafePath(_ path: String) -> Bool {
            guard !path.isEmpty, path.count <= 1024, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
            return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }
    }

    /// `move.status` and the answer to most move methods.
    public struct MoveStatus: Codable, Sendable, Equatable {
        public var moveID: String
        /// source or target; empty for `none`.
        public var role: String
        public var stage: MoveStage
        public var goalIDs: [String]
        /// While stopping: what the source still waits for.
        public var waitingFor: [String]
        /// At needsDecision: the deliveries whose outcome is unknown.
        public var decision: [String]?
        /// Once packed (source) or offered (target): the package's files and the manifest's digest.
        public var files: [MoveFile]?
        public var digest: String?
        /// The last thing that went wrong; the move stays where `stage` says.
        public var error: String?
        public init(moveID: String, role: String = "", stage: MoveStage = .none, goalIDs: [String] = [], waitingFor: [String] = [], decision: [String]? = nil, files: [MoveFile]? = nil, digest: String? = nil, error: String? = nil) {
            self.moveID = moveID; self.role = role; self.stage = stage; self.goalIDs = goalIDs; self.waitingFor = waitingFor
            self.decision = decision; self.files = files; self.digest = digest; self.error = error
        }
    }

    /// What a move would do, before anything stops: the source's side (`move.preflight`).
    public struct MovePreflight: Codable, Sendable, Equatable {
        public struct Checkout: Codable, Sendable, Equatable {
            public var path: String
            /// The repository's remote URL (origin, else the first remote); empty without one.
            public var repository: String
            public var branch: String?
            /// Files with uncommitted changes, untracked ones included.
            public var uncommitted: Int
            /// Ignored files and folders that stay behind, the first 20, and how many in all.
            public var ignored: [String]
            public var ignoredCount: Int
            /// Why it can't move (not a git checkout, git failed).
            public var problem: String?
            /// Nil on older sources. When true, repository is the origin URL.
            public var hasOrigin: Bool?
            /// Nil on older sources.
            public var partialClone: Bool?
            /// Whether the source can exclude history known to its remote.
            public var hasBundleBase: Bool?
            public init(path: String, repository: String, branch: String? = nil, uncommitted: Int = 0, ignored: [String] = [], ignoredCount: Int = 0,
                        problem: String? = nil, hasOrigin: Bool? = nil, partialClone: Bool? = nil, hasBundleBase: Bool? = nil) {
                self.path = path; self.repository = repository; self.branch = branch; self.uncommitted = uncommitted; self.ignored = ignored; self.ignoredCount = ignoredCount; self.problem = problem
                self.hasOrigin = hasOrigin; self.partialClone = partialClone; self.hasBundleBase = hasBundleBase
            }
        }
        public var goalID: String
        public var goalTitles: [String]
        public var sessionCount: Int
        public var running: [RunningAgent]
        public var checkouts: [Checkout]
        /// The project folders' names.
        public var projects: [String]
        /// The providers the moved agents use (claude, codex).
        public var providers: [String]
        /// Why it can't move at all.
        public var blockers: [String]
        public init(goalID: String, goalTitles: [String], sessionCount: Int, running: [RunningAgent], checkouts: [Checkout], projects: [String], providers: [String], blockers: [String]) {
            self.goalID = goalID; self.goalTitles = goalTitles; self.sessionCount = sessionCount; self.running = running; self.checkouts = checkouts
            self.projects = projects; self.providers = providers; self.blockers = blockers
        }
    }

    /// `move.probe`: what the target already has.
    public struct MoveProbe: Codable, Sendable, Equatable {
        public var repositories: [String]; public var projects: [String]; public var providers: [String]
        /// Subset of repositories that have an origin URL the target may try.
        public var origins: [String]?
        public init(repositories: [String], projects: [String], providers: [String], origins: [String]? = nil) {
            self.repositories = repositories; self.projects = projects; self.providers = providers; self.origins = origins
        }
    }
    public struct MoveProbeResult: Codable, Sendable, Equatable {
        /// Remote URL → the clone's path, for the repositories it has.
        public var repositories: [String: String]
        /// The projects it has, by folder name.
        public var projects: [String]
        /// The providers that can start work there now.
        public var providers: [String]
        /// Where the target can clone from origin if a repository is missing.
        public var clonePaths: [String: String]?
        /// Folders searched by the target. Nil on older targets.
        public var repositoryFolders: [String]?
        public init(repositories: [String: String], projects: [String], providers: [String], clonePaths: [String: String]? = nil, repositoryFolders: [String]? = nil) {
            self.repositories = repositories; self.projects = projects; self.providers = providers
            self.clonePaths = clonePaths; self.repositoryFolders = repositoryFolders
        }
        public func fullRepositories(for checkouts: [MovePreflight.Checkout]) -> [String] {
            checkouts.map(\.repository).filter { !$0.isEmpty && repositories[$0] == nil && clonePaths?[$0] == nil }
        }
    }

    public struct MoveRef: Codable, Sendable, Equatable { public var moveID: String; public init(moveID: String) { self.moveID = moveID } }
    public struct MoveBegin: Codable, Sendable, Equatable {
        public var moveID: String; public var goalID: String
        /// The target: this Mac.
        public var peerHostID: String; public var peerName: String
        /// Interrupt running turns instead of waiting for them.
        public var interrupt: Bool
        /// Repositories (remote URLs) the target doesn't have: their bundles carry the whole history.
        public var fullRepositories: [String]
        public init(moveID: String, goalID: String, peerHostID: String, peerName: String, interrupt: Bool, fullRepositories: [String] = []) {
            self.moveID = moveID; self.goalID = goalID; self.peerHostID = peerHostID; self.peerName = peerName; self.interrupt = interrupt; self.fullRepositories = fullRepositories
        }
    }
    /// At needsDecision: move anyway (true) or cancel (false). Also `interrupt` while stopping.
    public struct MoveDecision: Codable, Sendable, Equatable {
        public var moveID: String; public var proceed: Bool?; public var interrupt: Bool?
        public init(moveID: String, proceed: Bool? = nil, interrupt: Bool? = nil) { self.moveID = moveID; self.proceed = proceed; self.interrupt = interrupt }
    }
    public struct MoveRead: Codable, Sendable, Equatable {
        public var moveID: String; public var path: String; public var offset: Int64
        public init(moveID: String, path: String, offset: Int64) { self.moveID = moveID; self.path = path; self.offset = offset }
    }
    public struct MoveChunk: Codable, Sendable, Equatable {
        public var moveID: String; public var path: String; public var offset: Int64; public var data: Data
        public init(moveID: String, path: String, offset: Int64, data: Data) { self.moveID = moveID; self.path = path; self.offset = offset; self.data = data }
        /// Bytes per `move.read` or `move.write`: about 5.4 MB of base64, far under a line's limit.
        public static let maximumLength = 4 * 1024 * 1024
    }
    public struct MoveWritten: Codable, Sendable, Equatable {
        /// How much of the file the target now has.
        public var size: Int64
        public init(size: Int64) { self.size = size }
    }
    public struct MoveCommit: Codable, Sendable, Equatable {
        public var moveID: String; public var digest: String
        public init(moveID: String, digest: String) { self.moveID = moveID; self.digest = digest }
    }
    public struct MoveOffer: Codable, Sendable, Equatable {
        public var moveID: String
        /// The source: this Mac.
        public var peerHostID: String; public var peerName: String
        public var files: [MoveFile]; public var digest: String
        public init(moveID: String, peerHostID: String, peerName: String, files: [MoveFile], digest: String) {
            self.moveID = moveID; self.peerHostID = peerHostID; self.peerName = peerName; self.files = files; self.digest = digest
        }
    }
}
