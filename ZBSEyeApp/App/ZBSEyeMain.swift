import Foundation

/// Entry point. By default — a SwiftUI app. New setup uses
/// `--mcp-read-only`; the historical `--mcp` contract remains full-access for
/// existing harness configurations and is equivalent to `--mcp-full`.
@main
struct ZBSEyeMain {
    static func main() {
        if CommandLine.arguments.contains(AudioCaptureProbe.flag) {
            Task { @MainActor in exit(await AudioCaptureProbe.run()) }
            dispatchMain()
        }
        if CommandLine.arguments.contains(CallAudioHelperSecurity.helperFlag) {
            Task { @MainActor in
                let command = CallAudioHelperCommand()
                await command.run()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3_600))
                }
                withExtendedLifetime(command) {}
            }
            dispatchMain()
        }
        if CommandLine.arguments.contains(AppRelaunchPlan.helperFlag) {
            guard let plan = AppRelaunchPlan(arguments: CommandLine.arguments) else {
                FileHandle.standardError.write(Data("Invalid relaunch helper arguments.\n".utf8))
                exit(2)
            }
            do {
                try plan.execute(
                    waitForExit: AppRelaunchPlan.waitForProcessExit,
                    openBundle: AppRelaunchPlan.openReplacement
                )
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Relaunch failed (relaunch_failed).\n".utf8))
                exit(1)
            }
        }
        if CommandLine.arguments.contains(WhisperHelperCommand.flag) {
            do {
                let root = try StorageLocation.requireAvailableDataRoot()
                let command = try WhisperHelperCommand(
                    arguments: CommandLine.arguments,
                    dataRoot: root
                )
                try command.execute()
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Whisper helper failed.\n".utf8))
                exit(1)
            }
        }
        if CommandLine.arguments.contains(DiarizationHelperCommand.flag) {
            Task.detached {
                do {
                    let root = try StorageLocation.requireAvailableDataRoot()
                    let command = try DiarizationHelperCommand(
                        arguments: CommandLine.arguments,
                        dataRoot: root
                    )
                    try await command.execute()
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("Diarization helper failed.\n".utf8))
                    exit(1)
                }
            }
            dispatchMain()
        }
        if CommandLine.arguments.contains(WhisperModelSmokeCommand.flag) {
            do {
                let root = try StorageLocation.requireAvailableDataRoot()
                let command = try WhisperModelSmokeCommand(
                    arguments: CommandLine.arguments,
                    dataRoot: root
                )
                try command.execute()
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Whisper smoke test failed.\n".utf8))
                exit(1)
            }
        }
        LanguageManager.applyAtLaunch()   // apply the in-app language override before any UI loads
        let mcpProfile: MCPAccessProfile? = if CommandLine.arguments.contains("--mcp-full")
            || CommandLine.arguments.contains("--mcp") {
            .advancedFull
        } else if CommandLine.arguments.contains("--mcp-read-only") {
            .memoryReadOnly
        } else {
            nil
        }
        if let mcpProfile {
            let dataRoot: URL
            do {
                dataRoot = try StorageLocation.requireExistingDataRoot()
                    .standardizedFileURL
                    .resolvingSymlinksInPath()
                if let expectedPath = ProcessInfo.processInfo.environment[
                    SystemMCPSelfTester.expectedRootEnvironmentKey
                ] {
                    let expected = URL(fileURLWithPath: expectedPath, isDirectory: true)
                        .standardizedFileURL
                        .resolvingSymlinksInPath()
                    guard expected == dataRoot else {
                        throw StorageLocationError.configuredRootUnavailable(expected.path)
                    }
                }
            } catch {
                FileHandle.standardError.write(Data("MCP failed: data_root_unavailable\n".utf8))
                exit(1)
            }
            // MCP stdio: dispatchMain() keeps the process alive and lets the concurrency pool work
            // (DispatchSemaphore.wait would dead-block the main thread and Task would never run).
            Task.detached {
                await ZBSEyeMCPServer.runStdio(
                    profile: mcpProfile,
                    dataRoot: dataRoot
                )
                exit(0)
            }
            dispatchMain()
        } else if CommandLine.arguments.contains("--import-history") {
            // Headless import of prior history from ~/.screenpipe (same as the button in Settings; handy for
            // scripts/checks). Idempotent — can be interrupted and resumed.
            Task.detached {
                do {
                    _ = try StorageLocation.requireAvailableDataRoot()
                    let db = try ZBSEyeDatabase(path: ZBSEyeDatabase.defaultURL().path)
                    let importer = HistoryImporter(db: db)
                    print("Importing from \(HistoryImporter.defaultSourcePath)…")
                    let report = try await importer.run { f, a in
                        print("  frames: \(f), audio: \(a)")
                    }
                    print("Done: +\(report.frames) frames, +\(report.audio) audio.")
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("Import failed (import_failed).\n".utf8))
                    exit(1)
                }
            }
            dispatchMain()
        } else if let i = CommandLine.arguments.firstIndex(of: "--relocate"),
                  i + 1 < CommandLine.arguments.count {
            // Headless relocation of storage to <path>/ZBS Eye (same migrator as in the UI; no relaunch).
            // The data-root process lock enforces that the GUI is closed, so
            // COUNT/media parity cannot race live writers.
            let chosen = URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
            Task.detached {
                do {
                    let dataRoot = try StorageLocation.requireAvailableDataRoot()
                        .resolvingSymlinksInPath()
                        .standardizedFileURL
                    let relocationProcessLock = try StorageRelocationProcessLock(
                        dataRoot: dataRoot
                    )
                    let storage = try StorageManager()
                    let db = try ZBSEyeDatabase(path: ZBSEyeDatabase.defaultURL().path, runMigrations: false)
                    let report = try await StorageRelocator().migrate(
                        sourcePool: db.pool,
                        sourceDBURL: try ZBSEyeDatabase.defaultURL(),
                        sourceMedia: storage.mediaDirectory,
                        chosen: chosen,
                        progress: { p, m in print("  \(Int(p * 100))% \(m)") })
                    StorageLocation.setRoot(report.newDataRoot)
                    print("Relocated to: \(report.newDataRoot.path)")
                    print("  DB \(report.dbBytes) bytes, media \(report.mediaFilesCopied) files")
                    withExtendedLifetime(relocationProcessLock) {}
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("Relocation failed (relocation_failed).\n".utf8))
                    exit(1)
                }
            }
            dispatchMain()
        } else if CommandLine.arguments.contains("--backup-now") {
            // Headless backup to iCloud (same as the button/schedule; handy for checks).
            Task.detached {
                do {
                    _ = try StorageLocation.requireAvailableDataRoot()
                    let storage = try StorageManager()
                    let db = try ZBSEyeDatabase(path: ZBSEyeDatabase.defaultURL().path, runMigrations: false)
                    let mgr = BackupManager(db: db, storage: storage)
                    let keep = UserDefaults.standard.object(forKey: "zbseye.backup.keepN") as? Int ?? 7
                    let r = try await mgr.makeBackup(keepN: keep)
                    print("Backup: \(r.url.path)")
                    print("  \(r.compressedBytes) bytes (from \(r.sourceBytes)), \(r.frames) frames")
                    exit(0)
                } catch {
                    FileHandle.standardError.write(Data("Backup failed (backup_failed).\n".utf8))
                    exit(1)
                }
            }
            dispatchMain()
        } else if let i = CommandLine.arguments.firstIndex(of: "--backup-verify"),
                  i + 1 < CommandLine.arguments.count {
            // Unpack the snapshot and verify it (integrity + COUNT).
            let path = CommandLine.arguments[i + 1]
            do {
                let (ok, frames) = try BackupManager.verify(URL(fileURLWithPath: path))
                print("integrity_check=\(ok ? "ok" : "FAIL"), frames=\(frames)")
                exit(ok ? 0 : 2)
            } catch {
                FileHandle.standardError.write(Data("Verify failed (backup_verify_failed).\n".utf8))
                exit(1)
            }
        } else {
            ZBSEyeApp.main()
        }
    }
}
