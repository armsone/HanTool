import AppKit
import Foundation

private func printStorageCLIUsage() {
    let usage = """
    Usage:
      HanTool --storage-scan <PATH> --json [--include-app-data] [--folder-only]
      HanTool --mole <command> [args...]
      HanTool --help

    Mole allowlisted commands:
      Read-only / inspection:
        status, analyze, history, uninstall --list, version, help
      Management (mutating unless --dry-run is supported and passed):
        clean, uninstall, optimize, purge, installer, slim
      Blocked:
        update, self-update, remove, self-remove, install, touchid, sudo
    """
    print(usage)
}

private func resolveBundledMolePath() -> String? {
    if let resourceURL = Bundle.main.resourceURL {
        let candidate = resourceURL.appendingPathComponent("Mole/mole").path
        if FileManager.default.fileExists(atPath: candidate) {
            return candidate
        }
    }
    let execPath = (CommandLine.arguments.first ?? "") as NSString
    let resolvedExec = execPath.resolvingSymlinksInPath
    let macOSDir = (resolvedExec as NSString).deletingLastPathComponent
    let contentsDir = (macOSDir as NSString).deletingLastPathComponent
    let fallback = ((contentsDir as NSString).appendingPathComponent("Resources") as NSString)
        .appendingPathComponent("Mole/mole")
    return FileManager.default.fileExists(atPath: fallback) ? fallback : nil
}

private func runMoleCLI(arguments: [String]) -> Int32 {
    guard let moleIdx = arguments.firstIndex(of: "--mole") else {
        return 2
    }
    let rest = Array(arguments.dropFirst(moleIdx + 1))
    guard let subcommand = rest.first, !subcommand.isEmpty else {
        fputs("Error: --mole requires an allowlisted command.\n", stderr)
        printStorageCLIUsage()
        return 2
    }

    if subcommand == "-h" || subcommand == "--help" || subcommand == "help" {
        printStorageCLIUsage()
        return 0
    }

    let blockedCommands: Set<String> = [
        "update", "self-update", "remove", "self-remove", "install", "touchid", "sudo"
    ]
    if blockedCommands.contains(subcommand.lowercased()) {
        fputs("Error: Mole command '\(subcommand)' is blocked in HanTool.\n", stderr)
        return 2
    }

    let allowlistedCommands: Set<String> = [
        "status", "analyze", "history", "version", "--version",
        "clean", "uninstall", "optimize", "purge", "installer", "slim"
    ]
    guard allowlistedCommands.contains(subcommand) else {
        fputs("Error: unknown or non-allowlisted Mole command '\(subcommand)'.\n", stderr)
        printStorageCLIUsage()
        return 2
    }

    guard let molePath = resolveBundledMolePath() else {
        fputs("Error: bundled Mole entry point not found in Contents/Resources/Mole/mole.\n", stderr)
        return 1
    }

    let argvStrings = ["/bin/bash", molePath] + rest
    var cArgs = argvStrings.map { strdup($0) }
    cArgs.append(nil)
    execv("/bin/bash", &cArgs)
    // execv only returns on failure
    fputs("Error: failed to execute bundled Mole (\(errno)).\n", stderr)
    return 1
}

private func runCLI(arguments: [String]) -> Int32? {
    guard let first = arguments.first else {
        return nil
    }

    if first == "--mole" {
        return runMoleCLI(arguments: arguments)
    }

    if first == "--help" || first == "-h" {
        printStorageCLIUsage()
        return 0
    }

    guard first == "--storage-scan" else {
        return nil
    }
    let scanIdx = 0

    let nextIdx = arguments.index(after: scanIdx)
    guard nextIdx < arguments.endIndex else {
        fputs("Error: --storage-scan requires a directory path.\n", stderr)
        return 2
    }

    let rawPath = arguments[nextIdx]
    let wantsJSON = arguments.contains("--json")
    let includeAppData = arguments.contains("--include-app-data")
    let folderOnly = !includeAppData || arguments.contains("--folder-only")

    guard wantsJSON else {
        fputs("Error: --storage-scan requires --json.\n", stderr)
        return 2
    }

    let allowedFlags: Set<String> = ["--storage-scan", "--json", "--folder-only", "--include-app-data"]
    for (idx, arg) in arguments.enumerated() where idx != nextIdx {
        if !allowedFlags.contains(arg) {
            fputs("Error: unknown argument '\(arg)'.\n", stderr)
            return 2
        }
    }

    let expandedPath = (rawPath as NSString).expandingTildeInPath
    var isDir: ObjCBool = false
    guard !expandedPath.isEmpty,
          FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDir),
          isDir.boolValue else {
        fputs("Error: invalid directory path '\(rawPath)'.\n", stderr)
        return 2
    }

    let rootURL = URL(fileURLWithPath: expandedPath, isDirectory: true)
    let report = FileCareScanner.scan(rootURL: rootURL, folderOnly: folderOnly)
    guard let json = FileCareReport.encodeJSON(report) else {
        fputs("Error: failed to encode JSON report.\n", stderr)
        return 1
    }
    print(json)
    return 0
}

let cliArgs = CommandLine.arguments
if cliArgs.count >= 2 && cliArgs[1] == "capture" {
    exit(HanCaptureStudio.runCLI(cliArgs))
}

if let exitCode = runCLI(arguments: Array(CommandLine.arguments.dropFirst())) {
    exit(exitCode)
}

@MainActor
func runApp() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    // 저장된 설정대로 시작 정책을 먼저 정해 둔다(Info.plist의 LSUIElement=true가
    // 런치 단계에서 Dock 아이콘이 깜빡 보이는 것을 막아 준다).
    app.setActivationPolicy(DockVisibilityStore.shared.showDockIcon ? .regular : .accessory)
    app.run()
}

MainActor.assumeIsolated {
    runApp()
}
