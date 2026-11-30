import AppKit
import CoreServices
import Foundation
import Observation
import os

private let log = Logger(subsystem: "local.mybudget.MyBudget", category: "imports")

/// A plan's monitored folder, as the app saves it: a security-scoped
/// bookmark, since the app is sandboxed, and the folder of each account.
struct MonitoredFolderSettings: Codable, Hashable, Sendable {
    var bookmark: Data
    var folders: [Account.ID: AccountFolder] = [:]

    static func key(for planID: Plan.ID) -> String { "MonitoredFolder.\(planID)" }

    static func load(planID: Plan.ID, from defaults: UserDefaults) -> MonitoredFolderSettings? {
        defaults.data(forKey: key(for: planID)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func save(planID: Plan.ID, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key(for: planID))
        }
    }
}

/// The open plan's pending imports (SPEC section 19) and its monitored
/// folder.
///
/// The server runs inside the app's sandbox and can't reach a folder the
/// user picks, so the app watches it: an FSEvents stream on the folder,
/// plus a full check when the plan opens, when the Mac wakes, when the
/// accounts change, and every five minutes as a backstop. Each new or
/// changed statement in an account's folder is sent to the server, which
/// keeps its own copy and refuses one it has had before (SPEC 19.1, 19.4).
/// Nothing reaches the plan's transactions until the user imports it.
@MainActor
@Observable
final class ImportInbox {
    /// The files waiting for review, oldest first.
    private(set) var pending: [PendingImport] = []
    /// What importing each pending file with the sheet's default choices
    /// would do (SPEC 17.16).
    private(set) var counts: [PendingImport.ID: OutcomeCounts] = [:]
    private(set) var issues: [FolderIssue] = []
    /// The monitored folder, or `nil` when the plan has none.
    private(set) var folderURL: URL?
    private(set) var isScanning = false
    /// The last thing that went wrong talking to the server or the disk.
    private(set) var lastError: String?

    @ObservationIgnored private unowned let plan: PlanModel
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var settings: MonitoredFolderSettings?
    @ObservationIgnored private var accessing: URL?
    @ObservationIgnored private var events: FolderEvents?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var rescan = false
    /// Files already sent to the server this session, by path in the
    /// folder, with the size and date they had then. A file that changes is
    /// sent again: the server decides whether it's new.
    @ObservationIgnored private var sent: [String: FileStamp] = [:]
    /// Files the server couldn't read, with its message, until they change.
    @ObservationIgnored private var unreadable: [String: String] = [:]

    /// A file younger than this may still be being written.
    private static let settleTime: TimeInterval = 2
    /// Larger files would go over the server's 16 MiB body limit once in
    /// base64 (SPEC 3.13).
    private static let maxFileSize = 12 * 1024 * 1024

    init(plan: PlanModel, defaults: UserDefaults = .standard) {
        self.plan = plan
        self.defaults = defaults
    }

    var isMonitoring: Bool { folderURL != nil }

    func pending(for accountID: Account.ID) -> [PendingImport] {
        pending.filter { $0.accountId == accountID }
    }

    // MARK: Lifetime

