import Foundation
import Testing
@testable import MyBudget

/// The monitored folder end to end: a real folder in the test host's
/// container, watched by `ImportInbox`, against the bundled server.
@MainActor
@Suite(.serialized)
struct ImportInboxTests {
    private struct Fixture {
        let server: ServerProcess
        let plan: PlanModel
        let inbox: ImportInbox
        let root: URL
        let defaults: UserDefaults
        let checking: Account
    }

    private func makeFixture() async throws -> Fixture {
        let server = ServerProcess(dataDirectory: nil)
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()
        let checking = try await plan.addAccount(NewAccount(
            name: "Checking", type: .checking, startingBalance: 2_500_000, startingDate: "2026-10-01"
        ))
        _ = try await plan.addAccount(NewAccount(name: "Visa: Gold", type: .creditCard, startingBalance: 0, startingDate: nil))
        let root = FileManager.default.temporaryDirectory
            .appending(path: "inbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: "ImportInboxTests-\(UUID().uuidString)"))
        let inbox = ImportInbox(plan: plan, defaults: defaults)
        try inbox.choose(root)
        await inbox.scanNow()
        return Fixture(server: server, plan: plan, inbox: inbox, root: root, defaults: defaults, checking: checking)
    }

    private func cleanUp(_ fixture: Fixture) {
        fixture.inbox.stopMonitoring()
        fixture.server.stop()
        try? FileManager.default.removeItem(at: fixture.root)
    }

    /// Writes a file dated a minute ago, so the check doesn't wait for it to
    /// settle.
    private func drop(_ data: Data, at url: URL) throws {
        try data.write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(-60)], ofItemAtPath: url.path(percentEncoded: false)
        )
    }

    private func folders(in root: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: root.path(percentEncoded: false)))
    }

    @Test func makesAFolderForEachAccount() async throws {
        let fixture = try await makeFixture()
        defer { cleanUp(fixture) }
        #expect(fixture.inbox.isMonitoring)
        #expect(try folders(in: fixture.root) == ["Checking", "Visa_ Gold"])
        #expect(fixture.inbox.issues.isEmpty)
    }

    @Test func picksUpANewStatementOnce() async throws {
        let fixture = try await makeFixture()
        defer { cleanUp(fixture) }
        let folder = fixture.root.appending(path: "Checking", directoryHint: .isDirectory)

        try drop(BundledImportTests.statement, at: folder.appending(path: "October.ofx"))
        await fixture.inbox.scanNow()
        let item = try #require(fixture.inbox.pending.first)
        #expect(fixture.inbox.pending.count == 1)
        #expect(item.fileName == "October.ofx")
        #expect(item.accountId == fixture.checking.id)
        #expect(fixture.inbox.pending(for: fixture.checking.id) == [item])
        // SPEC 17.16, with the folder's account: all three are new.
        #expect(fixture.inbox.counts[item.id]?.new == 3)
        // Nothing reaches the register until it's imported.
        #expect(fixture.plan.transactions.count == 1)

        // The same bytes under another name, or the file touched, aren't
        // offered again (SPEC 19.4).
        try drop(BundledImportTests.statement, at: folder.appending(path: "October copy.ofx"))
        try drop(BundledImportTests.statement, at: folder.appending(path: "October.ofx"))
        await fixture.inbox.scanNow()
        #expect(fixture.inbox.pending == [item])

        // Imported, it leaves the inbox, and a copy dropped later stays out.
        _ = try await fixture.plan.importFile(
            .pending(item.id), statements: [StatementOptions(accountId: fixture.checking.id)]
        )
        await fixture.inbox.refresh()
        #expect(fixture.inbox.pending.isEmpty)
        try drop(BundledImportTests.statement, at: folder.appending(path: "Again.qfx"))
        await fixture.inbox.scanNow()
        #expect(fixture.inbox.pending.isEmpty)
    }

    @Test func waitsForAFileStillBeingWritten() async throws {
        let fixture = try await makeFixture()
        defer { cleanUp(fixture) }
        try BundledImportTests.statement.write(to: fixture.root.appending(path: "Checking/New.ofx"))
        await fixture.inbox.scanNow()
        #expect(fixture.inbox.pending.isEmpty)
    }

    @Test func warnsAboutWhatIsntInAnAccountsFolder() async throws {
        let fixture = try await makeFixture()
        defer { cleanUp(fixture) }
        let fileManager = FileManager.default
        try fileManager.moveItem(
            at: fixture.root.appending(path: "Checking"), to: fixture.root.appending(path: "Chequing")
        )
        try drop(BundledImportTests.statement, at: fixture.root.appending(path: "Loose.ofx"))
        try drop(Data("not a statement".utf8), at: fixture.root.appending(path: "Visa_ Gold/Bad.ofx"))
        await fixture.inbox.scanNow()

        let issues = Set(fixture.inbox.issues)
        #expect(issues.contains(.missingFolder(fixture.checking.id, folder: "Checking")))
        #expect(issues.contains(.unknownFolder("Chequing", suggested: fixture.checking.id)))
        #expect(issues.contains(.looseFiles(["Loose.ofx"])))
        #expect(issues.contains { if case .unreadable(path: "Visa_ Gold/Bad.ofx", _) = $0 { true } else { false } })
        #expect(fixture.inbox.pending.isEmpty)

        // Use for Checking puts the folder back, and its files are seen.
        fixture.inbox.useFolder("Chequing", for: fixture.checking.id)
        await fixture.inbox.scanNow()
        #expect(try folders(in: fixture.root).contains("Checking"))
        #expect(!fixture.inbox.issues.contains(.missingFolder(fixture.checking.id, folder: "Checking")))
    }

    @Test func renamesTheFolderWithItsAccount() async throws {
        let fixture = try await makeFixture()
        defer { cleanUp(fixture) }
        try await fixture.plan.update(fixture.checking, AccountPatch(name: "Everyday"))
        await fixture.inbox.scanNow()
        #expect(try folders(in: fixture.root) == ["Everyday", "Visa_ Gold"])
        #expect(fixture.inbox.issues.isEmpty)
    }

    /// FSEvents, not a manual check, picks up a file dropped while running.
    @Test func noticesAFileDroppedWhileRunning() async throws {
        let fixture = try await makeFixture()
        defer { cleanUp(fixture) }
        try drop(BundledImportTests.statement, at: fixture.root.appending(path: "Checking/Dropped.ofx"))
        for _ in 0..<80 where fixture.inbox.pending.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(fixture.inbox.pending.map(\.fileName) == ["Dropped.ofx"])
    }

    @Test func remembersTheFolderAcrossLaunches() async throws {
        let fixture = try await makeFixture()
        defer { cleanUp(fixture) }
        let reopened = ImportInbox(plan: fixture.plan, defaults: fixture.defaults)
        let task = Task { await reopened.run() }
        defer { task.cancel() }
        for _ in 0..<50 where !reopened.isMonitoring { try await Task.sleep(for: .milliseconds(20)) }
        #expect(reopened.folderURL?.standardizedFileURL == fixture.inbox.folderURL?.standardizedFileURL)
    }
}
