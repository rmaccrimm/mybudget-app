import Foundation
import Testing
@testable import MyBudget

private func account(_ id: String, _ name: String, closed: Bool = false) -> Account {
    Account(
        id: id, name: name, type: .checking, onBudget: true, closed: closed, note: nil,
        balance: 0, clearedBalance: 0, unclearedBalance: 0, transferPayeeId: "p-\(id)", paymentCategoryId: nil
    )
}

private func folder(_ name: String, for accountName: String? = nil) -> AccountFolder {
    AccountFolder(name: name, accountName: accountName ?? name)
}

struct FolderNameTests {
    @Test(arguments: [
        ("Checking", "Checking"),
        ("Bills/Rent: 2027", "Bills_Rent_ 2027"),
        (" .hidden. ", "hidden"),
        ("...", "Account"),
        ("A*B?C\"D<E>F|G\\H", "A_B_C_D_E_F_G_H"),
        ("Tab\there", "Tab_here"),
    ])
    func makesNamesSafe(name: String, expected: String) {
        #expect(FolderLayout.safeName(name) == expected)
    }

    @Test func cutsLongNamesToWholeCharacters() {
        let name = FolderLayout.safeName(String(repeating: "é", count: 150))
        #expect(name.utf8.count <= 200)
        #expect(name == String(repeating: "é", count: 100))
    }

    @Test(arguments: ["statement.ofx", "STATEMENT.QFX", "a.b.Ofx"])
    func picksUpStatements(name: String) {
        #expect(FolderLayout.isStatement(name))
    }

    @Test(arguments: ["notes.txt", "ofx", "statement.ofx.download", "statement.csv"])
    func ignoresOtherFiles(name: String) {
        #expect(!FolderLayout.isStatement(name))
    }
}

struct FolderUpdateTests {
    @Test func createsAFolderForEachOpenAccount() {
        let accounts = [account("a", "Checking"), account("b", "Visa"), account("c", "Old", closed: true)]
        let (folders, changes) = FolderLayout.update([:], accounts: accounts, listing: FolderListing())
        #expect(folders == ["a": folder("Checking"), "b": folder("Visa")])
        #expect(changes == [.create("Checking"), .create("Visa")])
    }

    @Test func usesAFolderThatIsAlreadyThere() {
        let (folders, changes) = FolderLayout.update(
            [:], accounts: [account("a", "Checking")], listing: FolderListing(folders: ["checking"])
        )
        #expect(folders == ["a": folder("Checking")])
        #expect(changes.isEmpty)
    }

    @Test func numbersAccountsThatShareAName() {
        let accounts = [account("a", "Savings"), account("b", "Savings"), account("c", "savings")]
        let (folders, _) = FolderLayout.update([:], accounts: accounts, listing: FolderListing())
        #expect(folders["a"]?.name == "Savings")
        #expect(folders["b"]?.name == "Savings (2)")
        #expect(folders["c"]?.name == "savings (3)")
    }

    @Test func renamesTheFolderWithItsAccount() {
        let (folders, changes) = FolderLayout.update(
            ["a": folder("Checking")], accounts: [account("a", "Everyday")],
            listing: FolderListing(folders: ["Checking"])
        )
        #expect(folders == ["a": folder("Everyday")])
        #expect(changes == [.rename(from: "Checking", to: "Everyday")])
    }

    @Test func keepsTheFolderWhenTheNewNameIsTaken() {
        let (folders, changes) = FolderLayout.update(
            ["a": folder("Checking")], accounts: [account("a", "Everyday")],
            listing: FolderListing(folders: ["Checking", "Everyday"])
        )
        #expect(folders == ["a": folder("Checking", for: "Everyday")])
        #expect(changes.isEmpty)
    }

    @Test func neverRemakesAMissingFolder() {
        let (folders, changes) = FolderLayout.update(
            ["a": folder("Checking")], accounts: [account("a", "Checking")], listing: FolderListing()
        )
        #expect(folders == ["a": folder("Checking")])
        #expect(changes.isEmpty)
    }

    @Test func forgetsDeletedAccounts() {
        let (folders, _) = FolderLayout.update(
            ["a": folder("Checking"), "gone": folder("Old")], accounts: [account("a", "Checking")],
            listing: FolderListing(folders: ["Checking", "Old"])
        )
        #expect(folders == ["a": folder("Checking")])
    }
}