    /// Watches the folder until the task is cancelled, as when the plan
    /// closes.
    func run() async {
        activate()
        await refresh()
        scheduleScan()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(300))
            if !Task.isCancelled { scheduleScan() }
        }
        deactivate()
    }

    private func activate() {
        deactivate()
        guard var settings = MonitoredFolderSettings.load(planID: plan.plan.id, from: defaults) else { return }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: settings.bookmark, options: .withSecurityScope, bookmarkDataIsStale: &stale
        ) else {
            self.settings = settings
            issues = [.unavailable("The monitored folder can't be found. Choose it again.")]
            return
        }
        if url.startAccessingSecurityScopedResource() { accessing = url }
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) {
            settings.bookmark = fresh
            settings.save(planID: plan.plan.id, to: defaults)
        }
        self.settings = settings
        folderURL = url
        events = FolderEvents(watching: url) { [weak self] in self?.scheduleScan(after: .milliseconds(300)) }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleScan() }
        }
        log.info("Monitoring \(url.path(percentEncoded: false), privacy: .private)")
    }

    private func deactivate() {
        scanTask?.cancel()
        events?.stop()
        events = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        accessing?.stopAccessingSecurityScopedResource()
        accessing = nil
        folderURL = nil
        settings = nil
        sent = [:]
        unreadable = [:]
    }

    // MARK: Choosing the folder

    /// Monitors `url`, a folder the user picked, creating a folder in it for
    /// each open account.
    func choose(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: .withSecurityScope)
        MonitoredFolderSettings(bookmark: bookmark).save(planID: plan.plan.id, to: defaults)
        issues = []
        activate()
        scheduleScan()
    }

    /// Stops monitoring. The folder and its files stay as they are, and so
    /// do the files already waiting.
    func stopMonitoring() {
        deactivate()
        defaults.removeObject(forKey: MonitoredFolderSettings.key(for: plan.plan.id))
        issues = []
    }

    // MARK: Fixing the folder

    /// Makes an account's missing folder again.
    func createFolder(for accountID: Account.ID) {
        guard let root = folderURL, let folder = settings?.folders[accountID] else { return }
        perform("Couldn't create the folder “\(folder.name)”") {
            try FileManager.default.createDirectory(
                at: root.appending(path: folder.name, directoryHint: .isDirectory),
                withIntermediateDirectories: false
            )
        }
    }

    /// Renames a folder that isn't any account's to be `accountID`'s.
    func useFolder(_ name: String, for accountID: Account.ID) {
        guard let root = folderURL, let folder = settings?.folders[accountID] else { return }
        perform("Couldn't rename “\(name)” to “\(folder.name)”") {
            try FileManager.default.moveItem(
                at: root.appending(path: name, directoryHint: .isDirectory),
                to: root.appending(path: folder.name, directoryHint: .isDirectory)
            )
        }
    }

    func reveal(_ path: String? = nil) {
        guard let root = folderURL else { return }
        let url = path.map { root.appending(path: $0) } ?? root
        if path == nil {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func perform(_ failure: String, _ change: () throws -> Void) {
        do {
            try change()
            lastError = nil
        } catch {
            lastError = "\(failure): \(error.localizedDescription)"
        }
        scheduleScan()
    }

    // MARK: Pending imports

    /// Reloads the pending imports and works out what each would do.
    func refresh() async {
        do {
            let pending = try await plan.pendingImports()
            var counts: [PendingImport.ID: OutcomeCounts] = [:]
            for item in pending {
                counts[item.id] = try? await dryRun(item)
            }
            self.pending = pending
            self.counts = counts
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// What importing `item` with the import sheet's default choices would
    /// do (SPEC 17.16).
    private func dryRun(_ item: PendingImport) async throws -> OutcomeCounts {
        let preview = try await plan.previewImport(.pending(item.id))
        let choices = StatementChoice.defaults(
            for: preview, suggested: item.accountId, exists: { self.plan.account(id: $0) != nil }
        )
        guard choices.contains(where: { $0.accountID != nil }) else { return OutcomeCounts() }
        let outcome = try await plan.previewImport(.pending(item.id), statements: choices.map(\.options))
        return outcome.statements.map { OutcomeCounts($0.transactions) }.reduce(OutcomeCounts(), +)
    }

    /// Dismisses a file without importing it. The server remembers it, so
    /// the folder never offers it again (SPEC 19.3).
    func dismiss(_ ids: [PendingImport.ID]) async {
        for id in ids {
            do {
                try await plan.deletePendingImport(id)
            } catch {
                lastError = error.localizedDescription
            }
        }
        await refresh()
    }

    /// The files whose transactions are all in the plan already.
    var nothingNew: [PendingImport] {
        pending.filter { counts[$0.id]?.nothingNew == true }
    }

    // MARK: Scanning

    /// Checks the folder soon. Events come in bursts, so a check already
    /// waiting is pushed back rather than repeated.
    func scheduleScan(after delay: Duration = .zero) {
        guard isMonitoring else { return }
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.scan()
        }
    }

    /// Checks the folder now, after any check already running, and returns
    /// once it's done.
    func scanNow() async {
        scanTask?.cancel()
        await scanTask?.value
        await scan()
    }

    private func scan() async {
        if isScanning {
            rescan = true
            return
        }
        isScanning = true
        defer { isScanning = false }
        repeat {
            rescan = false
            await scanOnce()
        } while rescan
    }

    private func scanOnce() async {
        guard let root = folderURL, var settings else { return }
        lastError = nil
        let fileManager = FileManager.default
        guard var listing = try? Self.list(root) else {
            issues = [.unavailable("The monitored folder “\(root.lastPathComponent)” can't be opened. It may have been moved to the Trash.")]
            return
        }

        var problems: [FolderIssue] = []
        let (folders, changes) = FolderLayout.update(settings.folders, accounts: plan.accounts, listing: listing)
        for change in changes {
            do {
                switch change {
                case .create(let name):
                    try fileManager.createDirectory(
                        at: root.appending(path: name, directoryHint: .isDirectory), withIntermediateDirectories: false
                    )
                case .rename(let from, let to):
                    try fileManager.moveItem(
                        at: root.appending(path: from, directoryHint: .isDirectory),
                        to: root.appending(path: to, directoryHint: .isDirectory)
                    )
                }
            } catch {
                problems.append(.failed(error.localizedDescription))
            }
        }
        if folders != settings.folders {
            settings.folders = folders
            settings.save(planID: plan.plan.id, to: defaults)
            self.settings = settings
        }
        if !changes.isEmpty, let fresh = try? Self.list(root) { listing = fresh }

        let (present, folderIssues) = FolderLayout.check(folders, accounts: plan.accounts, listing: listing)
        problems += folderIssues

        var added = false
        var unsettled = false
        for (accountID, folderName) in present {
            let directory = root.appending(path: folderName, directoryHint: .isDirectory)
            let files: [(name: String, stamp: FileStamp)]
            do {
                files = try Self.statements(in: directory)
            } catch {
                problems.append(.failed("“\(folderName)” can't be read: \(error.localizedDescription)"))
                continue
            }
            for (name, stamp) in files {
                let path = "\(folderName)/\(name)"
                if sent[path] == stamp {
                    if let message = unreadable[path] { problems.append(.unreadable(path: path, message: message)) }
                    continue
                }
                if stamp.modified.timeIntervalSinceNow > -Self.settleTime {
                    unsettled = true
                    continue
                }
                unreadable[path] = nil
                if stamp.size > Self.maxFileSize {
                    unreadable[path] = "It's too large to be a bank statement."
                } else {
                    do {
                        let data = try Data(contentsOf: directory.appending(path: name))
                        _ = try await plan.addPendingImport(data, fileName: name, accountID: accountID)
                        added = true
                        log.info("Picked up \(path, privacy: .private)")
                    } catch let error as APIClient.ServerError where error.status == 409 {
                        // The plan has had this file before (SPEC 19.4).
                    } catch let error as APIClient.ServerError where error.status == 400 || error.status == 413 {
                        unreadable[path] = error.message
                    } catch {
                        // The server or the disk failed: try again next time.
                        lastError = "Couldn't pick up “\(name)”: \(error.localizedDescription)"
                        continue
                    }
                }
                sent[path] = stamp
                if let message = unreadable[path] { problems.append(.unreadable(path: path, message: message)) }
            }
        }

        issues = problems
        if added { await refresh() }
        if unsettled { scheduleScan(after: .seconds(Self.settleTime)) }
    }

    /// The visible folders and files directly in `url`.
    private static func list(_ url: URL) throws -> FolderListing {
        let entries = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: [.skipsHiddenFiles]
        )
        var listing = FolderListing()
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if values?.isDirectory == true && values?.isPackage != true {
                listing.folders.append(entry.lastPathComponent)
            } else {
                listing.files.append(entry.lastPathComponent)
            }
        }
        return listing
    }

    /// The statements directly in an account's folder, oldest first, so
    /// pending imports keep the order they were dropped in.
    private static func statements(in directory: URL) throws -> [(name: String, stamp: FileStamp)] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        return try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        )
        .compactMap { url -> (String, FileStamp)? in
            guard FolderLayout.isStatement(url.lastPathComponent),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { return nil }
            return (url.lastPathComponent, FileStamp(size: values.fileSize ?? 0, modified: values.contentModificationDate ?? .distantPast))
        }
        .sorted { ($0.1.modified, $0.0) < ($1.1.modified, $1.0) }
    }
}

/// A file's size and modification date, to tell when it has changed.
struct FileStamp: Hashable, Sendable {
    let size: Int
    let modified: Date
}

/// An FSEvents stream on a folder and everything in it, delivered on the
/// main queue. Events are coalesced over a second; the handler only learns
/// that something changed, and checks the folder itself.
@MainActor
final class FolderEvents {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor () -> Void

    init(watching url: URL, onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            MainActor.assumeIsolated {
                Unmanaged<FolderEvents>.fromOpaque(info).takeUnretainedValue().onChange()
            }
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [url.path(percentEncoded: false)] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags
        ) else {
            log.error("Couldn't watch the monitored folder")
            return
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    /// Must be called before the last reference goes: the stream holds an
    /// unretained pointer to this object.
    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
