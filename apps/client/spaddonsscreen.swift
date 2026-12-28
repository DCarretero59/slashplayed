// Settings' Addons pages for one game (spsettings.swift pushes them from the game's section): Installed,
// with each addon's version, repository provenance, asset name, and SHA-256 fingerprint, Update, Update All,
// Remove, and the "Update Automatically" switch; Browse, the catalog filtered to the game; Add from GitHub…;
// and Open AddOns Folder. Installs and updates preview the resolved release tag, repository, asset name, and
// SHA-256 before downloading or swapping (and stage digestless GitHub releases to hash them before approval).
// The work is spaddons.m's, on its queue (sp_addons_preview, sp_addons_install_entries,
// sp_addons_discard_preview, and sp_addons_run, through spswift.h); these pages only show what it reads back
// (sp_addons_rows, sp_addons_browse) and say what went wrong.
import SwiftUI
import UIKit

private func say(_ s: String) { sp_launch_say("addons: " + s) }

private func validSHA(_ sha: String?) -> String? {
    guard let sha, sha.count == 64, sha.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    return sha.lowercased()
}

private func shortSHA(_ sha: String?) -> String? {
    validSHA(sha).map { String($0.prefix(12)) }
}

// One row of Installed (spaddons.h's sp_addons_list).
struct AddonRow: Identifiable, Hashable {
    let id: String, name: String, version: String, source: String, folders: [String]
    let repo: String?, file: String?, sha256: String?, digestSource: String?
    let latest: String?, latestFile: String?, latestSha256: String?
    let update: Bool, digestMismatch: Bool
    let catalog: String?, previous: String?, updated: Date?, needs: [String]
    init(_ d: NSDictionary) {
        id = d["id"] as? String ?? ""
        name = d["name"] as? String ?? id
        version = d["version"] as? String ?? ""
        source = d["source"] as? String ?? "hand"
        folders = d["folders"] as? [String] ?? []
        repo = (d["repo"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        file = (d["file"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        sha256 = validSHA(d["sha256"] as? String)
        digestSource = (d["digest_source"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        latest = d["latest"] as? String
        latestFile = (d["latest_file"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        latestSha256 = validSHA(d["latest_sha256"] as? String)
        update = d["update"] as? Bool ?? false
        digestMismatch = d["digest_mismatch"] as? Bool ?? false
        catalog = d["catalog"] as? String
        previous = d["previous"] as? String
        updated = (d["updated"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        needs = d["needs"] as? [String] ?? []
    }
    // Installed by Slashplayed, so it can remove it; a folder added by hand is the person's to remove, in Files.
    var removable: Bool { source == "catalog" || source == "github" }
}

// One addon the catalog offers for the game (sp_addons_offered).
struct CatalogAddon: Identifiable, Hashable {
    let id: String, name: String, notes: String, version: String, folders: [String], requires: [String]
    let repo: String?, fileName: String, sha256: String?
    init(_ d: NSDictionary) {
        id = d["id"] as? String ?? ""
        name = d["name"] as? String ?? id
        notes = d["notes"] as? String ?? ""
        version = d["version"] as? String ?? ""
        let recipe = d["recipe"] as? [String: Any]
        repo = ((d["repo"] as? String) ?? (recipe?["repo"] as? String)).flatMap { $0.isEmpty ? nil : $0 }
        let file = d["file"] as? [String: Any] ?? [:]
        fileName = file["name"] as? String ?? ""
        sha256 = validSHA(file["sha256"] as? String)
        folders = (file["folders"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        requires = file["requires"] as? [String] ?? []
    }
}

// A resolved release entry ready to preview and install verbatim (no re-fetch of /releases/latest after approval).
struct AddonPreview {
    let entry: NSDictionary
    let id: String, name: String, version: String, source: String
    let repo: String?, repoID: Int64?, fileName: String, sha256: String?, digestSource: String?
    let overwritesHand: [String], bindingRepoID: Bool
    init(_ d: NSDictionary) {
        entry = d
        id = d["id"] as? String ?? ""
        name = d["name"] as? String ?? id
        version = (d["tag"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (d["version"] as? String ?? "")
        source = d["source"] as? String ?? "catalog"
        let recipe = d["recipe"] as? [String: Any]
        repo = ((d["repo"] as? String) ?? (recipe?["repo"] as? String)).flatMap { $0.isEmpty ? nil : $0 }
        repoID = (d["repo_id"] as? NSNumber)?.int64Value
        let file = d["file"] as? [String: Any] ?? [:]
        let rawURL = file["url"] as? String ?? ""
        fileName = (file["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? URL(string: rawURL)?.lastPathComponent ?? ""
        sha256 = validSHA(file["sha256"] as? String)
        digestSource = (d["digest_source"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        overwritesHand = d["_overwrites_hand"] as? [String] ?? []
        bindingRepoID = d["_binding_repo_id"] as? Bool ?? false
    }
}

// The asks the pages make, each with Cancel as its default.
enum AddonAsk: Identifiable {
    case remove(AddonRow)
    case confirmInstall(AddonPreview, String)  // resolved entry and its busy key ("link" or entry.id)
    case confirmUpdate(AddonRow, AddonPreview)
    case confirmUpdateAll([AddonPreview], String?)  // resolved updates and optional note for skipped repos
    case dependencies(CatalogAddon, [CatalogAddon], AddonPreview, [AddonPreview])
    case discardStuckBackups
    var id: String {
        switch self {
        case .remove(let r): "remove-" + r.id
        case .confirmInstall(let p, _): "install-" + p.id
        case .confirmUpdate(let r, _): "update-" + r.id
        case .confirmUpdateAll: "update-all"
        case .dependencies(let a, _, _, _): "deps-" + a.id
        case .discardStuckBackups: "discard-stuck-backups"
        }
    }
    var previewEntries: [NSDictionary] {
        switch self {
        case .remove, .discardStuckBackups: []
        case .confirmInstall(let p, _): [p.entry]
        case .confirmUpdate(_, let p): [p.entry]
        case .confirmUpdateAll(let list, _): list.map(\.entry)
        case .dependencies(_, _, let main, let deps): [main.entry] + deps.map(\.entry)
        }
    }
}

// One game's addons, shared by its Installed and Browse pages.
final class Addons: ObservableObject {
    let flavor: String
    @Published var rows: [AddonRow] = []
    @Published var offered: [CatalogAddon] = []
    @Published var busy: Set<String> = []  // ids being worked on; "all", "link", and "catalog" for the rest
    @Published var problem: String?
    @Published var unsure: String?  // what GitHub gave no sure answer about, so may have updates
    @Published var ask: AddonAsk?
    @Published var linkShown = false
    @Published var link = ""
    @Published var tokenShown = false
    @Published var tokenInput = ""
    @Published var hasGitHubToken = sp_addons_has_github_token()
    @Published var automatic = sp_addons_auto()
    @Published var stuckRecovery = false
    private var previewing = false  // serializes preview lookups so a late completion can never replace `ask`
    private var pendingLink: String?  // deferred until Add from GitHub's alert finishes dismissing
    private var refreshed = false
    private var afterRefresh: [() -> Void] = []

    init(flavor: String) {
        self.flavor = flavor
        reload()
    }

    func reload() {
        hasGitHubToken = sp_addons_has_github_token()
        stuckRecovery = sp_addons_has_stuck_recovery(flavor)
        rows = sp_addons_rows(flavor).map { AddonRow($0 as NSDictionary) }
        offered = sp_addons_browse(flavor).map { CatalogAddon($0 as NSDictionary) }
    }

    func saveGitHubToken() {
        let value = tokenInput
        tokenInput = ""
        if let err = sp_addons_set_github_token(value) {
            problem = err
            return
        }
        hasGitHubToken = sp_addons_has_github_token()
        refreshed = false
        refreshOnce()
    }

    func clearGitHubToken() {
        tokenInput = ""
        _ = sp_addons_clear_github_token()
        hasGitHubToken = sp_addons_has_github_token()
    }

    func clearStuckRecovery() {
        busy.insert("recovery")
        sp_addons_clear_stuck_recovery(flavor) { [weak self] in
            guard let self else { return }
            busy.remove("recovery")
            reload()
        }
    }

    // The catalog (and GitHub links' latest releases), once per sheet: the Installed page's updates come from it.
    // `then` runs once it's done.
    func refreshOnce(then: (() -> Void)? = nil) {
        if let then { afterRefresh.append(then) }
        if refreshed {
            if !busy.contains("catalog") { runAfterRefresh() }
            return
        }
        refreshed = true
        busy.insert("catalog")
        sp_addons_refresh(flavor) { [weak self] problem, unsure in
            guard let self else { return }
            busy.remove("catalog")
            reload()
            self.unsure = unsure
            // Offline with a catalog kept from before: the lists say what they can, without an alert.
            if let problem, offered.isEmpty { self.problem = problem }
            runAfterRefresh()
        }
    }

    private func runAfterRefresh() {
        let waiting = afterRefresh
        afterRefresh = []
        waiting.forEach { $0() }
    }

    // Settings' addon-install, addon-update, addon-remove, and addon-link drills: install, update, and link
    // open their release preview (or dependency) confirmation alert; remove acts without confirmation.
    func drill(_ action: String, _ id: String) {
        refreshOnce { [self] in
            if action == "link" { resolveLink(id) }
            else if action == "remove", let r = rows.first(where: { $0.id == id }) { remove(r) }
            else if action == "update", let r = rows.first(where: { $0.id == id }) { update(r) }
            else if action == "install", let a = offered.first(where: { $0.id == id }) { install(a) }
            else { say("drill: no \(action == "install" ? "catalog" : "installed") addon \(id) for \(flavor)") }
        }
    }

    private func run(_ action: String, _ argument: String, busy key: String) {
        busy.insert(key)
        sp_addons_run(flavor, action, argument) { [weak self] problem in
            guard let self else { return }
            busy.remove(key)
            reload()
            if let problem { self.problem = problem }
        }
    }

    private func discardStaged(_ entries: [NSDictionary]) {
        let bridged = entries.compactMap { $0 as? [AnyHashable: Any] }
        if !bridged.isEmpty { sp_addons_discard_preview(bridged) }
    }

    func cancelAsk(_ ask: AddonAsk) {
        discardStaged(ask.previewEntries)
    }

    private func installEntries(_ entries: [NSDictionary], busy keys: [String]) {
        for key in keys { busy.insert(key) }
        let bridged = entries.compactMap { $0 as? [AnyHashable: Any] }
        sp_addons_install_entries(flavor, bridged) { [weak self] problem in
            guard let self else { return }
            for key in keys { busy.remove(key) }
            reload()
            if let problem { self.problem = problem }
        }
    }

    private var installedFolders: Set<String> { Set(rows.flatMap(\.folders).map { $0.lowercased() }) }

    // The catalog's addon that installs `folder`, if any.
    func providing(_ folder: String) -> CatalogAddon? {
        offered.first { $0.folders.contains { $0.caseInsensitiveCompare(folder) == .orderedSame } }
    }

    // Install: resolves and validates the catalog entry (plus any missing catalog requirements) through
    // sp_addons_preview so every dependency is checked for SHA-256, ownership collisions, and hand-added folders.
    func install(_ addon: CatalogAddon) {
        guard !previewing && ask == nil && !busy.contains(addon.id) else { return }
        let have = installedFolders
        let deps = Array(Set(addon.requires.filter { !have.contains($0.lowercased()) }.compactMap(providing)))
            .filter { $0.id != addon.id }
            .sorted { $0.name < $1.name }
        let action = deps.isEmpty ? "install" : "install-batch"
        let argument = deps.isEmpty ? addon.id : ([addon.id] + deps.map(\.id)).joined(separator: "\n")
        previewing = true
        busy.insert(addon.id)
        sp_addons_preview(flavor, action, argument) { [weak self] entries, problem in
            guard let self else {
                if let entries { sp_addons_discard_preview(entries) }
                return
            }
            previewing = false
            busy.remove(addon.id)
            guard let list = entries, !list.isEmpty else {
                if let problem { self.problem = problem }
                return
            }
            let dicts = list.map { $0 as NSDictionary }
            guard ask == nil else {
                discardStaged(dicts)
                return
            }
            let previews = dicts.map(AddonPreview.init)
            let main = previews[0]
            let depPreviews = Array(previews.dropFirst())
            if depPreviews.isEmpty {
                ask = .confirmInstall(main, addon.id)
            } else {
                let matchedDeps = depPreviews.compactMap { p in deps.first { $0.id == p.id } }
                ask = .dependencies(addon, matchedDeps, main, depPreviews)
            }
        }
    }

    // Installs a single previewed entry (catalog install, GitHub link, or single update).
    func confirmInstall(_ preview: AddonPreview, busyKey: String) {
        installEntries([preview.entry], busy: [busyKey])
    }

    // After the dependency ask: the requirements first, so the addon's first start finds them.
    func install(_ addon: CatalogAddon, main: AddonPreview, with deps: [AddonPreview], discarding skipped: [AddonPreview] = []) {
        if !skipped.isEmpty { discardStaged(skipped.map(\.entry)) }
        let entries = deps.map(\.entry) + [main.entry]
        let keys = deps.map(\.id) + [addon.id]
        installEntries(entries, busy: keys)
    }

    // Single update: resolves the target release (and stages/hashes digestless GitHub releases) before asking.
    func update(_ row: AddonRow) {
        guard !previewing && ask == nil && !busy.contains(row.id) && !busy.contains("all") else { return }
        previewing = true
        busy.insert(row.id)
        sp_addons_preview(flavor, "update", row.id) { [weak self] entries, problem in
            guard let self else {
                if let entries { sp_addons_discard_preview(entries) }
                return
            }
            previewing = false
            busy.remove(row.id)
            if let first = entries?.first {
                guard ask == nil else {
                    discardStaged([first as NSDictionary])
                    return
                }
                ask = .confirmUpdate(row, AddonPreview(first as NSDictionary))
            } else if let problem {
                self.problem = problem
            }
        }
    }

    // Update All: resolves every pending update and previews them before downloading or swapping.
    func updateAll() {
        guard !previewing && ask == nil && !busy.contains("all") else { return }
        previewing = true
        busy.insert("all")
        sp_addons_preview(flavor, "update-all", "") { [weak self] entries, problem in
            guard let self else {
                if let entries { sp_addons_discard_preview(entries) }
                return
            }
            previewing = false
            busy.remove("all")
            if let list = entries, !list.isEmpty {
                let dicts = list.map { $0 as NSDictionary }
                guard ask == nil else {
                    discardStaged(dicts)
                    return
                }
                ask = .confirmUpdateAll(dicts.map(AddonPreview.init), problem)
            } else if let problem {
                self.problem = problem
            }
        }
    }

    func confirmUpdateAll(_ previews: [AddonPreview]) {
        installEntries(previews.map(\.entry), busy: ["all"])
    }

    func remove(_ row: AddonRow) { run("remove", row.id, busy: row.id) }

    // Called from the "Add from GitHub" alert's Continue button: defers resolution until the text-field alert
    // finishes dismissing so a fast-path catalog hit or invalid-link error is never dropped by UIKit.
    func submitLink() {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        link = ""
        if !text.isEmpty { pendingLink = text }
    }

    func resolvePendingLink() {
        guard let text = pendingLink else { return }
        pendingLink = nil
        DispatchQueue.main.async { [weak self] in
            self?.resolveLink(text)
        }
    }

    // Resolves a GitHub link (staging and hashing digestless releases) and presents the confirmation preview.
    func resolveLink(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty && !previewing && ask == nil && !busy.contains("link") else { return }
        previewing = true
        busy.insert("link")
        sp_addons_preview(flavor, "link", trimmed) { [weak self] entries, problem in
            guard let self else {
                if let entries { sp_addons_discard_preview(entries) }
                return
            }
            previewing = false
            busy.remove("link")
            if let first = entries?.first {
                guard ask == nil else {
                    discardStaged([first as NSDictionary])
                    return
                }
                ask = .confirmInstall(AddonPreview(first as NSDictionary), "link")
            } else if let problem {
                self.problem = problem
            }
        }
    }

    func setAutomatic(_ on: Bool) {
        sp_addons_set_auto(on)
        automatic = sp_addons_auto()
    }

    // The game's Interface/AddOns in Files (as Settings' Open in Files opens the game's folder): before anything
    // made it, the nearest folder there is.
    func openFolder() {
        var folder = sp_addons_folder(flavor)
        var directory: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: folder, isDirectory: &directory) && directory.boolValue) && folder.count > 1 {
            folder = (folder as NSString).deletingLastPathComponent
        }
        var url = URLComponents()
        url.scheme = "shareddocuments"
        url.path = folder
        guard let target = url.url else { return }
        UIApplication.shared.open(target) { opened in
            say("open \(self.flavor) folder: \((folder as NSString).lastPathComponent) \(opened ? "opened" : "refused")")
        }
    }
}

// What a row says under its name: its version, where it updates from (including owner/repo), and what's new.
private func detail(_ r: AddonRow) -> String {
    var parts: [String] = []
    if r.update, let latest = r.latest, !latest.isEmpty {
        parts.append(r.version.isEmpty ? "Update to \(latest)" : "\(r.version) → \(latest)")
    } else if !r.version.isEmpty {
        parts.append(r.version)
    }
    switch r.source {
    case "catalog":
        parts.append(r.repo.map { "Catalog (\($0))" } ?? "From the catalog")
    case "github":
        parts.append(r.repo.map { "GitHub (\($0))" } ?? "From GitHub")
    default:
        parts.append(r.catalog != nil ? "Added by hand, in the catalog" : "Updated by hand")
    }
    if let when = r.updated, let previous = r.previous, -when.timeIntervalSinceNow < 7 * 86400, !r.update {
        parts.append("Updated from \(previous.isEmpty ? "an earlier version" : previous) \(when.formatted(.relative(presentation: .named)))")
    }
    return parts.joined(separator: " · ")
}

// Secondary provenance line under an installed row: asset filename and truncated SHA-256 fingerprint.
private func provenance(_ r: AddonRow) -> String? {
    var parts: [String] = []
    if let file = r.file { parts.append(file) }
    if let fp = shortSHA(r.sha256) {
        parts.append(r.digestSource == "downloaded" ? "SHA-256 \(fp) (computed on install)" : "SHA-256 \(fp)")
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
}

private func browseDetail(_ a: CatalogAddon) -> String {
    var parts: [String] = []
    if !a.version.isEmpty { parts.append(a.version) }
    if let repo = a.repo { parts.append(repo) }
    if let fp = shortSHA(a.sha256) { parts.append("SHA-256 \(fp)") }
    return parts.joined(separator: " · ")
}

// Provenance block shown in single-addon install and update confirmation alerts (full 64-hex SHA-256 so the
// person can compare it character for character with GitHub or the catalog).
private func previewMessage(_ p: AddonPreview, currentVersion: String? = nil) -> String {
    var lines: [String] = []
    if let repo = p.repo {
        lines.append("Repository: \(repo)")
    } else if p.source == "catalog" {
        lines.append("Source: Slashplayed’s catalog")
    }
    if let current = currentVersion, !current.isEmpty, !p.version.isEmpty, current != p.version {
        lines.append("Release: \(current) → \(p.version)")
    } else if !p.version.isEmpty {
        lines.append("Release: \(p.version)")
    }
    if !p.fileName.isEmpty {
        lines.append("Asset: \(p.fileName)")
    }
    if let sha = p.sha256 {
        if p.digestSource == "downloaded" {
            lines.append("SHA-256 (computed from download; not published by GitHub):\n\(sha)")
        } else {
            lines.append("SHA-256:\n\(sha)")
        }
    } else if p.source == "catalog" {
        lines.append("SHA-256: missing (cannot be installed)")
    } else {
        lines.append("SHA-256: not published by GitHub")
    }
    if p.bindingRepoID, let rid = p.repoID {
        lines.append("Pins GitHub repository ID \(rid) for future updates.")
    }
    if !p.overwritesHand.isEmpty {
        lines.append("Replaces your hand-added copy in AddOns (\(p.overwritesHand.joined(separator: ", "))).")
    }
    return lines.joined(separator: "\n")
}

// Compact single-line provenance summary for batch confirmations (Update All and dependency installs).
private func compactPreviewLine(_ p: AddonPreview) -> String {
    var detail: [String] = []
    if let repo = p.repo { detail.append(repo) }
    if !p.version.isEmpty { detail.append(p.version) }
    if !p.fileName.isEmpty { detail.append(p.fileName) }
    if let fp = shortSHA(p.sha256) {
        detail.append(p.digestSource == "downloaded" ? "SHA-256 \(fp)… (computed)" : "SHA-256 \(fp)…")
    } else {
        detail.append("no published SHA-256")
    }
    if p.bindingRepoID, let rid = p.repoID {
        detail.append("pins repo ID \(rid)")
    }
    if !p.overwritesHand.isEmpty {
        detail.append("replaces hand-added: \(p.overwritesHand.joined(separator: ", "))")
    }
    return detail.isEmpty ? p.name : "\(p.name) (\(detail.joined(separator: ", ")))"
}

private func updateAllMessage(_ previews: [AddonPreview], note: String?) -> String {
    var lines = previews.map(compactPreviewLine)
    if let note, !note.isEmpty {
        lines.append("")
        lines.append("Skipped: \(note)")
    }
    return lines.joined(separator: "\n")
}

private func dependenciesMessage(_ main: AddonPreview, deps: [AddonPreview]) -> String {
    let depNames = deps.map(\.name).formatted(.list(type: .and))
    var lines = ["\(main.name) needs \(depNames), which the catalog has.", "", previewMessage(main)]
    if !deps.isEmpty {
        lines.append("")
        lines.append("Also installs:")
        lines.append(contentsOf: deps.map(compactPreviewLine))
    }
    return lines.joined(separator: "\n")
}

private struct BusyOr<Content: View>: View {
    let busy: Bool
    @ViewBuilder let content: Content
    var body: some View {
        if busy { ProgressView() } else { content }
    }
}

struct AddonsView: View {
    @ObservedObject var addons: Addons
    let settings: Settings

    private var name: String { sp_flavor_name(addons.flavor) }

    var body: some View {
        List {
            if addons.stuckRecovery {
                Section {
                    Text("A previous addon change couldn’t finish rolling back, so addon installs, updates, and removals are paused to protect its backups.")
                        .font(.subheadline).foregroundStyle(.orange)
                    BusyOr(busy: addons.busy.contains("recovery")) {
                        Button("Discard Stuck Backups…", role: .destructive) { addons.ask = .discardStuckBackups }
                    }
                } header: {
                    Text("Recovery")
                }
            }
            installed
            updates
            add
        }
        .listStyle(.insetGrouped)
        .navigationTitle("\(name) Addons")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { DoneButton(settings: settings) }
        .onAppear { addons.reload(); addons.refreshOnce() }
        .modifier(AddonAlerts(addons: addons))
    }

    private var installed: some View {
        Section {
            if addons.rows.isEmpty {
                Text("No addons yet.").foregroundStyle(.secondary)
            }
            ForEach(addons.rows) { r in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(r.name)
                        Spacer()
                        BusyOr(busy: addons.busy.contains(r.id) || (addons.busy.contains("all") && r.update)) {
                            if r.update { Button("Update") { addons.update(r) }.buttonStyle(.borderless) }
                        }
                    }
                    Text(detail(r)).font(.subheadline).foregroundStyle(.secondary)
                    if let prov = provenance(r) {
                        Text(prov).font(.caption).foregroundStyle(.secondary)
                    }
                    if r.digestMismatch {
                        let tag = (r.latest?.isEmpty == false ? r.latest : nil) ?? r.version
                        Text("Release \(tag) changed its SHA-256 on GitHub since it was installed.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    ForEach(r.needs, id: \.self) { need in
                        if let provider = addons.providing(need) {
                            Button("Needs \(need): Install \(provider.name)") { addons.install(provider) }
                                .font(.subheadline).buttonStyle(.borderless)
                        } else {
                            Text("Needs \(need), which isn’t in the catalog.").font(.subheadline).foregroundStyle(.orange)
                        }
                    }
                }
                .swipeActions {
                    if r.removable { Button("Remove", role: .destructive) { addons.ask = .remove(r) } }
                }
                .contextMenu {
                    if r.removable { Button("Remove", systemImage: "trash", role: .destructive) { addons.ask = .remove(r) } }
                }
            }
        } header: {
            Text("Installed")
        } footer: {
            Text("Changes apply the next time \(name) starts. Addons you added in Files are updated by hand, unless the catalog has them: then Update replaces them with the catalog’s.")
        }
    }

    private var updates: some View {
        Section {
            if let unsure = addons.unsure { Text(unsure).font(.subheadline).foregroundStyle(.orange) }
            if addons.rows.contains(where: \.update) {
                BusyOr(busy: addons.busy.contains("all")) {
                    Button("Update All") { addons.updateAll() }
                }
            }
            Toggle("Update Automatically", isOn: Binding(get: { addons.automatic }, set: { addons.setAutomatic($0) }))
        } footer: {
            Text("For every game. When Slashplayed opens, it checks at most every few hours, and updates the addons it installed.")
        }
    }

    private var add: some View {
        Section {
            NavigationLink(value: Page.browse(addons.flavor)) {
                LabeledContent("Browse the Catalog") {
                    if addons.busy.contains("catalog") && addons.offered.isEmpty { ProgressView() }
                    else { Text("\(addons.offered.count)") }
                }
            }
            BusyOr(busy: addons.busy.contains("link")) {
                Button("Add from GitHub…") { addons.linkShown = true }
            }
            Button { addons.tokenShown = true } label: {
                LabeledContent("GitHub Access Token…") {
                    Text(addons.hasGitHubToken ? "Saved" : "None").foregroundStyle(.secondary)
                }
            }
            Button("Open AddOns Folder") { addons.openFolder() }
        } footer: {
            Text("Each addon downloads from where its author publishes it, verified against its SHA-256 digest and checked before unpacking. Add from GitHub previews the latest release of a repository the catalog doesn’t have; private repositories can use a read-only GitHub token kept in this device’s keychain.")
        }
    }
}

// The catalog's addons for the game, searchable.
struct AddonBrowseView: View {
    @ObservedObject var addons: Addons
    let settings: Settings
    @State private var search = ""

    private var shown: [CatalogAddon] {
        let s = search.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return addons.offered }
        return addons.offered.filter {
            $0.name.localizedCaseInsensitiveContains(s) ||
            $0.notes.localizedCaseInsensitiveContains(s) ||
            ($0.repo?.localizedCaseInsensitiveContains(s) ?? false)
        }
    }

    var body: some View {
        List {
            Section {
                if addons.offered.isEmpty {
                    if addons.busy.contains("catalog") { ProgressView() }
                    else { Text("The catalog couldn’t be downloaded. Check your connection, then come back.").foregroundStyle(.secondary) }
                }
                ForEach(shown) { a in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(a.name)
                            if !a.notes.isEmpty { Text(a.notes).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
                            let meta = browseDetail(a)
                            if !meta.isEmpty { Text(meta).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        BusyOr(busy: addons.busy.contains(a.id) || addons.busy.contains("hand:" + a.id)) { action(a) }
                    }
                }
            } footer: {
                if !addons.offered.isEmpty {
                    Text("Addons whose authors publish them on GitHub, WoWInterface, or Tukui, for \(sp_flavor_name(addons.flavor)). Addons only on CurseForge or Wago aren’t here: add those in Files.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $search)
        .navigationTitle("Catalog")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { DoneButton(settings: settings) }
        .onAppear { addons.refreshOnce() }
        .modifier(AddonAlerts(addons: addons))
    }

    @ViewBuilder private func action(_ a: CatalogAddon) -> some View {
        if let row = addons.rows.first(where: { $0.id == a.id || $0.catalog == a.id }) {
            if row.update { Button("Update") { addons.update(row) }.buttonStyle(.borderless) }
            else { Text("Installed").foregroundStyle(.secondary) }
        } else {
            Button("Install") { addons.install(a) }.buttonStyle(.borderless)
        }
    }
}

// The pages' alerts: what went wrong, Remove's confirmation, release previews, the dependency ask, and Add from
// GitHub's field.
private struct AddonAlerts: ViewModifier {
    @ObservedObject var addons: Addons

    func body(content: Content) -> some View {
        content
            .alert("Addons", isPresented: Binding(get: { addons.problem != nil }, set: { if !$0 { addons.problem = nil } })) {
                Button("OK") {}
            } message: {
                Text(addons.problem ?? "")
            }
            .alert(askTitle, isPresented: Binding(get: { addons.ask != nil }, set: { if !$0 { addons.ask = nil } }),
                   presenting: addons.ask) { ask in
                switch ask {
                case .remove(let r):
                    Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
                    Button("Remove", role: .destructive) { addons.remove(r) }
                case .confirmInstall(let p, let busyKey):
                    Button("Cancel", role: .cancel) { addons.cancelAsk(ask) }.keyboardShortcut(.defaultAction)
                    Button("Install") { addons.confirmInstall(p, busyKey: busyKey) }
                case .confirmUpdate(let r, let p):
                    Button("Cancel", role: .cancel) { addons.cancelAsk(ask) }.keyboardShortcut(.defaultAction)
                    Button("Update") { addons.confirmInstall(p, busyKey: r.id) }
                case .confirmUpdateAll(let list, _):
                    Button("Cancel", role: .cancel) { addons.cancelAsk(ask) }.keyboardShortcut(.defaultAction)
                    Button("Update All") { addons.confirmUpdateAll(list) }
                case .dependencies(let a, let deps, let main, let depPreviews):
                    Button(deps.count == 1 ? "Install Both" : "Install All") { addons.install(a, main: main, with: depPreviews) }
                    Button("Install \(a.name) Only") { addons.install(a, main: main, with: [], discarding: depPreviews) }
                    Button("Cancel", role: .cancel) { addons.cancelAsk(ask) }.keyboardShortcut(.defaultAction)
                case .discardStuckBackups:
                    Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
                    Button("Discard Backups", role: .destructive) { addons.clearStuckRecovery() }
                }
            } message: { ask in
                switch ask {
                case .remove(let r):
                    Text("Its folders (\(r.folders.joined(separator: ", "))) are deleted. Its saved settings are kept.")
                case .confirmInstall(let p, _):
                    Text(previewMessage(p))
                case .confirmUpdate(let r, let p):
                    Text(previewMessage(p, currentVersion: r.version))
                case .confirmUpdateAll(let list, let note):
                    Text(updateAllMessage(list, note: note))
                case .dependencies(_, _, let main, let depPreviews):
                    Text(dependenciesMessage(main, deps: depPreviews))
                case .discardStuckBackups:
                    Text("Deletes the kept staging backups so addon changes can resume. Your current AddOns folder and saved settings aren’t deleted.")
                }
            }
            .alert("Add from GitHub", isPresented: $addons.linkShown) {
                TextField("owner/repo", text: $addons.link)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Cancel", role: .cancel) { addons.link = "" }
                Button("Continue") { addons.submitLink() }
            } message: {
                Text("Enter owner/repo, or paste its link. Slashplayed previews the latest release, asset, and SHA-256 before installing.")
            }
            .onChange(of: addons.linkShown) { _, shown in
                if !shown { addons.resolvePendingLink() }
            }
            .alert("GitHub Access Token", isPresented: $addons.tokenShown) {
                SecureField("github_pat_…", text: $addons.tokenInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save") { addons.saveGitHubToken() }
                if addons.hasGitHubToken {
                    Button("Remove Token", role: .destructive) { addons.clearGitHubToken() }
                }
                Button("Cancel", role: .cancel) { addons.tokenInput = "" }
            } message: {
                Text("Optional fine-grained personal access token (Contents: Read) for private GitHub addon repositories. Kept only in this device’s keychain and sent only to api.github.com.")
            }
    }

    private var askTitle: String {
        switch addons.ask {
        case .remove(let r): "Remove \(r.name)?"
        case .confirmInstall(let p, _): "Install \(p.name)?"
        case .confirmUpdate(let r, _): "Update \(r.name)?"
        case .confirmUpdateAll(let list, _): "Update \(list.count) \(list.count == 1 ? "Addon" : "Addons")?"
        case .dependencies(let a, _, _, _): "Install \(a.name)?"
        case .discardStuckBackups: "Discard Stuck Backups?"
        case nil: ""
        }
    }
}
