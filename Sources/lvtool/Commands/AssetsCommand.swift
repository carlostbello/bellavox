import Foundation
import LVCore
import LVModelAssets
import Synchronization

enum AssetsCommand {
    static func run(_ args: [String]) async -> Int32 {
        switch args.first {
        case "list": return list(Array(args.dropFirst()))
        case "verify": return verify(Array(args.dropFirst()))
        case "download": return await download(Array(args.dropFirst()))
        case "status": return status(Array(args.dropFirst()))
        case "import": return importFolder(Array(args.dropFirst()))
        default:
            printError("usage: lvtool assets list|verify|status|download|import (see `lvtool help`)")
            return 64
        }
    }

    static func loadStore(_ args: [String]) -> ModelAssetStore? {
        do {
            return try loadAssetStore(args)
        } catch {
            printError("error: \(describe(error))")
            return nil
        }
    }

    static func selectedKinds(_ args: [String]) -> [ModelKind]? {
        guard let raw = argValue(args, "--kind") else { return ModelKind.allCases }
        guard let kind = parseModelKind(raw) else {
            printError("error: --kind must be asr or diarizer")
            return nil
        }
        return [kind]
    }

    static func list(_ args: [String]) -> Int32 {
        guard let store = loadStore(args) else { return 6 }
        let m = store.manifest
        print("assetSetId:     \(m.assetSetId)")
        print("approvalStatus: \(m.approvalStatus)")
        print("schemaVersion:  \(m.schemaVersion)")
        print("platform:       \(m.platform.architecture), macOS \(m.platform.minimumMacOS)")
        print("adapter:        \(m.adapterContract)")
        print("search roots:   \(store.searchRoots.map(\.path).joined(separator: " : "))")
        for c in m.components {
            let total = c.files.reduce(Int64(0)) { $0 + $1.bytes }
            print("")
            print("[\(c.kind.rawValue)] \(c.id)")
            print("  directory: \(c.directory)")
            print("  source:    \(c.source.repo)@\(c.source.revision)")
            if let upstream = c.source.upstream { print("  upstream:  \(upstream)") }
            print("  license:   \(c.license)")
            print("  files:     \(c.files.count), \(total) bytes")
            if hasFlag(args, "--files") {
                for f in c.files { print("    \(f.sha256)  \(f.bytes)  \(f.path)") }
            }
        }
        return 0
    }

    static func verify(_ args: [String]) -> Int32 {
        guard let store = loadStore(args) else { return 6 }
        guard let kinds = selectedKinds(args) else { return 64 }
        var firstFailure: Int32 = 0
        for kind in kinds {
            guard let component = store.manifest.component(kind) else {
                print("\(kind.rawValue): FAIL manifest has no component")
                if firstFailure == 0 { firstFailure = 6 }
                continue
            }
            let total = component.files.reduce(Int64(0)) { $0 + $1.bytes }
            let location = store.locate(component)?.path ?? "(not found in any search root)"
            print("\(kind.rawValue): verifying \(component.files.count) files, \(total) bytes in \(location)")
            let started = Date()
            do {
                let verified = try store.verify(kind, useReceipt: false)
                let seconds = Date().timeIntervalSince(started)
                print("\(kind.rawValue): OK \(verified.component.source.repo)@\(verified.component.source.revision) (\(String(format: "%.1f", seconds)) s)")
            } catch {
                print("\(kind.rawValue): FAIL \(describe(error))")
                if firstFailure == 0 { firstFailure = exitCode(for: error) }
            }
        }
        return firstFailure
    }

    static func status(_ args: [String]) -> Int32 {
        guard let store = loadStore(args) else { return 6 }
        var firstFailure: Int32 = 0
        for kind in ModelKind.allCases {
            switch store.quickStatus(kind) {
            case .ready:
                print("\(kind.rawValue): ready (sizes only; run `assets verify` for hashes)")
            case .notProvisioned:
                print("\(kind.rawValue): not provisioned")
                if firstFailure == 0 { firstFailure = 3 }
            case .invalid(let error):
                print("\(kind.rawValue): invalid \(describe(error))")
                if firstFailure == 0 { firstFailure = error.exitCode }
            }
        }
        return firstFailure
    }

