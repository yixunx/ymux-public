import Foundation
import YmuxCore
import YmuxMac

extension Probe {
    /// No real CLI or credentials: a private macOS ymuxd reached through a local runner.
    @MainActor static func agentUpdateFixture() throws {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--agent-update-fixture"), args.indices.contains(index + 1),
              let binaryIndex = args.firstIndex(of: "--ymuxd"), args.indices.contains(binaryIndex + 1) else { throw YmuxError.message("--agent-update-fixture ROOT --ymuxd BINARY") }
        let root = URL(fileURLWithPath: args[index + 1]), binary = args[binaryIndex + 1], fm = FileManager.default
        let home = root.appendingPathComponent("home"), config = root.appendingPathComponent("config/ymux"), remote = root.appendingPathComponent("host"), mac = root.appendingPathComponent("mac")
        for folder in [home.appendingPathComponent(".local/bin"), config, remote, mac, root.appendingPathComponent("projects")] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        func script(_ path: URL, _ text: String) throws {
            try ("#!/bin/sh\n" + text).write(to: path, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        let installed = home.appendingPathComponent(".local/bin/ymuxd")
        if fm.fileExists(atPath: installed.path) { try fm.removeItem(at: installed) }
        try fm.copyItem(atPath: binary, toPath: installed.path)
        let cli = root.appendingPathComponent("claude-fixture"), model = root.appendingPathComponent("model")
        try "before-hook".write(to: model, atomically: true, encoding: .utf8)
        try script(cli, """
            if [ "${1:-}" = --version ]; then echo 'Claude fixture 346'; exit 0; fi
            read request
            model=$(cat \(CodexHost.quote(model.path)))
            printf '{"type":"control_response","response":{"subtype":"success","response":{"models":[{"value":"%s","displayName":"%s","supportedEffortLevels":["high"]}]}}}\n' "$model" "$model"
            read more
            """)
        try script(config.appendingPathComponent("update-agents"), "export PATH=/usr/bin:/bin\necho 'Updating fixture agent CLIs'\nprintf after-hook > " + CodexHost.quote(model.path) + "\necho 'Fixture agents updated; new model: after-hook'\n")
        let runner = root.appendingPathComponent("runner")
        try script(runner, """
            export HOME=\(CodexHost.quote(home.path)) XDG_CONFIG_HOME=\(CodexHost.quote(config.deletingLastPathComponent().path)) YMUXD_DATA=\(CodexHost.quote(remote.path)) SHELL=/bin/sh
            if [ "$#" = 1 ]; then
                if [ "$1" = 'uname -sm' ]; then echo 'Linux x86_64'; exit 0; fi
                exec /bin/sh -c "$1"
            fi
            exec "$@"
            """)
        // sha256sum is the Linux deployment prerequisite; macOS uses its equivalent here.
        let bin = root.appendingPathComponent("bin"); try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try script(bin.appendingPathComponent("sha256sum"), "exec /usr/bin/shasum -a 256 \"$@\"\n")
        let remoteModel = try Coordinator(directory: remote.appendingPathComponent("state"))
        remoteModel.state.settings.executable = root.appendingPathComponent("no-codex").path
        remoteModel.state.settings.claudeExecutable = cli.path
        remoteModel.state.settings.piExecutable = root.appendingPathComponent("no-pi").path
        remoteModel.state.settings.projectRoot = root.appendingPathComponent("projects").path
        try remoteModel.persist("fixture.agent_update")
        let local = try Coordinator(directory: mac)
        local.state.settings.executable = root.appendingPathComponent("no-codex").path
        local.state.settings.claudeExecutable = root.appendingPathComponent("no-claude").path
        local.state.settings.piExecutable = root.appendingPathComponent("no-pi").path
        local.state.settings.projectRoot = root.appendingPathComponent("projects").path
        local.state.settings.remoteHosts = [RemoteHostConfig(id: "issue-346-fixture", name: "Isolated local host", command: "env PATH=" + CodexHost.quote(bin.path + ":/usr/bin:/bin") + " " + CodexHost.quote(runner.path) + " " + CodexHost.quote(installed.path) + " connect")]
        try local.persist("fixture.agent_update")
        print("DATA \(mac.path)")
        print("RUNNER \(runner.path)")
    }
}
