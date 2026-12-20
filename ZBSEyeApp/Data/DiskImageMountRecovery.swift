import AppKit
import Foundation

struct AttachedDiskImageCandidate: Sendable, Equatable {
    let imagePath: String
    let rootDeviceIdentifier: String?
    let unmountedDeviceIdentifiers: [String]
    let mountedPaths: [String]
}

struct DiskutilVolumeInspection: Sendable, Equatable {
    let deviceIdentifier: String
    let volumeName: String?
    let isMounted: Bool
    let isLocked: Bool
}

/// Recovers external storage backed by macOS disk images (`.sparsebundle`, `.dmg`, `.sparseimage`),
/// including the common macOS state where an image remains attached in the kernel (`/dev/diskXsY`)
/// while its APFS volume was unmounted (`Mounted: No`).
enum DiskImageMountRecovery {
    static func extractVolumeName(fromConfiguredRootPath path: String) -> String? {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        let prefix = "/Volumes/"
        guard standardized.hasPrefix(prefix) else { return nil }
        let remainder = standardized.dropFirst(prefix.count)
        guard let name = remainder.split(separator: "/", omittingEmptySubsequences: true).first,
              !name.isEmpty else {
            return nil
        }
        return String(name)
    }

    static func parseHdiutilInfoPlist(_ data: Data) -> [AttachedDiskImageCandidate] {
        guard let root = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
              let images = root["images"] as? [[String: Any]] else {
            return []
        }
        var results: [AttachedDiskImageCandidate] = []
        for image in images {
            guard let imagePath = image["image-path"] as? String, !imagePath.isEmpty else {
                continue
            }
            let entities = (image["system-entities"] as? [[String: Any]]) ?? []
            var rootDev: String?
            var unmountedDevs: [String] = []
            var mountedPaths: [String] = []
            for entity in entities {
                if let devEntry = entity["dev-entry"] as? String {
                    let bsdName = URL(fileURLWithPath: devEntry).lastPathComponent
                    let hint = (entity["content-hint"] as? String) ?? ""
                    if rootDev == nil,
                       bsdName.range(of: #"^disk\d+$"#, options: .regularExpression) != nil,
                       hint == "GUID_partition_scheme" || hint == "FDisk_partition_scheme" || hint == "Apple_partition_scheme" {
                        rootDev = bsdName
                    }
                }
                if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                    mountedPaths.append(mountPoint)
                    continue
                }
                guard let devEntry = entity["dev-entry"] as? String else { continue }
                let hint = (entity["content-hint"] as? String) ?? ""
                let bsdName = URL(fileURLWithPath: devEntry).lastPathComponent
                let isSlice = bsdName.range(of: #"^disk\d+s\d+$"#, options: .regularExpression) != nil
                let isContainerOrEFI = hint == "Apple_APFS"
                    || hint == "GUID_partition_scheme"
                    || hint == "EFI"
                    || hint == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
                    || hint == "7C3457EF-0000-11AA-AA11-00306543ECAC"
                    || hint == "EF57347C-0000-11AA-AA11-00306543ECAC"
                if isSlice && !isContainerOrEFI {
                    unmountedDevs.append(bsdName)
                }
            }
            if rootDev == nil {
                for entity in entities {
                    if let devEntry = entity["dev-entry"] as? String {
                        let bsdName = URL(fileURLWithPath: devEntry).lastPathComponent
                        if bsdName.range(of: #"^disk\d+$"#, options: .regularExpression) != nil {
                            rootDev = bsdName
                            break
                        }
                    }
                }
            }
            results.append(
                AttachedDiskImageCandidate(
                    imagePath: imagePath,
                    rootDeviceIdentifier: rootDev,
                    unmountedDeviceIdentifiers: unmountedDevs,
                    mountedPaths: mountedPaths
                )
            )
        }
        return results
    }

    static func parseDiskutilInfoPlist(_ data: Data) -> DiskutilVolumeInspection? {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any],
              let dev = plist["DeviceIdentifier"] as? String, !dev.isEmpty else {
            return nil
        }
        let volumeName = plist["VolumeName"] as? String
        let mountedPoint = plist["MountPoint"] as? String
        let isMounted = (mountedPoint != nil && !(mountedPoint?.isEmpty ?? true))
        let isLocked = (plist["Locked"] as? Bool) ?? false
        return DiskutilVolumeInspection(
            deviceIdentifier: dev,
            volumeName: volumeName,
            isMounted: isMounted,
            isLocked: isLocked
        )
    }