struct FolderCheckTests {
    @Test func findsAccountFoldersIgnoringCase() {
        let (present, issues) = FolderLayout.check(
            ["a": folder("Checking")], accounts: [account("a", "Checking")],
            listing: FolderListing(folders: ["CHECKING"])
        )
        #expect(present.map(\.folder) == ["CHECKING"])
        #expect(issues.isEmpty)
    }

    @Test func warnsAboutMissingAndUnknownFolders() {
        let accounts = [account("a", "Checking"), account("b", "Visa")]
        let (_, issues) = FolderLayout.check(
            ["a": folder("Checking"), "b": folder("Visa")], accounts: accounts,
            listing: FolderListing(folders: ["Chequing", "Visa"])
        )
        #expect(issues == [
            .missingFolder("a", folder: "Checking"),
            .unknownFolder("Chequing", suggested: "a"),
        ])
    }

    @Test func suggestsNothingWhenSeveralFoldersAreMissing() {
        let accounts = [account("a", "Checking"), account("b", "Visa")]
        let (_, issues) = FolderLayout.check(
            ["a": folder("Checking"), "b": folder("Visa")], accounts: accounts,
            listing: FolderListing(folders: ["Stuff"])
        )
        #expect(issues.contains(.unknownFolder("Stuff", suggested: nil)))
    }

    @Test func closedAccountsMayLoseTheirFolders() {
        let (_, issues) = FolderLayout.check(
            ["a": folder("Old")], accounts: [account("a", "Old", closed: true)], listing: FolderListing()
        )
        #expect(issues.isEmpty)
    }

    @Test func warnsAboutStatementsOutsideAccountFolders() {
        let (_, issues) = FolderLayout.check(
            [:], accounts: [], listing: FolderListing(files: ["b.qfx", "notes.txt", "a.ofx"])
        )
        #expect(issues == [.looseFiles(["a.ofx", "b.qfx"])])
    }
}

struct PendingImportDecodingTests {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    @Test func decodesAPendingImport() throws {
        // SPEC 19.1's example.
        let json = """
            {"id": "PENDING_ID", "file_name": "October.ofx", "account_id": "CHECKING_ID",
             "received": "2026-11-05", "sha256": "ab12", "transaction_count": 3}
            """
        let item = try decoder.decode(PendingImport.self, from: Data(json.utf8))
        #expect(item.fileName == "October.ofx")
        #expect(item.accountId == "CHECKING_ID")
        #expect(item.transactionCount == 3)
    }

