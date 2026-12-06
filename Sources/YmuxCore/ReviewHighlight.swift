import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Syntax highlighting for the Review tab (#188 round 2). highlight.js
/// (BSD-3-Clause, embedded by `scripts/vendor-highlightjs.sh`) runs in the
/// system's JavaScriptCore shell (`jsc`), in helper processes the app starts,
/// never in the page, whose JavaScript stays off. Its token spans are read back, the text re-escaped by ymux, and
/// split per line so a multi-line comment or string is colored on every line.
/// Results are cached by language and content hash.
public enum ReviewHighlight {
    /// Texts longer than this stay plain, and a load stops highlighting after `loadLimit`.
    public static let textLimit = 1_000_000
    public static let loadLimit = 12_000_000
    /// How long highlight.js may take on one text, and on one load; past that
    /// the text shows plain (review R23-3).
    public static let timeLimit: TimeInterval = 2
    public static let loadTimeLimit: TimeInterval = 8

    // MARK: Languages

    static let extensions: [String: String] = [
        "swift": "swift", "kt": "kotlin", "kts": "kotlin", "java": "java", "go": "go", "rs": "rust",
        "py": "python", "pyi": "python", "pyw": "python",
        "ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "typescript",
        "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascript",
        "c": "c", "h": "cpp", "cc": "cpp", "cpp": "cpp", "cxx": "cpp", "hpp": "cpp", "hh": "cpp", "hxx": "cpp", "ipp": "cpp", "inl": "cpp",
        "m": "objectivec", "mm": "objectivec", "cs": "csharp", "csx": "csharp",
        "rb": "ruby", "rake": "ruby", "gemspec": "ruby", "podspec": "ruby", "php": "php", "phtml": "php",
        "sh": "bash", "bash": "bash", "zsh": "bash", "ksh": "bash", "command": "bash", "fish": "bash",
        "sql": "sql", "psql": "sql", "yml": "yaml", "yaml": "yaml", "json": "json", "jsonc": "json", "json5": "json", "jsonl": "json", "geojson": "json",
        "toml": "ini", "ini": "ini", "cfg": "ini", "conf": "ini", "editorconfig": "ini", "properties": "properties", "env": "bash",
        "md": "markdown", "markdown": "markdown", "mdx": "markdown",
        "html": "xml", "htm": "xml", "xhtml": "xml", "xml": "xml", "svg": "xml", "plist": "xml", "storyboard": "xml", "xib": "xml", "entitlements": "xml",
        "xcscheme": "xml", "vue": "xml", "csproj": "xml", "props": "xml", "targets": "xml",
        "css": "css", "scss": "scss", "sass": "scss", "less": "less",
        "dockerfile": "dockerfile", "containerfile": "dockerfile", "mk": "makefile", "mak": "makefile", "make": "makefile",
        "gradle": "groovy", "groovy": "groovy", "proto": "protobuf", "lua": "lua", "pl": "perl", "pm": "perl", "r": "r",
        "scala": "scala", "sc": "scala", "dart": "dart", "ex": "elixir", "exs": "elixir", "hs": "haskell", "clj": "clojure", "cljs": "clojure", "edn": "clojure",
        "erl": "erlang", "hrl": "erlang", "cmake": "cmake", "ps1": "powershell", "psm1": "powershell", "jl": "julia", "ml": "ocaml", "mli": "ocaml",
        "fs": "fsharp", "fsx": "fsharp", "tex": "latex", "nix": "nix", "graphql": "graphql", "gql": "graphql", "diff": "diff", "patch": "diff",
        "vb": "vbnet", "wat": "wasm",
    ]
    static let names: [String: String] = [
        "dockerfile": "dockerfile", "containerfile": "dockerfile", "makefile": "makefile", "gnumakefile": "makefile",
        "gemfile": "ruby", "rakefile": "ruby", "podfile": "ruby", "brewfile": "ruby", "fastfile": "ruby", "vagrantfile": "ruby", "appfile": "ruby",
        "cmakelists.txt": "cmake", "jenkinsfile": "groovy", "nginx.conf": "nginx",
        ".bashrc": "bash", ".zshrc": "bash", ".bash_profile": "bash", ".profile": "bash", ".zprofile": "bash", ".envrc": "bash",
        ".gitconfig": "ini", ".gitmodules": "ini", ".npmrc": "ini", "cargo.lock": "ini", "poetry.lock": "ini", "pipfile": "ini",
        "package.resolved": "json", ".swiftlint.yml": "yaml",
    ]

    /// highlight.js's language for a file, from its name or extension, or a
    /// shebang on its first line; nil for plain text.
    public static func language(path: String, firstLine: String? = nil) -> String? {
        let name = (path as NSString).lastPathComponent.lowercased()
        if let language = names[name] { return language }
        if name.hasPrefix("dockerfile.") || name.hasSuffix(".dockerfile") { return "dockerfile" }
        let ext = (name as NSString).pathExtension
        if name.hasSuffix(".gradle.kts") { return "kotlin" }
        if !ext.isEmpty, let language = extensions[ext] { return language }
        guard ext.isEmpty, let line = firstLine, line.hasPrefix("#!") else { return nil }
        // "#!/bin/bash", "#!/usr/bin/env python3", "#!/usr/bin/env -S node --flag".
        let words = line.dropFirst(2).split(separator: " ").map { ($0 as Substring).split(separator: "/").last.map(String.init) ?? "" }
        let interpreter = words.first == "env" ? words.dropFirst().first { !$0.hasPrefix("-") } ?? "" : words.first ?? ""
        for (prefix, language) in [("bash", "bash"), ("sh", "bash"), ("zsh", "bash"), ("python", "python"), ("ruby", "ruby"), ("node", "javascript"), ("perl", "perl"), ("swift", "swift"), ("php", "php")]
        where interpreter.hasPrefix(prefix) { return language }
        return nil
    }

    // MARK: Highlighting

    /// Each of `lines` as HTML: ymux-escaped text in `<span class="hljs-…">`
    /// spans that open and close on that line. Nil for unknown languages, text
    /// over `textLimit`, or a failure; the caller shows plain text then.
    public static func lines(_ lines: [String], language: String, timeLimit: TimeInterval = timeLimit) -> [String]? {
        self.lines(lines, language: language, deadline: now + timeLimit)
    }
    /// `deadline` is on the monotonic clock `now`.
    static func lines(_ lines: [String], language: String, deadline: TimeInterval, engine: Engine = .shared) -> [String]? {
        guard !lines.isEmpty else { return [] }
        let text = lines.joined(separator: "\n")
        guard text.utf8.count <= textLimit else { return nil }
        return engine.highlight(text, language: language, lineCount: lines.count, deadline: deadline)
    }

    /// highlight.js's HTML split into lines. Only `<span class="…">`, `</span>`
    /// and its five entities are read; text is unescaped and escaped again by
    /// ymux, class names keep only letters, digits, `_`, `-` and spaces, so
    /// nothing else from the library reaches the page.
    static func split(_ html: String, lineCount: Int) -> [String]? {
        let scalars = Array(html.unicodeScalars)
        var result: [String] = [], line = "", open: [String] = []
        var text = String.UnicodeScalarView()
        func flush() { if !text.isEmpty { line += ReviewPage.code(String(text)); text = String.UnicodeScalarView() } }
        func starts(_ prefix: String, _ at: Int) -> Bool {
            var k = at
            for u in prefix.unicodeScalars { guard k < scalars.count, scalars[k] == u else { return false }; k += 1 }
            return true
        }
        var i = 0
        while i < scalars.count {
            let u = scalars[i]
            if u == "<" {
                if starts("<span class=\"", i) {
                    var j = i + 13, name = String.UnicodeScalarView()
                    while j < scalars.count, scalars[j] != "\"" { name.append(scalars[j]); j += 1 }
                    guard starts("\">", j) else { return nil }
                    flush()
                    let safe = String(String(name).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-" || $0 == " " })
                    open.append(safe); line += "<span class=\"\(safe)\">"
                    i = j + 2; continue
                }
                if starts("</span>", i) {
                    flush()
                    if !open.isEmpty { open.removeLast(); line += "</span>" }
                    i += 7; continue
                }
                return nil
            }
            if u == "&" {
                var matched = false
                for (entity, value) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#x27;", "'"), ("&#39;", "'")] where starts(entity, i) {
                    text.append(contentsOf: value.unicodeScalars); i += entity.unicodeScalars.count; matched = true; break
                }
                if !matched { text.append(u); i += 1 }
                continue
            }
            if u == "\n" {
                flush()
                line += String(repeating: "</span>", count: open.count)
                result.append(line)
                line = open.map { "<span class=\"\($0)\">" }.joined()
                i += 1; continue
            }
            text.append(u); i += 1
        }
        flush()
        line += String(repeating: "</span>", count: open.count)
        result.append(line)
        return result.count == lineCount ? result : nil
    }

    /// highlight.js runs in a few `jsc` helper processes, one job at a time
    /// each, so files highlight in parallel and a job past its deadline can be
    /// stopped by killing its process (review R23-3): JavaScriptCore's own
    /// execution time limit only checks between JavaScript steps, and a
    /// pathological input spends seconds to minutes inside single regex runs.
    /// One monotonic deadline per job covers waiting for a worker, starting a
    /// helper, writing the request and reading the answer (RV23-2).
    /// Results are cached by language and content hash, bounded by bytes with
    /// least-recently-used eviction (review R23-6).
    final class Engine: @unchecked Sendable {
        static let shared = Engine()
        /// Bytes of cached HTML in all, and in one entry (larger results aren't kept).
        var cacheBytes = 64 << 20
        var entryBytes = 8 << 20
        /// A helper may use this much CPU (`ulimit -t`), so one left running after
        /// the app crashed dies on its own; it's replaced after `recycleSeconds`
        /// of work, well before that (RV23-3).
        static let cpuLimit = 20
        static let recycleSeconds: TimeInterval = 5
        private final class Worker {
            let lock = NSLock()
            var helper: Helper?
        }
        private let workers: [Worker] = (0..<max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))).map { _ in Worker() }
        private let cacheLock = NSLock()
        private var cache: [String: (lines: [String], bytes: Int)] = [:]
        /// Least recently used first.
        private var order: [String] = []
        private(set) var cachedBytes = 0
        /// For tests: how many texts highlight.js ran on, and how many failed or ran out of time.
        private(set) var runs = 0
        private(set) var timeouts = 0
        var cachedEntries: Int { cacheLock.lock(); defer { cacheLock.unlock() }; return cache.count }
        /// The helper processes this engine started and hasn't reaped, for `shutdown`.
        private let pidLock = NSLock()
        private var pids: Set<pid_t> = []
        private var isShutDown = false
        var helperPIDs: Set<pid_t> { pidLock.lock(); defer { pidLock.unlock() }; return pids }

        func highlight(_ text: String, language: String, lineCount: Int, deadline: TimeInterval) -> [String]? {
            let key = language + "\u{1}" + ReviewDiff.hash(text) + "\u{1}\(text.utf8.count)"
            cacheLock.lock()
            if let hit = cache[key] {
                if let i = order.firstIndex(of: key) { order.remove(at: i); order.append(key) }
                cacheLock.unlock(); return hit.lines
            }
            runs += 1
            cacheLock.unlock()
            func failed() -> [String]? { cacheLock.lock(); timeouts += 1; cacheLock.unlock(); return nil }
            // A free worker before the deadline, else plain text.
            guard let worker = acquire(before: deadline) else { return failed() }
            let started = ReviewHighlight.now
            var outcome = Helper.Outcome.failed
            if worker.helper == nil { worker.helper = start() }
            if let helper = worker.helper { outcome = helper.highlight(text, language: language, deadline: deadline) }
            worker.helper?.busy += ReviewHighlight.now - started
            // A helper that ran out of time or broke, or has done its share, is replaced.
            if case .failed = outcome { worker.helper?.stop(); worker.helper = nil }
            else if let helper = worker.helper, helper.busy > Self.recycleSeconds { helper.stop(); worker.helper = nil }
            worker.lock.unlock()
            guard case .html(let html) = outcome else {
                if case .failed = outcome { return failed() }
                return nil
            }
            guard let lines = ReviewHighlight.split(html, lineCount: lineCount) else { return nil }
            let bytes = lines.reduce(0) { $0 + $1.utf8.count }
            guard bytes <= entryBytes else { return lines }
            cacheLock.lock(); defer { cacheLock.unlock() }
            if cache[key] == nil {
                cache[key] = (lines, bytes); order.append(key); cachedBytes += bytes
                while cachedBytes > cacheBytes, let oldest = order.first {
                    order.removeFirst(); cachedBytes -= cache.removeValue(forKey: oldest)?.bytes ?? 0
                }
            }
            return lines
        }
        private func acquire(before deadline: TimeInterval) -> Worker? {
            while ReviewHighlight.now < deadline {
                if let worker = workers.first(where: { $0.lock.try() }) { return worker }
                usleep(5_000)
            }
            return nil
        }
        private func start() -> Helper? {
            pidLock.lock(); let closed = isShutDown; pidLock.unlock()
            guard !closed, let helper = Helper.start(owner: self) else { return nil }
            return helper
        }
        /// Records a new helper's process; false once the engine is shut down.
        fileprivate func own(_ pid: pid_t) -> Bool {
            pidLock.lock(); defer { pidLock.unlock() }
            guard !isShutDown else { return false }
            pids.insert(pid); return true
        }
        /// Kills and reaps a helper's process exactly once, whoever asks first,
        /// so a reaped (and maybe reused) PID is never signalled again.
        fileprivate func reap(_ pid: pid_t) {
            pidLock.lock(); let owned = pids.remove(pid) != nil; pidLock.unlock()
            guard owned else { return }
            kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        }
        /// Stops every helper this engine started, busy or not, without waiting
        /// for a worker; no new ones start after. Safe to call more than once (RV23-3).
        func shutdown() {
            pidLock.lock(); isShutDown = true; let all = pids; pidLock.unlock()
            for pid in all { reap(pid) }
        }
    }

    /// When the app quits: stops the highlight helpers, including one deep in a regex.
    public static func shutdown() { Engine.shared.shutdown() }
    /// A monotonic clock for deadlines.
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// One `jsc` process running highlight.js: a request is a JSON line
    /// `{"l": language, "t": text}`, the answer a JSON line with the HTML, or
    /// null for an unknown language. The script and library are written once to
    /// a file in the user's temporary folder.
    final class Helper {
        static let executable = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc"
        enum Outcome { case html(String), unknownLanguage, failed }
        let pid: pid_t
        /// Seconds of work done, for recycling.
        var busy: TimeInterval = 0
        private weak var owner: Engine?
        private var input: Int32, output: Int32
        private var buffered = Data()
        private init(pid: pid_t, owner: Engine, input: Int32, output: Int32) { self.pid = pid; self.owner = owner; self.input = input; self.output = output }
        deinit { stop() }

        static let script: URL? = {
            let loop = """

            for (;;) {
              const line = readline();
              if (line === null || line === undefined || line === "") break;
              let out = "null";
              try {
                const r = JSON.parse(line);
                if (hljs.getLanguage(r.l)) { const v = hljs.highlight(r.t, {language: r.l, ignoreIllegals: true}).value; out = JSON.stringify(ymuxEnrich[r.l] ? ymuxEnrich[r.l](v) : v); }
              } catch (e) { out = "null"; }
              print(out);
            }
            """
            let source = HighlightJS.source + "\n" + enrichment + loop
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-highlight-\(HighlightJS.version)-\(ReviewDiff.hash(source)).js")
            if (try? String(contentsOf: url, encoding: .utf8)) != source {
                do { try Data(source.utf8).write(to: url, options: .atomic); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
                catch { return nil }
            }
            return url
        }()

        /// Nil when `jsc` or the script isn't available, or `owner` is shut down;
        /// the page then shows plain text. The shell sets the CPU limit, then
        /// becomes `jsc`.
        static func start(owner: Engine, cpuLimit: Int = Engine.cpuLimit) -> Helper? {
            guard FileManager.default.isExecutableFile(atPath: executable), let script else { return nil }
            var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
            guard pipe(&toChild) == 0 else { return nil }
            guard pipe(&fromChild) == 0 else { close(toChild[0]); close(toChild[1]); return nil }
            let devNull = open("/dev/null", O_WRONLY)
            defer { close(toChild[0]); close(fromChild[1]); if devNull >= 0 { close(devNull) } }
            #if canImport(Darwin)
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
            posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
            posix_spawn_file_actions_adddup2(&actions, devNull, 2)
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
            posix_spawnattr_setpgroup(&attributes, 0)
            var none = sigset_t(), all = sigset_t()
            sigemptyset(&none); sigfillset(&all)
            posix_spawnattr_setsigmask(&attributes, &none); posix_spawnattr_setsigdefault(&attributes, &all)
            #endif
            let shell = "/bin/sh", command = "ulimit -c 0 && ulimit -t \(max(1, cpuLimit)) && exec \"$0\" \"$@\""
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup(shell), strdup("-c"), strdup(command), strdup(executable), strdup(script.path), nil]
            let envp: [UnsafeMutablePointer<CChar>?] = [nil]
            defer { for p in argv { free(p) } }
            var pid: pid_t = 0
            #if canImport(Darwin)
            let spawned = posix_spawn(&pid, shell, &actions, &attributes, argv, envp)
            #else
            let spawned = LinuxSpawn.spawn(&pid, shell, argv: argv, envp: envp, stdio: [.dup(toChild[0]), .dup(fromChild[1]), .dup(devNull)], resetSignals: true)
            #endif
            guard spawned == 0 else { close(toChild[1]); close(fromChild[0]); return nil }
            guard owner.own(pid) else {
                close(toChild[1]); close(fromChild[0]); kill(pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                return nil
            }
            #if canImport(Darwin)
            _ = fcntl(toChild[1], F_SETNOSIGPIPE, 1)
            #else
            ignoreBrokenPipes
            #endif
            for fd in [toChild[1], fromChild[0]] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
            return Helper(pid: pid, owner: owner, input: toChild[1], output: fromChild[0])
        }

        /// `readline()` in `jsc` reads stdin as Latin-1, one character per byte, so UTF-8
        /// text would come back garbled: the request's other characters go as `\uXXXX`.
        /// JSON has them only inside strings. The answer needs nothing: `print` writes UTF-8.
        static func asciiJSON(_ json: Data) -> Data {
            let hex = Array("0123456789abcdef".utf8)
            var ascii = Data(capacity: json.count)
            for unit in String(decoding: json, as: UTF8.self).utf16 {
                if unit < 0x80 { ascii.append(UInt8(unit)); continue }
                ascii.append(contentsOf: [UInt8(ascii: "\\"), UInt8(ascii: "u"), hex[Int(unit >> 12)], hex[Int(unit >> 8 & 15)], hex[Int(unit >> 4 & 15)], hex[Int(unit & 15)]])
            }
            return ascii
        }
        func highlight(_ text: String, language: String, deadline: TimeInterval) -> Outcome {
            guard input >= 0, let request = try? JSONSerialization.data(withJSONObject: ["l": language, "t": text]) else { return .failed }
            guard write(Self.asciiJSON(request) + Data([10]), until: deadline), let line = readLine(until: deadline),
                  let value = try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed) else { return .failed }
            if let html = value as? String { return .html(html) }
            return value is NSNull ? .unknownLanguage : .failed
        }
        /// Waits on `fd` for `events` until `deadline`; false when it passed or failed.
        private func wait(_ fd: Int32, _ events: Int32, until deadline: TimeInterval) -> Bool {
            while true {
                let remaining = deadline - ReviewHighlight.now
                guard remaining > 0 else { return false }
                var fds = [pollfd(fd: fd, events: Int16(events), revents: 0)]
                let ready = poll(&fds, 1, Int32(min(remaining * 1000, 1000)) + 1)
                if ready > 0 { return true }
                if ready < 0 && errno != EINTR { return false }
            }
        }
        /// Non-blocking, so a helper that stops reading can't hold the caller past the deadline.
        private func write(_ data: Data, until deadline: TimeInterval) -> Bool {
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    #if canImport(Darwin)
                    let n = Darwin.write(input, raw.baseAddress! + offset, raw.count - offset)
                    #else
                    let n = posixWrite(input, raw.baseAddress! + offset, raw.count - offset)
                    #endif
                    if n > 0 { offset += n; continue }
                    if n < 0 && errno == EINTR { continue }
                    guard n < 0 && errno == EAGAIN, wait(input, POLLOUT, until: deadline) else { return false }
                }
                return true
            }
        }
        private func readLine(until deadline: TimeInterval) -> Data? {
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                if let newline = buffered.firstIndex(of: 10) {
                    let line = buffered[buffered.startIndex..<newline]
                    buffered = Data(buffered[buffered.index(after: newline)...])
                    return Data(line)
                }
                let n = read(output, &chunk, chunk.count)
                if n > 0 { buffered.append(contentsOf: chunk[0..<n]); continue }
                if n == 0 || (errno != EAGAIN && errno != EINTR) { return nil }
                guard wait(output, POLLIN, until: deadline) else { return nil }
            }
        }
        /// Closes the pipes and has the owner kill and reap the process (it may be
        /// deep in a regex), unless shutdown already did.
        func stop() {
            guard input >= 0 else { return }
            close(input); close(output); input = -1; output = -1
            owner?.reap(pid)
        }
    }
}

