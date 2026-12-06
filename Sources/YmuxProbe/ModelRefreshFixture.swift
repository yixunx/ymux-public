import Foundation
import YmuxCore

extension Probe {
    @MainActor static func modelRefreshFixture() throws {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--model-refresh-fixture"), args.indices.contains(i + 1),
              let b = args.firstIndex(of: "--ymuxd"), args.indices.contains(b + 1) else { throw YmuxError.message("--model-refresh-fixture ROOT --ymuxd BINARY") }
        let root = URL(fileURLWithPath: args[i + 1]), fm = FileManager.default
        let home = root.appendingPathComponent("home"), agent = home.appendingPathComponent(".pi/agent")
        for folder in [agent, root.appendingPathComponent("config/ymux"), root.appendingPathComponent("projects"), root.appendingPathComponent("mac-home")] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        func script(_ path: URL, _ text: String) throws {
            try ("#!/bin/sh\n" + text).write(to: path, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        try "[\"before\"]".write(to: agent.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        let cli = root.appendingPathComponent("pi-fixture")
        try script(cli, """
            if [ "$1" = --version ]; then echo 1.5.2; exit 0; fi
            read request
            exec /usr/bin/python3 -c 'import json,time
            from pathlib import Path
            time.sleep(1)
            models=json.loads(Path(\(jsonText(agent.appendingPathComponent("models.json").path).replacingOccurrences(of: "\\/", with: "/"))).read_text())
            print(json.dumps({"type":"ymux_model_levels","levels":{"fixture/"+m:["medium","high"] for m in models}}))
            print(json.dumps({"command":"get_available_models","success":True,"data":{"models":[{"provider":"fixture","id":m,"reasoning":True} for m in models]}}))'
            """)
        try script(root.appendingPathComponent("config/ymux/update-agents"), "touch " + CodexHost.quote(root.appendingPathComponent("HOOK_RAN").path) + "\n")
        let runner = root.appendingPathComponent("runner")
        try script(runner, "export HOME=" + CodexHost.quote(home.path) + " XDG_CONFIG_HOME=" + CodexHost.quote(root.appendingPathComponent("config").path) + " YMUXD_DATA=" + CodexHost.quote(root.appendingPathComponent("host").path) + " SHELL=/bin/sh\nexec " + CodexHost.quote(args[b + 1]) + " \"$@\"\n")
        func capabilities(_ names: [String]) -> [ModelCapability] { names.map { ModelCapability(provider: .pi, model: "fixture/" + $0, name: $0, efforts: ["medium", "high"], defaultEffort: "medium", isDefault: false) } }
        let remote = try Coordinator(directory: root.appendingPathComponent("host/state"))
        remote.state.settings.modelCatalog = capabilities(["before"])
        remote.state.settings.executable = root.appendingPathComponent("no-codex").path
        remote.state.settings.claudeExecutable = root.appendingPathComponent("no-claude").path
        remote.state.settings.piExecutable = cli.path
        remote.state.settings.projectRoot = root.appendingPathComponent("projects").path
        try remote.persist("fixture.model_refresh")
        let local = try Coordinator(directory: root.appendingPathComponent("mac"))
        local.state.settings.executable = root.appendingPathComponent("no-codex").path
        local.state.settings.claudeExecutable = root.appendingPathComponent("no-claude").path
        local.state.settings.piExecutable = root.appendingPathComponent("no-pi").path
        local.state.settings.projectRoot = root.appendingPathComponent("projects").path
        local.state.settings.modelCatalog = capabilities(["before", "after-all", "after-host"])
        local.state.settings.allowedModels = capabilities(["before", "after-all", "after-host"]).flatMap(\.choices)
        local.state.settings.remoteHosts = [RemoteHostConfig(id: "issue-347-fixture", name: "Isolated Pi host", command: CodexHost.quote(runner.path) + " connect"), RemoteHostConfig(id: "issue-347-offline", name: "Offline fixture host", command: "/usr/bin/false")]
        try local.persist("fixture.model_refresh")
        print("DATA " + local.directory.path)
    }
}
