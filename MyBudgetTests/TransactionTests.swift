import Foundation
import Testing
@testable import MyBudget

struct TransactionRuleTests {
    @Test func decodesTheServersTransaction() throws {
        // SPEC 10.1's example response.
        let json = """
        {"id": "SPLIT_ID", "account_id": "CHECKING_ID", "date": "2026-10-06", "amount": -90000,
         "payee_id": "MEGASTORE_ID", "category_id": null, "memo": null,
         "cleared": "uncleared", "approved": true, "flag_color": null,
         "transfer_account_id": null, "transfer_transaction_id": null,
         "subtransactions": [{"amount": -60000, "category_id": "GROCERIES_ID", "memo": null},
                             {"amount": -30000, "category_id": "HOUSEHOLD_ID", "memo": "light bulbs"}]}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let transaction = try decoder.decode(Transaction.self, from: Data(json.utf8))
        #expect(transaction.accountId == "CHECKING_ID")
        #expect(transaction.cleared == .uncleared)
        #expect(transaction.isSplit)
        #expect(!transaction.isTransfer)
        #expect(transaction.subtransactions[1].memo == "light bulbs")
    }

    @Test func registerListsAnAccountNewestFirst() {
        let transactions = [
            Self.transaction("a", account: "checking", amount: 2_500_000),
            Self.transaction("b", account: "savings", amount: 100_000),
            Self.transaction("c", account: "checking", amount: -120_000),
            Self.transaction("d", account: "checking", amount: -30_000),
        ]
        #expect(Transaction.register(transactions, accountID: "checking").map(\.id) == ["d", "c", "a"])
        #expect(Transaction.register(transactions, accountID: nil).map(\.id) == ["d", "c", "b", "a"])
    }

    @Test func resolvesPayeeNames() {
        let payees = [
            Payee(id: "shop", name: "Corner Shop", transferAccountId: nil),
            Payee(id: "to-checking", name: "Transfer : Checking", transferAccountId: "checking"),
            Payee(id: "to-savings", name: "Transfer : Savings", transferAccountId: "savings"),
            Payee(id: "fake", name: "Transfer : Savings", transferAccountId: nil),
        ]
        func resolve(_ text: String, allowTransfers: Bool = true) -> PayeeChoice {
            .resolve(text, in: payees, ownAccount: "checking", allowTransfers: allowTransfers)
        }
        #expect(resolve("") == .none)
        #expect(resolve("  ") == .none)
        #expect(resolve("Corner Shop") == .existing("shop"))
        #expect(resolve("corner shop ") == .existing("shop"))
        #expect(resolve("Bakery") == .named("Bakery"))
        // SPEC 6.6: a transfer payee may share an ordinary payee's name.
        #expect(resolve("Transfer : Savings") == .existing("to-savings"))
        #expect(resolve("Transfer : Savings", allowTransfers: false) == .existing("fake"))
        // SPEC 9.2: no transfer from an account to itself.
        #expect(resolve("Transfer : Checking") == .named("Transfer : Checking"))
    }

    @Test func categoriesFollowTheAccounts() {
        let checking = AccountRuleTests.account("checking", .checking)
        let visa = AccountRuleTests.account("visa", .creditCard)
        let house = AccountRuleTests.account("house", .otherAsset)
        let loan = AccountRuleTests.account("loan", .otherLiability)
        #expect(CategoryRule.of(account: checking, transferTo: nil) == .required)
        #expect(CategoryRule.of(account: house, transferTo: nil) == .noneForTracking)
        // SPEC 9.3.
        #expect(CategoryRule.of(account: checking, transferTo: visa) == .noneForTransfer)
        #expect(CategoryRule.of(account: house, transferTo: loan) == .noneForTransfer)
        #expect(CategoryRule.of(account: checking, transferTo: house) == .required)
        #expect(CategoryRule.of(account: house, transferTo: checking) == .required)
    }

    @Test func newTransactionSendsAPayeeByIdOrName() throws {
        var new = NewTransaction(
            accountId: "checking", date: "2026-10-04", amount: -120_000,
            payee: .named("Corner Shop"), categoryId: "groceries", memo: nil,
            cleared: .uncleared, flagColor: nil
        )
        var body = try Self.json(new)
        #expect(body.keys.sorted() == ["account_id", "amount", "category_id", "cleared", "date", "payee_name"])
        #expect(body["payee_name"] as? String == "Corner Shop")

        new.payee = .existing("shop")
        new.categoryId = nil
        body = try Self.json(new)
        #expect(body["payee_id"] as? String == "shop")
        #expect(body["category_id"] == nil)
    }

    @Test func patchSendsOnlyWhatChanged() throws {
        #expect(try Self.json(TransactionPatch(cleared: .cleared)).keys.sorted() == ["cleared"])
        #expect(TransactionPatch().isEmpty)

        let cleared = try Self.json(TransactionPatch(payee: PayeeChoice.none, memo: .some(nil), flagColor: .some(nil)))
        #expect(cleared.keys.sorted() == ["flag_color", "memo", "payee_id"])
        #expect(cleared.values.allSatisfy { $0 is NSNull })

        let renamed = try Self.json(TransactionPatch(payee: .named("Bakery"), categoryId: .some("bread")))
        #expect(renamed.keys.sorted() == ["category_id", "payee_name"])
    }

    @Test func readsAndShowsPlanDates() throws {
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let date = try #require(PlanDate.date(from: "2026-10-04", timeZone: losAngeles))
        #expect(PlanDate.string(from: date, timeZone: losAngeles) == "2026-10-04")
        #expect(PlanDate.date(from: "2026-13-01") == nil)
        #expect(PlanDate.display("2026-10-04", timeZone: losAngeles, locale: Locale(identifier: "en_US")) == "10/4/2026")
    }

    static func transaction(_ id: String, account: String, amount: Int, date: String = "2026-10-01") -> Transaction {
        Transaction(
            id: id, accountId: account, date: date, amount: amount, payeeId: nil, categoryId: nil,
            memo: nil, cleared: .uncleared, approved: true, flagColor: nil,
            transferAccountId: nil, transferTransactionId: nil, subtransactions: []
        )
    }

    static func json(_ body: some Encodable) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: APIClient.encoder.encode(body)) as! [String: Any]
    }
}

/// `PlanModel` against the bundled server, kept in memory.
@MainActor
@Suite(.serialized)
struct BundledTransactionTests {
    @Test func addsEditsAndDeletesTransactions() async throws {
        let server = ServerProcess(dataDirectory: nil)
        defer { server.stop() }
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()

        let checking = try await plan.addAccount(NewAccount(
            name: "Checking", type: .checking, startingBalance: 1_000_000, startingDate: "2026-10-01"
        ))
        let groceries = try await plan.addCategory(name: "Groceries", to: .new("Everyday"))
        #expect(plan.userCategoryGroups.map(\.name) == ["Everyday"])

        let shop = try await plan.addTransaction(NewTransaction(
            accountId: checking.id, date: "2026-10-04", amount: -120_000,
            payee: .named("Corner Shop"), categoryId: groceries.id, memo: "weekly shop",
            cleared: .uncleared, flagColor: nil
        ))
        // The payee was created by name (SPEC 6.5), and the balance moved.
        #expect(plan.payeeName(shop.payeeId) == "Corner Shop")
        #expect(plan.account(id: checking.id)?.balance == 880_000)
        #expect(plan.account(id: checking.id)?.unclearedBalance == -120_000)
        #expect(Transaction.register(plan.transactions, accountID: checking.id).map(\.id).first == shop.id)
        #expect(plan.lastCategory(forPayee: try #require(shop.payeeId)) == groceries.id)

        try await plan.update(shop, TransactionPatch(cleared: .cleared, flagColor: .some(.green)))
        let edited = try #require(plan.transaction(id: shop.id))
        #expect(edited.cleared == .cleared)
        #expect(edited.flagColor == .green)
        #expect(edited.memo == "weekly shop")
        #expect(plan.account(id: checking.id)?.clearedBalance == 880_000)

        try await plan.delete([edited])
        #expect(plan.transaction(id: shop.id) == nil)
        #expect(plan.account(id: checking.id)?.balance == 1_000_000)
    }

    /// The Plan page may show the month while a transaction or account
    /// changes elsewhere, so the loaded month follows those changes.
    @Test func theLoadedMonthFollowsTransactionsAndAccounts() async throws {
        let server = ServerProcess(dataDirectory: nil)
        defer { server.stop() }
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()
        plan.selectMonth(BudgetMonth(year: 2026, month: 10))

        // No month is loaded until something asks for one.
        let checking = try await plan.addAccount(NewAccount(
            name: "Checking", type: .checking, startingBalance: 1_000_000, startingDate: "2026-10-01"
        ))
        #expect(plan.month == nil)
        let groceries = try await plan.addCategory(name: "Groceries", to: .new("Everyday"))
        try await plan.loadMonth()
        let readyToAssign = try #require(plan.month?.readyToAssign)

        let shop = try await plan.addTransaction(NewTransaction(
            accountId: checking.id, date: "2026-10-04", amount: -120_000,
            payee: .named("Corner Shop"), categoryId: groceries.id, memo: nil,
            cleared: .uncleared, flagColor: nil
        ))
        #expect(plan.month?.entry(for: groceries.id)?.activity == -120_000)
        #expect(plan.month?.entry(for: groceries.id)?.available == -120_000)

        try await plan.update(shop, TransactionPatch(amount: -100_000))
        #expect(plan.month?.entry(for: groceries.id)?.activity == -100_000)

        // A starting balance is money to assign (SPEC 5.5).
        _ = try await plan.addAccount(NewAccount(
            name: "Savings", type: .savings, startingBalance: 500_000, startingDate: "2026-10-02"
        ))
        #expect(plan.month?.readyToAssign == readyToAssign + 500_000)

        try await plan.delete([try #require(plan.transaction(id: shop.id))])
        #expect(plan.month?.entry(for: groceries.id)?.activity == 0)
    }

    @Test func transfersShowInBothAccounts() async throws {
        let server = ServerProcess(dataDirectory: nil)
        defer { server.stop() }
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()

        let checking = try await plan.addAccount(NewAccount(name: "Checking", type: .checking, startingBalance: 0))
        let savings = try await plan.addAccount(NewAccount(name: "Savings", type: .savings, startingBalance: 0))
        let toSavings = PayeeChoice.resolve("Transfer : Savings", in: plan.payees, ownAccount: checking.id)
        #expect(toSavings == .existing(savings.transferPayeeId))

        let out = try await plan.addTransaction(NewTransaction(
            accountId: checking.id, date: "2026-10-05", amount: -500_000, payee: toSavings,
            categoryId: nil, memo: nil, cleared: .uncleared, flagColor: nil
        ))
        let otherHalf = try #require(out.transferTransactionId.flatMap(plan.transaction(id:)))
        #expect(otherHalf.accountId == savings.id)
        #expect(otherHalf.amount == 500_000)
        #expect(plan.account(id: savings.id)?.balance == 500_000)

        // SPEC 9.4: a new amount on one half moves the other.
        try await plan.update(out, TransactionPatch(amount: -400_000))
        #expect(plan.transaction(id: otherHalf.id)?.amount == 400_000)

        // SPEC 9.6: deleting one half deletes both, and asking for both is fine.
        try await plan.delete([out, otherHalf])
        #expect(plan.transactions.isEmpty)
    }
}

/// Importing SPEC 17.6's file into the bundled server, kept in memory.
@MainActor
@Suite(.serialized)
struct BundledImportTests {
    /// SPEC 17.6's example file, in OFX 1.x.
    static let statement = Data("""
    OFXHEADER:100
    DATA:OFXSGML
    VERSION:102
    ENCODING:USASCII
    CHARSET:1252

    <OFX>
    <BANKMSGSRSV1><STMTTRNRS><TRNUID>1<STMTRS>
    <CURDEF>USD
    <BANKACCTFROM><BANKID>021000021<ACCTID>000123456789<ACCTTYPE>CHECKING</BANKACCTFROM>
    <BANKTRANLIST><DTSTART>20261001<DTEND>20261031
    <STMTTRN><TRNTYPE>DEBIT<DTPOSTED>20261005120000.000[-5:EST]<TRNAMT>-120.00
    <FITID>202610050001<NAME>CORNER SHOP #42<MEMO>POS PURCHASE</STMTTRN>
    <STMTTRN><TRNTYPE>CREDIT<DTPOSTED>20261015<TRNAMT>1800.00<FITID>202610150001
    <NAME>ACME PAYROLL</STMTTRN>
    <STMTTRN><TRNTYPE>DEBIT<DTPOSTED>20261020<TRNAMT>-64.99<FITID>202610200001
    <NAME>CITY POWER & LIGHT</STMTTRN>
    </BANKTRANLIST>
    <LEDGERBAL><BALAMT>4115.01<DTASOF>20261031</LEDGERBAL>
    </STMTRS></STMTTRNRS></BANKMSGSRSV1>
    </OFX>
    """.utf8)

    @Test func skippedStatementsAreSentAsNull() throws {
        let body = try TransactionRuleTests.json(
            ["statements": [StatementOptions(accountId: "checking", invertAmounts: true), nil]]
        )
        let statements = try #require(body["statements"] as? [Any])
        let first = try #require(statements[0] as? [String: Any])
        #expect(first["account_id"] as? String == "checking")
        #expect(first["swap_payee_memo"] as? Bool == false)
        #expect(first["invert_amounts"] as? Bool == true)
        #expect(statements[1] is NSNull)
    }

    @Test func previewsImportsAndSkipsDuplicates() async throws {
        let server = ServerProcess(dataDirectory: nil)
        defer { server.stop() }
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()
        let checking = try await plan.addAccount(NewAccount(
            name: "Checking", type: .checking, startingBalance: 2_500_000, startingDate: "2026-10-01"
        ))
        let shop = try await plan.addTransaction(NewTransaction(
            accountId: checking.id, date: "2026-10-04", amount: -120_000, payee: .named("Corner Shop"),
            categoryId: nil, memo: "weekly shop", cleared: .uncleared, flagColor: nil
        ))

        let preview = try await plan.previewImport(.file(Self.statement))
        let statement = try #require(preview.statements.first)
        #expect(statement.type == .bank)
        #expect(ImportSheet.title(statement) == "Checking ••••6789")
        #expect(statement.ledgerBalance == 4_115_010)
        #expect(statement.accountId == nil)
        #expect(statement.transactions.map(\.amount) == [-120_000, 1_800_000, -64_990])

        let result = try await plan.importFile(
            .file(Self.statement), statements: [StatementOptions(accountId: checking.id)]
        )
        let outcome = try #require(result.statements.first ?? nil)
        #expect(outcome.matched.map(\.id) == [shop.id])
        #expect(outcome.imported.count == 2)
        #expect(outcome.duplicates.isEmpty)
        // The model reloaded: the balance is the bank's, and the match cleared.
        #expect(plan.account(id: checking.id)?.balance == 4_115_010)
        #expect(plan.transaction(id: shop.id)?.cleared == .cleared)
        #expect(plan.payees.contains { $0.name == "ACME PAYROLL" })

        // SPEC 17.13: the account is remembered, and SPEC 17.9: nothing twice.
        #expect(try await plan.previewImport(.file(Self.statement)).statements.first?.accountId == checking.id)
        let again = try await plan.importFile(
            .file(Self.statement), statements: [StatementOptions(accountId: checking.id)]
        )
        #expect(again.statements.first??.duplicates.count == 3)
        #expect(again.statements.first??.imported.isEmpty == true)
    }

    /// SPEC 17.17: bank transactions dated before the account's starting
    /// balance are skipped, and the dry run says so.
    @Test func skipsTransactionsBeforeTheStartingBalance() async throws {
        let server = ServerProcess(dataDirectory: nil)
        defer { server.stop() }
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()
        // The start falls on the payroll, which isn't skipped; the shop
        // before it is.
        let checking = try await plan.addAccount(NewAccount(
            name: "Checking", type: .checking, startingBalance: 2_500_000, startingDate: "2026-10-15"
        ))

        let options = [StatementOptions(accountId: checking.id)]
        let dryRun = try await plan.previewImport(.file(Self.statement), statements: options)
        let transactions = try #require(dryRun.statements.first).transactions
        #expect(transactions.map(\.outcome?.status) == [.beforeStart, .new, .new])
        #expect(transactions[0].outcome?.transactionId == nil)
        let counts = OutcomeCounts(transactions)
        #expect(counts.summary == "2 new · 1 before starting balance")
        #expect(!counts.nothingNew)

        let result = try await plan.importFile(.file(Self.statement), statements: options)
        let outcome = try #require(result.statements.first ?? nil)
        #expect(outcome.beforeStart.map(\.id) == ["202610050001"])
        #expect(outcome.beforeStart.first?.amount == -120_000)
        #expect(outcome.imported.count == 2)
        #expect(outcome.duplicates.isEmpty)
        #expect(plan.account(id: checking.id)?.balance == 2_500_000 + 1_800_000 - 64_990)

        // Again, everything is skipped one way or the other: nothing new.
        let again = try await plan.previewImport(.file(Self.statement), statements: options)
        let repeated = OutcomeCounts(try #require(again.statements.first).transactions)
        #expect(repeated.summary == "2 already imported · 1 before starting balance")
        #expect(repeated.nothingNew)
    }

    /// SPEC section 19 and 17.16: a file from the monitored folder waits,
    /// changing nothing, until it's imported.
    @Test func waitsAsAPendingImportUntilImported() async throws {
        let server = ServerProcess(dataDirectory: nil)
        defer { server.stop() }
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()
        let checking = try await plan.addAccount(NewAccount(
            name: "Checking", type: .checking, startingBalance: 2_500_000, startingDate: "2026-10-01"
        ))
        _ = try await plan.addTransaction(NewTransaction(
            accountId: checking.id, date: "2026-10-04", amount: -120_000, payee: .named("Corner Shop"),
            categoryId: nil, memo: "weekly shop", cleared: .uncleared, flagColor: nil
        ))

        let pending = try await plan.addPendingImport(Self.statement, fileName: "October.ofx", accountID: checking.id)
        #expect(pending.transactionCount == 3)
        #expect(pending.accountId == checking.id)
        #expect(try await plan.pendingImports() == [pending])
        #expect(try await client.transactions(planID: plan.plan.id).count == 2)

        // SPEC 19.1: the same bytes again, under another name, are refused.
        let error = try await #require(throws: APIClient.ServerError.self) {
            try await plan.addPendingImport(Self.statement, fileName: "October (1).ofx", accountID: nil)
        }
        #expect(error.status == 409)

        // SPEC 17.16: the dry run matches the shop and adds the other two.
        let options = [StatementOptions(accountId: checking.id)]
        let dryRun = try await plan.previewImport(.pending(pending.id), statements: options)
        let counts = OutcomeCounts(try #require(dryRun.statements.first).transactions)
        #expect((counts.new, counts.matched, counts.duplicates) == (2, 1, 0))
        #expect(try await client.transactions(planID: plan.plan.id).count == 2)

        // SPEC 19.3: importing it takes it out of the pending imports.
        let result = try await plan.importFile(.pending(pending.id), statements: options)
        #expect(result.statements.first??.imported.count == 2)
        #expect(try await plan.pendingImports().isEmpty)
        #expect(plan.account(id: checking.id)?.balance == 4_115_010)
    }
}