    /// Determines which attached root device (`diskN`) must be detached before interactive `open`
    /// so `DiskImageMounter` does not silently ignore an already-attached unmounted/locked image.
    static func rootDevicesToDetachBeforeInteractiveOpen(
        candidates: [AttachedDiskImageCandidate],
        imageURL: URL
    ) -> [String] {
        let targetPath = imageURL.resolvingSymlinksInPath().standardizedFileURL.path
        var roots: [String] = []
        for candidate in candidates {
            let candPath = URL(fileURLWithPath: candidate.imagePath).resolvingSymlinksInPath().standardizedFileURL.path
            guard candPath == targetPath,
                  candidate.mountedPaths.isEmpty,
                  let rootDev = candidate.rootDeviceIdentifier,
                  rootDev.range(of: #"^disk\d+$"#, options: .regularExpression) != nil else {
                continue
            }
            roots.append(rootDev)
        }
        return roots
    }

    /// Attempts a non-interactive `diskutil mount` ONLY if the target volume is already attached
    /// and unlocked in the kernel (`Mounted: false`, `Locked: false`). Never triggers password dialogs.
    static func trySilentMountAttachedUnlockedVolume(
        configuredRootPath: String,
        storedDiskImagePath: String?
    ) async -> Bool {
        if FileManager.default.fileExists(atPath: configuredRootPath) {
            return true
        }
        guard let expectedVolumeName = extractVolumeName(fromConfiguredRootPath: configuredRootPath) else {
            return false
        }
        return await Task.detached(priority: .utility) {
            guard let hdiData = runCommand("/usr/bin/hdiutil", arguments: ["info", "-plist"]) else {
                return false
            }
            let candidates = parseHdiutilInfoPlist(hdiData)
            let prioritized = candidates.sorted { lhs, rhs in
                let lhsMatch = (storedDiskImagePath != nil && lhs.imagePath == storedDiskImagePath)
                    || lhs.imagePath.localizedCaseInsensitiveContains(expectedVolumeName)
                let rhsMatch = (storedDiskImagePath != nil && rhs.imagePath == storedDiskImagePath)
                    || rhs.imagePath.localizedCaseInsensitiveContains(expectedVolumeName)
                if lhsMatch != rhsMatch { return lhsMatch }
                return lhs.imagePath < rhs.imagePath
            }
            for candidate in prioritized {
                for dev in candidate.unmountedDeviceIdentifiers {
                    guard let infoData = runCommand("/usr/sbin/diskutil", arguments: ["info", "-plist", dev]),
                          let inspection = parseDiskutilInfoPlist(infoData) else {
                        continue
                    }
                    if inspection.volumeName == expectedVolumeName,
                       !inspection.isMounted,
                       !inspection.isLocked {
                        _ = runCommand("/usr/sbin/diskutil", arguments: ["mount", inspection.deviceIdentifier])
                        if FileManager.default.fileExists(atPath: configuredRootPath) {
                            return true
                        }
                    }
                }
            }
            return FileManager.default.fileExists(atPath: configuredRootPath)
        }.value
    }

