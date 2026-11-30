import Foundation
import Testing
@testable import MyBudget

/// Which transactions need a category, and the register's category picker.
struct CategoryChoiceTests {
    private static let checking = AccountRuleTests.account("checking", .checking)
    private static let savings = AccountRuleTests.account("savings", .savings)
    private static let house = AccountRuleTests.account("house", .otherAsset)

    private static func transaction(
        _ id: String, in account: Account, category: MyBudget.Category.ID? = nil,
        transferTo other: Account? = nil, split: Bool = false
    ) -> Transaction {
        var transaction = TransactionRuleTests.transaction(id, account: account.id, amount: -10_000)
        transaction.categoryId = category
        transaction.transferAccountId = other?.id
        if split {
            transaction.subtransactions = [Subtransaction(amount: -10_000, categoryId: "groceries", memo: nil)]
        }
        return transaction
    }

    private static func category(_ id: String, hidden: Bool = false) -> MyBudget.Category {
        MyBudget.Category(id: id, groupId: "", name: id.capitalized, hidden: hidden, note: nil, paymentAccountId: nil)
    }

    private static func group(
        _ id: String, internal isInternal: Bool = false, hidden: Bool = false, _ categories: [MyBudget.Category]
    ) -> CategoryGroup {
        CategoryGroup(id: id, name: id.capitalized, hidden: hidden, internal: isInternal, categories: categories)
    }

    private static let groups = [
        group("ccp", internal: true, [category("visa")]),
        group("bills", [category("rent"), category("old", hidden: true), category("power")]),
        group("archive", hidden: true, [category("x")]),
        group("empty", [category("y", hidden: true)]),
        group("everyday", [category("groceries")]),
    ]

    /// SPEC 16.1.
    @Test func tellsWhichTransactionsNeedACategory() {
        let (checking, savings, house) = (Self.checking, Self.savings, Self.house)
        #expect(Self.transaction("a", in: checking).isUncategorized(in: checking, transferTo: nil))

        let categorized = Self.transaction("b", in: checking, category: "groceries")
        #expect(categorized.takesCategory(in: checking, transferTo: nil))
        #expect(!categorized.isUncategorized(in: checking, transferTo: nil))

        // A split's categories are on its parts (SPEC 10.2).
        #expect(!Self.transaction("c", in: checking, split: true).takesCategory(in: checking, transferTo: nil))
        // A transfer between budget accounts has none (SPEC 9.3).
        #expect(!Self.transaction("d", in: checking, transferTo: savings).takesCategory(in: checking, transferTo: savings))
        // Money leaving the plan: the budget account's half holds it.
        #expect(Self.transaction("e", in: checking, transferTo: house).isUncategorized(in: checking, transferTo: house))
        #expect(!Self.transaction("f", in: house, transferTo: checking).takesCategory(in: house, transferTo: checking))
        // Tracking accounts don't use categories (SPEC 8.2).
        #expect(!Self.transaction("g", in: house).takesCategory(in: house, transferTo: nil))
    }

    @Test func movesOnBelowThenFromTheTop() {
        let rows = ["a", "b", "c", "d"].map { TransactionRuleTests.transaction($0, account: "checking", amount: -1) }
        #expect(Transaction.rows(after: "b", in: rows) == ["c", "d", "a"])
        #expect(Transaction.rows(after: "d", in: rows) == ["a", "b", "c"])
        // The row the picker was on may have left a filtered register.
        #expect(Transaction.rows(after: "gone", in: rows) == ["a", "b", "c", "d"])
    }

    @Test func listsWhatThePlanPageShows() {
        let visible = CategoryGroup.visible(Self.groups)
        #expect(visible.map(\.id) == ["ccp", "bills", "everyday"])
        #expect(visible[1].categories.map(\.id) == ["rent", "power"])
    }

    @Test func pickerListsInflowThenTheUsersGroups() {
        let groups = CategoryGroup.visible(Self.groups)
        let all = CategoryPicker.sections(groups: groups, filter: "")
        // Payment categories are never allowed on a transaction (SPEC 8.2).
        #expect(all.map(\.title) == ["Inflow", "Bills", "Everyday"])
        #expect(all.flatMap(\.rows).map(\.id) == [MyBudget.Category.readyToAssign, "rent", "power", "groceries"])

        func filtered(_ text: String) -> [MyBudget.Category.ID] {
            CategoryPicker.sections(groups: groups, filter: text).flatMap(\.rows).map(\.id)
        }
        #expect(filtered("GROC") == ["groceries"])
        #expect(filtered("ready") == [MyBudget.Category.readyToAssign])
        // A group's name keeps all its categories.
        #expect(filtered("bills") == ["rent", "power"])
        #expect(filtered("zzz").isEmpty)
        #expect(filtered("  ").count == 4)
    }