    static func download(_ args: [String]) async -> Int32 {
        let usage = "usage: lvtool assets download [--kind asr|diarizer|all] [--into <root>] [--manifest <path>]"
        if args.contains("--help") || args.contains("-h") {
            print(usage)
            return 0
        }
        let flags: Set<String> = ["--kind", "--into", "--manifest"]
        let valid = args.filter { $0.hasPrefix("--") }.allSatisfy { argument in
            let flag = String(argument.prefix(while: { $0 != "=" }))
            guard flags.contains(flag), let value = argValue(args, flag) else { return false }
            return !value.isEmpty && !value.hasPrefix("--")
        }
        guard valid, positionalArgs(args, valueFlags: flags).isEmpty else {
            printError(usage)
            return 64
        }
        let kinds: [ModelKind]
        switch argValue(args, "--kind") {
        case nil where !hasFlag(args, "--kind"), "all": kinds = ModelKind.allCases
        case "asr": kinds = [.asr]
        case "diarizer": kinds = [.diarizer]
        default:
            printError("error: --kind must be asr, diarizer or all")
            return 64
        }
        guard let manifestStore = loadStore(args) else { return 6 }
        let path = argValue(args, "--into") ?? ProcessInfo.processInfo.environment["LV_MODELS_DIR"]
        let root = path.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? ModelAssetStore.userModelsDirectory()
        let store = ModelAssetStore(manifest: manifestStore.manifest, searchRoots: [root], allowCandidate: true)
        let downloader = ModelDownloader(store: store)
        let last = Mutex("")
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
        let task = Task {
            try await downloader.download(kinds) { progress in
                let label = progress.stage == .verifying ? "verifying" : "downloading \(progress.percent)%"
                let key = "\(progress.kind.rawValue): \(label)"
                last.withLock { previous in
                    if progress.resumedBytes > 0 {
                        printError("\(progress.kind.rawValue): HTTP 206, resumed file from \(progress.resumedBytes) bytes")
                    }
                    guard previous != key else { return }
                    previous = key
                    printError("\(key) (\(progress.overallBytes)/\(progress.overallTotal) bytes overall)")
                }
            } installed: { component in
                print("installed and verified \(component.component.kind.rawValue) at \(component.directory.path)")
            }
        }
        interrupt.setEventHandler { task.cancel() }
        interrupt.resume()
        defer {
            interrupt.cancel()
            signal(SIGINT, SIG_DFL)
        }
        do {
            try await task.value
            return 0
        } catch is CancellationError {
            printError("Download canceled. Retry to resume.")
            return 130
        } catch {
            printError(ModelDownloader.message(for: error))
            return exitCode(for: error)
        }
    }

    static func importFolder(_ args: [String]) -> Int32 {
        let positional = positionalArgs(args, valueFlags: ["--kind", "--into", "--manifest"])
        guard let folder = positional.first, let raw = argValue(args, "--kind"), let kind = parseModelKind(raw) else {
            printError("usage: lvtool assets import <folder> --kind asr|diarizer [--into <root>] [--manifest <path>]")
            return 64
        }
        guard let store = loadStore(args) else { return 6 }
        do {
            let verified: VerifiedComponent
            if let into = argValue(args, "--into") {
                try store.checkApproval()
                let component = try store.component(kind)
                verified = try ModelImporter.importFolder(URL(fileURLWithPath: folder), component: component,
                                                          into: URL(fileURLWithPath: into), assetSetId: store.manifest.assetSetId)
            } else {
                verified = try ModelImporter.importFolder(URL(fileURLWithPath: folder), component: kind, into: store)
            }
            print("\(kind.rawValue): imported and verified at \(verified.directory.path)")
            return 0
        } catch {
            print("\(kind.rawValue): import FAILED \(describe(error))")
            return exitCode(for: error)
        }
    }
}
