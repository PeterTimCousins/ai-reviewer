import AppKit
import Darwin
import Foundation

struct ParsedCommand {
    let command: Command
    let configPath: String
    let bundle: String?
    let arguments: [String]
}

func parseCommand(_ args: [String]) throws -> ParsedCommand {
    guard args.count >= 2, let command = Command(rawValue: args[1]) else {
        throw AIReviewerError.missingArgument(usage())
    }

    // Without --config the app's own config is used, which is the one agents and people mean.
    var trailing = Array(args.dropFirst(2))
    let configPath: String
    if let configIndex = trailing.firstIndex(of: "--config") {
        guard trailing.indices.contains(configIndex + 1) else {
            throw AIReviewerError.missingArgument(usage())
        }
        configPath = trailing[configIndex + 1]
        trailing.removeSubrange(configIndex...(configIndex + 1))
    } else {
        configPath = defaultAppConfigURL().path
    }

    switch command {
    case .validate, .logs, .watch, .materializeHead, .reviewHead, .reviewOnce:
        guard trailing.isEmpty else {
            throw AIReviewerError.missingArgument(usage())
        }
        return ParsedCommand(command: command, configPath: configPath, bundle: nil, arguments: [])
    case .status:
        guard trailing.isEmpty || trailing == ["--json"] else {
            throw AIReviewerError.missingArgument(usage())
        }
        return ParsedCommand(command: command, configPath: configPath, bundle: nil, arguments: trailing)
    case .activity:
        guard trailing == ["dismiss-errors"] || trailing.allSatisfy({ ["--json", "--check"].contains($0) }) else {
            throw AIReviewerError.missingArgument(usage())
        }
        return ParsedCommand(command: command, configPath: configPath, bundle: nil, arguments: trailing)
    case .runPlainReview:
        guard trailing.count == 2, trailing[0] == "--bundle" else {
            throw AIReviewerError.missingArgument(usage())
        }
        return ParsedCommand(command: command, configPath: configPath, bundle: trailing[1], arguments: trailing)
    case .app, .watcher, .reviews, .config, .instructionSet, .engine, .models:
        guard !trailing.isEmpty else {
            throw AIReviewerError.missingArgument(usage())
        }
        return ParsedCommand(command: command, configPath: configPath, bundle: nil, arguments: trailing)
    }
}

if CommandLine.arguments.count == 1 {
    runApp()
} else if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "ui-snapshot" {
    runWindowSnapshot(outputPath: CommandLine.arguments[2])
} else if (4...6).contains(CommandLine.arguments.count) && CommandLine.arguments[1] == "window-check" {
    let size = CommandLine.arguments.dropFirst(5).first?.split(separator: "x").compactMap { Double($0) } ?? []
    runWindowCheck(
        configPath: CommandLine.arguments[2], scriptPath: CommandLine.arguments[3], dark: CommandLine.arguments.dropFirst(4).first == "dark",
        size: size.count == 2 ? NSSize(width: size[0], height: size[1]) : nil
    )
} else if CommandLine.arguments.count == 4 && CommandLine.arguments[1] == "review-again" {
    runReviewAgain(configPath: CommandLine.arguments[2], commit: CommandLine.arguments[3])
} else if CommandLine.arguments.count == 2 && ["--help", "-h", "help"].contains(CommandLine.arguments[1]) {
    print(usage())
} else {
    // Engines run in groups of their own, so Ctrl-C does not reach them by itself. `watch` has its own handling.
    let interruptions = CommandLine.arguments.contains("watch") ? [] : onTerminationSignal {
        EngineProcesses.shared.stopAll()
        exit(130)
    }
    defer {
        withExtendedLifetime(interruptions) {}
    }
    do {
        let parsed = try parseCommand(CommandLine.arguments)
        let config = try loadConfig(path: parsed.configPath)

        switch parsed.command {
        case .validate:
            try validate(config: config)
        case .status:
            guard parsed.arguments.isEmpty || parsed.arguments == ["--json"] else {
                throw AIReviewerError.missingArgument(usage())
            }
            if parsed.arguments == ["--json"] {
                print(try jsonText(statusJSONObject(config: config)))
            } else {
                print(try statusSummary(config: config))
            }
        case .activity:
            if parsed.arguments == ["dismiss-errors"] {
                try dismissActivityErrors()
                try? postAppCommand(action: "refresh", launchIfNeeded: false)
                print("Cleared. Errors recorded up to now are no longer reported; new ones will be.")
            } else {
                let snapshot = buildActivitySnapshot(config: config)
                let watching = watcherIsRunningSomewhere()
                if parsed.arguments.contains("--json") {
                    print(try jsonText(activityJSONObject(snapshot: snapshot, watcherRunning: watching)))
                } else {
                    print(activityText(snapshot: snapshot, watcherRunning: watching))
                }
                if parsed.arguments.contains("--check") {
                    // 0 healthy, 10 something to look at, 20 reviews cannot run.
                    switch snapshot.health {
                    case .ok:
                        break
                    case .attention:
                        exit(10)
                    case .blocked:
                        exit(20)
                    }
                }
            }
        case .logs:
            print(readLogText())
        case .app:
            try runAppCLI(arguments: parsed.arguments)
        case .watcher:
            try runWatcherCLI(arguments: parsed.arguments)
        case .reviews:
            try runReviewsCLI(config: config, arguments: parsed.arguments)
        case .config:
            try runConfigCLI(configPath: parsed.configPath, arguments: parsed.arguments)
        case .instructionSet:
            try runInstructionSetCLI(configPath: parsed.configPath, config: config, arguments: parsed.arguments)
        case .engine:
            try runEngineCLI(configPath: parsed.configPath, config: config, arguments: parsed.arguments)
        case .models:
            try runModelsCLI(configPath: parsed.configPath, config: config, arguments: parsed.arguments)
        case .watch:
            try watch(config: config, configURL: URL(fileURLWithPath: expandedPath(parsed.configPath)))
        case .materializeHead:
            _ = try materializeHead(config: config)
        case .runPlainReview:
            guard let bundle = parsed.bundle else {
                throw AIReviewerError.missingArgument(usage())
            }
            let bundleURL = try resolveBundleURL(config: config, bundle: bundle)
            _ = try runPlainReview(config: config, bundleURL: bundleURL)
        case .reviewHead:
            let prepared = try ReviewOverrides().prepare(config)
            let bundleURL = try materializeHead(config: config, profile: prepared.profile)
            _ = try runReviewProfile(config: config, bundleURL: bundleURL, profile: prepared.profile, settings: prepared.settings)
        case .reviewOnce:
            _ = try reviewPendingNow(config: config)
        }
    } catch {
        if EngineProcesses.shared.isStopping {
            // Interrupted, not failed. The signal handler is clearing up and ends the process.
            sleep(10)
        }
        fputs("\(error)\n", stderr)
        exit(1)
    }
}
