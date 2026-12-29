import Foundation
import Darwin

/// Syncs World of Warcraft `Interface/AddOns/` and `WTF/Account/<acct>/SavedVariables/*.lua` between
/// this Mac and paired devices, or mirrors SavedVariables between two paired devices (and pulls local
/// SavedVariables snapshots).
///
/// Safety and privacy invariants:
/// - **Never deletes container contents**: every upload goes through `Device.copy` (`xcrun devicectl
///   device copy to` without `--remove-existing-content`), never wiping the app's data container.
/// - **Built-in addons untouched**: Slashplayed's own `SPKeyboard`, `SPMovie`, and `SPHover` folders are
///   always skipped (case-insensitively), so the launcher keeps placing its matching versions.
/// - **No credentials or Config.wtf**: only `Interface/AddOns/<Addon>/...` and
///   `WTF/Account/<acct>/SavedVariables/*.lua` (excluding `.bak`) are read or written.
/// - **Descriptor-anchored symlink refusal**: local directory walks, reads, and snapshot writes traverse
///   via `openat(..., O_NOFOLLOW)` from verified directory descriptors, refusing symbolic links and
///   special files at any ancestor or leaf. Push uploads stage each file from its verified file descriptor
///   into a private `0600` file inside a `0700` temp directory so `devicectl` and its retries never reopen
///   mutable source paths.
/// - **Atomic snapshots**: Device → Mac snapshots fetch into a private `0700` payload directory inside a
///   companion-owned `0700` container in the backup parent, publish atomically via
///   `renameatx_np(containerFd, "payload", parentFd, candidate, RENAME_EXCL)` with inode identity
///   verification only after every file succeeds, and clean up via open descriptors on error or cancellation.
/// - **Privacy (`CLAUDE.md`)**: WoW account folder names and SavedVariables contents are never logged,
///   shown in UI paths or step details, or included in error messages (only file/folder counts, byte totals,
///   addon names, and `<account>`-redacted text).
enum AddonSync {
    /// Slashplayed's built-in addons (apps/client/spaddons.m, spcdn.m), matched case-insensitively so
    /// mixed-case folders from case-insensitive macOS APFS volumes can never shadow or duplicate the
    /// launcher's built-in addons on case-sensitive iOS/visionOS APFS data volumes.
    static let protectedAddons: Set<String> = ["spkeyboard", "spmovie", "sphover"]

    static func isProtectedAddon(_ folderName: String) -> Bool {
        protectedAddons.contains(folderName.lowercased())
    }

    /// Finder and archive metadata names that should never be copied to a device.
    static func isIgnoredMetadataName(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == "__MACOSX"
    }

    /// True only for flat, non-hidden `.lua` files in `SavedVariables/` (never `.bak`, `.lua.bak`,
    /// `Config.wtf`, or credentials).
    static func isSavedVariablesFile(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("."), !isIgnoredMetadataName(name) else { return false }
        let lower = name.lowercased()
        guard !lower.hasSuffix(".bak") else { return false }
        return lower.hasSuffix(".lua")
    }

    static func isEllesmereUIFile(_ name: String) -> Bool {
        name.caseInsensitiveCompare("EllesmereUI.lua") == .orderedSame
    }

    // MARK: - Privacy & Path Validation

    private static let wtfAccountRegex = try! NSRegularExpression(
        pattern: #"(^|[^A-Za-z0-9_])(WTF[/\\]Account[/\\])([^/\\\s"'<>()]+)"#,
        options: [.caseInsensitive])

    private static let truncatedAccountRegex = try! NSRegularExpression(
        pattern: #"(^|[^A-Za-z0-9_])(Account[/\\])([^/\\\s"'<>()]+)(?=[/\\]SavedVariables(?=$|[^A-Za-z0-9_]))"#,
        options: [.caseInsensitive])

    /// Redacts any `WTF/Account/<accountID>` path (bare, quoted, or embedded in error text), any
    /// truncated `Account/<accountID>/SavedVariables` tail (e.g. from `CommandFailed`'s 400-char suffix),
    /// and any literal known WoW account folder names in `accounts`, so account IDs never reach logs,
    /// UI step details, or exported diagnostics.
    static func sanitizePathForLog(_ text: String, redacting accounts: [String] = []) -> String {
        var out = text
        let fullRange = NSRange(out.startIndex..<out.endIndex, in: out)
        out = wtfAccountRegex.stringByReplacingMatches(in: out, range: fullRange, withTemplate: "$1$2<account>")
        let secondRange = NSRange(out.startIndex..<out.endIndex, in: out)
        out = truncatedAccountRegex.stringByReplacingMatches(in: out, range: secondRange, withTemplate: "$1$2<account>")

        let uniqueAccounts = Set(accounts.filter { !$0.isEmpty }).sorted { $0.count > $1.count }
        for acct in uniqueAccounts {
            out = out.replacingOccurrences(of: acct, with: "<account>", options: [.caseInsensitive])
        }
        return out
    }

    /// Redacts the WoW account folder segment in a slash-delimited filesystem path even when the account
    /// folder name contains spaces or punctuation, then applies `sanitizePathForLog`.
    static func sanitizeFilesystemPath(_ path: String, redacting accounts: [String] = []) -> String {
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 3 {
            for i in 0..<(parts.count - 2) {
                if parts[i].caseInsensitiveCompare("WTF") == .orderedSame,
                   parts[i + 1].caseInsensitiveCompare("Account") == .orderedSame,
                   !parts[i + 2].isEmpty {
                    parts[i + 2] = "<account>"
                }
            }
        }
        return sanitizePathForLog(parts.joined(separator: "/"), redacting: accounts)
    }

    /// Privacy-safe leaf display name for a local URL: never reveals a WoW account folder name even if the
    /// user picked `…/WTF/Account/<acct>` directly.
    static func safeDisplayName(for url: URL) -> String {
        let redacted = sanitizeFilesystemPath(url.standardizedFileURL.path)
        let leaf = URL(fileURLWithPath: redacted).lastPathComponent
        return leaf.isEmpty ? "the chosen folder" : leaf
    }

    /// Formats a device or command error safely for UI and logs. When `redactCommandStderr` is true (used
    /// for device file listings and SavedVariables transfers, where `devicectl` stderr can contain raw or
    /// truncated `WTF/Account/<acct>` paths before account names are known), `CommandFailed` omits raw
    /// stderr completely and reports only the command and exit status.
    static func sanitizeDeviceError(
        _ error: Error,
        redacting accounts: [String] = [],
        redactCommandStderr: Bool = false
    ) -> String {
        if redactCommandStderr, let cmd = error as? CommandFailed {
            return "\(cmd.command) exited with status \(cmd.result.status)"
        }
        return sanitizePathForLog(error.localizedDescription, redacting: accounts)
    }

    /// Main-window Cancel only stops `ClientLauncher` when a Play/launch session owns the client; cancelling
    /// any sync, snapshot, or mirror must only cancel its own task and never touch a running game.
    static func shouldStopLauncherOnCancel(isRunning: Bool, activeLaunch: Bool) -> Bool {
        isRunning || activeLaunch
    }

