import AppKit
import SwiftUI

/// Sheet opened from `Device > Sync Addons & Profiles…`: lets players delta-sync AddOns and
/// SavedVariables from this Mac to a paired device, pull a local SavedVariables snapshot from a
/// device, or mirror SavedVariables between two paired devices with optional EllesmereUI scale
/// preservation.
struct AddonSyncSheet: View {
    let pipeline: Pipeline
    @Environment(\.dismiss) private var dismiss

    @State private var mode: AddonSync.Mode = .macToDevice
    @State private var flavor: Flavor = .classicEra
    @State private var targetDeviceUDID: String = ""
    @State private var sourceDeviceUDID: String = ""
    @State private var customSourceFolder: URL?
    @State private var customBackupFolder: URL?
    @State private var includeAddons = true
    @State private var includeSavedVariables = true
    @State private var keepDestinationUIScale = true

    private static var defaultBackupFolder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents", directoryHint: .isDirectory)
        return docs.appending(path: "Slashplayed Backups", directoryHint: .isDirectory)
    }

    private var effectiveSourceFolder: URL {
        customSourceFolder ?? Flavor.installRoot.appending(path: flavor.folder, directoryHint: .isDirectory)
    }

    private var effectiveBackupFolder: URL {
        customBackupFolder ?? Self.defaultBackupFolder
    }

    private var targetDevice: Device? {
        pipeline.devices.first { $0.udid == targetDeviceUDID }
    }

    private var sourceDevice: Device? {
        pipeline.devices.first { $0.udid == sourceDeviceUDID }
    }

    private var validationError: String? {
        if pipeline.devices.isEmpty {
            return "No device is paired with this Mac."
        }
        switch mode {
        case .macToDevice:
            guard let target = targetDevice else { return "Choose a target device." }
            if let reason = pipeline.unsupportedReason(target) { return reason }
            if !includeAddons && !includeSavedVariables {
                return "Turn on AddOns, SavedVariables / Profiles, or both."
            }
            if let custom = customSourceFolder,
               let detected = AddonSync.detectedFlavor(for: custom),
               detected != flavor {
                return AddonSync.SyncError.flavorMismatch(found: detected.name, selected: flavor.name).localizedDescription
            }
            return nil
        case .deviceToMac:
            guard sourceDevice != nil else { return "Choose a source device." }
            return nil
        case .deviceToDevice:
            guard pipeline.devices.count >= 2 else {
                return "Pair at least two devices with this Mac to mirror SavedVariables between them."
            }
            guard let source = sourceDevice, let target = targetDevice else {
                return "Choose both a source device and a destination device."
            }
            if source.udid == target.udid {
                return "Choose two different devices."
            }
            if let reason = pipeline.unsupportedReason(target) { return reason }
            return nil
        }
    }

    private var primaryButtonTitle: String {
        switch mode {
        case .macToDevice:
            if let target = targetDevice { return "Sync to \(target.name)" }
            return "Sync"
        case .deviceToMac:
            return "Pull Snapshot"
        case .deviceToDevice:
            if let target = targetDevice { return "Mirror to \(target.name)" }
            return "Mirror"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Sync Addons & Profiles")
                    .font(.title3.weight(.semibold))
                Picker("Mode", selection: $mode) {
                    ForEach(AddonSync.Mode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding([.top, .horizontal], 20)
            .padding(.bottom, 12)

            Divider()

            Form {
                Section {
                    Picker("Game", selection: $flavor) {
                        ForEach(Flavor.allCases) { f in
                            Text("\(f.name) (\(f.folder))").tag(f)
                        }
                    }
                    switch mode {
                    case .macToDevice:
                        devicePicker(label: "Target device", selection: $targetDeviceUDID, allowUnsupported: false)
                    case .deviceToMac:
                        devicePicker(label: "Source device", selection: $sourceDeviceUDID, allowUnsupported: true)
                    case .deviceToDevice:
                        devicePicker(label: "From device", selection: $sourceDeviceUDID, allowUnsupported: true)
                        devicePicker(label: "To device", selection: $targetDeviceUDID, allowUnsupported: false)
                    }
                }

                switch mode {
                case .macToDevice:
                    macToDeviceSections
                case .deviceToMac:
                    deviceToMacSection
                case .deviceToDevice:
                    deviceToDeviceSection
                }

                if let error = validationError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(width: 520)
            .frame(minHeight: 300, idealHeight: 420)

            Divider()

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(primaryButtonTitle) { startSync() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(validationError != nil || pipeline.isBusy)
            }
            .padding(16)
        }
        .onAppear {
            initializeSelections()
            Task {
                await pipeline.refreshDevices()
                reconcileDeviceSelections()
            }
        }
        .onChange(of: mode) {
            if mode == .deviceToDevice {
                ensureDistinctMirrorDevices()
            }
        }
        .onChange(of: sourceDeviceUDID) {
            if mode == .deviceToDevice && sourceDeviceUDID == targetDeviceUDID {
                if let other = pipeline.devices.first(where: { $0.udid != sourceDeviceUDID && pipeline.unsupportedReason($0) == nil })
                    ?? pipeline.devices.first(where: { $0.udid != sourceDeviceUDID }) {
                    targetDeviceUDID = other.udid
                }
            }
        }
        .onChange(of: targetDeviceUDID) {
            if mode == .deviceToDevice && sourceDeviceUDID == targetDeviceUDID {
                if let other = pipeline.devices.first(where: { $0.udid != targetDeviceUDID }) {
                    sourceDeviceUDID = other.udid
                }
            }
        }
    }

    @ViewBuilder
    private var macToDeviceSections: some View {
        Section {
            LabeledContent("Source folder") {
                HStack {
                    let displaySource = AddonSync.sanitizeFilesystemPath(effectiveSourceFolder.path)
                    Text(displaySource)
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .help(displaySource)
                    Button("Choose…", action: chooseSourceFolder)
                    if customSourceFolder != nil {
                        Button("Use Default") { customSourceFolder = nil }
                    }
                }
            }
        } footer: {
            caption("Defaults to this Mac's \(flavor.name) folder (\(flavor.folder)). You can also choose a World of Warcraft install folder, an AddOns folder, or a SavedVariables backup folder.")
        }

        Section("What to Sync") {
            Toggle("AddOns (Interface/AddOns)", isOn: $includeAddons)
            Toggle("SavedVariables / Profiles (WTF/Account/…/SavedVariables)", isOn: $includeSavedVariables)
            Toggle("Keep destination UI scale (EllesmereUI)", isOn: $keepDestinationUIScale)
                .disabled(!includeSavedVariables)
        }

        Section {
            caption("AddOns delta-copy only new or changed files, leaving Slashplayed's built-in SPKeyboard, SPMovie, and SPHover addons untouched. SavedVariables overwrite matching .lua files in the device's WoW account folder (pull a snapshot first if you want a backup), skip .bak backups, and never touch Config.wtf or credentials. Keeping destination UI scale preserves EllesmereUIDB.ppUIScale and ppUIScaleAuto if EllesmereUI.lua already exists on the target device. If Slashplayed is open on the target device, exit World of Warcraft so settings save and close Slashplayed; syncing waits until it closes.")
        }
    }

    @ViewBuilder
    private var deviceToMacSection: some View {
        Section {
            LabeledContent("Backup folder") {
                HStack {
                    let displayBackup = AddonSync.sanitizeFilesystemPath(effectiveBackupFolder.path)
                    Text(displayBackup)
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .help(displayBackup)
                    Button("Choose…", action: chooseBackupFolder)
                    if customBackupFolder != nil {
                        Button("Use Default") { customBackupFolder = nil }
                    }
                }
            }
        } footer: {
            caption("Pulls SavedVariables/*.lua from the selected device into a timestamped folder inside this backup directory (skipping .bak files and never touching Config.wtf or credentials). If World of Warcraft is open on the source device, log out or /reload first so its latest settings are saved to disk. You can push a saved snapshot to any device later using Mac to Device.")
        }
    }

    @ViewBuilder
    private var deviceToDeviceSection: some View {
        Section {
            Toggle("Keep destination UI scale (EllesmereUI)", isOn: $keepDestinationUIScale)
        } header: {
            Text("Options")
        } footer: {
            caption("Overwrites matching SavedVariables/*.lua files on the destination device with changed files from the source device (pull a snapshot first if you want a backup), skipping .bak files and never touching Config.wtf or credentials. When enabled, EllesmereUIDB.ppUIScale and ppUIScaleAuto already on the destination device are preserved. If World of Warcraft is open on the source device, log out or /reload first so its latest settings are saved. If Slashplayed is open on the destination device, exit World of Warcraft so settings save and close Slashplayed; mirroring waits until it closes.")
        }
    }

    @ViewBuilder
    private func devicePicker(label: String, selection: Binding<String>, allowUnsupported: Bool) -> some View {
        Picker(label, selection: selection) {
            if pipeline.devices.isEmpty {
                Text("No paired devices").tag("")
            }
            ForEach(pipeline.devices) { device in
                let unsupported = !allowUnsupported && pipeline.unsupportedReason(device) != nil
                Text(unsupported ? "\(device.name) (not supported)" : device.name)
                    .tag(device.udid)
                    .disabled(unsupported)
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func initializeSelections() {
        let current = pipeline.device
        flavor = current.playGame ?? current.flavors.first ?? .classicEra
        reconcileDeviceSelections()
    }

    private func reconcileDeviceSelections() {
        let devices = pipeline.devices
        guard !devices.isEmpty else {
            targetDeviceUDID = ""
            sourceDeviceUDID = ""
            return
        }
        let supported = devices.filter { pipeline.unsupportedReason($0) == nil }
        let preferredTarget = (pipeline.device != .none && pipeline.unsupportedReason(pipeline.device) == nil ? pipeline.device : nil)
            ?? supported.first ?? devices.first!
        if !devices.contains(where: { $0.udid == targetDeviceUDID }) {
            targetDeviceUDID = preferredTarget.udid
        }
        if !devices.contains(where: { $0.udid == sourceDeviceUDID }) {
            sourceDeviceUDID = pipeline.device != .none ? pipeline.device.udid : devices[0].udid
        }
        if mode == .deviceToDevice {
            ensureDistinctMirrorDevices()
        }
    }

    private func ensureDistinctMirrorDevices() {
        let devices = pipeline.devices
        guard devices.count >= 2, sourceDeviceUDID == targetDeviceUDID else { return }
        if let other = devices.first(where: { $0.udid != sourceDeviceUDID && pipeline.unsupportedReason($0) == nil })
            ?? devices.first(where: { $0.udid != sourceDeviceUDID }) {
            targetDeviceUDID = other.udid
        }
    }

    private func chooseSourceFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = effectiveSourceFolder.deletingLastPathComponent()
        panel.message = "Choose a World of Warcraft folder, flavor folder, AddOns folder, or SavedVariables backup folder."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        customSourceFolder = url
    }

    private func chooseBackupFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = effectiveBackupFolder.deletingLastPathComponent()
        panel.message = "Choose where to save the SavedVariables snapshot folder."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        customBackupFolder = url
    }

    private func startSync() {
        guard validationError == nil else { return }
        let request: AddonSync.Request
        switch mode {
        case .macToDevice:
            guard let target = targetDevice else { return }
            request = AddonSync.Request(
                mode: .macToDevice,
                flavor: flavor,
                primaryDevice: target,
                sourceDevice: nil,
                localFolder: effectiveSourceFolder,
                includeAddons: includeAddons,
                includeSavedVariables: includeSavedVariables,
                keepDestinationUIScale: keepDestinationUIScale)
        case .deviceToMac:
            guard let source = sourceDevice else { return }
            request = AddonSync.Request(
                mode: .deviceToMac,
                flavor: flavor,
                primaryDevice: source,
                sourceDevice: nil,
                localFolder: effectiveBackupFolder,
                includeAddons: false,
                includeSavedVariables: true,
                keepDestinationUIScale: false)
        case .deviceToDevice:
            guard let source = sourceDevice, let target = targetDevice else { return }
            request = AddonSync.Request(
                mode: .deviceToDevice,
                flavor: flavor,
                primaryDevice: target,
                sourceDevice: source,
                localFolder: nil,
                includeAddons: false,
                includeSavedVariables: true,
                keepDestinationUIScale: keepDestinationUIScale)
        }
        dismiss()
        pipeline.syncAddonsAndProfiles(request)
    }
}
