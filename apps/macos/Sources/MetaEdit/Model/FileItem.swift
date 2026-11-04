import AppKit
import Foundation
import Observation

/// One file in the list: its providers, the values read from disk and the staged (unsaved) changes.
/// Reading and writing the file run off the main thread; their results are applied here on the main actor.
@MainActor
@Observable
final class FileItem: Identifiable {
    let id = UUID()
    private(set) var url: URL
    private(set) var providers: [any MetadataProvider] = []
    private(set) var specs: [FieldSpec] = [] {
        didSet { specsByKey = Dictionary(specs.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    /// The same specs by key: views look fields up for every selected file on every render.
    @ObservationIgnored private var specsByKey: [FieldKey: FieldSpec] = [:]
    /// Provider that owns each field (General fields are shared keys, so the owner is not in the key).
    private(set) var owners: [FieldKey: ProviderID] = [:]
    private(set) var values: [FieldKey: FieldValue] = [:]
    /// Staged changes. A key present with a nil value means "remove this tag".
    private(set) var staged: [FieldKey: FieldValue?] = [:]
    private(set) var isWritable = true
    /// Whether a copy of the original lies next to the file. Kept here because views ask on every render.
    private(set) var hasOriginalCopy = false
    /// Grows with every read of the file, so a preview knows when to refresh.
    private(set) var revision = 0
    var error: String?

    init(url: URL) {
        self.url = url
    }

    var name: String { url.lastPathComponent }
    var directory: String { url.deletingLastPathComponent().path }
    var isDirty: Bool { !staged.isEmpty }
    /// Finder icon of the file, looked up once per path because list rows ask for it on every render.
    var icon: NSImage {
        if let cachedIcon, cachedIcon.url == url { return cachedIcon.image }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cachedIcon = (url, image)
        return image
    }
    @ObservationIgnored private var cachedIcon: (url: URL, image: NSImage)?

    // MARK: Reading

    /// What a read of the file found.
    struct Snapshot: Sendable {
        var providers: [any MetadataProvider] = []
        var specs: [FieldSpec] = []
        var owners: [FieldKey: ProviderID] = [:]
        var values: [FieldKey: FieldValue] = [:]
        var isWritable = true
        var hasOriginalCopy = false
        var error: String?
    }

    /// Reads the file through every provider that supports it. Safe to call off the main thread.
    nonisolated static func read(_ url: URL) -> Snapshot {
        var snapshot = Snapshot()
        snapshot.providers = ProviderRegistry.providers(for: url)
        snapshot.isWritable = FileManager.default.isWritableFile(atPath: url.path)
        snapshot.hasOriginalCopy = OriginalCopy.find(for: url) != nil
        var errors: [String] = []
        for provider in snapshot.providers {
            do {
                let data = try provider.read(url: url)
                for spec in data.specs where snapshot.owners[spec.key] == nil {
                    snapshot.specs.append(spec)
                    snapshot.owners[spec.key] = provider.id
                }
                snapshot.values.merge(data.values) { old, _ in old }
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        if !snapshot.isWritable {
            snapshot.specs = snapshot.specs.map { spec in
                var copy = spec
                copy.writable = false
                return copy
            }
        }
        snapshot.error = errors.isEmpty ? nil : errors.joined(separator: "\n")
        return snapshot
    }

    /// Reads the file synchronously. The app loads files with `read(_:)` in the background instead.
    func load() {
        apply(Self.read(url))
    }

    func apply(_ snapshot: Snapshot) {
        providers = snapshot.providers
        specs = snapshot.specs
        owners = snapshot.owners
        values = snapshot.values
        isWritable = snapshot.isWritable
        hasOriginalCopy = snapshot.hasOriginalCopy
        revision += 1
        error = snapshot.error
        // A staged value the file already holds is no longer a change, e.g. after a save that failed halfway.
        staged = staged.filter { key, value in value != values[key] }
    }

    // MARK: Editing

    func spec(for key: FieldKey) -> FieldSpec? { specsByKey[key] }
    func supports(_ key: FieldKey) -> Bool { specsByKey[key] != nil }

    /// Value as the user currently sees it: staged change if any, otherwise what is on disk.
    func currentValue(for key: FieldKey) -> FieldValue? {
        if let staged = staged[key] { return staged }
        return values[key]
    }

    /// Stages a value. Staging the original value again removes the staged change.
    func stage(_ value: FieldValue?, for key: FieldKey) {
        guard supports(key) else { return }
        let normalized = (value?.isEmpty ?? true) ? nil : value
        if normalized == values[key] {
            staged.removeValue(forKey: key)
        } else {
            staged[key] = .some(normalized)
        }
    }

    /// Whether the file holds a signed origin record.
    var hasContentCredentials: Bool { supports(.container(ImageContainer.c2paName)) }

    /// Whether the whole origin record is staged for removal.
    var isRemovingCredentials: Bool {
        let key = FieldKey.container(ImageContainer.c2paName)
        return staged.keys.contains(key) && currentValue(for: key) == nil
    }

    /// Stages the removal of the origin record alone: every value shows as gone, other metadata stays.
    func stageCredentialsRemoval() {
        for spec in specs where spec.group == .credentials && spec.writable { stage(nil, for: spec.key) }
    }

    func revertCredentialsRemoval() {
        for spec in specs where spec.group == .credentials { revert(spec.key) }
    }

    /// Whether saving the staged changes would invalidate the signature. See "Content Credentials" in docs/metadata-schema.md.
    var stagedChangesBreakSignature: Bool {
        hasContentCredentials && staged.keys.contains { owners[$0] == .imageIO }
    }

    /// Whether Clear All Metadata reaches inside this file, and not only its file attributes.
    var canClearEmbeddedMetadata: Bool { spec(for: .embeddedMetadata)?.writable == true }

    /// Stages the removal of everything removable. The name and the dates stay: the file system needs them.
    func stageClearAll() {
        for spec in specs where spec.writable && spec.key != FileField.name.key && !FileAttributesProvider.dateKeys.contains(spec.key) {
            stage(nil, for: spec.key)
        }
    }

    func revert(_ key: FieldKey) { staged.removeValue(forKey: key) }
    func revertAll() { staged = [:] }

    // MARK: Saving

    /// Changes captured on the main actor, so the write itself can run in the background.
    private struct WritePlan: Sendable {
        let url: URL
        let providers: [any MetadataProvider]
        let owners: [FieldKey: ProviderID]
        let changes: [FieldKey: FieldValue?]
        let preserveModificationDate: Bool
        let keepsOriginal: Bool
        let existing: [FieldKey: FieldValue]
        let hadReadError: Bool

        /// Writes the changes through every provider and returns the file URL afterwards (it changes on rename).
        /// Whatever goes wrong, the file ends up as it was. See "Keeping the original" in docs/metadata-schema.md.
        func run() throws -> URL {
            let modificationDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let touchesDates = !FileAttributesProvider.dateKeys.isDisjoint(with: changes.keys)
            let changesContent = changes.keys.contains { owners[$0] != .file }
            // Filling an empty attribute loses nothing, and a name can be changed back.
            let replacesAttribute = changes.keys.contains { $0 != FileField.name.key && owners[$0] == .file && existing[$0] != nil }
            let keptCopy = keepsOriginal && (changesContent || replacesAttribute) ? try OriginalCopy.keep(of: url) : nil

            func dropKeptCopy() {
                if let keptCopy, FileManager.default.contentsEqual(atPath: keptCopy.path, andPath: url.path) {
                    try? FileManager.default.removeItem(at: keptCopy)
                }
            }
            let saveGuard: SaveGuard?
            do {
                saveGuard = changesContent
                    ? try SaveGuard(file: url, values: existing, hadReadError: hadReadError, isImage: owners.values.contains(.imageIO))
                    : nil
            } catch {
                dropKeptCopy()
                throw error
            }
            defer { saveGuard?.discard() }

            var current = url
            do {
                for provider in providers {
                    let mine = changes.filter { owners[$0.key] == provider.id }
                    guard !mine.isEmpty else { continue }
                    current = try provider.write(url: current, changes: mine)
                }
                try saveGuard?.check(current)
            } catch {
                if current != url { _ = Foundation.rename(current.path, url.path) }
                saveGuard?.putBack(at: url)
                dropKeptCopy()
                throw error
            }
            if current != url { OriginalCopy.follow(from: url, to: current) }
            if preserveModificationDate, !touchesDates, let modificationDate {
                var resourceValues = URLResourceValues()
                resourceValues.contentModificationDate = modificationDate
                try? current.setResourceValues(resourceValues)
            }
            return current
        }
    }

    /// Writes staged changes in the background, then re-reads the file.
    /// On success the written changes are unstaged; changes made while the write ran stay staged.
    /// On failure every change stays staged except those the file now holds, and `error` explains what went wrong.
    func save(preserveModificationDate: Bool, onlyWhereEmpty: Set<FieldKey>, keepsOriginal: Bool = true) async throws {
        let saving = staged
        let changes = saving.filter { key, _ in
            guard onlyWhereEmpty.contains(key), let existing = values[key] else { return true }
            return existing.isEmpty
        }
        guard !changes.isEmpty else {
            unstage(saving)
            return
        }
        let plan = WritePlan(
            url: url, providers: providers, owners: owners, changes: changes,
            preserveModificationDate: preserveModificationDate, keepsOriginal: keepsOriginal,
            existing: values, hadReadError: error != nil
        )
        let (result, snapshot) = await Task.detached(priority: .userInitiated) {
            let result = Result { try plan.run() }
            return (result, Self.read((try? result.get()) ?? plan.url))
        }.value
        switch result {
        case .success(let newURL):
            url = newURL
            unstage(saving)
            apply(snapshot)
        case .failure(let failure):
            apply(snapshot)
            error = failure.localizedDescription
            throw failure
        }
    }

    /// Puts the kept original back in place of the file and drops unsaved changes, which were made to what is now gone.
    func restoreOriginal(trash: @escaping @Sendable (URL) throws -> Void = OriginalCopy.moveToTrash) async throws {
        let url = url
        let snapshot = try await Task.detached(priority: .userInitiated) {
            try OriginalCopy.restore(url, trash: trash)
            return Self.read(url)
        }.value
        staged = [:]
        apply(snapshot)
    }

    /// Sends the kept original to the Trash, once the user is happy with the result.
    func removeOriginalCopy(trash: @escaping @Sendable (URL) throws -> Void = OriginalCopy.moveToTrash) async throws {
        let url = url
        let found = try await Task.detached(priority: .userInitiated) {
            try OriginalCopy.remove(for: url, trash: trash)
            return OriginalCopy.find(for: url) != nil
        }.value
        hasOriginalCopy = found
    }

    /// Removes staged changes that still hold the values in `changes`.
    private func unstage(_ changes: [FieldKey: FieldValue?]) {
        for (key, value) in changes where staged[key] == value {
            staged.removeValue(forKey: key)
        }
    }
}
