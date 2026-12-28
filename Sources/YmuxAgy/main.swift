import YmuxAgyHooks

if let operation = CommandLine.arguments.dropFirst().first {
    try? await runAgyHelper(operation)
}