    @Test func countsOutcomes() throws {
        // SPEC 17.16's example, cut to its transactions.
        let json = """
            [{"import_id": "1", "type": null, "date": "2026-10-05", "amount": -120000, "name": null, "memo": null,
              "outcome": {"status": "matched", "transaction_id": "SHOP_TXN_ID"}},
             {"import_id": "2", "type": null, "date": "2026-10-15", "amount": 1800000, "name": null, "memo": null,
              "outcome": {"status": "new", "transaction_id": null}},
             {"import_id": "3", "type": null, "date": "2026-10-20", "amount": -64990, "name": null, "memo": null,
              "outcome": {"status": "duplicate", "transaction_id": "POWER_TXN_ID"}},
             {"import_id": "4", "type": null, "date": "2026-10-20", "amount": -64990, "name": null, "memo": null,
              "outcome": null}]
            """
        let transactions = try decoder.decode([BankTransaction].self, from: Data(json.utf8))
        let counts = OutcomeCounts(transactions)
        #expect(counts == {
            var expected = OutcomeCounts()
            (expected.new, expected.matched, expected.duplicates) = (1, 1, 1)
            return expected
        }())
        #expect(counts.summary == "1 new · 1 matched · 1 already imported")
        #expect(!counts.nothingNew)
    }

    @Test func countsTransactionsBeforeTheStartAsNothingNew() throws {
        // SPEC 17.16 and 17.17: a bank transaction dated before the account's
        // starting balance is skipped, so it adds nothing.
        let json = """
            [{"import_id": "1", "type": null, "date": "2026-09-28", "amount": -5000, "name": null, "memo": null,
              "outcome": {"status": "before_start", "transaction_id": null}},
             {"import_id": "2", "type": null, "date": "2026-09-30", "amount": -7000, "name": null, "memo": null,
              "outcome": {"status": "before_start", "transaction_id": null}},
             {"import_id": "3", "type": null, "date": "2026-10-20", "amount": -64990, "name": null, "memo": null,
              "outcome": {"status": "duplicate", "transaction_id": "POWER_TXN_ID"}}]
            """
        let transactions = try decoder.decode([BankTransaction].self, from: Data(json.utf8))
        #expect(transactions.map(\.outcome?.status) == [.beforeStart, .beforeStart, .duplicate])
        #expect(transactions[0].outcome?.transactionId == nil)
        let counts = OutcomeCounts(transactions)
        #expect((counts.new, counts.matched, counts.duplicates, counts.beforeStart) == (0, 0, 1, 2))
        #expect(counts.summary == "1 already imported · 2 before starting balance")
        #expect(counts.nothingNew)
        #expect((counts + counts).beforeStart == 4)
    }

    @Test func decodesTransactionsSkippedBeforeTheStart() throws {
        // SPEC 17.7: each statement's result lists them, as bank data.
        let json = """
            {"account_id": "CHECKING_ID", "imported": [], "matched": [], "duplicates": [],
             "before_start": [{"id": "1", "date": "2026-09-28", "amount": -5000,
                               "payee_name": "CORNER SHOP", "memo": null}]}
            """
        let result = try decoder.decode(StatementResult.self, from: Data(json.utf8))
        #expect(result.beforeStart == [
            SkippedTransaction(id: "1", date: "2026-09-28", amount: -5000, payeeName: "CORNER SHOP", memo: nil)
        ])

        // A server from before SPEC 17.17 sends none.
        let older = """
            {"account_id": "CHECKING_ID", "imported": [], "matched": [], "duplicates": []}
            """
        #expect(try decoder.decode(StatementResult.self, from: Data(older.utf8)).beforeStart.isEmpty)
    }

    @Test func sendsThePendingImportInsteadOfTheFile() throws {
        let body = APIClient.ImportBody(.pending("P"), statements: [nil, StatementOptions(accountId: "A")])
        let json = String(decoding: try APIClient.encoder.encode(body), as: UTF8.self)
        #expect(!json.contains("\"file\""))
        #expect(json.contains(#""pending_import_id":"P""#))
        #expect(json.contains(#""statements":[null,{"#))
    }

    @Test func sendsNoStatementsForAPlainPreview() throws {
        let body = APIClient.ImportBody(.file(Data("x".utf8)), statements: nil)
        let json = String(decoding: try APIClient.encoder.encode(body), as: UTF8.self)
        #expect(json == #"{"file":"eA=="}"#)
    }

    @Test func suggestsTheFoldersAccountForAOneStatementFile() throws {
        let json = """
            {"statements": [{"type": "bank", "bank_id": null, "account_number": "1", "account_type": null,
              "currency_code": null, "start_date": null, "end_date": null, "ledger_balance": null,
              "ledger_balance_date": null, "account_id": "SAVINGS", "swap_payee_memo": true,
              "invert_amounts": false, "transactions": []}]}
            """
        let preview = try decoder.decode(ImportPreview.self, from: Data(json.utf8))
        let all: Set<Account.ID> = ["CHECKING", "SAVINGS"]
        let fromFolder = StatementChoice.defaults(for: preview, suggested: "CHECKING", exists: all.contains)
        #expect(fromFolder == [StatementChoice(accountID: "CHECKING", swapPayeeMemo: true, invertAmounts: false)])
        let deletedFolder = StatementChoice.defaults(for: preview, suggested: "GONE", exists: all.contains)
        #expect(deletedFolder.first?.accountID == "SAVINGS")
    }
}

struct PlanFileTests {
    @Test func namesFilesAsTheServerDoes() {
        let plan = Plan(id: "3f9a2c1e-0000-4000-8000-000000000000", name: "Bills/Rent: 2027", currencyCode: "USD")
        #expect(PlanFile.candidateNames(for: plan) == [
            "Bills_Rent_ 2027 (3f9a2c1e-0000-4000-8000-000000000000).sqlite",
            "Bills_Rent_ 2027 (3f9a2c1e).sqlite",
            "Bills_Rent_ 2027.sqlite",
        ])
    }

    @Test func namesAnEmptySafeNamePlan() {
        let plan = Plan(id: "abc", name: "...", currencyCode: "USD")
        #expect(PlanFile.candidateNames(for: plan).last == "Plan.sqlite")
    }

    @Test func prefersTheSuffixedFile() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = Plan(id: "3f9a2c1e-0000-4000-8000-000000000000", name: "household", currencyCode: "USD")
        #expect(PlanFile.url(for: plan, in: directory) == nil)
        for name in ["Household.sqlite", "household (3f9a2c1e).sqlite"] {
            try Data().write(to: directory.appending(path: name))
        }
        #expect(PlanFile.url(for: plan, in: directory)?.lastPathComponent == "household (3f9a2c1e).sqlite")
    }
}