    /// Finds an accessible `.sparsebundle`, `.dmg`, or `.sparseimage` file on any currently mounted
    /// outer drive (such as `/Volumes/Celeste/ZBS Private Storage.sparsebundle`) so the UI can offer
    /// a one-click `Mount` button.
    static func discoverBackingDiskImageURL(
        configuredRootPath: String,
        storedDiskImagePath: String?
    ) -> URL? {
        let fm = FileManager.default
        if let stored = storedDiskImagePath, !stored.isEmpty, fm.fileExists(atPath: stored) {
            return URL(fileURLWithPath: stored)
        }
        guard let volumeName = extractVolumeName(fromConfiguredRootPath: configuredRootPath) else {
            return nil
        }
        let extensions = ["sparsebundle", "dmg", "sparseimage"]
        let volumesRoot = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard let mountedVolumes = try? fm.contentsOfDirectory(
            at: volumesRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for outer in mountedVolumes where outer.lastPathComponent != volumeName {
            for ext in extensions {
                let candidate = outer.appendingPathComponent("\(volumeName).\(ext)")
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Records `zbseye.dataRoot.diskImagePath` when the active data root lives inside a mounted disk image.
    static func recordBackingImagePathIfMounted(
        forDataRoot dataRoot: URL,
        defaults: UserDefaults = .standard
    ) async {
        let canonicalRoot = dataRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let matchedImagePath: String? = await Task.detached(priority: .utility) {
            guard let hdiData = runCommand("/usr/bin/hdiutil", arguments: ["info", "-plist"]) else {
                return nil
            }
            for candidate in parseHdiutilInfoPlist(hdiData) {
                for mountPoint in candidate.mountedPaths {
                    let stdMount = URL(fileURLWithPath: mountPoint).resolvingSymlinksInPath().standardizedFileURL.path
                    let prefix = stdMount.hasSuffix("/") ? stdMount : stdMount + "/"
                    if canonicalRoot == stdMount || canonicalRoot.hasPrefix(prefix) {
                        return candidate.imagePath
                    }
                }
            }
            return nil
        }.value
        if let matchedImagePath, !matchedImagePath.isEmpty {
            defaults.set(matchedImagePath, forKey: StorageLocation.diskImagePathKey)
        }
    }

    /// Detaches any completely unmounted kernel attachment of `imageURL` (e.g. an attached-but-locked
    /// sparsebundle whose slices have `mountedPaths.isEmpty`) so `DiskImageMounter` reliably presents
    /// the standard unlock prompt, then opens `imageURL`.
    static func prepareAndOpenDiskImageForInteractiveUnlock(_ imageURL: URL) async {
        await Task.detached(priority: .userInitiated) {
            guard let hdiData = runCommand("/usr/bin/hdiutil", arguments: ["info", "-plist"]) else {
                return
            }
            let candidates = parseHdiutilInfoPlist(hdiData)
            for rootDev in rootDevicesToDetachBeforeInteractiveOpen(candidates: candidates, imageURL: imageURL) {
                _ = runCommand("/usr/bin/hdiutil", arguments: ["detach", rootDev])
            }
        }.value
        await MainActor.run {
            NSWorkspace.shared.open(imageURL)
        }
    }

    private static func runCommand(
        _ launchPath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 3.0
    ) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice

        final class OutputBuffer: @unchecked Sendable {
            var data = Data()
        }
        let buffer = OutputBuffer()
        let readGroup = DispatchGroup()
        let exitSemaphore = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try proc.run()
        } catch {
            return nil
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            buffer.data = out.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let waitResult = exitSemaphore.wait(timeout: .now() + timeoutSeconds)
        if waitResult == .timedOut {
            proc.terminate()
            _ = exitSemaphore.wait(timeout: .now() + 0.5)
            try? out.fileHandleForReading.close()
            _ = readGroup.wait(timeout: .now() + 0.5)
            return nil
        }
        _ = readGroup.wait(timeout: .now() + 1.0)
        guard proc.terminationStatus == 0 else { return nil }
        return buffer.data
    }
}