    @Test func showsUncategorizedOnlyWhenItHasSomething() {
        func month(activity: Int, available: Int) -> MonthBudget {
            MonthBudget(
                income: 0, cashAdvances: 0, assigned: 0, activity: activity, cashOverspendingLastMonth: 0,
                leftOverFromLastMonth: 0, assignedInFuture: 0, readyToAssign: 0, underfunded: 0, categories: [],
                uncategorized: MonthCategory(
                    categoryId: nil, assigned: 0, activity: activity, available: available,
                    cashOverspending: 0, creditOverspending: 0
                )
            )
        }
        #expect(month(activity: 0, available: 0).uncategorizedToShow == nil)
        #expect(month(activity: -50_000, available: -50_000).uncategorizedToShow?.activity == -50_000)
        // An uncategorized inflow carried in from last month (SPEC 16.2).
        #expect(month(activity: 0, available: 20_000).uncategorizedToShow?.available == 20_000)
    }
}

/// `PlanModel`'s category choices against the bundled server.
@MainActor
@Suite(.serialized)
struct BundledCategoryChoiceTests {
    @Test func suggestsAndSetsCategories() async throws {
        let server = ServerProcess(dataDirectory: nil)
        defer { server.stop() }
        let client = APIClient(baseURL: try await server.start())
        let plan = PlanModel(plan: try await client.createPlan(name: "Household"), client: client)
        try await plan.reload()
        plan.selectMonth(BudgetMonth(year: 2026, month: 10))
        let october = BudgetMonth(year: 2026, month: 10)

        let checking = try await plan.addAccount(NewAccount(
            name: "Checking", type: .checking, startingBalance: 1_000_000, startingDate: "2026-10-01"
        ))
        let house = try await plan.addAccount(NewAccount(name: "House", type: .otherAsset, startingBalance: 0))
        // The sheet gets back what it saved, in a new group here.
        let dining = try await plan.saveCategory(nil, name: "Dining Out", note: nil, group: .new("Everyday"))
        #expect(plan.visibleCategoryGroups.flatMap(\.categories).map(\.id) == [dining.id])

        func add(_ day: Int, _ amount: Int, _ payee: PayeeChoice, in account: Account) async throws -> Transaction {
            try await plan.addTransaction(NewTransaction(
                accountId: account.id, date: String(format: "2026-10-%02d", day), amount: amount,
                payee: payee, categoryId: nil, memo: nil, cleared: .cleared, flagColor: nil
            ))
        }

        // Two from a payee nothing has been categorized for yet.
        let first = try await add(4, -18_750, .named("New Cafe"), in: checking)
        let second = try await add(6, -9_200, .named("New Cafe"), in: checking)
        #expect(plan.isUncategorized(first) && plan.isUncategorized(second))
        #expect(plan.suggestedCategory(for: second) == nil)
        // They count in the month's Uncategorized (SPEC 16.3).
        #expect(try await plan.monthBudget(for: october).uncategorizedToShow?.activity == -27_950)

        // Categorizing one suggests its category for the other.
        try await plan.setCategory(dining.id, on: [first])
        #expect(try #require(plan.transaction(id: first.id)).categoryId == dining.id)
        let waiting = try #require(plan.transaction(id: second.id))
        #expect(plan.suggestedCategory(for: waiting) == dining.id)

        // Money into a cash account with no history gets Ready to Assign, as
        // an import would (SPEC 17.12).
        let refund = try await add(8, 5_000, .named("Mystery Refund"), in: checking)
        #expect(plan.suggestedCategory(for: refund) == MyBudget.Category.readyToAssign)

        // Money leaving the plan: only the budget half needs a category (SPEC
        // 9.3, 16.1).
        let toHouse = try await add(9, -100_000, .existing(house.transferPayeeId), in: checking)
        let houseHalf = try #require(toHouse.transferTransactionId.flatMap(plan.transaction(id:)))
        #expect(plan.isUncategorized(toHouse))
        #expect(!plan.takesCategory(houseHalf))

        // Several at once, and Uncategorized empties.
        try await plan.setCategory(dining.id, on: [waiting, refund, toHouse])
        #expect(!plan.transactions.contains(where: plan.isUncategorized))
        #expect(try await plan.monthBudget(for: october).uncategorizedToShow == nil)
    }
}