/// Highlighted lines for one loaded diff (#188 round 2), computed off the main
/// thread with the source. Whole files give head-side lines; hunks give removed
/// lines, and added lines of files whose content wasn't read.
public struct ReviewHighlights: Sendable {
    /// path → head line − 1 → HTML.
    public var files: [String: [String]] = [:]
    /// path → removed line number → HTML.
    public var removed: [String: [Int: String]] = [:]
    /// path → added line number → HTML, for files without their whole content.
    public var added: [String: [Int: String]] = [:]
    /// Step ID → each context's lines as HTML.
    public var contexts: [String: [[String]]] = [:]
    public init() {}

    /// A row's HTML, or nil to show it plain.
    public func html(_ row: ReviewRow, path: String) -> String? {
        if row.kind == .removed { return row.oldLine.flatMap { removed[path]?[$0] } }
        guard let line = row.newLine else { return nil }
        if let lines = files[path] { return lines.indices.contains(line - 1) ? lines[line - 1] : nil }
        return added[path]?[line]
    }

    /// Highlights a diff's files: whole contents where read, else each hunk's
    /// lines on their own. Files run in parallel; work past
    /// `ReviewHighlight.loadLimit` bytes stays plain.
    public static func make(_ diff: ReviewDiff, contents: [String: [String]], contexts: [ReviewStep] = [], skip: Set<String> = [], loadTimeLimit: TimeInterval = ReviewHighlight.loadTimeLimit) -> ReviewHighlights {
        enum Target { case file(String), removed(String, Int), added(String, Int), context(String, Int) }
        var jobs: [(target: Target, lines: [String], language: String)] = [], budget = ReviewHighlight.loadLimit
        @discardableResult func add(_ target: Target, _ lines: [String], _ language: String) -> Bool {
            let size = lines.reduce(0) { $0 + $1.utf8.count + 1 }
            guard !lines.isEmpty, size <= budget, size <= ReviewHighlight.textLimit else { return false }
            budget -= size; jobs.append((target, lines, language))
            return true
        }
        // Collapsed files wait until the reviewer opens them (round 4).
        for file in diff.files where !file.binary && !skip.contains(file.path) {
            let content = contents[file.path]
            guard let language = ReviewHighlight.language(path: file.path, firstLine: content?.first ?? file.hunks.first?.added.first) else { continue }
            let whole = content.map { add(.file(file.path), $0, language) } ?? false
            for hunk in file.hunks {
                add(.removed(file.path, hunk.oldStart), hunk.removed, language)
                if !whole { add(.added(file.path, hunk.newStart), hunk.added, language) }
            }
        }
        for step in contexts {
            for (k, context) in step.context.enumerated() {
                if let language = ReviewHighlight.language(path: context.file, firstLine: context.lines.first) { add(.context(step.id, k), context.lines, language) }
            }
        }
        var outputs = [[String]?](repeating: nil, count: jobs.count)
        let lock = NSLock()
        // Largest first, so one long file doesn't finish alone at the end.
        let order = jobs.indices.sorted { jobs[$0].lines.count > jobs[$1].lines.count }
        // One monotonic deadline for the load; each job's (its own limit, or the
        // load's if sooner) also covers waiting for a worker (RV23-2). What's left shows plain.
        let loadDeadline = ReviewHighlight.now + loadTimeLimit
        DispatchQueue.concurrentPerform(iterations: order.count) { n in
            let i = order[n]
            let deadline = min(loadDeadline, ReviewHighlight.now + ReviewHighlight.timeLimit)
            guard deadline - ReviewHighlight.now > 0.05 else { return }
            let lines = ReviewHighlight.lines(jobs[i].lines, language: jobs[i].language, deadline: deadline)
            lock.lock(); outputs[i] = lines; lock.unlock()
        }
        var result = ReviewHighlights()
        for (i, job) in jobs.enumerated() {
            guard let lines = outputs[i] else { continue }
            switch job.target {
            case .file(let path): result.files[path] = lines
            case .removed(let path, let start): for (k, html) in lines.enumerated() { result.removed[path, default: [:]][start + k] = html }
            case .added(let path, let start): for (k, html) in lines.enumerated() { result.added[path, default: [:]][start + k] = html }
            case .context(let step, let k):
                let count = contexts.first { $0.id == step }?.context.count ?? 0
                if result.contexts[step] == nil { result.contexts[step] = Array(repeating: [], count: count) }
                if k < count { result.contexts[step]![k] = lines }
            }
        }
        return result
    }
}
