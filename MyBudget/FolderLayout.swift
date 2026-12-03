import Foundation

/// The folder an account's statements go in, inside the plan's monitored
/// folder. `accountName` is the account's name when the folder was named,
/// so a renamed account can rename its folder.
struct AccountFolder: Codable, Hashable, Sendable {
    var name: String
    var accountName: String
}

/// What's directly inside the monitored folder.
struct FolderListing: Hashable, Sendable {
    var folders: [String] = []
    var files: [String] = []
}

/// Something wrong with the monitored folder that the user should fix.
enum FolderIssue: Hashable, Identifiable, Sendable {
    /// The monitored folder itself can't be found or opened.
    case unavailable(String)
    /// An account's folder isn't there: deleted, moved or renamed in Finder.
    case missingFolder(Account.ID, folder: String)
    /// A folder that isn't any account's. `suggested` is the account it
    /// most likely belongs to: the only one whose folder is missing.
    case unknownFolder(String, suggested: Account.ID?)
    /// Statements dropped straight into the monitored folder, outside any
    /// account's folder.
    case looseFiles([String])
    /// A file that isn't a statement the server can read (SPEC 17.2 to 17.5).
    case unreadable(path: String, message: String)
    /// A folder the app couldn't create, rename or read.
    case failed(String)

    var id: Self { self }
}

/// The monitored folder's layout: one folder per account, named after it.
/// Everything here is worked out from listings, so it can be tested without
/// touching the disk; `ImportInbox` does the file system work.
enum FolderLayout {
    /// The extensions of the files the app picks up, as for Import File.
    static let statementExtensions: Set<String> = ["ofx", "qfx"]

    static func isStatement(_ fileName: String) -> Bool {
        statementExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    /// An account name made safe as a folder name, by the rules the server
    /// uses for plan files (SPEC 15.3): characters Finder or other systems
    /// can't take become `_`, the name is cut to 200 bytes, and white space
    /// and dots are trimmed from its ends. `empty` is the name when nothing
    /// is left.
    static func safeName(_ name: String, empty: String = "Account") -> String {
        let unsafe = Set("/\\:*?\"<>|")
        var result = String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F || unsafe.contains(Character(scalar)) ? "_" : scalar
        }))
        while result.utf8.count > 200 { result.removeLast() }
        let trimmed = result.unicodeScalars.drop { isTrimmed($0) }.reversed().drop { isTrimmed($0) }.reversed()
        result = String(String.UnicodeScalarView(trimmed))
        return result.isEmpty ? empty : result
    }

    private static func isTrimmed(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "." || scalar.properties.isWhitespace
    }

    /// How the file system compares names: macOS volumes ignore case by
    /// default.
    static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
    }

    /// What to change on disk.
    enum Change: Hashable, Sendable {
        case create(String)
        case rename(from: String, to: String)
    }

    /// Brings the account folders up to date with the plan's accounts.
    ///
    /// - A deleted account's entry goes; its folder stays, as an unknown one.
    /// - An open account without a folder gets one, named after it, with
    ///   " (2)" and so on when another account's folder has that name. A
    ///   folder that's already there with that name is used as it is.
    /// - A renamed account's folder is renamed with it, when it's there and
    ///   the new name is free.
    ///
    /// A folder that has gone missing isn't made again: the user is warned
    /// instead (`issues`), since it may have been renamed by mistake.
    static func update(
        _ folders: [Account.ID: AccountFolder], accounts: [Account], listing: FolderListing
    ) -> (folders: [Account.ID: AccountFolder], changes: [Change]) {
        let ids = Set(accounts.map(\.id))
        var folders = folders.filter { ids.contains($0.key) }
        var changes: [Change] = []
        var onDisk = Set(listing.folders.map(key))

        func taken(_ name: String, by owner: Account.ID?) -> Bool {
            folders.contains { $0.key != owner && key($0.value.name) == key(name) }
        }
        func freeName(for account: Account) -> String {
            let base = safeName(account.name)
            var name = base
            var n = 2
            while taken(name, by: account.id) {
                name = "\(base) (\(n))"
                n += 1
            }
            return name
        }

        for account in accounts {
            if var folder = folders[account.id] {
                guard folder.accountName != account.name else { continue }
                let new = freeName(for: account)
                folder.accountName = account.name
                if key(new) == key(folder.name) {
                    folders[account.id] = folder
                    continue
                }
                if onDisk.contains(key(folder.name)) && !onDisk.contains(key(new)) {
                    changes.append(.rename(from: folder.name, to: new))
                    onDisk.remove(key(folder.name))
                    onDisk.insert(key(new))
                    folder.name = new
                } else if !onDisk.contains(key(folder.name)) {
                    // Its folder is missing anyway: warn under the new name.
                    folder.name = new
                }
                folders[account.id] = folder
            } else if !account.closed {
                let name = freeName(for: account)
                folders[account.id] = AccountFolder(name: name, accountName: account.name)
                if !onDisk.contains(key(name)) {
                    changes.append(.create(name))
                    onDisk.insert(key(name))
                }
            }
        }
        return (folders, changes)
    }

    /// The account folders that are there, under the names they have on
    /// disk, and what's wrong with the rest.
    static func check(
        _ folders: [Account.ID: AccountFolder], accounts: [Account], listing: FolderListing
    ) -> (present: [(account: Account.ID, folder: String)], issues: [FolderIssue]) {
        let onDisk = Dictionary(listing.folders.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var present: [(Account.ID, String)] = []
        var missing: [Account.ID] = []
        var issues: [FolderIssue] = []

        for account in accounts {
            guard let folder = folders[account.id] else { continue }
            if let actual = onDisk[key(folder.name)] {
                present.append((account.id, actual))
            } else if !account.closed {
                missing.append(account.id)
                issues.append(.missingFolder(account.id, folder: folder.name))
            }
        }

        let known = Set(folders.values.map { key($0.name) })
        let suggested = missing.count == 1 ? missing.first : nil
        for name in listing.folders.sorted() where !known.contains(key(name)) {
            issues.append(.unknownFolder(name, suggested: suggested))
        }

        let loose = listing.files.filter(isStatement).sorted()
        if !loose.isEmpty { issues.append(.looseFiles(loose)) }
        return (present, issues)
    }
}