    /// Validates a relative path from a device listing or local scan before joining it onto a local or
    /// remote base path, blocking traversal segments, absolute paths, backslashes, and NUL bytes.
    static func validateSafeRelativePath(_ path: String, displayPath: String? = nil) throws {
        let shown = displayPath ?? sanitizePathForLog(path)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw SyncError.unsafeDevicePath(path: shown)
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                throw SyncError.unsafeDevicePath(path: shown)
            }
        }
    }

    private static func isSafeSingleSegment(_ segment: String) -> Bool {
        !segment.isEmpty && segment != "." && segment != ".."
            && !segment.contains("/") && !segment.contains("\\") && !segment.contains("\0")
    }

    /// Detects if `folder` explicitly identifies a specific WoW flavor (either as a flavor folder such as
    /// `_retail_` / `_forever_`, a subdirectory inside one, or a `SavedVariables-<flavor>-…` snapshot).
    static func detectedFlavor(for folder: URL) -> Flavor? {
        let std = folder.standardizedFileURL
        var cur = std
        for _ in 0..<5 {
            let name = cur.lastPathComponent
            if name.isEmpty || name == "/" { break }
            if let match = Flavor.allCases.first(where: { $0.folder.caseInsensitiveCompare(name) == .orderedSame }) {
                return match
            }
            let lower = name.lowercased()
            if lower.hasPrefix("savedvariables-") {
                let tail = String(lower.dropFirst("savedvariables-".count))
                // Longest rawValue first so `classic_era` matches before `classic`.
                for f in Flavor.allCases.sorted(by: { $0.rawValue.count > $1.rawValue.count }) {
                    if tail == f.rawValue || tail.hasPrefix("\(f.rawValue)-") {
                        return f
                    }
                }
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }
        return nil
    }

    // MARK: - Errors & Models

    enum SyncError: LocalizedError, Equatable, NonRetryableError {
        case symlinkRefused(path: String)
        case unsupportedFileType(path: String)
        case unsafeDevicePath(path: String)
        case invalidSource(message: String)
        case flavorMismatch(found: String, selected: String)
        case missingTargetAccount(flavor: String)
        case noSavedVariablesOnDevice(deviceName: String, flavor: String)
        case uiScalePreservationFailed(reason: String)
        case clientProcessCheckFailed(deviceName: String, reason: String)
        case sameSourceAndDestination
        case nothingSelected
        case existingFilesMissingAfterBatch(count: Int)

        var errorDescription: String? {
            switch self {
            case .symlinkRefused(let path):
                return "Refused to follow a symbolic link at \(AddonSync.sanitizePathForLog(path)). Remove or replace the symbolic link before syncing."
            case .unsupportedFileType(let path):
                return "Refused to copy an unsupported special file at \(AddonSync.sanitizePathForLog(path))."
            case .unsafeDevicePath(let path):
                return "Refused an unsafe path (\(AddonSync.sanitizePathForLog(path)))."
            case .invalidSource(let message):
                return message
            case .flavorMismatch(let found, let selected):
                return "The chosen folder is for \(found), but \(selected) is selected. Switch the game to \(found) or choose a \(selected) folder."
            case .missingTargetAccount(let flavor):
                return "The target device doesn't have a \(flavor) WoW account folder yet, and this backup folder doesn't name one. Launch \(flavor) once on the device so it creates its WTF/Account folder, or sync from a full \(flavor) game folder."
            case .noSavedVariablesOnDevice(let deviceName, let flavor):
                return "No SavedVariables .lua files were found on \(deviceName) for \(flavor)."
            case .uiScalePreservationFailed(let reason):
                return "Stopped before overwriting EllesmereUI.lua because Keep destination UI scale is on: \(reason). Fix the file or turn off Keep destination UI scale and try again."
            case .clientProcessCheckFailed(let deviceName, let reason):
                return "Couldn't check whether Slashplayed is running on \(deviceName) (\(reason)). Refusing to overwrite addons or SavedVariables while the app may be open."
            case .sameSourceAndDestination:
                return "Choose two different paired devices to mirror SavedVariables between."
            case .nothingSelected:
                return "Choose AddOns, SavedVariables / Profiles, or both to sync."
            case .existingFilesMissingAfterBatch(let count):
                let verb = count == 1 ? "isn't" : "aren't"
                return "\(SetupStatus.count(count, "existing addon file")) on the device \(verb) listed after a folder copy; stopped folder batching so nothing else is affected. Sync again to check or restore any missing addons."
            }
        }
    }

    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case macToDevice
        case deviceToMac
        case deviceToDevice

        var id: String { rawValue }

        var title: String {
            switch self {
            case .macToDevice: "Mac to Device"
            case .deviceToMac: "Device to Mac"
            case .deviceToDevice: "Device to Device"
            }
        }
    }

    enum DeviceSide: Equatable, Sendable {
        case source
        case target
    }

    struct Request: Sendable {
        var mode: Mode
        var flavor: Flavor
        /// Target device for `.macToDevice` and `.deviceToDevice`; source device for `.deviceToMac`.
        var primaryDevice: Device
        /// Source device for `.deviceToDevice`; nil for other modes.
        var sourceDevice: Device?
        /// Source folder for `.macToDevice`, or local backup parent folder for `.deviceToMac`.
        var localFolder: URL?
        var includeAddons: Bool
        var includeSavedVariables: Bool
        var keepDestinationUIScale: Bool

        /// Device-to-Mac snapshots only read from a device, so even older/unsupported models can export
        /// their SavedVariables before moving to a newer device.
        var allowsAnyPrimaryModel: Bool { mode == .deviceToMac }
    }

    /// Resolved directories under a Mac folder chosen for `.macToDevice`.
    struct SourceLayout: Equatable, Sendable {
        var addonsDirectory: URL?
        var wtfDirectory: URL?
        var directSavedVariablesDirectory: URL?
        /// Account folder inferred when the user chooses `…/WTF/Account/<acct>/SavedVariables` directly.
        /// Never logged.
        var inferredSourceAccount: String?

        /// Resolves a user-chosen folder (or the default flavor folder) into its `AddOns`, `WTF`, or
        /// direct `SavedVariables` snapshot directories, refusing symbolic links anywhere in the path
        /// (including ancestors) and rejecting folders clearly belonging to a different WoW flavor.
        static func resolve(picked: URL, flavor: Flavor) throws -> SourceLayout {
            let root = picked.standardizedFileURL
            if let detected = detectedFlavor(for: root), detected != flavor {
                throw SyncError.flavorMismatch(found: detected.name, selected: flavor.name)
            }
            let safeRootLabel = safeDisplayName(for: root)
            let rootFd = try openVerifiedDirectory(root, displayPath: safeRootLabel)
            guard let rootFd else {
                throw SyncError.invalidSource(message: "The chosen source folder doesn't exist (\(safeRootLabel)).")
            }
            defer { close(rootFd) }

            // 1. WoW install root holding `<flavor.folder>/` (e.g. `/Applications/World of Warcraft`).
            if let flavorFd = try openChildDirectory(in: rootFd, name: flavor.folder, displayPath: flavor.folder) {
                defer { close(flavorFd) }
                let flavorDir = root.appending(path: flavor.folder, directoryHint: .isDirectory)
                let layout = try inspectFlavorFolder(flavorDir, fd: flavorFd, prefix: flavor.folder)
                if layout.addonsDirectory != nil || layout.wtfDirectory != nil {
                    return layout
                }
            }

            // 2. A flavor folder directly (holding `Interface/AddOns` and/or `WTF`).
            let directFlavor = try inspectFlavorFolder(root, fd: rootFd, prefix: "")
            if directFlavor.addonsDirectory != nil || directFlavor.wtfDirectory != nil {
                return directFlavor
            }

            // 3. `Interface` folder directly (holding `AddOns/`).
            if let addonsFd = try openChildDirectory(in: rootFd, name: "AddOns", displayPath: "AddOns") {
                close(addonsFd)
                return SourceLayout(addonsDirectory: root.appending(path: "AddOns", directoryHint: .isDirectory),
                                    wtfDirectory: nil, directSavedVariablesDirectory: nil, inferredSourceAccount: nil)
            }

            // 4. Direct `AddOns` folder.
            if root.lastPathComponent.caseInsensitiveCompare("AddOns") == .orderedSame {
                return SourceLayout(addonsDirectory: root, wtfDirectory: nil,
                                    directSavedVariablesDirectory: nil, inferredSourceAccount: nil)
            }

            // 5. Account folder directly (`…/WTF/Account/<acct>`, containing `SavedVariables/`).
            if let svChildFd = try openChildDirectory(in: rootFd, name: "SavedVariables", displayPath: "SavedVariables") {
                defer { close(svChildFd) }
                if try containsDirectSavedVariables(in: svChildFd, folderName: "SavedVariables") {
                    let svURL = root.appending(path: "SavedVariables", directoryHint: .isDirectory)
                    return SourceLayout(addonsDirectory: nil, wtfDirectory: nil,
                                        directSavedVariablesDirectory: svURL,
                                        inferredSourceAccount: inferAccountFromSavedVariablesFolder(svURL))
                }
            }

            // 6. Direct `SavedVariables` snapshot folder (named `SavedVariables` or containing flat `.lua`
            //    files without any `.toc` manifest, so a single addon folder is never misclassified).
            if try containsDirectSavedVariables(in: rootFd, folderName: root.lastPathComponent) {
                return SourceLayout(addonsDirectory: nil, wtfDirectory: nil,
                                    directSavedVariablesDirectory: root,
                                    inferredSourceAccount: inferAccountFromSavedVariablesFolder(root))
            }

            // 7. Fallback: check if subfolders look like addon folders (contain a `.toc` file).
            if try containsAddonSubfolders(in: rootFd) {
                return SourceLayout(addonsDirectory: root, wtfDirectory: nil,
                                    directSavedVariablesDirectory: nil, inferredSourceAccount: nil)
            }

            return SourceLayout(addonsDirectory: nil, wtfDirectory: nil,
                                directSavedVariablesDirectory: nil, inferredSourceAccount: nil)
        }

        private static func inspectFlavorFolder(_ folder: URL, fd: Int32, prefix: String) throws -> SourceLayout {
            let pfx = prefix.isEmpty ? "" : "\(prefix)/"
            var addonsDir: URL?
            if let interfaceFd = try openChildDirectory(in: fd, name: "Interface", displayPath: "\(pfx)Interface") {
                defer { close(interfaceFd) }
                if let addonsFd = try openChildDirectory(in: interfaceFd, name: "AddOns", displayPath: "\(pfx)Interface/AddOns") {
                    close(addonsFd)
                    addonsDir = folder.appending(path: "Interface/AddOns", directoryHint: .isDirectory)
                }
            }
            var wtfDir: URL?
            if let wtfFd = try openChildDirectory(in: fd, name: "WTF", displayPath: "\(pfx)WTF") {
                close(wtfFd)
                wtfDir = folder.appending(path: "WTF", directoryHint: .isDirectory)
            }
            return SourceLayout(addonsDirectory: addonsDir, wtfDirectory: wtfDir,
                                directSavedVariablesDirectory: nil, inferredSourceAccount: nil)
        }

        private static func containsDirectSavedVariables(in dirFd: Int32, folderName: String) throws -> Bool {
            let isExplicitSV = folderName.caseInsensitiveCompare("SavedVariables") == .orderedSame
            let names = try listDirectoryNames(in: dirFd)
            var foundLua = false
            var foundToc = false
            for name in names {
                if name.hasPrefix(".") || isIgnoredMetadataName(name) { continue }
                guard let kind = try statChild(in: dirFd, name: name, displayPath: name) else { continue }
                if kind == .regular {
                    if name.lowercased().hasSuffix(".toc") { foundToc = true }
                    if isSavedVariablesFile(name) { foundLua = true }
                }
            }
            if isExplicitSV { return true }
            // Never mistake a single addon directory (which has a `.toc` alongside `.lua` files) for SavedVariables.
            return foundLua && !foundToc
        }

        private static func containsAddonSubfolders(in dirFd: Int32) throws -> Bool {
            let names = try listDirectoryNames(in: dirFd)
            for name in names {
                if name.hasPrefix(".") || isIgnoredMetadataName(name) || isProtectedAddon(name) { continue }
                guard let childFd = try openChildDirectory(in: dirFd, name: name, displayPath: name) else { continue }
                defer { close(childFd) }
                let subNames = (try? listDirectoryNames(in: childFd)) ?? []
                if subNames.contains(where: { $0.lowercased().hasSuffix(".toc") }) {
                    return true
                }
            }
            return false
        }

        /// Infers `<acct>` when the user picked `…/WTF/Account/<acct>/SavedVariables` directly.
        private static func inferAccountFromSavedVariablesFolder(_ folder: URL) -> String? {
            guard folder.lastPathComponent.caseInsensitiveCompare("SavedVariables") == .orderedSame else { return nil }
            let acctURL = folder.deletingLastPathComponent()
            let accountParentURL = acctURL.deletingLastPathComponent()
            let wtfURL = accountParentURL.deletingLastPathComponent()
            guard accountParentURL.lastPathComponent.caseInsensitiveCompare("Account") == .orderedSame,
                  wtfURL.lastPathComponent.caseInsensitiveCompare("WTF") == .orderedSame else { return nil }
            let acct = acctURL.lastPathComponent
            guard isSafeSingleSegment(acct), !acct.hasPrefix("."),
                  acct.caseInsensitiveCompare("SavedVariables") != .orderedSame else { return nil }
            return acct
        }
    }

    struct LocalFile: Equatable, Sendable {
        var url: URL
        var relativePath: String
        var size: Int64
        var date: Date
    }

    struct AccountInfo: Equatable, Sendable {
        /// Raw WoW account folder name on disk/device. Never log or expose in diagnostics.
        var name: String
        var savedVariablesCount: Int
        var latestSavedVariablesDate: Date?
        var latestAnyFileDate: Date?
    }

    struct PlannedCopy: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case addon(name: String)
            case savedVariables
        }

        var source: URL
        /// Verified root directory (`AddOns/` or `SavedVariables/`) used to re-anchor descriptor opens at
        /// upload time so ancestor or subdirectory symlink swaps are refused.
        var sourceRoot: URL
        /// Relative path components from `sourceRoot` to `source`.
        var sourceRelativeComponents: [String]
        /// Full app container path (e.g. `Documents/_forever_/Interface/AddOns/...`). Never log raw
        /// SavedVariables destinations; use `displayName` or `AddonSync.sanitizePathForLog`.
        var destination: String
        /// Privacy-safe display label (e.g. `Details/Details.lua` or `SavedVariables/EllesmereUI.lua`).
        var displayName: String
        var kind: Kind
        var size: Int64
        /// Existing device file size being replaced (0 when missing), for free-space calculation.
        var replacing: Int64
        var reason: GameFiles.Reason
        var sourceDate: Date
        /// When true, `executePush` fetches the target's existing `EllesmereUI.lua` and preserves
        /// `EllesmereUIDB.ppUIScale` / `ppUIScaleAuto` before pushing (skipping upload if merged bytes match).
        var preserveEllesmereScale: Bool = false
        /// When true, a prior interrupted run left this destination dirty AND the device currently shows
        /// the same size and mtime, so `devicectl` would skip copying over a potentially half-sent file.
        /// `executePush` sends an empty file first (singly) before sending the real file.
        var looksSent: Bool = false
    }

    struct Plan: Equatable, Sendable {
        var flavor: Flavor
        var copies: [PlannedCopy]
        var skippedUnchangedAddons: Int
        var skippedUnchangedSavedVariables: Int
        /// How many scheduled SavedVariables files will overwrite a newer copy on the destination device.
        var newerOnDestinationSavedVariablesCount: Int
        /// Addon names that have at least one file scheduled to copy.
        var changedAddonNames: [String]
        /// All non-protected addon folders scanned on the Mac.
        var scannedAddonNames: [String]
        /// Protected Slashplayed addons skipped from the source (`SPKeyboard`, `SPMovie`, `SPHover`).
        var skippedProtectedAddons: [String]
        /// Source WoW account folder name (for literal redaction in error text). Never logged.
        var resolvedSourceAccount: String?
        /// Target WoW account folder on the device when SavedVariables are included. Never logged.
        var resolvedTargetAccount: String?
        /// Total distinct account folders discovered on the target device (privacy-safe count).
        var targetDeviceAccountCount: Int
        var destinationHasEllesmereUI: Bool
        var destinationEllesmereDate: Date?
        /// True when this plan scanned `Interface/AddOns/` (so a finished sync can prune stale addon
        /// `dirty` entries for `flavor` without touching another flavor's or a SavedVariables-only run's).
        var includedAddons: Bool = false

        var redactedAccounts: [String] {
            [resolvedSourceAccount, resolvedTargetAccount].compactMap { $0 }.filter { !$0.isEmpty }
        }

        var totalBytes: Int64 { copies.reduce(0) { $0 + $1.size } }
        var copyGrowth: Int64 { copies.reduce(0) { $0 + max($1.size - $1.replacing, 0) } }
        var addonCopyCount: Int {
            copies.reduce(0) { count, item in
                if case .addon = item.kind { return count + 1 }
                return count
            }
        }
        var savedVariablesCopyCount: Int {
            copies.reduce(0) { count, item in
                if case .savedVariables = item.kind { return count + 1 }
                return count
            }
        }

        /// Privacy-safe summary for `companion.txt` (never includes WoW account ID folder names or
        /// SavedVariables contents).
        var summaryLogLine: String {
            var parts: [String] = []
            if addonCopyCount > 0 || skippedUnchangedAddons > 0 {
                let addonList = changedAddonNames.isEmpty ? "" : " (\(changedAddonNames.prefix(8).joined(separator: ", "))\(changedAddonNames.count > 8 ? ", …" : ""))"
                parts.append("addons: \(SetupStatus.count(addonCopyCount, "file")) to copy\(addonList), \(skippedUnchangedAddons) unchanged")
            }
            if !skippedProtectedAddons.isEmpty {
                parts.append("preserved built-in: \(skippedProtectedAddons.joined(separator: ", "))")
            }
            if savedVariablesCopyCount > 0 || skippedUnchangedSavedVariables > 0 {
                var sv = "SavedVariables: \(SetupStatus.count(savedVariablesCopyCount, "file")) to copy, \(skippedUnchangedSavedVariables) unchanged"
                if newerOnDestinationSavedVariablesCount > 0 {
                    sv += " (\(newerOnDestinationSavedVariablesCount) newer on destination)"
                }
                if targetDeviceAccountCount > 1 {
                    sv += " (selected 1 of \(targetDeviceAccountCount) device accounts)"
                }
                parts.append(sv)
            }
            let bytes = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(flavor.name): \(SetupStatus.count(copies.count, "file")) (\(bytes)) — " + parts.joined(separator: "; ")
        }
    }

    struct MirrorItem: Equatable, Sendable {
        var sourcePath: String
        var targetPath: String
        var fileName: String
        var size: Int64
        var replacing: Int64
        var sourceDate: Date
        var targetDate: Date?
        var preserveScale: Bool
        var isNewerOnDestination: Bool = false
    }

    struct MirrorPlan: Equatable, Sendable {
        var flavor: Flavor
        var items: [MirrorItem]
        var skippedUnchangedFiles: Int
        var newerOnDestinationCount: Int
        /// Never logged; kept for literal redaction in error text.
        var sourceAccount: String
        var targetAccount: String
        var sourceAccountCount: Int
        var targetAccountCount: Int

        var redactedAccounts: [String] {
            [sourceAccount, targetAccount].filter { !$0.isEmpty }
        }

        var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }
        var copyGrowth: Int64 { items.reduce(0) { $0 + max($1.size - $1.replacing, 0) } }

        /// Privacy-safe one-line summary for `companion.txt` (never includes WoW account IDs).
        var summaryLogLine: String {
            var parts: [String] = []
            parts.append("\(SetupStatus.count(items.count, "file")) to mirror, \(skippedUnchangedFiles) unchanged")
            if newerOnDestinationCount > 0 {
                parts.append("\(newerOnDestinationCount) newer on destination")
            }
            if sourceAccountCount > 1 {
                parts.append("selected 1 of \(sourceAccountCount) source accounts")
            }
            if targetAccountCount > 1 {
                parts.append("selected 1 of \(targetAccountCount) target accounts")
            }
            let bytes = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            return "\(flavor.name): \(SetupStatus.count(items.count, "file")) (\(bytes)) — " + parts.joined(separator: "; ")
        }
    }

    // MARK: - Descriptor-Anchored No-Follow POSIX Helpers

    private enum EntryKind {
        case regular, directory
    }

    /// Rewrites only macOS's standard system root symlinks (`/var` → `/private/var`, `/tmp` →
    /// `/private/tmp`, `/etc` → `/private/etc`) so `$TMPDIR` paths work while every user-space component
    /// from `/` downward is checked strictly with `O_NOFOLLOW`.
    private static func normalizeSystemRootPrefix(_ path: String) -> String {
        for link in ["/var", "/tmp", "/etc"] {
            if path == link { return "/private" + link }
            if path.hasPrefix(link + "/") { return "/private" + path }
        }
        return path
    }

    private static func posixError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
    }

    private static func modificationDate(from st: stat) -> Date {
        Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
    }

    private static func safeOffendingLabel(components: [String], failingIndex: Int, fallback: String) -> String {
        guard failingIndex >= 0 && failingIndex < components.count else {
            return sanitizeFilesystemPath(fallback)
        }
        let prefix = "/" + components[0...failingIndex].joined(separator: "/")
        let redacted = sanitizeFilesystemPath(prefix)
        let leaf = URL(fileURLWithPath: redacted).lastPathComponent
        return leaf.isEmpty ? sanitizeFilesystemPath(fallback) : leaf
    }

    /// Opens `url` as a directory descriptor by walking every path component from `/` with
    /// `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)`. Returns `nil` when missing, throws
    /// `SyncError.symlinkRefused` if any ancestor or the leaf is a symlink, and throws
    /// `SyncError.invalidSource` or `SyncError.unsupportedFileType` if a non-directory blocks the path.
    private static func openVerifiedDirectory(_ url: URL, displayPath: String) throws -> Int32? {
        let path = normalizeSystemRootPrefix(url.standardizedFileURL.path)
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var curFd = open("/", O_RDONLY | O_DIRECTORY)
        guard curFd >= 0 else { throw posixError(errno) }

        for (index, comp) in components.enumerated() {
            let nextFd = openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if nextFd >= 0 {
                close(curFd)
                curFd = nextFd
                continue
            }
            let err = errno
            let offending = safeOffendingLabel(components: components, failingIndex: index, fallback: displayPath)
            var st = stat()
            if (err == ELOOP || err == ENOTDIR), fstatat(curFd, comp, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                let mode = st.st_mode & S_IFMT
                close(curFd)
                if mode == S_IFLNK {
                    throw SyncError.symlinkRefused(path: offending)
                }
                if mode == S_IFREG {
                    if index == components.count - 1 {
                        throw SyncError.invalidSource(message: "The chosen location isn't a folder (\(offending)).")
                    }
                    return nil
                }
                throw SyncError.unsupportedFileType(path: offending)
            }
            close(curFd)
            if err == ENOENT || err == ENOTDIR { return nil }
            if err == ELOOP { throw SyncError.symlinkRefused(path: offending) }
            throw posixError(err)
        }
        return curFd
    }

    /// Verifies that every existing ancestor (and the target itself, if it already exists) of `url` is a
    /// real directory without creating any missing directories yet.
    private static func verifyDirectoryOrFuturePath(_ url: URL, displayPath: String) throws {
        let path = normalizeSystemRootPrefix(url.standardizedFileURL.path)
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var curFd = open("/", O_RDONLY | O_DIRECTORY)
        guard curFd >= 0 else { throw posixError(errno) }
        defer { close(curFd) }

        for (index, comp) in components.enumerated() {
            let nextFd = openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if nextFd >= 0 {
                close(curFd)
                curFd = nextFd
                continue
            }
            let err = errno
            let offending = safeOffendingLabel(components: components, failingIndex: index, fallback: displayPath)
            var st = stat()
            if (err == ELOOP || err == ENOTDIR), fstatat(curFd, comp, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK { throw SyncError.symlinkRefused(path: offending) }
                if mode == S_IFREG {
                    throw SyncError.invalidSource(message: "The chosen location isn't a folder (\(offending)).")
                }
                throw SyncError.unsupportedFileType(path: offending)
            }
            if err == ENOENT { return }
            if err == ELOOP { throw SyncError.symlinkRefused(path: offending) }
            throw posixError(err)
        }
    }

    /// Creates `url` (if missing) component-by-component via `mkdirat` + `openat(..., O_NOFOLLOW)`,
    /// refusing any symlink in ancestors or at the target, and returns its open directory descriptor.
    private static func createVerifiedDirectory(_ url: URL, displayPath: String, mode: mode_t = 0o755) throws -> Int32 {
        let path = normalizeSystemRootPrefix(url.standardizedFileURL.path)
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var curFd = open("/", O_RDONLY | O_DIRECTORY)
        guard curFd >= 0 else { throw posixError(errno) }

        for (index, comp) in components.enumerated() {
            var nextFd = openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if nextFd < 0 && errno == ENOENT {
                if mkdirat(curFd, comp, mode) != 0 && errno != EEXIST {
                    let err = errno
                    close(curFd)
                    throw posixError(err)
                }
                nextFd = openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            }
            if nextFd >= 0 {
                close(curFd)
                curFd = nextFd
                continue
            }
            let err = errno
            let offending = safeOffendingLabel(components: components, failingIndex: index, fallback: displayPath)
            var st = stat()
            if (err == ELOOP || err == ENOTDIR), fstatat(curFd, comp, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                let ftype = st.st_mode & S_IFMT
                close(curFd)
                if ftype == S_IFLNK { throw SyncError.symlinkRefused(path: offending) }
                if ftype == S_IFREG {
                    throw SyncError.invalidSource(message: "The chosen location isn't a folder (\(offending)).")
                }
                throw SyncError.unsupportedFileType(path: offending)
            }
            close(curFd)
            if err == ELOOP { throw SyncError.symlinkRefused(path: offending) }
            throw posixError(err)
        }
        return curFd
    }

    private static func openChildDirectory(in parentFd: Int32, name: String, displayPath: String) throws -> Int32? {
        guard isSafeSingleSegment(name) else {
            throw SyncError.unsafeDevicePath(path: sanitizePathForLog(displayPath))
        }
        let fd = openat(parentFd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd >= 0 { return fd }
        let err = errno
        var st = stat()
        if (err == ELOOP || err == ENOTDIR), fstatat(parentFd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK { throw SyncError.symlinkRefused(path: displayPath) }
            if mode == S_IFREG { return nil }
            throw SyncError.unsupportedFileType(path: displayPath)
        }
        if err == ENOENT { return nil }
        if err == ELOOP { throw SyncError.symlinkRefused(path: displayPath) }
        throw posixError(err)
    }

    private static func statChild(in parentFd: Int32, name: String, displayPath: String) throws -> EntryKind? {
        var st = stat()
        guard fstatat(parentFd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw posixError(errno)
        }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFLNK { throw SyncError.symlinkRefused(path: displayPath) }
        if mode == S_IFDIR { return .directory }
        if mode == S_IFREG { return .regular }
        throw SyncError.unsupportedFileType(path: displayPath)
    }

    private static func regularChildAttributes(in parentFd: Int32, name: String, displayPath: String) throws -> (size: Int64, date: Date)? {
        var st = stat()
        guard fstatat(parentFd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw posixError(errno)
        }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFLNK { throw SyncError.symlinkRefused(path: displayPath) }
        guard mode == S_IFREG else { throw SyncError.unsupportedFileType(path: displayPath) }
        return (Int64(st.st_size), modificationDate(from: st))
    }

    private static func listDirectoryNames(in dirFd: Int32) throws -> [String] {
        let dupFd = dup(dirFd)
        guard dupFd >= 0 else { throw posixError(errno) }
        guard let dp = fdopendir(dupFd) else {
            let err = errno
            close(dupFd)
            throw posixError(err)
        }
        defer { closedir(dp) }
        rewinddir(dp)
        var names: [String] = []
        while let ent = readdir(dp) {
            let name = withUnsafePointer(to: ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    /// Opens a regular file anchored at `root` + `components` via component-by-component `O_NOFOLLOW`,
    /// returning its open read-only file descriptor, size, and modification date.
    private static func openAnchoredRegularFile(
        root: URL,
        components: [String],
        displayPath: String
    ) throws -> (fd: Int32, size: Int64, date: Date)? {
        guard let leaf = components.last else { return nil }
        guard var curFd = try openVerifiedDirectory(root, displayPath: displayPath) else { return nil }

        for dirComp in components.dropLast() {
            do {
                guard let nextFd = try openChildDirectory(in: curFd, name: dirComp, displayPath: displayPath) else {
                    close(curFd)
                    return nil
                }
                close(curFd)
                curFd = nextFd
            } catch {
                close(curFd)
                throw error
            }
        }
        defer { close(curFd) }

        guard isSafeSingleSegment(leaf) else {
            throw SyncError.unsafeDevicePath(path: sanitizePathForLog(displayPath))
        }
        let fd = openat(curFd, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return nil }
            if err == ELOOP { throw SyncError.symlinkRefused(path: displayPath) }
            throw posixError(err)
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            throw posixError(err)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw SyncError.unsupportedFileType(path: displayPath)
        }
        return (fd, Int64(st.st_size), modificationDate(from: st))
    }

    private static func readAllBytes(from fd: Int32) throws -> Data {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw posixError(errno)
            }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    private static func setModificationDate(_ date: Date, onFd fd: Int32) throws {
        let secs = date.timeIntervalSince1970
        let whole = floor(secs)
        let nanos = max(0, min(999_999_999, Int((secs - whole) * 1_000_000_000.0)))
        var times = [
            timespec(tv_sec: Int(whole), tv_nsec: nanos),
            timespec(tv_sec: Int(whole), tv_nsec: nanos),
        ]
        guard futimens(fd, &times) == 0 else { throw posixError(errno) }
    }

    /// Streams bytes from an open verified source descriptor `srcFd` into a brand-new `0600` file inside
    /// `stagingDirFd` (`O_CREAT | O_EXCL | O_NOFOLLOW`) and stamps its modification time via `futimens`.
    private static func copyDescriptorToNewFile(
        srcFd: Int32,
        stagingDirFd: Int32,
        fileName: String,
        modificationDate: Date
    ) throws -> Int64 {
        let dstFd = openat(stagingDirFd, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard dstFd >= 0 else { throw posixError(errno) }
        var total: Int64 = 0
        var closed = false
        do {
            var buf = [UInt8](repeating: 0, count: 262_144)
            while true {
                let n = buf.withUnsafeMutableBytes { read(srcFd, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw posixError(errno)
                }
                if n == 0 { break }
                var written = 0
                while written < n {
                    let w = buf.withUnsafeBytes { write(dstFd, $0.baseAddress!.advanced(by: written), n - written) }
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw posixError(errno)
                    }
                    written += w
                }
                total += Int64(n)
            }
            try setModificationDate(modificationDate, onFd: dstFd)
            closed = true
            guard close(dstFd) == 0 else { throw posixError(errno) }
            return total
        } catch {
            if !closed { close(dstFd) }
            _ = unlinkat(stagingDirFd, fileName, 0)
            throw error
        }
    }

    private static func writeBytesToNewFile(
        _ data: Data,
        stagingDirFd: Int32,
        fileName: String,
        modificationDate: Date
    ) throws {
        let dstFd = openat(stagingDirFd, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard dstFd >= 0 else { throw posixError(errno) }
        var closed = false
        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let w = write(dstFd, base.advanced(by: written), raw.count - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw posixError(errno)
                    }
                    written += w
                }
            }
            try setModificationDate(modificationDate, onFd: dstFd)
            closed = true
            guard close(dstFd) == 0 else { throw posixError(errno) }
        } catch {
            if !closed { close(dstFd) }
            _ = unlinkat(stagingDirFd, fileName, 0)
            throw error
        }
    }

    // MARK: - Account Directory Resolution

    /// Normalizes a device file listing so keys are always prefixed with `Documents/` regardless of
    /// whether the caller passed raw `device.files(in: "Documents", recursive: true)` output or
    /// already-prefixed paths.
    static func normalizeDeviceDocuments(_ files: [String: (size: Int64, date: Date)]) -> [String: (size: Int64, date: Date)] {
        var out: [String: (size: Int64, date: Date)] = [:]
        out.reserveCapacity(files.count)
        for (key, value) in files {
            let normalized = key.hasPrefix("Documents/") ? key : "Documents/\(key)"
            out[normalized] = value
        }
        return out
    }

    /// Discovers WoW account folders present under `Documents/<flavor>/WTF/Account/` on a device,
    /// rejecting unsafe segment names containing traversal characters, backslashes, or NUL bytes.
    static func deviceAccounts(in deviceFiles: [String: (size: Int64, date: Date)], flavor: Flavor) -> [AccountInfo] {
        let normalized = normalizeDeviceDocuments(deviceFiles)
        let prefix = "Documents/\(flavor.folder)/WTF/Account/"
        var accounts: [String: AccountInfo] = [:]

        for (path, info) in normalized where path.hasPrefix(prefix) {
            let tail = String(path.dropFirst(prefix.count))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            let acct = parts[0]
            guard isSafeSingleSegment(acct), !acct.hasPrefix("."),
                  acct.caseInsensitiveCompare("SavedVariables") != .orderedSame else { continue }

            var record = accounts[acct] ?? AccountInfo(name: acct, savedVariablesCount: 0,
                                                       latestSavedVariablesDate: nil, latestAnyFileDate: nil)
            if record.latestAnyFileDate == nil || info.date > record.latestAnyFileDate! {
                record.latestAnyFileDate = info.date
            }
            if parts.count == 3,
               parts[1].caseInsensitiveCompare("SavedVariables") == .orderedSame,
               isSafeSingleSegment(parts[2]),
               isSavedVariablesFile(parts[2]) {
                record.savedVariablesCount += 1
                if record.latestSavedVariablesDate == nil || info.date > record.latestSavedVariablesDate! {
                    record.latestSavedVariablesDate = info.date
                }
            }
            accounts[acct] = record
        }

        return sortAccounts(Array(accounts.values))
    }

    /// Picks the best WoW account directory on a target device for `flavor`:
    /// 1. Exact or case-insensitive match for `preferredSourceAccount`, if the device already has it.
    /// 2. The device's existing account folder (preferring one with SavedVariables and most recent mtime).
    /// 3. Falls back to `preferredSourceAccount` when the device has no account folder yet.
    static func resolveDeviceAccount(in deviceFiles: [String: (size: Int64, date: Date)],
                                     flavor: Flavor,
                                     preferredSourceAccount: String?) -> String? {
        let existing = deviceAccounts(in: deviceFiles, flavor: flavor)
        if let preferred = preferredSourceAccount, isSafeSingleSegment(preferred) {
            if let exact = existing.first(where: { $0.name == preferred }) {
                return exact.name
            }
            if let folded = existing.first(where: { $0.name.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return folded.name
            }
        }
        if let best = existing.first {
            return best.name
        }
        if let preferred = preferredSourceAccount, isSafeSingleSegment(preferred) {
            return preferred
        }
        return nil
    }

    /// Discovers WoW account folders under a local `WTF/` folder via descriptor-anchored `O_NOFOLLOW`
    /// walks, refusing symbolic links at every step.
    static func localAccounts(in wtfDirectory: URL) throws -> [AccountInfo] {
        guard let wtfFd = try openVerifiedDirectory(wtfDirectory, displayPath: "WTF") else { return [] }
        defer { close(wtfFd) }
        guard let accountRootFd = try openChildDirectory(in: wtfFd, name: "Account", displayPath: "WTF/Account") else {
            return []
        }
        defer { close(accountRootFd) }

        let names = try listDirectoryNames(in: accountRootFd)
        var found: [AccountInfo] = []
        for name in names {
            if name.hasPrefix(".") || isIgnoredMetadataName(name) { continue }
            if name.caseInsensitiveCompare("SavedVariables") == .orderedSame { continue }
            guard let acctFd = try openChildDirectory(in: accountRootFd, name: name, displayPath: "WTF/Account/<account>") else {
                continue
            }
            defer { close(acctFd) }
            var svCount = 0
            var latestSV: Date?
            if let svFd = try openChildDirectory(in: acctFd, name: "SavedVariables",
                                                 displayPath: "WTF/Account/<account>/SavedVariables") {
                defer { close(svFd) }
                let svURL = wtfDirectory.appending(path: "Account/\(name)/SavedVariables", directoryHint: .isDirectory)
                let svFiles = try scanSavedVariables(inFd: svFd, directoryURL: svURL)
                svCount = svFiles.count
                latestSV = svFiles.map(\.date).max()
            }
            found.append(AccountInfo(name: name, savedVariablesCount: svCount,
                                     latestSavedVariablesDate: latestSV, latestAnyFileDate: latestSV))
        }
        return sortAccounts(found)
    }

    /// Picks the best local WoW account folder under `wtfDirectory` (preferring an account matching
    /// `preferredDeviceAccount` when multiple accounts exist, otherwise the most recently active account
    /// that has SavedVariables).
    static func resolveLocalAccount(in wtfDirectory: URL, preferredDeviceAccount: String? = nil) throws -> String? {
        let accounts = try localAccounts(in: wtfDirectory).filter { $0.savedVariablesCount > 0 }
        guard !accounts.isEmpty else { return nil }
        if let preferred = preferredDeviceAccount, isSafeSingleSegment(preferred) {
            if let exact = accounts.first(where: { $0.name == preferred }) { return exact.name }
            if let folded = accounts.first(where: { $0.name.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return folded.name
            }
        }
        return accounts.first?.name
    }

    private static func sortAccounts(_ accounts: [AccountInfo]) -> [AccountInfo] {
        accounts.sorted { a, b in
            let aHasSV = a.savedVariablesCount > 0
            let bHasSV = b.savedVariablesCount > 0
            if aHasSV != bHasSV { return aHasSV }
            let aDate = a.latestSavedVariablesDate ?? a.latestAnyFileDate ?? .distantPast
            let bDate = b.latestSavedVariablesDate ?? b.latestAnyFileDate ?? .distantPast
            if aDate != bDate { return aDate > bDate }
            if a.savedVariablesCount != b.savedVariablesCount { return a.savedVariablesCount > b.savedVariablesCount }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    // MARK: - Local Scanning (Descriptor-Anchored Symlink Refusal)

    /// Scans `Interface/AddOns/` for regular files inside non-hidden, non-protected addon folders.
    /// Skips Slashplayed's built-in `SPKeyboard`, `SPMovie`, and `SPHover` folders (case-insensitively),
    /// skips hidden files/folders (`.git`, `.DS_Store`, `._*`, `__MACOSX`), and refuses any symbolic link
    /// or special file at any depth via `openat(..., O_NOFOLLOW)`.
    static func scanAddons(in addonsDirectory: URL) throws -> (files: [LocalFile], addonNames: [String], skippedProtected: [String]) {
        guard let rootFd = try openVerifiedDirectory(addonsDirectory, displayPath: "Interface/AddOns") else {
            return ([], [], [])
        }
        defer { close(rootFd) }

        let topNames = try listDirectoryNames(in: rootFd)
        var files: [LocalFile] = []
        var addonNames: [String] = []
        var skippedProtected: [String] = []

        for top in topNames {
            try Task.checkCancellation()
            if top.hasPrefix(".") || isIgnoredMetadataName(top) { continue }
            if isProtectedAddon(top) {
                skippedProtected.append(top)
                continue
            }
            guard let addonFd = try openChildDirectory(in: rootFd, name: top, displayPath: "Interface/AddOns/\(top)") else {
                // WoW loads addons from subdirectories only; skip stray top-level regular files.
                continue
            }
            defer { close(addonFd) }
            addonNames.append(top)
            let addonURL = addonsDirectory.appending(path: top, directoryHint: .isDirectory)
            try walkDirectory(inFd: addonFd, directoryURL: addonURL,
                              relativePrefix: top, displayPrefix: "Interface/AddOns/\(top)", into: &files)
        }

        files.sort { $0.relativePath < $1.relativePath }
        return (files, addonNames, skippedProtected)
    }

    private static func walkDirectory(inFd dirFd: Int32, directoryURL: URL,
                                      relativePrefix: String, displayPrefix: String,
                                      into files: inout [LocalFile]) throws {
        try Task.checkCancellation()
        let entries = try listDirectoryNames(in: dirFd)
        for name in entries {
            try Task.checkCancellation()
            let rel = "\(relativePrefix)/\(name)"
            let display = "\(displayPrefix)/\(name)"
            // Check fstatat before filtering hidden/metadata names so a disguised symlink is still refused.
            guard let kind = try statChild(in: dirFd, name: name, displayPath: display) else { continue }
            if name.hasPrefix(".") || isIgnoredMetadataName(name) { continue }
            let childURL = directoryURL.appending(path: name)
            switch kind {
            case .directory:
                guard let subFd = try openChildDirectory(in: dirFd, name: name, displayPath: display) else { continue }
                defer { close(subFd) }
                try walkDirectory(inFd: subFd, directoryURL: childURL,
                                  relativePrefix: rel, displayPrefix: display, into: &files)
            case .regular:
                if let attrs = try regularChildAttributes(in: dirFd, name: name, displayPath: display) {
                    files.append(LocalFile(url: childURL, relativePath: rel, size: attrs.size, date: attrs.date))
                }
            }
        }
    }

    /// Scans a `SavedVariables/` folder for flat `*.lua` files, skipping `.bak` files and hidden metadata,
    /// and refusing any symbolic link or special file via `openat`/`fstatat` with `O_NOFOLLOW`.
    static func scanSavedVariables(in savedVariablesDirectory: URL) throws -> [LocalFile] {
        guard let dirFd = try openVerifiedDirectory(savedVariablesDirectory, displayPath: "SavedVariables") else {
            return []
        }
        defer { close(dirFd) }
        return try scanSavedVariables(inFd: dirFd, directoryURL: savedVariablesDirectory)
    }

    private static func scanSavedVariables(inFd dirFd: Int32, directoryURL: URL) throws -> [LocalFile] {
        let entries = try listDirectoryNames(in: dirFd)
        var files: [LocalFile] = []
        for name in entries {
            try Task.checkCancellation()
            let display = "SavedVariables/\(name)"
            guard let kind = try statChild(in: dirFd, name: name, displayPath: display) else { continue }
            guard kind == .regular, isSavedVariablesFile(name) else { continue }
            if let attrs = try regularChildAttributes(in: dirFd, name: name, displayPath: display) {
                files.append(LocalFile(url: directoryURL.appending(path: name),
                                       relativePath: name, size: attrs.size, date: attrs.date))
            }
        }
        files.sort { $0.relativePath < $1.relativePath }
        return files
    }

    // MARK: - Delta Planning (Mac -> Device & Device -> Device)

    /// Plans a delta sync of AddOns and/or SavedVariables from `sourceRoot` to `deviceFiles` for `flavor`.
    /// Any addon destination in `dirtyDestinations` (left unconfirmed by an interrupted sync) is never
    /// skipped even if its size and date match on the device.
    static func planMacToDevice(
        flavor: Flavor,
        sourceRoot: URL,
        includeAddons: Bool,
        includeSavedVariables: Bool,
        keepDestinationUIScale: Bool,
        preferredSourceAccount: String? = nil,
        deviceFiles: [String: (size: Int64, date: Date)],
        dirtyDestinations: Set<String> = []
    ) throws -> Plan {
        guard includeAddons || includeSavedVariables else {
            throw SyncError.nothingSelected
        }

        let layout = try SourceLayout.resolve(picked: sourceRoot, flavor: flavor)
        let onDevice = normalizeDeviceDocuments(deviceFiles)
        let targetAccounts = deviceAccounts(in: onDevice, flavor: flavor)

        var copies: [PlannedCopy] = []
        var skippedUnchangedAddons = 0
        var skippedUnchangedSavedVariables = 0
        var scannedAddonFileCount = 0
        var scannedSavedVariablesFileCount = 0
        var newerOnDestSV = 0
        var changedAddonSet: Set<String> = []
        var scannedAddonNames: [String] = []
        var skippedProtectedAddons: [String] = []
        var resolvedSourceAccount: String?
        var resolvedTargetAccount: String?
        var destinationHasEllesmereUI = false
        var destinationEllesmereDate: Date?

        if includeAddons {
            if let addonsDir = layout.addonsDirectory {
                let scanned = try scanAddons(in: addonsDir)
                scannedAddonNames = scanned.addonNames
                skippedProtectedAddons = scanned.skippedProtected
                scannedAddonFileCount = scanned.files.count
                let baseDest = "Documents/\(flavor.folder)/Interface/AddOns/"
                for file in scanned.files {
                    try validateSafeRelativePath(file.relativePath)
                    let components = file.relativePath.split(separator: "/").map(String.init)
                    let addonName = components.first ?? ""
                    let dest = baseDest + file.relativePath
                    try validateSafeRelativePath(dest)
                    let have = onDevice[dest]
                    let isDirty = dirtyDestinations.contains(dest)
                    let why = GameFiles.whyCopy(have: have, source: (file.size, file.date), sizeOnly: false)
                    if let reason = why ?? (isDirty ? .date(device: have?.date ?? file.date) : nil) {
                        let looksSent = isDirty && why == nil && file.size > 0
                        changedAddonSet.insert(addonName)
                        copies.append(PlannedCopy(
                            source: file.url,
                            sourceRoot: addonsDir,
                            sourceRelativeComponents: components,
                            destination: dest,
                            displayName: file.relativePath,
                            kind: .addon(name: addonName),
                            size: file.size,
                            replacing: have?.size ?? 0,
                            reason: reason,
                            sourceDate: file.date,
                            looksSent: looksSent))
                    } else {
                        skippedUnchangedAddons += 1
                    }
                }
            } else if !includeSavedVariables {
                throw SyncError.invalidSource(message: "No Interface/AddOns folder found for \(flavor.name) in the chosen folder.")
            }
        }

        if includeSavedVariables {
            let safePreferred: String?
            if let preferred = preferredSourceAccount, !preferred.isEmpty {
                guard isSafeSingleSegment(preferred) else {
                    throw SyncError.unsafeDevicePath(path: "WTF/Account/<account>")
                }
                safePreferred = preferred
            } else {
                safePreferred = nil
            }
            let existingDeviceAccount = resolveDeviceAccount(in: onDevice, flavor: flavor, preferredSourceAccount: safePreferred)
            let sourceSVDir: URL?
            let sourceAccountName: String?

            if let wtfDir = layout.wtfDirectory {
                let chosenLocal: String?
                if let preferred = safePreferred,
                   let wtfFd = try openVerifiedDirectory(wtfDir, displayPath: "WTF") {
                    defer { close(wtfFd) }
                    if let acctRootFd = try openChildDirectory(in: wtfFd, name: "Account", displayPath: "WTF/Account") {
                        defer { close(acctRootFd) }
                        if let acctFd = try openChildDirectory(in: acctRootFd, name: preferred, displayPath: "WTF/Account/<account>") {
                            defer { close(acctFd) }
                            if let svFd = try openChildDirectory(in: acctFd, name: "SavedVariables", displayPath: "WTF/Account/<account>/SavedVariables") {
                                close(svFd)
                                chosenLocal = preferred
                            } else {
                                chosenLocal = try resolveLocalAccount(in: wtfDir, preferredDeviceAccount: existingDeviceAccount)
                            }
                        } else {
                            chosenLocal = try resolveLocalAccount(in: wtfDir, preferredDeviceAccount: existingDeviceAccount)
                        }
                    } else {
                        chosenLocal = nil
                    }
                } else {
                    chosenLocal = try resolveLocalAccount(in: wtfDir, preferredDeviceAccount: existingDeviceAccount)
                }
                if let localAcct = chosenLocal {
                    sourceAccountName = localAcct
                    sourceSVDir = wtfDir.appending(path: "Account/\(localAcct)/SavedVariables", directoryHint: .isDirectory)
                } else {
                    sourceAccountName = nil
                    sourceSVDir = nil
                }
            } else if let directSV = layout.directSavedVariablesDirectory {
                sourceAccountName = safePreferred ?? layout.inferredSourceAccount
                sourceSVDir = directSV
            } else {
                sourceAccountName = nil
                sourceSVDir = nil
            }
            resolvedSourceAccount = sourceAccountName

            if let svDir = sourceSVDir {
                let svFiles = try scanSavedVariables(in: svDir)
                scannedSavedVariablesFileCount = svFiles.count
                if !svFiles.isEmpty {
                    guard let targetAccount = resolveDeviceAccount(in: onDevice, flavor: flavor, preferredSourceAccount: sourceAccountName) else {
                        throw SyncError.missingTargetAccount(flavor: flavor.name)
                    }
                    guard isSafeSingleSegment(targetAccount) else {
                        throw SyncError.unsafeDevicePath(path: "WTF/Account/<account>")
                    }
                    resolvedTargetAccount = targetAccount
                    let baseDest = "Documents/\(flavor.folder)/WTF/Account/\(targetAccount)/SavedVariables/"

                    // Look up existing EllesmereUI.lua on the device case-insensitively (including SavedVariables/).
                    let existingEllesmere = findDeviceSavedVariablesFile(named: "EllesmereUI.lua", in: onDevice,
                                                                         flavor: flavor, account: targetAccount)
                    destinationHasEllesmereUI = existingEllesmere != nil
                    destinationEllesmereDate = existingEllesmere?.info.date

                    for file in svFiles {
                        let isEllesmere = isEllesmereUIFile(file.relativePath)
                        let existing = findDeviceSavedVariablesFile(named: file.relativePath, in: onDevice,
                                                                    flavor: flavor, account: targetAccount)
                        let dest = existing?.path ?? (baseDest + file.relativePath)
                        try validateSafeRelativePath(dest, displayPath: "Documents/\(flavor.folder)/WTF/Account/<account>/SavedVariables/\(file.relativePath)")
                        let have = existing?.info
                        let mustVerifyScaleMerge = keepDestinationUIScale && isEllesmere && destinationHasEllesmereUI
                        // Always inspect EllesmereUI.lua when scale preservation is on and a destination
                        // copy exists so a same-length edit within 1 s isn't skipped by metadata alone
                        // (executePush skips uploading if the merged bytes already match the destination).
                        let reason = GameFiles.whyCopy(have: have, source: (file.size, file.date), sizeOnly: false)
                            ?? (mustVerifyScaleMerge ? .date(device: have?.date ?? file.date) : nil)
                        if let reason {
                            if !mustVerifyScaleMerge, let haveDate = have?.date, haveDate.timeIntervalSince(file.date) >= 1 {
                                newerOnDestSV += 1
                            }
                            copies.append(PlannedCopy(
                                source: file.url,
                                sourceRoot: svDir,
                                sourceRelativeComponents: [file.relativePath],
                                destination: dest,
                                displayName: "SavedVariables/\(file.relativePath)",
                                kind: .savedVariables,
                                size: file.size,
                                replacing: have?.size ?? 0,
                                reason: reason,
                                sourceDate: file.date,
                                preserveEllesmereScale: mustVerifyScaleMerge))
                        } else {
                            skippedUnchangedSavedVariables += 1
                        }
                    }
                } else if !includeAddons {
                    throw SyncError.invalidSource(message: "No SavedVariables .lua files found for \(flavor.name) in the chosen folder.")
                }
            } else if !includeAddons {
                throw SyncError.invalidSource(message: "No SavedVariables .lua files found for \(flavor.name) in the chosen folder.")
            }
        }

        if scannedAddonFileCount == 0 && scannedSavedVariablesFileCount == 0 && skippedProtectedAddons.isEmpty {
            if includeAddons && includeSavedVariables {
                throw SyncError.invalidSource(message: "No addons or SavedVariables .lua files were found for \(flavor.name) in the chosen folder.")
            } else if includeAddons {
                throw SyncError.invalidSource(message: "No addon files were found in Interface/AddOns for \(flavor.name).")
            } else {
                throw SyncError.invalidSource(message: "No SavedVariables .lua files were found for \(flavor.name) in the chosen folder.")
            }
        }

        return Plan(
            flavor: flavor,
            copies: copies,
            skippedUnchangedAddons: skippedUnchangedAddons,
            skippedUnchangedSavedVariables: skippedUnchangedSavedVariables,
            newerOnDestinationSavedVariablesCount: newerOnDestSV,
            changedAddonNames: changedAddonSet.sorted(),
            scannedAddonNames: scannedAddonNames,
            skippedProtectedAddons: skippedProtectedAddons,
            resolvedSourceAccount: resolvedSourceAccount,
            resolvedTargetAccount: resolvedTargetAccount,
            targetDeviceAccountCount: targetAccounts.count,
            destinationHasEllesmereUI: destinationHasEllesmereUI,
            destinationEllesmereDate: destinationEllesmereDate,
            includedAddons: includeAddons)
    }

    /// Plans a cross-device SavedVariables mirror before checking free space or asking the user to quit a
    /// running game, so a no-op mirror never disturbs an active game session.
    static func planCrossDeviceMirror(
        flavor: Flavor,
        sourceDeviceName: String,
        keepDestinationUIScale: Bool,
        sourceDeviceFiles: [String: (size: Int64, date: Date)],
        targetDeviceFiles: [String: (size: Int64, date: Date)]
    ) throws -> MirrorPlan {
        let srcNormalized = normalizeDeviceDocuments(sourceDeviceFiles)
        let dstNormalized = normalizeDeviceDocuments(targetDeviceFiles)
        let srcAccounts = deviceAccounts(in: srcNormalized, flavor: flavor)
        let dstAccounts = deviceAccounts(in: dstNormalized, flavor: flavor)

        guard let sourceAccount = resolveDeviceAccount(in: srcNormalized, flavor: flavor, preferredSourceAccount: nil) else {
            throw SyncError.noSavedVariablesOnDevice(deviceName: sourceDeviceName, flavor: flavor.name)
        }
        let srcEntries = try collectDeviceSavedVariables(in: srcNormalized, flavor: flavor, account: sourceAccount)
        guard !srcEntries.isEmpty else {
            throw SyncError.noSavedVariablesOnDevice(deviceName: sourceDeviceName, flavor: flavor.name)
        }

        let targetAccount = resolveDeviceAccount(in: dstNormalized, flavor: flavor, preferredSourceAccount: sourceAccount) ?? sourceAccount
        guard isSafeSingleSegment(targetAccount) else {
            throw SyncError.unsafeDevicePath(path: "WTF/Account/<account>")
        }
        let dstBase = "Documents/\(flavor.folder)/WTF/Account/\(targetAccount)/SavedVariables/"
        let existingDstEllesmere = findDeviceSavedVariablesFile(named: "EllesmereUI.lua", in: dstNormalized,
                                                                flavor: flavor, account: targetAccount)

        var items: [MirrorItem] = []
        var skippedUnchanged = 0
        var newerOnDest = 0
        for entry in srcEntries {
            let isEllesmere = isEllesmereUIFile(entry.fileName)
            let existing = findDeviceSavedVariablesFile(named: entry.fileName, in: dstNormalized,
                                                        flavor: flavor, account: targetAccount)
            let targetPath = existing?.path ?? (dstBase + entry.fileName)
            try validateSafeRelativePath(targetPath, displayPath: "Documents/\(flavor.folder)/WTF/Account/<account>/SavedVariables/\(entry.fileName)")
            let have = existing?.info
            let mustVerifyScaleMerge = keepDestinationUIScale && isEllesmere && existingDstEllesmere != nil
            if mustVerifyScaleMerge || GameFiles.whyCopy(have: have, source: (entry.size, entry.date), sizeOnly: false) != nil {
                let isNewerOnDest = have.map { $0.date.timeIntervalSince(entry.date) >= 1 } ?? false
                if isNewerOnDest && !mustVerifyScaleMerge {
                    newerOnDest += 1
                }
                items.append(MirrorItem(
                    sourcePath: entry.devicePath,
                    targetPath: targetPath,
                    fileName: entry.fileName,
                    size: entry.size,
                    replacing: have?.size ?? 0,
                    sourceDate: entry.date,
                    targetDate: have?.date,
                    preserveScale: mustVerifyScaleMerge,
                    isNewerOnDestination: isNewerOnDest))
            } else {
                skippedUnchanged += 1
            }
        }

        return MirrorPlan(
            flavor: flavor,
            items: items,
            skippedUnchangedFiles: skippedUnchanged,
            newerOnDestinationCount: newerOnDest,
            sourceAccount: sourceAccount,
            targetAccount: targetAccount,
            sourceAccountCount: srcAccounts.count,
            targetAccountCount: dstAccounts.count)
    }

    // MARK: - Safe Running-Client Wait Helper

    /// Confirms that Slashplayed isn't running on the target device before writing addons or SavedVariables.
    /// Never sends `SIGKILL` (which discards unsaved in-game settings), never silently ignores a failed
    /// process lookup, and polls cleanly until the player closes Slashplayed or cancels.
    ///
    /// Returns `true` if Slashplayed was running and we waited for it to close (so callers can refresh the
    /// destination file listing and replan in case WoW wrote SavedVariables or created an account on exit),
    /// or `false` if it was already closed on the first check.
    @discardableResult
    static func waitUntilClientStopped(
        deviceName: String,
        pollInterval: Duration = .seconds(2),
        clientPID: () async throws -> Int?,
        onWaiting: @Sendable (Int) async -> Void = { _ in },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> Bool {
        var didWait = false
        while true {
            try Task.checkCancellation()
            let pid: Int?
            do {
                pid = try await clientPID()
            } catch let e as CancellationError {
                throw e
            } catch {
                throw SyncError.clientProcessCheckFailed(
                    deviceName: deviceName,
                    reason: sanitizeDeviceError(error, redactCommandStderr: true))
            }
            guard let pid else { return didWait }
            if !didWait {
                didWait = true
                await onWaiting(pid)
            }
            try Task.checkCancellation()
            try await sleep(pollInterval)
        }
    }

    // MARK: - EllesmereUI.lua UI Scale Preservation (Byte-Oriented Lua 5.1 Parser)

    /// Keys inside top-level `EllesmereUIDB` preserved when "Keep destination UI scale" is enabled.
    static let ellesmereScaleKeys = ["ppUIScale", "ppUIScaleAuto"]

    struct EllesmereScaleResult: Equatable, Sendable {
        enum Status: Equatable, Sendable {
            /// Destination's `EllesmereUIDB` parsed cleanly and had at least one scale key preserved.
            case preserved
            /// Both files parsed cleanly as Lua, and destination had neither `ppUIScale` nor `ppUIScaleAuto`.
            case noDestinationScale
            /// Either file was malformed Lua, lacked a parseable top-level `EllesmereUIDB` table when scale
            /// needed preserving, or used a non-scalar expression for a scale key.
            case unparseable(String)
        }

        var text: String
        var preservedKeys: [String]
        var didModify: Bool
        var status: Status
    }

    /// Preserves top-level `EllesmereUIDB.ppUIScale` and `EllesmereUIDB.ppUIScaleAuto` from `destination`
    /// into `source` using a byte-oriented Lua 5.1 lexer (immune to Unicode combining-mark / CRLF grapheme
    /// coalescing), bracket + Lua block-depth tracking (ignoring assignments inside functions or blocks),
    /// and ascending byte-range reconstruction.
    ///
    /// Returns `.unparseable` if `destination` cannot be parsed cleanly or has scale keys that cannot be
    /// safely applied to `source`, so callers never silently overwrite a player's UI scale.
    static func preserveEllesmereUIScale(source: String, destination: String) -> EllesmereScaleResult {
        let destBytes = Array(destination.utf8)
        let destParsed = parseTopLevelTable(named: "EllesmereUIDB", in: destBytes)
        let destTable: LuaTable
        switch destParsed {
        case .found(let table):
            destTable = table
        case .explicitlyNil, .absent:
            // WoW writes `EllesmereUIDB = nil` or an empty file after a reset: there is no destination UI
            // scale to preserve, as long as the incoming file itself parses cleanly.
            if case .invalidLua(let why) = parseTopLevelTable(named: "EllesmereUIDB", in: Array(source.utf8)) {
                return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                            status: .unparseable("couldn't parse incoming EllesmereUI.lua (\(why))"))
            }
            return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false, status: .noDestinationScale)
        case .invalidLua(let why):
            return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                        status: .unparseable("couldn't parse destination EllesmereUI.lua (\(why))"))
        }

        var destValues: [String: [UInt8]] = [:]
        for key in ellesmereScaleKeys {
            if let entry = destTable.entries.last(where: { $0.key == key }) {
                guard entry.isSafeScalarValue else {
                    return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                                status: .unparseable("destination \(key) isn't a supported scalar value"))
                }
                destValues[key] = Array(destBytes[entry.valueRange])
            }
        }
        guard !destValues.isEmpty else {
            // Confirm source is valid Lua too; if destination simply has no scale keys, leave source untouched.
            if case .invalidLua(let why) = parseTopLevelTable(named: "EllesmereUIDB", in: Array(source.utf8)) {
                return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                            status: .unparseable("couldn't parse incoming EllesmereUI.lua (\(why))"))
            }
            return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false, status: .noDestinationScale)
        }

        let srcBytes = Array(source.utf8)
        let srcTable: LuaTable
        switch parseTopLevelTable(named: "EllesmereUIDB", in: srcBytes) {
        case .found(let table):
            srcTable = table
        case .explicitlyNil, .absent:
            return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                        status: .unparseable("incoming EllesmereUI.lua has no top-level EllesmereUIDB table"))
        case .invalidLua(let why):
            return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                        status: .unparseable("couldn't parse incoming EllesmereUI.lua (\(why))"))
        }

        struct ByteEdit {
            var range: Range<Int>
            var replacement: [UInt8]
        }

        var edits: [ByteEdit] = []
        var keysToInsert: [(key: String, value: [UInt8])] = []
        var removedEntryIndices: Set<Int> = []
        var preservedKeys: [String] = []

        for key in ellesmereScaleKeys {
            let matchingIndices = srcTable.entries.indices.filter { srcTable.entries[$0].key == key }
            for idx in matchingIndices {
                guard srcTable.entries[idx].isSafeScalarValue else {
                    return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                                status: .unparseable("incoming \(key) isn't a supported scalar value"))
                }
            }
            if let destValue = destValues[key] {
                preservedKeys.append(key)
                if let lastIdx = matchingIndices.last {
                    for dupIdx in matchingIndices.dropLast() {
                        removedEntryIndices.insert(dupIdx)
                        edits.append(ByteEdit(range: removalRange(for: srcTable.entries[dupIdx], in: srcBytes), replacement: []))
                    }
                    let entry = srcTable.entries[lastIdx]
                    if Array(srcBytes[entry.valueRange]) != destValue {
                        edits.append(ByteEdit(range: entry.valueRange, replacement: destValue))
                    }
                } else {
                    keysToInsert.append((key, destValue))
                }
            } else {
                // Destination intentionally omits this partner key while setting the other scale key:
                // remove it from source so destination's manual-vs-auto scale mode stays intact.
                for idx in matchingIndices {
                    removedEntryIndices.insert(idx)
                    edits.append(ByteEdit(range: removalRange(for: srcTable.entries[idx], in: srcBytes), replacement: []))
                }
            }
        }

        if !keysToInsert.isEmpty {
            let eol: [UInt8] = containsCRLF(srcBytes) ? [0x0D, 0x0A] : [0x0A]
            let indent: [UInt8] = detectEntryIndent(table: srcTable, in: srcBytes) ?? [0x09]
            let closeLineStart = lineStartByte(containing: srcTable.closeBraceRange.lowerBound, in: srcBytes)
            let closePrefix = srcBytes[closeLineStart..<srcTable.closeBraceRange.lowerBound]
            let closeOnOwnLine = closePrefix.allSatisfy { $0 == 0x20 || $0 == 0x09 }
            let closeIndent: [UInt8] = closeOnOwnLine ? Array(closePrefix) : []

            if let lastRemainingIdx = srcTable.entries.indices.last(where: { !removedEntryIndices.contains($0) }) {
                let lastEntry = srcTable.entries[lastRemainingIdx]
                if !lastEntry.hasSeparator {
                    let pos = lastEntry.valueRange.upperBound
                    edits.append(ByteEdit(range: pos..<pos, replacement: [UInt8(ascii: ",")]))
                }
            }

            var formatted: [UInt8] = []
            for item in keysToInsert {
                formatted.append(contentsOf: indent)
                formatted.append(contentsOf: "[\"\(item.key)\"] = ".utf8)
                formatted.append(contentsOf: item.value)
                formatted.append(UInt8(ascii: ","))
                formatted.append(contentsOf: eol)
            }
            if closeOnOwnLine {
                edits.append(ByteEdit(range: closeLineStart..<closeLineStart, replacement: formatted))
            } else {
                var block: [UInt8] = []
                block.append(contentsOf: eol)
                block.append(contentsOf: formatted)
                block.append(contentsOf: closeIndent)
                let pos = srcTable.closeBraceRange.lowerBound
                edits.append(ByteEdit(range: pos..<pos, replacement: block))
            }
        }

        guard !edits.isEmpty else {
            return EllesmereScaleResult(text: source, preservedKeys: preservedKeys, didModify: false, status: .preserved)
        }

        // Apply non-overlapping edits cleanly in ascending byte order into a new buffer.
        let sortedEdits = edits.enumerated().sorted { a, b in
            if a.element.range.lowerBound != b.element.range.lowerBound {
                return a.element.range.lowerBound < b.element.range.lowerBound
            }
            if a.element.range.upperBound != b.element.range.upperBound {
                return a.element.range.upperBound < b.element.range.upperBound
            }
            return a.offset < b.offset
        }.map(\.element)

        var out: [UInt8] = []
        out.reserveCapacity(srcBytes.count + 64)
        var cursor = 0
        for edit in sortedEdits {
            guard edit.range.lowerBound >= cursor else {
                return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                            status: .unparseable("overlapping table edit ranges"))
            }
            out.append(contentsOf: srcBytes[cursor..<edit.range.lowerBound])
            out.append(contentsOf: edit.replacement)
            cursor = edit.range.upperBound
        }
        out.append(contentsOf: srcBytes[cursor..<srcBytes.count])

        // Use Swift stdlib UTF-8 decoding rather than Foundation's String(bytes:encoding:.utf8), which
        // silently strips a leading UTF-8 BOM (EF BB BF).
        guard let resultText = String(validating: out, as: UTF8.self) else {
            return EllesmereScaleResult(text: source, preservedKeys: [], didModify: false,
                                        status: .unparseable("merged EllesmereUI.lua wasn't valid UTF-8"))
        }
        return EllesmereScaleResult(text: resultText, preservedKeys: preservedKeys,
                                    didModify: resultText != source, status: .preserved)
    }

    // MARK: Byte-Oriented Lua 5.1 Lexer & Table Parser

    private enum LuaTokenKind: Equatable {
        case identifier(String)
        case string(String)
        case number
        case symbol(UInt8)
    }

    private struct LuaToken {
        var kind: LuaTokenKind
        var range: Range<Int>
    }

    private struct LuaTableEntry {
        var key: String?
        var entryStart: Int
        var valueRange: Range<Int>
        var entryEnd: Int
        var hasSeparator: Bool
        var isSafeScalarValue: Bool
    }

    private struct LuaTable {
        var openBraceRange: Range<Int>
        var closeBraceRange: Range<Int>
        var entries: [LuaTableEntry]
    }

    private enum TableParseResult {
        case found(LuaTable)
        case explicitlyNil
        case absent
        case invalidLua(String)
    }

    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    private static func isASCIILetter(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    private static func lexLuaBytes(_ bytes: [UInt8]) -> [LuaToken]? {
        var tokens: [LuaToken] = []
        let n = bytes.count
        var i = 0

        // Skip optional UTF-8 BOM (EF BB BF).
        if n >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            i = 3
        }

        func matchLongBracket(from pos: Int) -> (equals: Int, contentStart: Int)? {
            guard pos < n, bytes[pos] == UInt8(ascii: "[") else { return nil }
            var p = pos + 1
            var eq = 0
            while p < n && bytes[p] == UInt8(ascii: "=") {
                eq += 1
                p += 1
            }
            guard p < n && bytes[p] == UInt8(ascii: "[") else { return nil }
            return (eq, p + 1)
        }

        func scanLongBracketBody(equals: Int, from contentStart: Int) -> (decoded: String, afterClose: Int)? {
            var strStart = contentStart
            // Lua strips a single immediately following newline (\r\n, \n, or \r) in long strings.
            if strStart < n && bytes[strStart] == 0x0D {
                strStart += 1
                if strStart < n && bytes[strStart] == 0x0A { strStart += 1 }
            } else if strStart < n && bytes[strStart] == 0x0A {
                strStart += 1
            }
            var p = strStart
            while p < n {
                if bytes[p] == UInt8(ascii: "]") {
                    var q = p + 1
                    var eq = 0
                    while q < n && eq < equals && bytes[q] == UInt8(ascii: "=") {
                        eq += 1
                        q += 1
                    }
                    if eq == equals && q < n && bytes[q] == UInt8(ascii: "]") {
                        let decoded = String(decoding: bytes[strStart..<p], as: UTF8.self)
                        return (decoded, q + 1)
                    }
                }
                p += 1
            }
            return nil
        }

        while i < n {
            let b = bytes[i]
            if isASCIIWhitespace(b) {
                i += 1
                continue
            }
            // Comments: `--` or `--[=[ ... ]=]`
            if b == UInt8(ascii: "-") && i + 1 < n && bytes[i + 1] == UInt8(ascii: "-") {
                let afterDashes = i + 2
                if let lb = matchLongBracket(from: afterDashes) {
                    guard let closed = scanLongBracketBody(equals: lb.equals, from: lb.contentStart) else { return nil }
                    i = closed.afterClose
                } else {
                    var p = afterDashes
                    while p < n && bytes[p] != 0x0A && bytes[p] != 0x0D {
                        p += 1
                    }
                    i = p
                }
                continue
            }
            // Long bracket string `[=[ ... ]=]`
            if b == UInt8(ascii: "["), let lb = matchLongBracket(from: i) {
                guard let closed = scanLongBracketBody(equals: lb.equals, from: lb.contentStart) else { return nil }
                tokens.append(LuaToken(kind: .string(closed.decoded), range: i..<closed.afterClose))
                i = closed.afterClose
                continue
            }
            // Quoted string `"..."` or `'...'`
            if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") {
                let quote = b
                let start = i
                var p = i + 1
                var decodedBytes: [UInt8] = []
                var closed = false
                while p < n {
                    let c = bytes[p]
                    if c == quote {
                        p += 1
                        closed = true
                        break
                    }
                    if c == 0x0A || c == 0x0D { return nil }
                    if c == UInt8(ascii: "\\") {
                        p += 1
                        guard p < n else { return nil }
                        let esc = bytes[p]
                        switch esc {
                        case UInt8(ascii: "a"): decodedBytes.append(0x07); p += 1
                        case UInt8(ascii: "b"): decodedBytes.append(0x08); p += 1
                        case UInt8(ascii: "f"): decodedBytes.append(0x0C); p += 1
                        case UInt8(ascii: "n"): decodedBytes.append(0x0A); p += 1
                        case UInt8(ascii: "r"): decodedBytes.append(0x0D); p += 1
                        case UInt8(ascii: "t"): decodedBytes.append(0x09); p += 1
                        case UInt8(ascii: "v"): decodedBytes.append(0x0B); p += 1
                        case UInt8(ascii: "\\"), UInt8(ascii: "\""), UInt8(ascii: "'"):
                            decodedBytes.append(esc); p += 1
                        case 0x0A:
                            decodedBytes.append(0x0A); p += 1
                        case 0x0D:
                            decodedBytes.append(0x0A); p += 1
                            if p < n && bytes[p] == 0x0A { p += 1 }
                        case 0x30...0x39:
                            var code = 0, digits = 0
                            while p < n && digits < 3 && isASCIIDigit(bytes[p]) {
                                code = code * 10 + Int(bytes[p] - 0x30)
                                digits += 1
                                p += 1
                            }
                            guard code <= 255 else { return nil }
                            decodedBytes.append(UInt8(code))
                        default:
                            decodedBytes.append(esc); p += 1
                        }
                    } else {
                        decodedBytes.append(c)
                        p += 1
                    }
                }
                guard closed else { return nil }
                let decoded = String(decoding: decodedBytes, as: UTF8.self)
                tokens.append(LuaToken(kind: .string(decoded), range: start..<p))
                i = p
                continue
            }
            // Identifier or keyword
            if isASCIILetter(b) || b == UInt8(ascii: "_") {
                let start = i
                var p = i + 1
                while p < n && (isASCIILetter(bytes[p]) || isASCIIDigit(bytes[p]) || bytes[p] == UInt8(ascii: "_")) {
                    p += 1
                }
                let ident = String(decoding: bytes[start..<p], as: UTF8.self)
                tokens.append(LuaToken(kind: .identifier(ident), range: start..<p))
                i = p
                continue
            }
            // Number (integer, float, hex, scientific)
            if isASCIIDigit(b) || (b == UInt8(ascii: ".") && i + 1 < n && isASCIIDigit(bytes[i + 1])) {
                let start = i
                var p = i + 1
                while p < n {
                    let c = bytes[p]
                    if isASCIILetter(c) || isASCIIDigit(c) || c == UInt8(ascii: ".") {
                        let isExp = c == UInt8(ascii: "e") || c == UInt8(ascii: "E") || c == UInt8(ascii: "p") || c == UInt8(ascii: "P")
                        p += 1
                        if isExp && p < n && (bytes[p] == UInt8(ascii: "+") || bytes[p] == UInt8(ascii: "-")) {
                            p += 1
                        }
                    } else {
                        break
                    }
                }
                tokens.append(LuaToken(kind: .number, range: start..<p))
                i = p
                continue
            }
            tokens.append(LuaToken(kind: .symbol(b), range: i..<(i + 1)))
            i += 1
        }
        return tokens
    }

    private static func isValidLuaNumber(_ slice: ArraySlice<UInt8>) -> Bool {
        let b = Array(slice)
        guard !b.isEmpty else { return false }
        // Hexadecimal integer (`0x...` / `0X...`) supported by Lua 5.1.
        if b.count >= 3 && b[0] == UInt8(ascii: "0") && (b[1] == UInt8(ascii: "x") || b[1] == UInt8(ascii: "X")) {
            return b.dropFirst(2).allSatisfy { c in
                isASCIIDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66)
            }
        }
        var i = 0
        var sawDigit = false
        while i < b.count && isASCIIDigit(b[i]) { sawDigit = true; i += 1 }
        if i < b.count && b[i] == UInt8(ascii: ".") {
            i += 1
            while i < b.count && isASCIIDigit(b[i]) { sawDigit = true; i += 1 }
        }
        guard sawDigit else { return false }
        if i < b.count && (b[i] == UInt8(ascii: "e") || b[i] == UInt8(ascii: "E")) {
            i += 1
            if i < b.count && (b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-")) { i += 1 }
            var expDigits = false
            while i < b.count && isASCIIDigit(b[i]) { expDigits = true; i += 1 }
            guard expDigits else { return false }
        }
        return i == b.count
    }

    private static func isSafeScalarExpression(_ slice: ArraySlice<LuaToken>, in bytes: [UInt8]) -> Bool {
        guard !slice.isEmpty else { return false }
        let items = Array(slice)
        if items.count == 1 {
            switch items[0].kind {
            case .number: return isValidLuaNumber(bytes[items[0].range])
            case .string: return true
            case .identifier(let id): return id == "true" || id == "false" || id == "nil"
            case .symbol: return false
            }
        }
        // Lua 5.1 supports unary minus (not unary plus).
        if items.count == 2,
           items[0].kind == .symbol(UInt8(ascii: "-")),
           items[1].kind == .number {
            return isValidLuaNumber(bytes[items[1].range])
        }
        return false
    }

    private static func isSupportedLiteralKey(_ slice: ArraySlice<LuaToken>, in bytes: [UInt8]) -> (valid: Bool, stringKey: String?) {
        let items = Array(slice)
        if items.count == 1 {
            switch items[0].kind {
            case .string(let s): return (true, s)
            case .number: return (isValidLuaNumber(bytes[items[0].range]), nil)
            case .identifier(let id): return (id == "true" || id == "false", nil)
            case .symbol: return (false, nil)
            }
        }
        if items.count == 2,
           items[0].kind == .symbol(UInt8(ascii: "-")),
           items[1].kind == .number {
            return (isValidLuaNumber(bytes[items[1].range]), nil)
        }
        return (false, nil)
    }

    private static func isSupportedSavedVariablesValue(
        _ tokens: [LuaToken],
        range: Range<Int>,
        in bytes: [UInt8]
    ) -> Bool {
        guard !range.isEmpty else { return false }
        if isSafeScalarExpression(tokens[range], in: bytes) { return true }
        // Table constructor `{ ... }` with no trailing tokens before `,`, `;`, or the outer `}`.
        if tokens[range.lowerBound].kind == .symbol(UInt8(ascii: "{")),
           let matchingClose = findMatchingCloseBrace(in: tokens, openIdx: range.lowerBound),
           matchingClose == range.upperBound - 1 {
            return true
        }
        return false
    }

    private static func parseTopLevelTable(named tableName: String, in bytes: [UInt8]) -> TableParseResult {
        guard let tokens = lexLuaBytes(bytes) else { return .invalidLua("unterminated string or comment") }
        enum TopLevelAssignment {
            case table(openIdx: Int, closeIdx: Int)
            case explicitNil
        }

        var bracketDepth = 0
        var blockDepth = 0
        var lastMatch: TopLevelAssignment?
        var sawTableNameInScope = false
        var idx = 0

        let openBrace = UInt8(ascii: "{")
        let closeBrace = UInt8(ascii: "}")
        let openBracket = UInt8(ascii: "[")
        let closeBracket = UInt8(ascii: "]")
        let openParen = UInt8(ascii: "(")
        let closeParen = UInt8(ascii: ")")
        let eqSym = UInt8(ascii: "=")
        let dotSym = UInt8(ascii: ".")
        let colonSym = UInt8(ascii: ":")
        let commaSym = UInt8(ascii: ",")
        let semiSym = UInt8(ascii: ";")

        while idx < tokens.count {
            let tok = tokens[idx]
            if case .identifier(let name) = tok.kind, name == tableName {
                let precededByMemberOp = idx > 0 && (
                    tokens[idx - 1].kind == .symbol(dotSym) || tokens[idx - 1].kind == .symbol(colonSym)
                )
                let precededByLocal = idx > 0 && tokens[idx - 1].kind == .identifier("local")
                if bracketDepth == 0 && blockDepth == 0 && !precededByMemberOp && !precededByLocal,
                   idx + 1 < tokens.count, tokens[idx + 1].kind == .symbol(eqSym) {
                    guard idx + 2 < tokens.count else { return .invalidLua("incomplete \(tableName) assignment") }
                    if tokens[idx + 2].kind == .symbol(openBrace) {
                        let openIdx = idx + 2
                        guard let closeIdx = findMatchingCloseBrace(in: tokens, openIdx: openIdx) else {
                            return .invalidLua("unclosed table brace")
                        }
                        lastMatch = .table(openIdx: openIdx, closeIdx: closeIdx)
                        idx = closeIdx + 1
                        continue
                    } else if tokens[idx + 2].kind == .identifier("nil") {
                        let followedByLogicOp = idx + 3 < tokens.count && (
                            tokens[idx + 3].kind == .identifier("or") || tokens[idx + 3].kind == .identifier("and")
                        )
                        if followedByLogicOp {
                            return .invalidLua("unsupported expression in \(tableName) assignment")
                        }
                        lastMatch = .explicitNil
                        idx += 3
                        continue
                    } else {
                        return .invalidLua("non-table \(tableName) assignment")
                    }
                } else if !precededByMemberOp {
                    sawTableNameInScope = true
                }
            }
            switch tok.kind {
            case .symbol(openBrace), .symbol(openBracket), .symbol(openParen):
                bracketDepth += 1
            case .symbol(closeBrace), .symbol(closeBracket), .symbol(closeParen):
                if bracketDepth == 0 { return .invalidLua("unmatched closing delimiter") }
                bracketDepth -= 1
            case .identifier(let kw):
                // In Lua 5.1, `function`, `if`, and `do` (covering `do`, `while ... do`, and `for ... do`)
                // each close with `end`; `repeat` closes with `until`.
                if kw == "function" || kw == "if" || kw == "do" || kw == "repeat" {
                    blockDepth += 1
                } else if kw == "end" || kw == "until" {
                    if blockDepth == 0 { return .invalidLua("unmatched \(kw)") }
                    blockDepth -= 1
                }
            default:
                break
            }
            idx += 1
        }
        guard bracketDepth == 0 && blockDepth == 0 else { return .invalidLua("unclosed block or delimiter") }

        let match: (openIdx: Int, closeIdx: Int)
        switch lastMatch {
        case .table(let openIdx, let closeIdx):
            match = (openIdx, closeIdx)
        case .explicitNil:
            return .explicitlyNil
        case nil:
            if sawTableNameInScope {
                return .invalidLua("ambiguous \(tableName) reference without top-level table")
            }
            return .absent
        }

        var entries: [LuaTableEntry] = []
        var p = match.openIdx + 1
        while p < match.closeIdx {
            if tokens[p].kind == .symbol(commaSym) || tokens[p].kind == .symbol(semiSym) {
                p += 1
                continue
            }
            let entryStart = tokens[p].range.lowerBound
            var keyName: String?
            var valueStartIdx = p

            if tokens[p].kind == .symbol(openBracket) {
                var bd = 1
                var q = p + 1
                while q < match.closeIdx && bd > 0 {
                    if tokens[q].kind == .symbol(openBracket) { bd += 1 }
                    else if tokens[q].kind == .symbol(closeBracket) { bd -= 1 }
                    q += 1
                }
                guard bd == 0, q < match.closeIdx, tokens[q].kind == .symbol(eqSym) else {
                    return .invalidLua("malformed bracketed table key")
                }
                let literalKey = isSupportedLiteralKey(tokens[(p + 1)..<(q - 1)], in: bytes)
                guard literalKey.valid else {
                    return .invalidLua("unsupported computed table key")
                }
                keyName = literalKey.stringKey
                valueStartIdx = q + 1
            } else if p + 1 < match.closeIdx,
                      case .identifier(let ident) = tokens[p].kind,
                      tokens[p + 1].kind == .symbol(eqSym) {
                keyName = ident
                valueStartIdx = p + 2
            }

            guard valueStartIdx < match.closeIdx else { return .invalidLua("missing table field value") }
            var valEndIdx = valueStartIdx
            var nested = 0
            var blockNested = 0
            while valEndIdx < match.closeIdx {
                let kind = tokens[valEndIdx].kind
                if nested == 0 && blockNested == 0 && (kind == .symbol(commaSym) || kind == .symbol(semiSym)) {
                    break
                }
                if nested == 0 && blockNested == 0 && kind == .symbol(eqSym) {
                    return .invalidLua("missing separator between table fields")
                }
                switch kind {
                case .symbol(openBrace), .symbol(openBracket), .symbol(openParen):
                    nested += 1
                case .symbol(closeBrace), .symbol(closeBracket), .symbol(closeParen):
                    if nested == 0 { return .invalidLua("unmatched closing delimiter in value") }
                    nested -= 1
                case .identifier(let kw):
                    if kw == "function" || kw == "if" || kw == "do" || kw == "repeat" {
                        blockNested += 1
                    } else if kw == "end" || kw == "until" {
                        if blockNested == 0 { return .invalidLua("unmatched \(kw) in value") }
                        blockNested -= 1
                    }
                default:
                    break
                }
                valEndIdx += 1
            }
            guard nested == 0, blockNested == 0, valEndIdx > valueStartIdx else {
                return .invalidLua("unterminated table field value")
            }
            guard isSupportedSavedVariablesValue(tokens, range: valueStartIdx..<valEndIdx, in: bytes) else {
                return .invalidLua("unsupported or unterminated table field value")
            }
            let valueRange = tokens[valueStartIdx].range.lowerBound..<tokens[valEndIdx - 1].range.upperBound
            let hasSep = valEndIdx < match.closeIdx && (tokens[valEndIdx].kind == .symbol(commaSym) || tokens[valEndIdx].kind == .symbol(semiSym))
            let entryEnd = hasSep ? tokens[valEndIdx].range.upperBound : tokens[valEndIdx - 1].range.upperBound
            let safeScalar = isSafeScalarExpression(tokens[valueStartIdx..<valEndIdx], in: bytes)
            entries.append(LuaTableEntry(key: keyName, entryStart: entryStart, valueRange: valueRange,
                                         entryEnd: entryEnd, hasSeparator: hasSep, isSafeScalarValue: safeScalar))
            p = hasSep ? valEndIdx + 1 : valEndIdx
        }

        return .found(LuaTable(openBraceRange: tokens[match.openIdx].range,
                               closeBraceRange: tokens[match.closeIdx].range,
                               entries: entries))
    }

    private static func findMatchingCloseBrace(in tokens: [LuaToken], openIdx: Int) -> Int? {
        let openBrace = UInt8(ascii: "{")
        let closeBrace = UInt8(ascii: "}")
        var depth = 0
        for i in openIdx..<tokens.count {
            if tokens[i].kind == .symbol(openBrace) { depth += 1 }
            else if tokens[i].kind == .symbol(closeBrace) {
                depth -= 1
                if depth == 0 { return i }
            }
        }
        return nil
    }

    private static func containsCRLF(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 2 else { return false }
        for i in 0..<(bytes.count - 1) where bytes[i] == 0x0D && bytes[i + 1] == 0x0A {
            return true
        }
        return false
    }

    private static func lineStartByte(containing idx: Int, in bytes: [UInt8]) -> Int {
        var p = idx
        while p > 0 {
            let prev = bytes[p - 1]
            if prev == 0x0A || prev == 0x0D { break }
            p -= 1
        }
        return p
    }

    private static func detectEntryIndent(table: LuaTable, in bytes: [UInt8]) -> [UInt8]? {
        for entry in table.entries {
            let start = lineStartByte(containing: entry.entryStart, in: bytes)
            let prefix = bytes[start..<entry.entryStart]
            if !prefix.isEmpty && prefix.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
                return Array(prefix)
            }
        }
        return nil
    }

    private static func removalRange(for entry: LuaTableEntry, in bytes: [UInt8]) -> Range<Int> {
        let lineStart = lineStartByte(containing: entry.entryStart, in: bytes)
        let leadingOnlySpaces = bytes[lineStart..<entry.entryStart].allSatisfy { $0 == 0x20 || $0 == 0x09 }
        var after = entry.entryEnd
        while after < bytes.count && (bytes[after] == 0x20 || bytes[after] == 0x09) {
            after += 1
        }
        if leadingOnlySpaces && after < bytes.count {
            if bytes[after] == 0x0D {
                after += 1
                if after < bytes.count && bytes[after] == 0x0A { after += 1 }
                return lineStart..<after
            }
            if bytes[after] == 0x0A {
                after += 1
                return lineStart..<after
            }
        }
        return entry.entryStart..<after
    }

    // MARK: - Transfer Progress, Results, & Partial Failures

    struct Progress: Equatable, Sendable {
        /// Monotonic snapshot sequence number so main-actor UI updates ignore out-of-order deliveries.
        var sequence: Int = 0
        var completedFiles: Int
        var totalFiles: Int
        var completedBytes: Int64
        var totalBytes: Int64
        /// Privacy-safe label for the active file (never contains WoW account IDs).
        var currentLabel: String?
        var retrying: Device.DropEvent?

        var fractionCompleted: Double {
            guard totalBytes > 0 else {
                return totalFiles > 0 ? min(1, max(0, Double(completedFiles) / Double(totalFiles))) : 1
            }
            return min(1, max(0, Double(min(completedBytes, totalBytes)) / Double(totalBytes)))
        }

        func detailLine(slowCableLine: String? = nil) -> String {
            let done = ByteCountFormatter.string(fromByteCount: min(completedBytes, totalBytes), countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            var lines = ["\(done) of \(total) (\(completedFiles) of \(SetupStatus.count(totalFiles, "file")))"]
            if let currentLabel {
                lines.append("syncing \(currentLabel)")
            }
            if let retry = retrying?.retryDetail {
                lines.append(retry)
            }
            if let slowCableLine {
                lines.append(slowCableLine)
            }
            return lines.joined(separator: "\n")
        }
    }

    struct PushResult: Equatable, Sendable {
        var copiedFiles: Int
        var copiedBytes: Int64
        var skippedUnchangedAddons: Int
        var skippedUnchangedSavedVariables: Int
        var skippedMatchingEllesmereUI: Bool
        var preservedEllesmereScaleKeys: [String]
        var skippedProtectedAddons: [String]
        var changedAddonNames: [String]
        var duration: TimeInterval
    }

    struct SnapshotResult: Equatable, Sendable {
        var snapshotDirectory: URL
        var pulledFiles: Int
        var pulledBytes: Int64
        var duration: TimeInterval
    }

    struct MirrorResult: Equatable, Sendable {
        var copiedFiles: Int
        var copiedBytes: Int64
        var skippedUnchangedFiles: Int
        var skippedMatchingEllesmereUI: Bool
        var replacedNewerFiles: Int = 0
        var preservedEllesmereScaleKeys: [String]
        var duration: TimeInterval
    }

    /// Thrown when a multi-file sync fails partway (never wraps `CancellationError`). Carries privacy-safe
    /// labels, exact failing device side (`.source` vs `.target`), literal account redaction list, and
    /// confirmed counts so the user knows finished files won't be re-copied (or that an atomic snapshot was
    /// cleanly discarded).
    struct PartialFailure: Error {
        var operation: String
        /// Privacy-safe display label (never contains WoW account IDs).
        var failedLabel: String
        var failedSide: DeviceSide = .target
        var underlying: Error
        var completedFiles: Int
        var totalFiles: Int
        var completedBytes: Int64
        var totalBytes: Int64
        /// Known source/target WoW account folder names redacted from any underlying error text.
        var redactedAccounts: [String] = []
        /// True when rollback discarded staged files (Device → Mac atomic snapshots), so the user is not
        /// told that completed files won't need to be copied again.
        var isAtomicRollback: Bool = false

        var hasRealProgress: Bool { completedFiles > 0 }

        var confirmedFraction: Double? {
            guard hasRealProgress, !isAtomicRollback else { return nil }
            guard totalBytes > 0 else {
                return totalFiles > 0 ? min(1, max(0, Double(completedFiles) / Double(totalFiles))) : nil
            }
            return min(1, max(0, Double(min(completedBytes, totalBytes)) / Double(totalBytes)))
        }

        var failureTitle: String? {
            if let problem = underlying as? Signing.Problem {
                return AddonSync.sanitizePathForLog(problem.title, redacting: redactedAccounts)
            }
            if let missing = underlying as? Device.AppMissing {
                return "Slashplayed isn't installed on the \(missing.noun)"
            }
            return nil
        }

        var failureMessage: String {
            if let missing = underlying as? Device.AppMissing {
                return AddonSync.sanitizePathForLog(missing.localizedDescription, redacting: redactedAccounts)
            }
            let isDrop = (underlying as? Signing.Problem)?.isConnectionDrop == true
            let progressNote: String?
            if isAtomicRollback {
                progressNote = "The incomplete snapshot was discarded; try pulling again."
            } else if hasRealProgress {
                let clampedBytes = min(completedBytes, totalBytes)
                let done = ByteCountFormatter.string(fromByteCount: clampedBytes, countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                progressNote = "\(completedFiles) of \(SetupStatus.count(totalFiles, "file")) (\(done) of \(total)) finished before the \(isDrop ? "drop" : "failure") and won't need to be copied again."
            } else {
                progressNote = nil
            }
            if let problem = underlying as? Signing.Problem {
                let sanitized = AddonSync.sanitizePathForLog(problem.message, redacting: redactedAccounts)
                return progressNote.map { "\(sanitized) \($0)" } ?? sanitized
            }
            let safeLabel = AddonSync.sanitizePathForLog(failedLabel, redacting: redactedAccounts)
            let safeDetail = AddonSync.sanitizeDeviceError(
                underlying,
                redacting: redactedAccounts,
                redactCommandStderr: safeLabel.hasPrefix("SavedVariables/"))
            let base = "\(operation) failed on \(safeLabel): \(safeDetail)"
            return progressNote.map { "\(base) \($0)" } ?? base
        }
    }

    // MARK: - Folder Batching Configuration, Journal, & Private Staging

    /// Limits for folder-batched addon uploads in `executePush` (modeled on `GameFiles.sendIndexes`).
    /// Setting `addonBatchFiles` to `0` disables folder batching and sends every addon file one by one.
    static var addonBatchFiles = 1024
    static var addonBatchBytes: Int64 = 32_000_000
    static var addonBatchLeast = 8
    /// How long to wait before a 3rd recursive listing when two consecutive post-batch listings still
    /// lack a pre-existing device file (a var so tests can shorten it).
    static var missingFileRecheckWait: Duration = .seconds(2)

    /// Base directory for private staging folders (`0700`). A var so tests can redirect staging onto a
    /// small disk image to verify Mac disk-full fallback.
    static var stagingBaseDirectory: URL {
        get { stagingBaseOverride.value ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath() }
        set { stagingBaseOverride.value = newValue }
    }
    private static let stagingBaseOverride = Locked<URL?>(nil)

    static func resetStagingBaseDirectory() {
        stagingBaseOverride.value = nil
    }

    /// Per-device journal of addon destinations that were in flight during a push and have not yet been
    /// confirmed on the device, plus whether a previous run's folder batch exhausted drop retries.
    /// Uses a write-through in-memory cache (`Store`) so stale `UserDefaults` reads (e.g. `MCXCompositor`)
    /// never lose recorded dirty entries.
    struct AddonJournal: Codable, Equatable, Sendable {
        var dirty: Set<String> = []
        var batchDroppedBefore: Bool = false

        var isEmpty: Bool { dirty.isEmpty && !batchDroppedBefore }

        static func key(for udid: String) -> String { "addonSyncJournal.\(udid)" }

        static func load(for udid: String, defaults: UserDefaults = .standard) -> AddonJournal {
            guard !udid.isEmpty, let data = defaults.data(forKey: key(for: udid)),
                  let decoded = try? JSONDecoder().decode(AddonJournal.self, from: data) else {
                return AddonJournal()
            }
            return decoded
        }

        func save(for udid: String, defaults: UserDefaults = .standard) {
            guard !udid.isEmpty else { return }
            if isEmpty {
                defaults.removeObject(forKey: Self.key(for: udid))
            } else if let data = try? JSONEncoder().encode(self) {
                defaults.set(data, forKey: Self.key(for: udid))
            }
        }

        struct Store: Sendable {
            let udid: String
            private static let cache = Locked<[String: AddonJournal]>([:])

            init(udid: String) { self.udid = udid }

            func load() -> AddonJournal {
                if let cached = Self.cache.withLock({ $0[udid] }) { return cached }
                let loaded = AddonJournal.load(for: udid)
                Self.cache.withLock { $0[udid] = loaded }
                return loaded
            }

            func save(_ journal: AddonJournal) {
                Self.cache.withLock { $0[udid] = journal }
                journal.save(for: udid)
            }

            func clear() {
                save(AddonJournal())
            }

            static func forget() {
                cache.withLock { $0.removeAll() }
            }
        }
    }

    /// Hooks for folder-batched addon uploads in `executePush`. When `nil`, every addon file is sent one
    /// by one via `copyFile`.
    struct AddonFolderBatcher: Sendable {
        /// Pre-existing files on the device before the push starts (normalized `Documents/...` or
        /// `Documents`-relative keys), used to verify no existing device file goes missing after a batch.
        var presentDeviceFiles: [String: (size: Int64, date: Date)]
        /// Optional persisted journal tracking dirty in-flight destinations and prior batch drops.
        var journalStore: AddonJournal.Store? = nil
        /// Copies a staged local folder tree to `deviceDestination` (never with `--remove-existing-content`).
        var copyFolder: @Sendable (_ localDirectory: URL, _ deviceDestination: String,
                                   _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
        /// Lists `deviceSubdirectory` recursively, returning paths relative to `deviceSubdirectory`.
        var listFolder: @Sendable (_ deviceSubdirectory: String,
                                   _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> [String: (size: Int64, date: Date)]
        /// Optional temporary-domain copy hook (`--domain-type temporary --domain-identifier <id>`), used
        /// once per sync right before the first folder batch to prove `devicectl` merges nested folder
        /// trees without replacing or nesting existing files before touching `Interface/AddOns/`.
        var copyToTemporary: (@Sendable (_ localDirectory: URL, _ destination: String, _ domainID: String,
                                         _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void)? = nil
        /// Optional temporary-domain recursive listing hook paired with `copyToTemporary`.
        var listTemporary: (@Sendable (_ subdirectory: String, _ domainID: String,
                                       _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> [String: (size: Int64, date: Date)])? = nil
    }

    /// Proves that `devicectl device copy to` merges nested folder trees beside existing files in a
    /// throwaway `temporary` domain (`--domain-type temporary --domain-identifier <unique>`) before any
    /// folder batch touches `Interface/AddOns/`.
    ///
    /// Copies two tiny trees (`A/one`, `A/sub/two`, then `A/sub/three`, `B/four`) to the same destination
    /// and lists it back; returns `true` only if all four files appear at their exact expected paths and
    /// sizes. Any error (unsupported domain, dropped connection after retries, or missing/misplaced files)
    /// logs one privacy-safe line and returns `false` so the caller falls back to single-file copies
    /// without failing the sync. `CancellationError` always propagates.
    private static func proveTemporaryFolderMerge(
        staging: URL,
        copyToTemporary: @Sendable (_ localDirectory: URL, _ destination: String, _ domainID: String,
                                    _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        listTemporary: @Sendable (_ subdirectory: String, _ domainID: String,
                                  _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> [String: (size: Int64, date: Date)],
        onDrop: @escaping @Sendable (Device.DropEvent) -> Void
    ) async throws -> Bool {
        let domainID = "sp-trial-\(UUID().uuidString)"
        let trialDest = "trial"
        let trialDir = staging.appending(path: "trial-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: trialDir) }

        let tree1 = trialDir.appending(path: "t1/root", directoryHint: .isDirectory)
        let tree2 = trialDir.appending(path: "t2/root", directoryHint: .isDirectory)
        let expected: [String: Int64] = [
            "A/one": 3,
            "A/sub/two": 4,
            "A/sub/three": 5,
            "B/four": 6,
        ]
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: tree1.appending(path: "A/sub"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: tree2.appending(path: "A/sub"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: tree2.appending(path: "B"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data("111".utf8).write(to: tree1.appending(path: "A/one"))
            try Data("2222".utf8).write(to: tree1.appending(path: "A/sub/two"))
            try Data("33333".utf8).write(to: tree2.appending(path: "A/sub/three"))
            try Data("444444".utf8).write(to: tree2.appending(path: "B/four"))

            try Task.checkCancellation()
            try await copyToTemporary(tree1, trialDest, domainID, onDrop)
            try Task.checkCancellation()
            try await copyToTemporary(tree2, trialDest, domainID, onDrop)
            try Task.checkCancellation()

            var listed = try await listTemporary(trialDest, domainID, onDrop)
            let matches: ([String: (size: Int64, date: Date)]) -> Bool = { files in
                expected.allSatisfy { path, size in files[path]?.size == size }
            }
            if !matches(listed) {
                try Task.checkCancellation()
                let second = try await listTemporary(trialDest, domainID, onDrop)
                listed.merge(second) { $1 }
            }
            if matches(listed) {
                return true
            }
            Device.log("[companion] folder-merge trial in temporary domain didn't list all 4 probe files at their expected paths; sending addon files one by one")
            return false
        } catch let e as CancellationError {
            throw e
        } catch {
            if Task.isCancelled { throw CancellationError() }
            Device.log("[companion] folder-merge trial in temporary domain failed (\(sanitizeDeviceError(error, redactCommandStderr: true))); sending addon files one by one")
            return false
        }
    }

    /// Creates a private (`0700`) staging directory under `stagingBaseDirectory` with no account names in
    /// its path.
    static func makePrivateStagingDirectory(prefix: String = "sp-addonsync") throws -> URL {
        let tempBase = stagingBaseDirectory
        let dir = tempBase.appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// Removes dead-PID leftover `sp-addonsync-push-<pid>-<uuid>` staging folders left behind if a
    /// previous companion process was killed (`SIGKILL`) mid-batch.
    static func removeLeftoverPushStagingDirectories() {
        let fm = FileManager.default
        let base = stagingBaseDirectory
        for name in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
            guard let made = name.wholeMatch(of: /sp-addonsync-push-([0-9]+)-[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}/),
                  let pid = pid_t(made.1), pid > 0, kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? fm.removeItem(at: base.appending(path: name))
        }
    }

    /// Creates nested subdirectories under `rootDirFd` via `mkdirat` + `openat(..., O_NOFOLLOW)` and
    /// copies `srcFd` into a private `0600` file at `relativeComponents` with `modificationDate`.
    private static func stageFileIntoTree(
        srcFd: Int32,
        rootDirFd: Int32,
        relativeComponents: [String],
        modificationDate: Date,
        displayPath: String
    ) throws -> Int64 {
        guard let leaf = relativeComponents.last, isSafeSingleSegment(leaf) else {
            throw SyncError.unsafeDevicePath(path: sanitizePathForLog(displayPath))
        }
        var curFd = dup(rootDirFd)
        guard curFd >= 0 else { throw posixError(errno) }
        defer { close(curFd) }

        for comp in relativeComponents.dropLast() {
            guard isSafeSingleSegment(comp) else {
                throw SyncError.unsafeDevicePath(path: sanitizePathForLog(displayPath))
            }
            var nextFd = openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if nextFd < 0 && errno == ENOENT {
                if mkdirat(curFd, comp, 0o700) != 0 && errno != EEXIST {
                    throw posixError(errno)
                }
                nextFd = openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            }
            guard nextFd >= 0 else { throw posixError(errno) }
            close(curFd)
            curFd = nextFd
        }
        return try copyDescriptorToNewFile(srcFd: srcFd, stagingDirFd: curFd,
                                           fileName: leaf, modificationDate: modificationDate)
    }

    private enum StagedEllesmereUI {
        /// Destination already has identical merged bytes; skip redundant upload.
        case identical(preservedKeys: [String])
        /// Staged merged bytes into a private `0600` file inside the `0700` staging dir with mtime bumped past destination.
        case staged(url: URL, fileName: String, size: Int64, preservedKeys: [String])
    }

    /// Merges destination UI scale into `sourceData` and writes a private `0600` staged file in
    /// `stagingDirFd`, throwing `SyncError.uiScalePreservationFailed` if either file can't be decoded or
    /// parsed so UI scale is never silently overwritten when preservation is enabled.
    private static func stageMergedEllesmereUI(
        sourceData: Data,
        destinationData: Data,
        destinationDate: Date?,
        stagingDirectory: URL,
        stagingDirFd: Int32
    ) throws -> StagedEllesmereUI {
        // Use Swift stdlib UTF-8 decoding so leading UTF-8 BOM bytes are preserved intact.
        guard let sourceText = String(validating: sourceData, as: UTF8.self) else {
            throw SyncError.uiScalePreservationFailed(reason: "incoming EllesmereUI.lua isn't valid UTF-8")
        }
        guard let destText = String(validating: destinationData, as: UTF8.self) else {
            throw SyncError.uiScalePreservationFailed(reason: "destination EllesmereUI.lua isn't valid UTF-8")
        }
        let merged = preserveEllesmereUIScale(source: sourceText, destination: destText)
        if case .unparseable(let reason) = merged.status {
            throw SyncError.uiScalePreservationFailed(reason: reason)
        }
        let mergedData = Data(merged.text.utf8)
        if mergedData == destinationData {
            return .identical(preservedKeys: merged.preservedKeys)
        }
        let fileName = "EllesmereUI-merged-\(UUID().uuidString).lua"
        // devicectl skips a copy when both size and mtime match the destination (e.g., same-length scale edit).
        // Stamp the staged file at least 1 s newer than the destination and verify the timestamp write succeeds.
        // Note: a subsequent sync will re-check EllesmereUI.lua because its timestamp differs from Mac's,
        // confirm merged bytes match destination, and skip uploading without writing again.
        let safeDate = max(Date(), (destinationDate ?? .distantPast).addingTimeInterval(1))
        try writeBytesToNewFile(mergedData, stagingDirFd: stagingDirFd, fileName: fileName, modificationDate: safeDate)
        return .staged(url: stagingDirectory.appending(path: fileName), fileName: fileName,
                       size: Int64(mergedData.count), preservedKeys: merged.preservedKeys)
    }

    // MARK: - Executors (Mac -> Device, Device -> Mac, Device -> Device)

    /// Executes a planned Mac → Device push.
    ///
    /// Any `EllesmereUI.lua` item with `preserveEllesmereScale` enabled is fetched and merged **before**
    /// uploading any file, so a merge failure stops cleanly with zero writes to the device. When
    /// `folderBatcher` is provided and `addonBatchFiles > 0`, `Interface/AddOns/` files are staged into
    /// bounded folder trees (after one single-file copy establishes the destination directory, starting
    /// with a small probe batch, keeping each addon together where possible, and bounding temporary disk
    /// use to one batch at a time), verified via a post-batch device listing, and fallen back to single
    /// files on any non-drop failure, missing arrival, or repeat drop. Existing device files must still
    /// be listed after every batch; if any disappears, folder batching stops immediately and the push
    /// fails clearly. SavedVariables and anything outside `Interface/AddOns/` always go one by one in
    /// today's order. `CancellationError` always propagates unwrapped.
    static func executePush(
        plan: Plan,
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        folderBatcher: AddonFolderBatcher? = nil,
        fetchFile: (_ devicePath: String, _ localDestination: URL,
                    _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        copyFile: (_ localSource: URL, _ deviceDestination: String,
                   _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> PushResult {
        let started = ProcessInfo.processInfo.systemUptime
        removeLeftoverPushStagingDirectories()
        let staging = try makePrivateStagingDirectory(prefix: "sp-addonsync-push-\(getpid())")
        guard let stagingFd = try openVerifiedDirectory(staging, displayPath: "staging") else {
            throw SyncError.invalidSource(message: "Couldn't open private staging directory.")
        }
        defer {
            close(stagingFd)
            try? FileManager.default.removeItem(at: staging)
        }

        let totalFiles = plan.copies.count
        let totalBytes = plan.totalBytes
        let redacted = plan.redactedAccounts
        var completedFiles = 0
        var completedBytes: Int64 = 0
        var copiedFiles = 0
        var copiedBytes: Int64 = 0
        var skippedMatchingEllesmere = false
        var preservedKeys: [String] = []
        let seq = Locked(0)
        let emit: @Sendable (Int, Int64, String?, Device.DropEvent?) -> Void = { files, bytes, label, retry in
            let next = seq.withLock { $0 += 1; return $0 }
            onProgress?(Progress(sequence: next, completedFiles: files, totalFiles: totalFiles,
                                 completedBytes: bytes, totalBytes: totalBytes,
                                 currentLabel: label, retrying: retry))
        }

        emit(0, 0, plan.copies.first?.displayName, nil)

        // Pre-fetch and pre-stage any EllesmereUI.lua scale merge BEFORE writing any file to the device,
        // so a parse/UTF-8 error never leaves SavedVariables or AddOns half-synced.
        var preStagedEllesmere: [Int: StagedEllesmereUI] = [:]
        var preStagedNamesToClean: [String] = []
        defer {
            for name in preStagedNamesToClean { _ = unlinkat(stagingFd, name, 0) }
        }
        for (idx, item) in plan.copies.enumerated() where item.preserveEllesmereScale {
            try Task.checkCancellation()
            emit(0, 0, item.displayName, nil)
            let destCopyName = "dest-ellesmere-\(UUID().uuidString).lua"
            let destCopy = staging.appending(path: destCopyName)
            defer { _ = unlinkat(stagingFd, destCopyName, 0) }
            do {
                try await fetchFile(item.destination, destCopy) { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(0, 0, item.displayName, activeRetry)
                }
                try Task.checkCancellation()
                guard let openedDest = try openAnchoredRegularFile(root: staging, components: [destCopyName], displayPath: item.displayName) else {
                    throw SyncError.invalidSource(message: "Fetched destination file was missing in staging (\(item.displayName)).")
                }
                let destData: Data
                do {
                    destData = try readAllBytes(from: openedDest.fd)
                    close(openedDest.fd)
                } catch {
                    close(openedDest.fd)
                    throw error
                }
                // Open source AFTER awaiting fetchFile via descriptor-anchored O_NOFOLLOW (zero TOCTOU gap).
                guard let opened = try openAnchoredRegularFile(root: item.sourceRoot,
                                                               components: item.sourceRelativeComponents,
                                                               displayPath: item.displayName) else {
                    throw SyncError.invalidSource(message: "Source file disappeared before it could be copied (\(sanitizePathForLog(item.displayName, redacting: redacted))).")
                }
                let sourceData: Data
                do {
                    sourceData = try readAllBytes(from: opened.fd)
                    close(opened.fd)
                } catch {
                    close(opened.fd)
                    throw error
                }
                let staged = try stageMergedEllesmereUI(
                    sourceData: sourceData,
                    destinationData: destData,
                    destinationDate: plan.destinationEllesmereDate,
                    stagingDirectory: staging,
                    stagingDirFd: stagingFd)
                if case .staged(_, let fileName, _, _) = staged {
                    preStagedNamesToClean.append(fileName)
                }
                preStagedEllesmere[idx] = staged
            } catch let e as CancellationError {
                throw e
            } catch let e as SyncError where {
                if case .symlinkRefused = e { return true }
                if case .unsupportedFileType = e { return true }
                return false
            }() {
                throw e
            } catch {
                throw PartialFailure(operation: "Syncing addons and profiles",
                                     failedLabel: item.displayName,
                                     failedSide: .target,
                                     underlying: error,
                                     completedFiles: 0, totalFiles: totalFiles,
                                     completedBytes: 0, totalBytes: totalBytes,
                                     redactedAccounts: redacted)
            }
        }

        let addonsBase = "Documents/\(plan.flavor.folder)/Interface/AddOns"
        let addonsPrefix = addonsBase + "/"
        var batchingEnabled = folderBatcher != nil && Self.addonBatchFiles > 0
        var sentFirstAddon = false
        var sentAnyBatch = false
        var provedFolderMerge = false
        var batchAttempted: Set<String> = []
        var confirmedInBatch: Set<String> = []
        var presentOnDevice: [String: (size: Int64, date: Date)] = [:]
        if let batcher = folderBatcher {
            for (path, info) in normalizeDeviceDocuments(batcher.presentDeviceFiles) where path.hasPrefix(addonsPrefix) {
                presentOnDevice[path] = info
            }
        }
        let journalStore = folderBatcher?.journalStore
        var journal = journalStore?.load() ?? AddonJournal()
        let batchDroppedBefore = journal.batchDroppedBefore
        let preExistingDirty = journal.dirty
        func persistJournal() { journalStore?.save(journal) }

        func addonName(of item: PlannedCopy) -> String? {
            if case .addon(let name) = item.kind { return name }
            return nil
        }

        /// Builds the next bounded batch of addon files starting at `startIdx`, keeping a single addon's
        /// files together where possible and avoiding case-insensitive staging collisions within a batch.
        func nextAddonBatch(from startIdx: Int) -> [PlannedCopy] {
            let maxFiles = max(1, Self.addonBatchFiles)
            let fileLimit = sentAnyBatch ? maxFiles : min(maxFiles, max(1, Self.addonBatchLeast))
            let byteLimit = Self.addonBatchBytes
            var batch: [PlannedCopy] = []
            var batchBytes: Int64 = 0
            var batchLowerPaths: Set<String> = []
            var currentAddon: String?

            var j = startIdx
            while j < plan.copies.count {
                let candidate = plan.copies[j]
                guard let name = addonName(of: candidate) else { break }
                if confirmedInBatch.contains(candidate.destination) {
                    j += 1
                    continue
                }
                guard !batchAttempted.contains(candidate.destination),
                      !candidate.looksSent,
                      candidate.size <= byteLimit else {
                    break
                }
                // When entering a new addon and we already have a full-enough batch, keep the new addon
                // together in the next batch if it fits whole in a fresh batch but overflows this one.
                if let prev = currentAddon, prev != name, batch.count >= Self.addonBatchLeast {
                    var addonFiles = 0
                    var addonBytes: Int64 = 0
                    var k = j
                    while k < plan.copies.count && addonFiles <= maxFiles {
                        let nextItem = plan.copies[k]
                        guard addonName(of: nextItem) == name else { break }
                        if !confirmedInBatch.contains(nextItem.destination)
                            && !batchAttempted.contains(nextItem.destination)
                            && !nextItem.looksSent
                            && nextItem.size <= byteLimit {
                            addonFiles += 1
                            addonBytes += nextItem.size
                        }
                        k += 1
                    }
                    let fitsWholeInFreshBatch = addonFiles <= maxFiles && addonBytes <= byteLimit
                    let overflowsCurrent = batch.count + addonFiles > fileLimit || batchBytes + addonBytes > byteLimit
                    if fitsWholeInFreshBatch && overflowsCurrent {
                        break
                    }
                }
                guard batch.count < fileLimit, batchBytes + candidate.size <= byteLimit else { break }
                let lowerRel = candidate.sourceRelativeComponents.joined(separator: "/").lowercased()
                guard batchLowerPaths.insert(lowerRel).inserted else { break }
                batch.append(candidate)
                batchBytes += candidate.size
                currentAddon = name
                j += 1
            }
            return batch
        }

        func sendAddonBatch(_ batch: [PlannedCopy], using batcher: AddonFolderBatcher) async throws {
            let distinctAddons = Array(Set(batch.compactMap(addonName))).sorted()
            let singleAddon = distinctAddons.count == 1 ? distinctAddons[0] : nil
            let singleAddonPrefix = singleAddon.map { "\(addonsBase)/\($0)/" }
            let targetSubdir: String
            let stagedRootName: String
            let stripAddonPrefix: Bool
            if let addon = singleAddon, let prefix = singleAddonPrefix,
               presentOnDevice.keys.contains(where: { $0.hasPrefix(prefix) }) {
                targetSubdir = "\(addonsBase)/\(addon)"
                stagedRootName = addon
                stripAddonPrefix = true
            } else {
                targetSubdir = addonsBase
                stagedRootName = "AddOns"
                stripAddonPrefix = false
            }

            let batchDests = batch.map(\.destination)
            let unsure = preExistingDirty.intersection(batchDests)
            batchAttempted.formUnion(batchDests)
            journal.dirty.formUnion(batchDests)
            persistJournal()

            let batchLabel: String = if let addon = singleAddon {
                "\(addon) (\(SetupStatus.count(batch.count, "file")))"
            } else if let first = distinctAddons.first {
                "\(first) and \(distinctAddons.count - 1) more (\(SetupStatus.count(batch.count, "file")))"
            } else {
                SetupStatus.count(batch.count, "addon file")
            }

            let curCompletedFiles = completedFiles
            let curCompletedBytes = completedBytes
            emit(curCompletedFiles, curCompletedBytes, batchLabel, nil)

            // Stage ONLY this batch's files into a private 0700 folder tree, deleted immediately after
            // copyFolder returns so temporary disk usage stays bounded to one batch.
            let batchContainerName = "batch-\(UUID().uuidString)"
            let batchContainerURL = staging.appending(path: batchContainerName, directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: batchContainerURL) }

            struct StagedEntry {
                var item: PlannedCopy
                var relPath: String
                var stagedSize: Int64
                var stagedDate: Date
            }

            var stagedEntries: [StagedEntry] = []
            stagedEntries.reserveCapacity(batch.count)
            let batchRootURL = batchContainerURL.appending(path: stagedRootName, directoryHint: .isDirectory)
            do {
                let batchRootFd = try createVerifiedDirectory(batchRootURL, displayPath: "batch staging", mode: 0o700)
                defer { close(batchRootFd) }

                for item in batch {
                    try Task.checkCancellation()
                    guard let opened = try openAnchoredRegularFile(root: item.sourceRoot,
                                                                   components: item.sourceRelativeComponents,
                                                                   displayPath: item.displayName) else {
                        throw SyncError.invalidSource(message: "Source file disappeared before it could be copied (\(sanitizePathForLog(item.displayName, redacting: redacted))).")
                    }
                    let stagedRelComponents: [String] = stripAddonPrefix
                        ? Array(item.sourceRelativeComponents.dropFirst())
                        : item.sourceRelativeComponents
                    let bytesWritten: Int64
                    do {
                        defer { close(opened.fd) }
                        bytesWritten = try stageFileIntoTree(
                            srcFd: opened.fd,
                            rootDirFd: batchRootFd,
                            relativeComponents: stagedRelComponents,
                            modificationDate: opened.date,
                            displayPath: item.displayName)
                    }
                    let relPath = stagedRelComponents.joined(separator: "/")
                    stagedEntries.append(StagedEntry(
                        item: item, relPath: relPath, stagedSize: bytesWritten, stagedDate: opened.date))
                }
            } catch let e as CancellationError {
                throw e
            } catch let e as SyncError {
                switch e {
                case .symlinkRefused, .unsupportedFileType:
                    throw e
                default:
                    throw PartialFailure(operation: "Syncing addons and profiles",
                                         failedLabel: batch.first?.displayName ?? batchLabel,
                                         failedSide: .target,
                                         underlying: e,
                                         completedFiles: completedFiles, totalFiles: totalFiles,
                                         completedBytes: completedBytes, totalBytes: totalBytes,
                                         redactedAccounts: redacted)
                }
            } catch {
                // E.g. Mac temp volume ran out of space staging a multi-megabyte batch: fall back to
                // one-by-one staging (which needs room for only one file at a time).
                batchingEnabled = false
                Device.log("[companion] couldn't stage \(batch.count) addon files together (\(sanitizeDeviceError(error, redacting: redacted))); sending them one by one")
                return
            }

            let targetPrefix = targetSubdir + "/"
            let existingUnderTarget: [String: (size: Int64, date: Date)] = presentOnDevice.filter {
                $0.key.hasPrefix(targetPrefix)
            }

            func isEntryVerified(_ entry: StagedEntry, in listed: [String: (size: Int64, date: Date)]) -> Bool {
                guard let have = listed[entry.relPath], have.size == entry.stagedSize else { return false }
                let mustCheckDate = unsure.contains(entry.item.destination)
                    || (entry.item.replacing > 0 && entry.item.replacing == entry.stagedSize)
                if mustCheckDate {
                    return abs(have.date.timeIntervalSince(entry.stagedDate)) < 1
                }
                return true
            }

            /// Lists `targetSubdir` recursively, asking once more and merging if any batch file or any
            /// pre-existing device file is missing from the first answer (devicectl can truncate listings).
            func look() async throws -> [String: (size: Int64, date: Date)] {
                let onDrop: @Sendable (Device.DropEvent) -> Void = { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(curCompletedFiles, curCompletedBytes, batchLabel, activeRetry)
                }
                var files = try await batcher.listFolder(targetSubdir, onDrop)
                let allBatchOK = stagedEntries.allSatisfy { isEntryVerified($0, in: files) }
                let allExistingOK = existingUnderTarget.keys.allSatisfy {
                    files[String($0.dropFirst(targetPrefix.count))] != nil
                }
                if !allBatchOK || !allExistingOK {
                    let second = try await batcher.listFolder(targetSubdir, onDrop)
                    files.merge(second) { $1 }
                }
                return files
            }

            var listed: [String: (size: Int64, date: Date)]?
            var sent = false
            do {
                try await batcher.copyFolder(batchRootURL, targetSubdir) { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(curCompletedFiles, curCompletedBytes, batchLabel, activeRetry)
                }
                try Task.checkCancellation()
                sent = true
                listed = try await look()
                try Task.checkCancellation()
            } catch {
                let cancelled = error is CancellationError || Task.isCancelled
                if cancelled {
                    persistJournal()
                    throw CancellationError()
                }
                let dropped = (error as? Signing.Problem)?.isConnectionDrop == true
                if dropped && !batchDroppedBefore {
                    journal.batchDroppedBefore = true
                    persistJournal()
                    throw PartialFailure(operation: "Syncing addons and profiles",
                                         failedLabel: batchLabel,
                                         failedSide: .target,
                                         underlying: error,
                                         completedFiles: completedFiles, totalFiles: totalFiles,
                                         completedBytes: completedBytes, totalBytes: totalBytes,
                                         redactedAccounts: redacted)
                }
                batchingEnabled = false
                Device.log("[companion] couldn't send \(batch.count) addon files together (\(sanitizeDeviceError(error, redacting: redacted))); sending them one by one")
                if !sent {
                    listed = try? await look()
                }
                try Task.checkCancellation()
                sent = false
            }

            // Verify every file that was already on the device under `targetSubdir` is still listed.
            // devicectl can truncate a long listing twice in a row, so wait briefly and re-list a third
            // time before concluding existing files aren't listed.
            if var currentListed = listed, !existingUnderTarget.isEmpty {
                var missingExisting = existingUnderTarget.keys.filter {
                    currentListed[String($0.dropFirst(targetPrefix.count))] == nil
                }
                if !missingExisting.isEmpty {
                    try await Task.sleep(for: Self.missingFileRecheckWait)
                    try Task.checkCancellation()
                    let thirdOnDrop: @Sendable (Device.DropEvent) -> Void = { event in
                        let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                        emit(curCompletedFiles, curCompletedBytes, batchLabel, activeRetry)
                    }
                    if let third = try? await batcher.listFolder(targetSubdir, thirdOnDrop) {
                        currentListed.merge(third) { $1 }
                        listed = currentListed
                        missingExisting = existingUnderTarget.keys.filter {
                            currentListed[String($0.dropFirst(targetPrefix.count))] == nil
                        }
                    }
                }
                if !missingExisting.isEmpty {
                    batchingEnabled = false
                    Device.log("[companion] \(missingExisting.count) existing addon files on the device aren't listed after a folder copy; stopping folder batching")
                    persistJournal()
                    throw PartialFailure(operation: "Syncing addons and profiles",
                                         failedLabel: batchLabel,
                                         failedSide: .target,
                                         underlying: SyncError.existingFilesMissingAfterBatch(count: missingExisting.count),
                                         completedFiles: completedFiles, totalFiles: totalFiles,
                                         completedBytes: completedBytes, totalBytes: totalBytes,
                                         redactedAccounts: redacted)
                }
            }

            guard sent, let listed else { return }

            sentAnyBatch = true
            var arrivedCount = 0
            for entry in stagedEntries {
                guard isEntryVerified(entry, in: listed), let have = listed[entry.relPath] else { continue }
                confirmedInBatch.insert(entry.item.destination)
                presentOnDevice[entry.item.destination] = (entry.stagedSize, have.date)
                journal.dirty.remove(entry.item.destination)
                copiedFiles += 1
                copiedBytes += entry.stagedSize
                completedFiles += 1
                completedBytes += entry.item.size
                arrivedCount += 1
            }
            if arrivedCount == stagedEntries.count && journal.batchDroppedBefore {
                journal.batchDroppedBefore = false
            }
            persistJournal()
            emit(completedFiles, completedBytes, nil, nil)

            if arrivedCount < stagedEntries.count {
                if arrivedCount == 0 {
                    batchingEnabled = false
                }
                Device.log("[companion] \(stagedEntries.count - arrivedCount) of \(stagedEntries.count) addon files sent together didn't show up as expected; sending \(batchingEnabled ? "those" : "the rest") one by one")
            }
        }

        var idx = 0
        while idx < plan.copies.count {
            try Task.checkCancellation()
            let item = plan.copies[idx]
            if confirmedInBatch.contains(item.destination) {
                idx += 1
                continue
            }

            if batchingEnabled, let batcher = folderBatcher, sentFirstAddon,
               case .addon = item.kind,
               !batchAttempted.contains(item.destination),
               !item.looksSent,
               item.size <= Self.addonBatchBytes {
                let batch = nextAddonBatch(from: idx)
                if batch.count >= Self.addonBatchLeast {
                    if !provedFolderMerge {
                        provedFolderMerge = true
                        if let copyTmp = batcher.copyToTemporary, let listTmp = batcher.listTemporary {
                            let curF = completedFiles, curB = completedBytes
                            let ok = try await proveTemporaryFolderMerge(
                                staging: staging,
                                copyToTemporary: copyTmp,
                                listTemporary: listTmp,
                                onDrop: { event in
                                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                                    emit(curF, curB, "checking folder copy support", activeRetry)
                                })
                            if !ok {
                                batchingEnabled = false
                            }
                        }
                    }
                    if batchingEnabled {
                        try await sendAddonBatch(batch, using: batcher)
                        try Task.checkCancellation()
                        if confirmedInBatch.contains(item.destination) {
                            idx += 1
                            continue
                        }
                    }
                }
            }

            let curCompletedFiles = completedFiles
            let curCompletedBytes = completedBytes
            emit(curCompletedFiles, curCompletedBytes, item.displayName, nil)

            let uploadURL: URL
            let stagedFileName: String
            let uploadSize: Int64
            var stagedDate = item.sourceDate

            if let preStaged = preStagedEllesmere[idx] {
                switch preStaged {
                case .identical(let keys):
                    preservedKeys = keys
                    skippedMatchingEllesmere = true
                    completedFiles += 1
                    completedBytes += item.size
                    emit(completedFiles, completedBytes, nil, nil)
                    idx += 1
                    continue
                case .staged(let url, let fileName, let size, let keys):
                    preservedKeys = keys
                    uploadURL = url
                    stagedFileName = fileName
                    uploadSize = size
                }
            } else {
                // Open source via verified directory descriptors and stage a private 0600 copy so devicectl
                // and any retry attempts never reopen the mutable original path.
                let opened: (fd: Int32, size: Int64, date: Date)
                do {
                    guard let found = try openAnchoredRegularFile(root: item.sourceRoot,
                                                                  components: item.sourceRelativeComponents,
                                                                  displayPath: item.displayName) else {
                        throw SyncError.invalidSource(message: "Source file disappeared before it could be copied (\(sanitizePathForLog(item.displayName, redacting: redacted))).")
                    }
                    opened = found
                } catch let e as CancellationError {
                    throw e
                } catch let e as SyncError where {
                    if case .symlinkRefused = e { return true }
                    if case .unsupportedFileType = e { return true }
                    return false
                }() {
                    throw e
                } catch {
                    throw PartialFailure(operation: "Syncing addons and profiles",
                                         failedLabel: item.displayName,
                                         failedSide: .target,
                                         underlying: error,
                                         completedFiles: completedFiles, totalFiles: totalFiles,
                                         completedBytes: completedBytes, totalBytes: totalBytes,
                                         redactedAccounts: redacted)
                }
                let fileName = "upload-\(UUID().uuidString)"
                do {
                    defer { close(opened.fd) }
                    uploadSize = try copyDescriptorToNewFile(srcFd: opened.fd, stagingDirFd: stagingFd,
                                                             fileName: fileName, modificationDate: opened.date)
                    stagedDate = opened.date
                    stagedFileName = fileName
                    uploadURL = staging.appending(path: fileName)
                } catch let e as CancellationError {
                    throw e
                } catch {
                    throw PartialFailure(operation: "Syncing addons and profiles",
                                         failedLabel: item.displayName,
                                         failedSide: .target,
                                         underlying: error,
                                         completedFiles: completedFiles, totalFiles: totalFiles,
                                         completedBytes: completedBytes, totalBytes: totalBytes,
                                         redactedAccounts: redacted)
                }
            }

            let isAddon = addonName(of: item) != nil
            if isAddon && journalStore != nil {
                journal.dirty.insert(item.destination)
                persistJournal()
            }

            defer { _ = unlinkat(stagingFd, stagedFileName, 0) }
            do {
                if item.looksSent && uploadSize > 0 {
                    let emptyName = "empty-\(UUID().uuidString)"
                    let emptyURL = staging.appending(path: emptyName)
                    try writeBytesToNewFile(Data(), stagingDirFd: stagingFd, fileName: emptyName, modificationDate: Date())
                    defer { _ = unlinkat(stagingFd, emptyName, 0) }
                    try await copyFile(emptyURL, item.destination) { event in
                        let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                        emit(curCompletedFiles, curCompletedBytes, item.displayName, activeRetry)
                    }
                }
                try await copyFile(uploadURL, item.destination) { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(curCompletedFiles, curCompletedBytes, item.displayName, activeRetry)
                }
            } catch let e as CancellationError {
                throw e
            } catch {
                throw PartialFailure(operation: "Syncing addons and profiles",
                                     failedLabel: item.displayName,
                                     failedSide: .target,
                                     underlying: error,
                                     completedFiles: completedFiles, totalFiles: totalFiles,
                                     completedBytes: completedBytes, totalBytes: totalBytes,
                                     redactedAccounts: redacted)
            }

            try Task.checkCancellation()
            if isAddon {
                sentFirstAddon = true
                presentOnDevice[item.destination] = (uploadSize, stagedDate)
                if journal.dirty.remove(item.destination) != nil {
                    persistJournal()
                }
            }
            copiedFiles += 1
            copiedBytes += uploadSize
            completedFiles += 1
            completedBytes += item.size
            emit(completedFiles, completedBytes, nil, nil)
            idx += 1
        }

        // At the end of a finished sync, clear batchDroppedBefore and prune any stale dirty entries for
        // this flavor that are no longer in the plan's source or on the device (e.g. a deleted addon).
        if journalStore != nil {
            var changed = false
            if journal.batchDroppedBefore {
                journal.batchDroppedBefore = false
                changed = true
            }
            if plan.includedAddons {
                let before = journal.dirty.count
                journal.dirty = journal.dirty.filter { !$0.hasPrefix(addonsPrefix) }
                if journal.dirty.count != before { changed = true }
            }
            if changed { persistJournal() }
        }

        return PushResult(
            copiedFiles: copiedFiles,
            copiedBytes: copiedBytes,
            skippedUnchangedAddons: plan.skippedUnchangedAddons,
            skippedUnchangedSavedVariables: plan.skippedUnchangedSavedVariables,
            skippedMatchingEllesmereUI: skippedMatchingEllesmere,
            preservedEllesmereScaleKeys: preservedKeys,
            skippedProtectedAddons: plan.skippedProtectedAddons,
            changedAddonNames: plan.changedAddonNames,
            duration: max(0, ProcessInfo.processInfo.systemUptime - started))
    }

    /// Pulls `WTF/Account/<acct>/SavedVariables/*.lua` from a paired device into a `0700` payload directory
    /// nested inside a companion-owned `0700` container in `backupParent`, then publishes the payload
    /// atomically under a unique timestamped name via
    /// `renameatx_np(containerFd, "payload", parentFd, candidate, RENAME_EXCL)` with `(st_dev, st_ino)`
    /// verification only after every file succeeds (leaving zero partial or mixed snapshot folders on error
    /// or cancellation, never re-resolving staging by name in `parentFd`, and never embedding the WoW
    /// account ID in paths or logs).
    static func executePullSnapshot(
        flavor: Flavor,
        sourceDeviceName: String,
        backupParent: URL,
        timestamp: Date = Date(),
        deviceFiles: [String: (size: Int64, date: Date)],
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        fetchFile: (_ devicePath: String, _ localDestination: URL,
                    _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> SnapshotResult {
        let started = ProcessInfo.processInfo.systemUptime
        let parent = backupParent.standardizedFileURL
        let safeParentLabel = safeDisplayName(for: parent)
        // Validate existing ancestors / parent BEFORE checking device files, without creating missing dirs yet.
        try verifyDirectoryOrFuturePath(parent, displayPath: safeParentLabel)

        let onDevice = normalizeDeviceDocuments(deviceFiles)
        guard let sourceAccount = resolveDeviceAccount(in: onDevice, flavor: flavor, preferredSourceAccount: nil) else {
            throw SyncError.noSavedVariablesOnDevice(deviceName: sourceDeviceName, flavor: flavor.name)
        }
        let svEntries = try collectDeviceSavedVariables(in: onDevice, flavor: flavor, account: sourceAccount)
        guard !svEntries.isEmpty else {
            throw SyncError.noSavedVariablesOnDevice(deviceName: sourceDeviceName, flavor: flavor.name)
        }

        let parentFd = try createVerifiedDirectory(parent, displayPath: safeParentLabel)
        defer { close(parentFd) }

        // Create a companion-owned 0700 outer container inside `parentFd`, then a 0700 `payload` directory
        // inside `containerFd`. Both writes and atomic publication operate through the open `containerFd`
        // and `stagingFd` descriptors with (st_dev, st_ino) identity verification, never re-resolving a
        // staging name inside `parentFd`.
        let containerName = ".sp-stage-\(UUID().uuidString)"
        let payloadName = "payload"
        guard mkdirat(parentFd, containerName, 0o700) == 0 else { throw posixError(errno) }
        guard let containerFd = try openChildDirectory(in: parentFd, name: containerName, displayPath: "snapshot staging") else {
            _ = unlinkat(parentFd, containerName, AT_REMOVEDIR)
            throw SyncError.invalidSource(message: "Couldn't open snapshot staging container.")
        }
        var containerStat = stat()
        guard fstat(containerFd, &containerStat) == 0 else {
            let err = errno
            close(containerFd)
            _ = unlinkat(parentFd, containerName, AT_REMOVEDIR)
            throw posixError(err)
        }
        var published = false
        var stagingFd: Int32 = -1
        defer {
            if stagingFd >= 0 {
                if !published {
                    if let entries = try? listDirectoryNames(in: stagingFd) {
                        for entry in entries { _ = unlinkat(stagingFd, entry, 0) }
                    }
                    _ = unlinkat(containerFd, payloadName, AT_REMOVEDIR)
                }
                close(stagingFd)
            }
            close(containerFd)
            // Remove the empty outer container from `parentFd` only if it still refers to our exact inode.
            var curStat = stat()
            if fstatat(parentFd, containerName, &curStat, AT_SYMLINK_NOFOLLOW) == 0,
               curStat.st_dev == containerStat.st_dev,
               curStat.st_ino == containerStat.st_ino {
                _ = unlinkat(parentFd, containerName, AT_REMOVEDIR)
            }
        }

        guard mkdirat(containerFd, payloadName, 0o700) == 0 else { throw posixError(errno) }
        guard let openedPayloadFd = try openChildDirectory(in: containerFd, name: payloadName, displayPath: "snapshot staging") else {
            _ = unlinkat(containerFd, payloadName, AT_REMOVEDIR)
            throw SyncError.invalidSource(message: "Couldn't open snapshot staging directory.")
        }
        stagingFd = openedPayloadFd
        var stagingStat = stat()
        guard fstat(stagingFd, &stagingStat) == 0 else { throw posixError(errno) }

        let fetchScratch = try makePrivateStagingDirectory(prefix: "sp-addonsync-pull")
        defer { try? FileManager.default.removeItem(at: fetchScratch) }

        let totalFiles = svEntries.count
        let totalBytes = svEntries.reduce(Int64(0)) { $0 + $1.size }
        var completedFiles = 0
        var completedBytes: Int64 = 0
        let seq = Locked(0)
        let emit: @Sendable (Int, Int64, String?, Device.DropEvent?) -> Void = { files, bytes, label, retry in
            let next = seq.withLock { $0 += 1; return $0 }
            onProgress?(Progress(sequence: next, completedFiles: files, totalFiles: totalFiles,
                                 completedBytes: bytes, totalBytes: totalBytes,
                                 currentLabel: label, retrying: retry))
        }

        emit(0, 0, svEntries.first.map { "SavedVariables/\($0.fileName)" }, nil)

        for entry in svEntries {
            try Task.checkCancellation()
            let label = "SavedVariables/\(entry.fileName)"
            let curFiles = completedFiles, curBytes = completedBytes
            emit(curFiles, curBytes, label, nil)

            let scratchFileName = "pull-\(UUID().uuidString).lua"
            let scratchFile = fetchScratch.appending(path: scratchFileName)
            defer { try? FileManager.default.removeItem(at: scratchFile) }
            do {
                try await fetchFile(entry.devicePath, scratchFile) { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(curFiles, curBytes, label, activeRetry)
                }
                try Task.checkCancellation()
                guard let opened = try openAnchoredRegularFile(root: fetchScratch,
                                                               components: [scratchFileName],
                                                               displayPath: label) else {
                    throw SyncError.invalidSource(message: "Fetched file was missing in staging (\(label)).")
                }
                defer { close(opened.fd) }
                do {
                    _ = try copyDescriptorToNewFile(srcFd: opened.fd, stagingDirFd: stagingFd,
                                                    fileName: entry.fileName, modificationDate: entry.date)
                } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EEXIST) {
                    throw SyncError.invalidSource(message: "Two SavedVariables files differ only in capitalization (\(entry.fileName)) and can't both be saved on a case-insensitive Mac volume.")
                }
            } catch let e as CancellationError {
                throw e
            } catch {
                throw PartialFailure(operation: "Pulling SavedVariables snapshot",
                                     failedLabel: label,
                                     failedSide: .source,
                                     underlying: error,
                                     completedFiles: completedFiles, totalFiles: totalFiles,
                                     completedBytes: completedBytes, totalBytes: totalBytes,
                                     redactedAccounts: [sourceAccount],
                                     isAtomicRollback: true)
            }
            try Task.checkCancellation()
            completedFiles += 1
            completedBytes += entry.size
            emit(completedFiles, completedBytes, nil, nil)
        }

        try Task.checkCancellation()

        // Verify `payload` inside our private `containerFd` is still our exact staging inode before publishing.
        var preStat = stat()
        guard fstatat(containerFd, payloadName, &preStat, AT_SYMLINK_NOFOLLOW) == 0,
              preStat.st_dev == stagingStat.st_dev,
              preStat.st_ino == stagingStat.st_ino else {
            throw SyncError.invalidSource(message: "Snapshot staging directory changed unexpectedly before publication.")
        }

        // Atomically publish `payload` from `containerFd` into `parentFd` under a unique timestamped name
        // (never overwriting an existing folder or symlink, never mixing same-second snapshots, and never
        // re-resolving a staging name in `parentFd`).
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        let baseName = "SavedVariables-\(flavor.rawValue)-\(fmt.string(from: timestamp))"
        var finalName: String?
        for suffix in 1...999 {
            let candidate = suffix == 1 ? baseName : "\(baseName)-\(suffix)"
            if renameatx_np(containerFd, payloadName, parentFd, candidate, UInt32(RENAME_EXCL)) == 0 {
                // Mark published immediately once the rename succeeds so `defer` never empties a
                // published directory through `stagingFd` if the sanity check below fails.
                published = true
                var pubStat = stat()
                guard fstatat(parentFd, candidate, &pubStat, AT_SYMLINK_NOFOLLOW) == 0,
                      pubStat.st_dev == stagingStat.st_dev,
                      pubStat.st_ino == stagingStat.st_ino else {
                    throw SyncError.invalidSource(message: "Published snapshot didn't match the staged directory.")
                }
                finalName = candidate
                break
            }
            if errno != EEXIST {
                throw posixError(errno)
            }
        }
        guard let finalName else {
            throw SyncError.invalidSource(message: "Couldn't pick a unique snapshot folder name in \(safeParentLabel).")
        }

        return SnapshotResult(
            snapshotDirectory: parent.appending(path: finalName, directoryHint: .isDirectory),
            pulledFiles: completedFiles,
            pulledBytes: completedBytes,
            duration: max(0, ProcessInfo.processInfo.systemUptime - started))
    }

    /// Executes a planned cross-device SavedVariables mirror through a private `0700` staging directory,
    /// optionally preserving `EllesmereUIDB.ppUIScale` / `ppUIScaleAuto` on the target device.
    ///
    /// Any `EllesmereUI.lua` item with `preserveScale` enabled is fetched from both devices and merged
    /// **before** uploading any file, so a merge failure aborts with zero writes to the target device.
    static func executeCrossDeviceMirror(
        plan: MirrorPlan,
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        fetchFromSource: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        fetchFromTarget: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        copyToTarget: (_ localSource: URL, _ deviceDestination: String,
                       _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> MirrorResult {
        let started = ProcessInfo.processInfo.systemUptime
        guard !plan.items.isEmpty else {
            return MirrorResult(copiedFiles: 0, copiedBytes: 0, skippedUnchangedFiles: plan.skippedUnchangedFiles,
                                skippedMatchingEllesmereUI: false, replacedNewerFiles: 0,
                                preservedEllesmereScaleKeys: [],
                                duration: max(0, ProcessInfo.processInfo.systemUptime - started))
        }

        let staging = try makePrivateStagingDirectory(prefix: "sp-addonsync-mirror")
        guard let stagingFd = try openVerifiedDirectory(staging, displayPath: "staging") else {
            throw SyncError.invalidSource(message: "Couldn't open private staging directory.")
        }
        defer {
            close(stagingFd)
            try? FileManager.default.removeItem(at: staging)
        }

        let totalFiles = plan.items.count
        let totalBytes = plan.totalBytes
        let redacted = plan.redactedAccounts
        var completedFiles = 0
        var completedBytes: Int64 = 0
        var copiedFiles = 0
        var copiedBytes: Int64 = 0
        var replacedNewerFiles = 0
        var skippedMatchingEllesmere = false
        var preservedKeys: [String] = []
        let seq = Locked(0)
        let emit: @Sendable (Int, Int64, String?, Device.DropEvent?) -> Void = { files, bytes, label, retry in
            let next = seq.withLock { $0 += 1; return $0 }
            onProgress?(Progress(sequence: next, completedFiles: files, totalFiles: totalFiles,
                                 completedBytes: bytes, totalBytes: totalBytes,
                                 currentLabel: label, retrying: retry))
        }

        // Pre-fetch and pre-stage any EllesmereUI.lua scale merge BEFORE writing any file to the target device.
        var preStagedEllesmere: [Int: StagedEllesmereUI] = [:]
        var preStagedNamesToClean: [String] = []
        defer {
            for name in preStagedNamesToClean { _ = unlinkat(stagingFd, name, 0) }
        }
        for (idx, item) in plan.items.enumerated() where item.preserveScale {
            try Task.checkCancellation()
            let label = "SavedVariables/\(item.fileName)"
            emit(0, 0, label, nil)

            let pulledName = "src-\(UUID().uuidString).lua"
            let pulledURL = staging.appending(path: pulledName)
            defer { _ = unlinkat(stagingFd, pulledName, 0) }
            let pulledData: Data
            do {
                try await fetchFromSource(item.sourcePath, pulledURL) { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(0, 0, label, activeRetry)
                }
                try Task.checkCancellation()
                guard let opened = try openAnchoredRegularFile(root: staging, components: [pulledName], displayPath: label) else {
                    throw SyncError.invalidSource(message: "Pulled file was missing in staging (\(label)).")
                }
                defer { close(opened.fd) }
                pulledData = try readAllBytes(from: opened.fd)
            } catch let e as CancellationError {
                throw e
            } catch {
                throw PartialFailure(operation: "Mirroring SavedVariables",
                                     failedLabel: label,
                                     failedSide: .source,
                                     underlying: error,
                                     completedFiles: 0, totalFiles: totalFiles,
                                     completedBytes: 0, totalBytes: totalBytes,
                                     redactedAccounts: redacted)
            }

            let dstExistingName = "dst-\(UUID().uuidString).lua"
            let dstExistingURL = staging.appending(path: dstExistingName)
            defer { _ = unlinkat(stagingFd, dstExistingName, 0) }
            do {
                try await fetchFromTarget(item.targetPath, dstExistingURL) { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(0, 0, label, activeRetry)
                }
                try Task.checkCancellation()
                guard let openedDst = try openAnchoredRegularFile(root: staging, components: [dstExistingName], displayPath: label) else {
                    throw SyncError.invalidSource(message: "Fetched destination file was missing in staging (\(label)).")
                }
                let dstData: Data
                do {
                    dstData = try readAllBytes(from: openedDst.fd)
                    close(openedDst.fd)
                } catch {
                    close(openedDst.fd)
                    throw error
                }
                let staged = try stageMergedEllesmereUI(
                    sourceData: pulledData,
                    destinationData: dstData,
                    destinationDate: item.targetDate,
                    stagingDirectory: staging,
                    stagingDirFd: stagingFd)
                if case .staged(_, let fileName, _, _) = staged {
                    preStagedNamesToClean.append(fileName)
                }
                preStagedEllesmere[idx] = staged
            } catch let e as CancellationError {
                throw e
            } catch {
                throw PartialFailure(operation: "Mirroring SavedVariables",
                                     failedLabel: label,
                                     failedSide: .target,
                                     underlying: error,
                                     completedFiles: 0, totalFiles: totalFiles,
                                     completedBytes: 0, totalBytes: totalBytes,
                                     redactedAccounts: redacted)
            }
        }

        for (idx, item) in plan.items.enumerated() {
            try Task.checkCancellation()
            let label = "SavedVariables/\(item.fileName)"
            let curFiles = completedFiles, curBytes = completedBytes
            emit(curFiles, curBytes, label, nil)

            let uploadURL: URL
            let uploadSize: Int64
            let tempNameToRemove: String

            if let preStaged = preStagedEllesmere[idx] {
                switch preStaged {
                case .identical(let keys):
                    preservedKeys = keys
                    skippedMatchingEllesmere = true
                    completedFiles += 1
                    completedBytes += item.size
                    emit(completedFiles, completedBytes, nil, nil)
                    continue
                case .staged(let url, let fileName, let size, let keys):
                    preservedKeys = keys
                    uploadURL = url
                    uploadSize = size
                    tempNameToRemove = fileName
                }
            } else {
                let pulledName = "src-\(UUID().uuidString).lua"
                let pulledURL = staging.appending(path: pulledName)
                do {
                    try await fetchFromSource(item.sourcePath, pulledURL) { event in
                        let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                        emit(curFiles, curBytes, label, activeRetry)
                    }
                    try Task.checkCancellation()
                    guard let opened = try openAnchoredRegularFile(root: staging, components: [pulledName], displayPath: label) else {
                        throw SyncError.invalidSource(message: "Pulled file was missing in staging (\(label)).")
                    }
                    defer { close(opened.fd) }
                    uploadSize = opened.size
                    // Preserve the source device's mtime on the open descriptor so repeat mirrors
                    // delta-skip unchanged files; fail loudly if stamping fails.
                    try setModificationDate(item.sourceDate, onFd: opened.fd)
                } catch let e as CancellationError {
                    _ = unlinkat(stagingFd, pulledName, 0)
                    throw e
                } catch {
                    _ = unlinkat(stagingFd, pulledName, 0)
                    throw PartialFailure(operation: "Mirroring SavedVariables",
                                         failedLabel: label,
                                         failedSide: .source,
                                         underlying: error,
                                         completedFiles: completedFiles, totalFiles: totalFiles,
                                         completedBytes: completedBytes, totalBytes: totalBytes,
                                         redactedAccounts: redacted)
                }
                uploadURL = pulledURL
                tempNameToRemove = pulledName
            }

            defer { _ = unlinkat(stagingFd, tempNameToRemove, 0) }
            do {
                try await copyToTarget(uploadURL, item.targetPath) { event in
                    let activeRetry: Device.DropEvent? = if case .retrying = event.phase { event } else { nil }
                    emit(curFiles, curBytes, label, activeRetry)
                }
            } catch let e as CancellationError {
                throw e
            } catch {
                throw PartialFailure(operation: "Mirroring SavedVariables",
                                     failedLabel: label,
                                     failedSide: .target,
                                     underlying: error,
                                     completedFiles: completedFiles, totalFiles: totalFiles,
                                     completedBytes: completedBytes, totalBytes: totalBytes,
                                     redactedAccounts: redacted)
            }

            try Task.checkCancellation()
            copiedFiles += 1
            copiedBytes += uploadSize
            if item.isNewerOnDestination { replacedNewerFiles += 1 }
            completedFiles += 1
            completedBytes += item.size
            emit(completedFiles, completedBytes, nil, nil)
        }

        return MirrorResult(
            copiedFiles: copiedFiles,
            copiedBytes: copiedBytes,
            skippedUnchangedFiles: plan.skippedUnchangedFiles,
            skippedMatchingEllesmereUI: skippedMatchingEllesmere,
            replacedNewerFiles: replacedNewerFiles,
            preservedEllesmereScaleKeys: preservedKeys,
            duration: max(0, ProcessInfo.processInfo.systemUptime - started))
    }

    /// Convenience wrapper that plans and executes a cross-device mirror in one call.
    static func executeCrossDeviceMirror(
        flavor: Flavor,
        sourceDeviceName: String,
        keepDestinationUIScale: Bool,
        sourceDeviceFiles: [String: (size: Int64, date: Date)],
        targetDeviceFiles: [String: (size: Int64, date: Date)],
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        fetchFromSource: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        fetchFromTarget: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        copyToTarget: (_ localSource: URL, _ deviceDestination: String,
                       _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> MirrorResult {
        let plan = try planCrossDeviceMirror(
            flavor: flavor,
            sourceDeviceName: sourceDeviceName,
            keepDestinationUIScale: keepDestinationUIScale,
            sourceDeviceFiles: sourceDeviceFiles,
            targetDeviceFiles: targetDeviceFiles)
        return try await executeCrossDeviceMirror(
            plan: plan,
            onProgress: onProgress,
            fetchFromSource: fetchFromSource,
            fetchFromTarget: fetchFromTarget,
            copyToTarget: copyToTarget)
    }

    // MARK: - End-to-End Sync Workflows (Plan -> Wait -> Post-Exit Replan -> Execute)

    enum PushWorkflowOutcome: Equatable, Sendable {
        case upToDate(Plan)
        case synced(Plan, PushResult)
    }

    enum MirrorWorkflowOutcome: Equatable, Sendable {
        case upToDate(MirrorPlan)
        case mirrored(MirrorPlan, MirrorResult)
    }

    /// Read-only check used before waiting for Slashplayed to close: when every planned push item is a
    /// scale-preserved `EllesmereUI.lua` (common on repeat syncs because merged uploads carry a bumped
    /// mtime), fetches and compares the merged bytes without writing anything. Returns the preserved keys
    /// when the merged bytes already match the destination (so no wait or write is needed), or `nil` when
    /// an upload is actually required.
    private static func checkOnlyEllesmereMatchesPush(
        plan: Plan,
        fetchFile: (_ devicePath: String, _ localDestination: URL,
                    _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> [String]? {
        guard !plan.copies.isEmpty, plan.copies.allSatisfy(\.preserveEllesmereScale) else { return nil }
        let staging = try makePrivateStagingDirectory(prefix: "sp-addonsync-check")
        guard let stagingFd = try openVerifiedDirectory(staging, displayPath: "staging") else {
            throw SyncError.invalidSource(message: "Couldn't open private staging directory.")
        }
        defer {
            close(stagingFd)
            try? FileManager.default.removeItem(at: staging)
        }
        var preservedKeys: [String] = []
        for item in plan.copies {
            try Task.checkCancellation()
            let destCopyName = "check-dst-\(UUID().uuidString).lua"
            let destCopy = staging.appending(path: destCopyName)
            defer { _ = unlinkat(stagingFd, destCopyName, 0) }
            do {
                try await fetchFile(item.destination, destCopy) { _ in }
                try Task.checkCancellation()
                guard let openedDest = try openAnchoredRegularFile(root: staging, components: [destCopyName], displayPath: item.displayName) else {
                    throw SyncError.invalidSource(message: "Fetched destination file was missing in staging (\(item.displayName)).")
                }
                let destData: Data
                do { destData = try readAllBytes(from: openedDest.fd); close(openedDest.fd) } catch { close(openedDest.fd); throw error }
                guard let openedSrc = try openAnchoredRegularFile(root: item.sourceRoot, components: item.sourceRelativeComponents, displayPath: item.displayName) else {
                    throw SyncError.invalidSource(message: "Source file disappeared before it could be checked (\(sanitizePathForLog(item.displayName, redacting: plan.redactedAccounts))).")
                }
                let srcData: Data
                do { srcData = try readAllBytes(from: openedSrc.fd); close(openedSrc.fd) } catch { close(openedSrc.fd); throw error }
                guard let sourceText = String(validating: srcData, as: UTF8.self) else {
                    throw SyncError.uiScalePreservationFailed(reason: "incoming EllesmereUI.lua isn't valid UTF-8")
                }
                guard let destText = String(validating: destData, as: UTF8.self) else {
                    throw SyncError.uiScalePreservationFailed(reason: "destination EllesmereUI.lua isn't valid UTF-8")
                }
                let merged = preserveEllesmereUIScale(source: sourceText, destination: destText)
                if case .unparseable(let reason) = merged.status {
                    throw SyncError.uiScalePreservationFailed(reason: reason)
                }
                guard Data(merged.text.utf8) == destData else { return nil }
                preservedKeys = merged.preservedKeys
            } catch let e as CancellationError {
                throw e
            } catch let e as SyncError where {
                if case .symlinkRefused = e { return true }
                if case .unsupportedFileType = e { return true }
                return false
            }() {
                throw e
            } catch {
                throw PartialFailure(operation: "Syncing addons and profiles",
                                     failedLabel: item.displayName,
                                     failedSide: .target,
                                     underlying: error,
                                     completedFiles: 0, totalFiles: plan.copies.count,
                                     completedBytes: 0, totalBytes: plan.totalBytes,
                                     redactedAccounts: plan.redactedAccounts)
            }
        }
        return preservedKeys
    }

    /// Read-only mirror counterpart of `checkOnlyEllesmereMatchesPush`: avoids prompting the player to close
    /// Slashplayed when a repeat mirror has only `EllesmereUI.lua` and merged bytes already match target.
    private static func checkOnlyEllesmereMatchesMirror(
        plan: MirrorPlan,
        fetchFromSource: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        fetchFromTarget: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> [String]? {
        guard !plan.items.isEmpty, plan.items.allSatisfy(\.preserveScale) else { return nil }
        let staging = try makePrivateStagingDirectory(prefix: "sp-addonsync-mcheck")
        guard let stagingFd = try openVerifiedDirectory(staging, displayPath: "staging") else {
            throw SyncError.invalidSource(message: "Couldn't open private staging directory.")
        }
        defer {
            close(stagingFd)
            try? FileManager.default.removeItem(at: staging)
        }
        var preservedKeys: [String] = []
        for item in plan.items {
            try Task.checkCancellation()
            let label = "SavedVariables/\(item.fileName)"
            let srcName = "check-src-\(UUID().uuidString).lua"
            let srcURL = staging.appending(path: srcName)
            defer { _ = unlinkat(stagingFd, srcName, 0) }
            let srcData: Data
            do {
                try await fetchFromSource(item.sourcePath, srcURL) { _ in }
                try Task.checkCancellation()
                guard let openedSrc = try openAnchoredRegularFile(root: staging, components: [srcName], displayPath: label) else {
                    throw SyncError.invalidSource(message: "Pulled file was missing in staging (\(label)).")
                }
                defer { close(openedSrc.fd) }
                srcData = try readAllBytes(from: openedSrc.fd)
            } catch let e as CancellationError {
                throw e
            } catch {
                throw PartialFailure(operation: "Mirroring SavedVariables",
                                     failedLabel: label,
                                     failedSide: .source,
                                     underlying: error,
                                     completedFiles: 0, totalFiles: plan.items.count,
                                     completedBytes: 0, totalBytes: plan.totalBytes,
                                     redactedAccounts: plan.redactedAccounts)
            }

            let dstName = "check-dst-\(UUID().uuidString).lua"
            let dstURL = staging.appending(path: dstName)
            defer { _ = unlinkat(stagingFd, dstName, 0) }
            do {
                try await fetchFromTarget(item.targetPath, dstURL) { _ in }
                try Task.checkCancellation()
                guard let openedDst = try openAnchoredRegularFile(root: staging, components: [dstName], displayPath: label) else {
                    throw SyncError.invalidSource(message: "Fetched destination file was missing in staging (\(label)).")
                }
                let dstData: Data
                do { dstData = try readAllBytes(from: openedDst.fd); close(openedDst.fd) } catch { close(openedDst.fd); throw error }
                guard let sourceText = String(validating: srcData, as: UTF8.self) else {
                    throw SyncError.uiScalePreservationFailed(reason: "incoming EllesmereUI.lua isn't valid UTF-8")
                }
                guard let destText = String(validating: dstData, as: UTF8.self) else {
                    throw SyncError.uiScalePreservationFailed(reason: "destination EllesmereUI.lua isn't valid UTF-8")
                }
                let merged = preserveEllesmereUIScale(source: sourceText, destination: destText)
                if case .unparseable(let reason) = merged.status {
                    throw SyncError.uiScalePreservationFailed(reason: reason)
                }
                guard Data(merged.text.utf8) == dstData else { return nil }
                preservedKeys = merged.preservedKeys
            } catch let e as CancellationError {
                throw e
            } catch {
                throw PartialFailure(operation: "Mirroring SavedVariables",
                                     failedLabel: label,
                                     failedSide: .target,
                                     underlying: error,
                                     completedFiles: 0, totalFiles: plan.items.count,
                                     completedBytes: 0, totalBytes: plan.totalBytes,
                                     redactedAccounts: plan.redactedAccounts)
            }
        }
        return preservedKeys
    }

    /// Runs the complete Mac → Device workflow: lists target files, plans, skips waiting if the only
    /// remaining item is a scale-preserved `EllesmereUI.lua` whose merged bytes already match the device,
    /// checks free space, waits for a running Slashplayed app to close (never disturbing it for a no-op
    /// sync), refreshes the target listing and replans if Slashplayed was running and just closed (capturing
    /// any SavedVariables or account created on exit, including a first-time `EllesmereUI.lua`), and
    /// executes the push.
    static func runPushWorkflow(
        targetDeviceName: String,
        pollInterval: Duration = .seconds(2),
        journalStore: AddonJournal.Store? = nil,
        listTargetFiles: () async throws -> [String: (size: Int64, date: Date)],
        makePlan: ([String: (size: Int64, date: Date)]) async throws -> Plan,
        onPlanned: (Plan, _ replanned: Bool) async -> Void = { _, _ in },
        checkFreeSpace: (Plan) async throws -> Void = { _ in },
        clientPID: () async throws -> Int?,
        onWaitingForClient: @Sendable (Int) async -> Void = { _ in },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onTransferStart: () async -> Void = {},
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        copyFolder: (@Sendable (_ localDirectory: URL, _ deviceDestination: String,
                                _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void)? = nil,
        listFolder: (@Sendable (_ deviceSubdirectory: String,
                                _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> [String: (size: Int64, date: Date)])? = nil,
        copyToTemporary: (@Sendable (_ localDirectory: URL, _ destination: String, _ domainID: String,
                                     _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void)? = nil,
        listTemporary: (@Sendable (_ subdirectory: String, _ domainID: String,
                                   _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> [String: (size: Int64, date: Date)])? = nil,
        fetchFile: (_ devicePath: String, _ localDestination: URL,
                    _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        copyFile: (_ localSource: URL, _ deviceDestination: String,
                   _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> PushWorkflowOutcome {
        func pruneStaleJournalOnUpToDate(_ upToDatePlan: Plan) {
            guard let journalStore, upToDatePlan.includedAddons else { return }
            let prefix = "Documents/\(upToDatePlan.flavor.folder)/Interface/AddOns/"
            var journal = journalStore.load()
            let before = journal.dirty.count
            journal.dirty = journal.dirty.filter { !$0.hasPrefix(prefix) }
            if journal.dirty.count != before || journal.batchDroppedBefore {
                journal.batchDroppedBefore = false
                journalStore.save(journal)
            }
        }

        var latestTargetFiles = try await listTargetFiles()
        var plan = try await makePlan(latestTargetFiles)
        await onPlanned(plan, false)
        guard !plan.copies.isEmpty else {
            pruneStaleJournalOnUpToDate(plan)
            return .upToDate(plan)
        }

        if let preservedKeys = try await checkOnlyEllesmereMatchesPush(plan: plan, fetchFile: fetchFile) {
            return .synced(plan, PushResult(
                copiedFiles: 0, copiedBytes: 0,
                skippedUnchangedAddons: plan.skippedUnchangedAddons,
                skippedUnchangedSavedVariables: plan.skippedUnchangedSavedVariables,
                skippedMatchingEllesmereUI: true,
                preservedEllesmereScaleKeys: preservedKeys,
                skippedProtectedAddons: plan.skippedProtectedAddons,
                changedAddonNames: plan.changedAddonNames,
                duration: 0))
        }

        try await checkFreeSpace(plan)
        let didWait = try await waitUntilClientStopped(
            deviceName: targetDeviceName,
            pollInterval: pollInterval,
            clientPID: clientPID,
            onWaiting: onWaitingForClient,
            sleep: sleep)
        if didWait {
            // WoW may have flushed SavedVariables (including a first-time EllesmereUI.lua or account folder)
            // before Slashplayed closed; refresh the destination listing and replan against the latest state.
            latestTargetFiles = try await listTargetFiles()
            plan = try await makePlan(latestTargetFiles)
            await onPlanned(plan, true)
            guard !plan.copies.isEmpty else {
                pruneStaleJournalOnUpToDate(plan)
                return .upToDate(plan)
            }
            try await checkFreeSpace(plan)
        }

        await onTransferStart()
        let batcher: AddonFolderBatcher? = if let copyFolder, let listFolder {
            AddonFolderBatcher(
                presentDeviceFiles: latestTargetFiles,
                journalStore: journalStore,
                copyFolder: copyFolder,
                listFolder: listFolder,
                copyToTemporary: copyToTemporary,
                listTemporary: listTemporary)
        } else {
            nil
        }
        let result = try await executePush(
            plan: plan,
            onProgress: onProgress,
            folderBatcher: batcher,
            fetchFile: fetchFile,
            copyFile: copyFile)
        return .synced(plan, result)
    }

    /// Runs the complete Device → Device SavedVariables mirror workflow: lists both devices, plans, skips
    /// waiting if the only remaining item is a scale-preserved `EllesmereUI.lua` whose merged bytes already
    /// match target, checks free space, waits for a running Slashplayed app on the target device to close
    /// (never disturbing it for a no-op mirror), refreshes the target listing and replans if Slashplayed was
    /// running and just closed, and executes the mirror.
    static func runMirrorWorkflow(
        flavor: Flavor,
        sourceDeviceName: String,
        targetDeviceName: String,
        keepDestinationUIScale: Bool,
        pollInterval: Duration = .seconds(2),
        listSourceFiles: () async throws -> [String: (size: Int64, date: Date)],
        listTargetFiles: () async throws -> [String: (size: Int64, date: Date)],
        onPlanned: (MirrorPlan, _ replanned: Bool) async -> Void = { _, _ in },
        checkFreeSpace: (MirrorPlan) async throws -> Void = { _ in },
        clientPID: () async throws -> Int?,
        onWaitingForClient: @Sendable (Int) async -> Void = { _ in },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onTransferStart: () async -> Void = {},
        onProgress: (@Sendable (Progress) -> Void)? = nil,
        fetchFromSource: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        fetchFromTarget: (_ devicePath: String, _ localDestination: URL,
                          _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void,
        copyToTarget: (_ localSource: URL, _ deviceDestination: String,
                       _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void
    ) async throws -> MirrorWorkflowOutcome {
        let sourceFiles = try await listSourceFiles()
        let initialTargetFiles = try await listTargetFiles()
        var plan = try planCrossDeviceMirror(
            flavor: flavor,
            sourceDeviceName: sourceDeviceName,
            keepDestinationUIScale: keepDestinationUIScale,
            sourceDeviceFiles: sourceFiles,
            targetDeviceFiles: initialTargetFiles)
        await onPlanned(plan, false)
        guard !plan.items.isEmpty else { return .upToDate(plan) }

        if let preservedKeys = try await checkOnlyEllesmereMatchesMirror(
            plan: plan, fetchFromSource: fetchFromSource, fetchFromTarget: fetchFromTarget) {
            return .mirrored(plan, MirrorResult(
                copiedFiles: 0, copiedBytes: 0,
                skippedUnchangedFiles: plan.skippedUnchangedFiles,
                skippedMatchingEllesmereUI: true,
                replacedNewerFiles: 0,
                preservedEllesmereScaleKeys: preservedKeys,
                duration: 0))
        }

        try await checkFreeSpace(plan)
        let didWait = try await waitUntilClientStopped(
            deviceName: targetDeviceName,
            pollInterval: pollInterval,
            clientPID: clientPID,
            onWaiting: onWaitingForClient,
            sleep: sleep)
        if didWait {
            let refreshedTargetFiles = try await listTargetFiles()
            plan = try planCrossDeviceMirror(
                flavor: flavor,
                sourceDeviceName: sourceDeviceName,
                keepDestinationUIScale: keepDestinationUIScale,
                sourceDeviceFiles: sourceFiles,
                targetDeviceFiles: refreshedTargetFiles)
            await onPlanned(plan, true)
            guard !plan.items.isEmpty else { return .upToDate(plan) }
            try await checkFreeSpace(plan)
        }

        await onTransferStart()
        let result = try await executeCrossDeviceMirror(
            plan: plan,
            onProgress: onProgress,
            fetchFromSource: fetchFromSource,
            fetchFromTarget: fetchFromTarget,
            copyToTarget: copyToTarget)
        return .mirrored(plan, result)
    }

    private struct DeviceSavedVariablesEntry {
        var devicePath: String
        var fileName: String
        var size: Int64
        var date: Date
    }

    private static func findDeviceSavedVariablesFile(
        named fileName: String,
        in normalizedFiles: [String: (size: Int64, date: Date)],
        flavor: Flavor,
        account: String
    ) -> (path: String, info: (size: Int64, date: Date))? {
        let exact = "Documents/\(flavor.folder)/WTF/Account/\(account)/SavedVariables/\(fileName)"
        if let info = normalizedFiles[exact] {
            return (exact, info)
        }
        let acctPrefix = "Documents/\(flavor.folder)/WTF/Account/\(account)/"
        for (path, info) in normalizedFiles.sorted(by: { $0.key < $1.key }) where path.hasPrefix(acctPrefix) {
            let tail = String(path.dropFirst(acctPrefix.count))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2,
               parts[0].caseInsensitiveCompare("SavedVariables") == .orderedSame,
               parts[1].caseInsensitiveCompare(fileName) == .orderedSame {
                return (path, info)
            }
        }
        return nil
    }

    private static func collectDeviceSavedVariables(
        in normalizedFiles: [String: (size: Int64, date: Date)],
        flavor: Flavor,
        account: String
    ) throws -> [DeviceSavedVariablesEntry] {
        let acctPrefix = "Documents/\(flavor.folder)/WTF/Account/\(account)/"
        var out: [DeviceSavedVariablesEntry] = []
        for (path, info) in normalizedFiles.sorted(by: { $0.key < $1.key }) where path.hasPrefix(acctPrefix) {
            let tail = String(path.dropFirst(acctPrefix.count))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, parts[0].caseInsensitiveCompare("SavedVariables") == .orderedSame else { continue }
            try validateSafeRelativePath(path, displayPath: "Documents/\(flavor.folder)/WTF/Account/<account>/SavedVariables/\(parts.dropFirst().joined(separator: "/"))")
            guard parts.count == 2 else { continue }
            let fileName = parts[1]
            guard isSavedVariablesFile(fileName) else { continue }
            out.append(DeviceSavedVariablesEntry(devicePath: path, fileName: fileName, size: info.size, date: info.date))
        }
        return out
    }
}
