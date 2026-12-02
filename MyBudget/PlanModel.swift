import Foundation
import Observation
import os

private let log = Logger(subsystem: "local.mybudget.MyBudget", category: "plan")

/// The open plan: its accounts, transactions, payees and categories. Every
/// change goes to the server first. A change often reaches further than the
/// object it's made on: a transfer edits its other half (SPEC 9.4), a payee
/// name creates a payee (SPEC 6.5), and renaming an account renames its
/// transfer payee (SPEC 5.7). So after each change the model reloads what it
/// might have touched, rather than patching its copy.
@MainActor
@Observable
final class PlanModel {
    let plan: Plan
    private(set) var accounts: [Account] = []
    /// In the server's order: by date, oldest first within a date (SPEC 8.5).
    private(set) var transactions: [Transaction] = []
    private(set) var payees: [Payee] = [] {
        didSet { payeesByID = Dictionary(uniqueKeysWithValues: payees.map { ($0.id, $0) }) }
    }
    private(set) var categoryGroups: [CategoryGroup] = [] {
        didSet {
            categoriesByID = Dictionary(
                uniqueKeysWithValues: categoryGroups.flatMap(\.categories).map { ($0.id, $0) }
            )
        }
    }

    /// The month the Plan page shows, and its budget once loaded.
    var selectedMonth = BudgetMonth.current()
    private(set) var month: MonthBudget?

    @ObservationIgnored private(set) var payeesByID: [Payee.ID: Payee] = [:]
    @ObservationIgnored private(set) var categoriesByID: [Category.ID: Category] = [:]
    @ObservationIgnored private let client: APIClient

    init(plan: Plan, client: APIClient) {
        self.plan = plan
        self.client = client
    }

    var currencyCode: String { plan.currencyCode }

    func account(id: Account.ID) -> Account? {
        accounts.first { $0.id == id }
    }

    func transaction(id: Transaction.ID) -> Transaction? {
        transactions.first { $0.id == id }
    }

    /// The groups a transaction's category can come from: every group but
    /// the internal one, whose payment categories are never allowed (SPEC
    /// 8.2).
    var userCategoryGroups: [CategoryGroup] {
        categoryGroups.filter { !$0.internal }
    }

    /// The groups and categories the Plan page lists, in its order. The
    /// register's category picker lists the same ones.
    var visibleCategoryGroups: [CategoryGroup] {
        CategoryGroup.visible(categoryGroups)
    }

    /// Loads everything, and the month if one is loaded.
    func reload() async throws {
        let (id, client) = (plan.id, client)
        async let accounts = client.accounts(planID: id)
        async let transactions = client.transactions(planID: id)
        async let payees = client.payees(planID: id)
        async let categoryGroups = client.categoryGroups(planID: id)
        (self.accounts, self.transactions, self.payees, self.categoryGroups) =
            try await (accounts, transactions, payees, categoryGroups)
        log.info("Loaded \(self.accounts.count) accounts and \(self.transactions.count) transactions")
        try await reloadMonthIfLoaded()
    }

    // MARK: Accounts

    /// Creating an account also creates its transfer payee, its starting
    /// balance and, for a credit account, its payment category (SPEC 5.5).
    func addAccount(_ new: NewAccount) async throws -> Account {
        let account = try await client.createAccount(planID: plan.id, new)
        try await reload()
        return account
    }

    func update(_ account: Account, _ patch: AccountPatch) async throws {
        _ = try await client.updateAccount(planID: plan.id, accountID: account.id, patch)
        try await reload()
    }

    func delete(_ account: Account) async throws {
        try await client.deleteAccount(planID: plan.id, accountID: account.id)
        try await reload()
    }

    // MARK: Transactions

    func addTransaction(_ new: NewTransaction) async throws -> Transaction {
        let transaction = try await client.createTransaction(planID: plan.id, new)
        try await reloadAfterTransactionChange()
        return transaction
    }

    func update(_ transaction: Transaction, _ patch: TransactionPatch) async throws {
        guard !patch.isEmpty else { return }
        _ = try await client.updateTransaction(
            planID: plan.id, transactionID: transaction.id, patch
        )
        try await reloadAfterTransactionChange()
    }

    /// Applies `patch` to each transaction in turn, stopping at the first
    /// failure, then reloads once.
    func update(_ transactions: [Transaction], _ patch: (Transaction) -> TransactionPatch?) async throws {
        try await eachThenReload(transactions) { transaction in
            guard let patch = patch(transaction), !patch.isEmpty else { return }
            _ = try await self.client.updateTransaction(
                planID: self.plan.id, transactionID: transaction.id, patch
            )
        }
    }

    /// Deletes each transaction, skipping the other half of a transfer
    /// already deleted with its first (SPEC 9.6).
    func delete(_ transactions: [Transaction]) async throws {
        var deleted = Set<Transaction.ID>()
        try await eachThenReload(transactions) { transaction in
            guard !deleted.contains(transaction.id) else { return }
            try await self.client.deleteTransaction(planID: self.plan.id, transactionID: transaction.id)
            deleted.insert(transaction.id)
            if let other = transaction.transferTransactionId {
                deleted.insert(other)
            }
        }
    }

    /// Gives each transaction the category (SPEC 8.6), skipping those that
    /// have it already, then reloads once. On a transfer between a budget and
    /// a tracking account, the category goes on the budget half (SPEC 9.3).
    func setCategory(_ categoryID: Category.ID, on transactions: [Transaction]) async throws {
        try await update(transactions) {
            $0.categoryId == categoryID ? nil : TransactionPatch(categoryId: .some(categoryID))
        }
    }

    /// Whether the transaction holds a category of its own: see
    /// `Transaction.takesCategory(in:transferTo:)`.
    func takesCategory(_ transaction: Transaction) -> Bool {
        guard let account = account(id: transaction.accountId) else { return false }
        return transaction.takesCategory(in: account, transferTo: transferAccount(of: transaction))
    }

    /// SPEC 16.1: the transaction takes a category but has none.
    func isUncategorized(_ transaction: Transaction) -> Bool {
        guard let account = account(id: transaction.accountId) else { return false }
        return transaction.isUncategorized(in: account, transferTo: transferAccount(of: transaction))
    }

    private func transferAccount(of transaction: Transaction) -> Account? {
        transaction.transferAccountId.flatMap { self.account(id: $0) }
    }

    /// The category to offer first for a transaction: its own; else the one
    /// its payee's latest transaction used (`lastCategory(forPayee:)`); else,
    /// for money coming into a cash account, Ready to Assign, as an import
    /// does (SPEC 17.12).
    func suggestedCategory(for transaction: Transaction) -> Category.ID? {
        if let own = transaction.categoryId { return own }
        if let payee = transaction.payeeId, let last = lastCategory(forPayee: payee) { return last }
        if transaction.amount > 0, account(id: transaction.accountId)?.type.group == .cash {
            return Category.readyToAssign
        }
        return nil
    }

    /// Runs `change` on each transaction in turn, then reloads, even when a
    /// change fails partway, so the register shows what did change.
    private func eachThenReload(
        _ transactions: [Transaction], _ change: (Transaction) async throws -> Void
    ) async throws {
        do {
            for transaction in transactions {
                try await change(transaction)
            }
        } catch {
            try? await reloadAfterTransactionChange()
            throw error
        }
        try await reloadAfterTransactionChange()
    }

    // MARK: Imports

    func previewImport(
        _ source: ImportSource, statements: [StatementOptions?]? = nil
    ) async throws -> ImportPreview {
        try await client.previewImport(planID: plan.id, source, statements: statements)
    }

    /// Imports a file's statements (SPEC 17.7), creating transactions and
    /// payees and clearing the ones it matches.
    func importFile(_ source: ImportSource, statements: [StatementOptions?]) async throws -> ImportResult {
        let result = try await client.importFile(planID: plan.id, source, statements: statements)
        try await reloadAfterTransactionChange()
        return result
    }

    func pendingImports() async throws -> [PendingImport] {
        try await client.pendingImports(planID: plan.id)
    }

    func addPendingImport(_ file: Data, fileName: String, accountID: Account.ID?) async throws -> PendingImport {
        try await client.addPendingImport(planID: plan.id, file: file, fileName: fileName, accountID: accountID)
    }

    func deletePendingImport(_ id: PendingImport.ID) async throws {
        try await client.deletePendingImport(planID: plan.id, pendingImportID: id)
    }

    /// Balances, transactions and payees can all change with a transaction,
    /// and so can the month's activity, available amounts and Ready to Assign.
    private func reloadAfterTransactionChange() async throws {
        let (id, client) = (plan.id, client)
        async let accounts = client.accounts(planID: id)
        async let transactions = client.transactions(planID: id)
        async let payees = client.payees(planID: id)
        (self.accounts, self.transactions, self.payees) = try await (accounts, transactions, payees)
        try await reloadMonthIfLoaded()
    }

    // MARK: Categories

    /// Creates a category at the end of a group, creating the group first
    /// when `group` names a new one.
    func addCategory(
        name: String, note: String? = nil, to group: CategoryGroupChoice
    ) async throws -> Category {
        let groupID = try await resolveGroupID(group)
        let category = try await client.createCategory(
            planID: plan.id, groupID: groupID, name: name, note: note
        )
        try await reloadCategories()
        return category
    }

    /// Saves a category from the category sheet: creates it when `category`
    /// is nil, and otherwise changes only the fields that differ. A change of
    /// group moves the category to the end of the new group (SPEC 7.6).
    /// Returns the category as saved.
    @discardableResult
    func saveCategory(
        _ category: Category?, name: String, note: String?, group: CategoryGroupChoice
    ) async throws -> Category {
        guard let category else {
            return try await addCategory(name: name, note: note, to: group)
        }
        let groupID = try await resolveGroupID(group)
        var patch = CategoryPatch()
        if name != category.name { patch.name = name }
        if note != category.note { patch.note = .some(note) }
        if groupID != category.groupId { patch.groupId = groupID }
        var saved = category
        if !patch.isEmpty {
            saved = try await client.updateCategory(planID: plan.id, categoryID: category.id, patch)
        }
        try await reloadCategories()
        return saved
    }

    /// Moves a category or group (SPEC 7.9, 7.10). The page shows the move at
    /// once, and the server's order replaces it once the server answers,
    /// whether or not the move worked.
    func move(_ move: CategoryMove) async throws {
        let before = categoriesByID
        categoryGroups = move.applied(to: categoryGroups)
        do {
            switch move {
            case let .category(id, groupID, position):
                // A payment category can't name a group, even its own (SPEC 7.6).
                let patch = CategoryPatch(
                    groupId: before[id]?.groupId == groupID ? nil : groupID, position: position
                )
                _ = try await client.updateCategory(planID: plan.id, categoryID: id, patch)
            case let .group(id, position):
                _ = try await client.moveCategoryGroup(planID: plan.id, groupID: id, position: position)
            }
        } catch {
            if let groups = try? await client.categoryGroups(planID: plan.id) { categoryGroups = groups }
            throw error
        }
        log.info("Moved \(String(describing: move), privacy: .public)")
        categoryGroups = try await client.categoryGroups(planID: plan.id)
    }

    /// Deletes a category (SPEC 13). With `replacement`, its transactions and
    /// assigned money move to that category; without it, a category in use
    /// fails with 409.
    func deleteCategory(_ category: Category, replacement: Category.ID?) async throws {
        try await client.deleteCategory(
            planID: plan.id, categoryID: category.id, reassignTo: replacement
        )
        try await reload()
    }

    /// Whether a transaction or subtransaction uses the category (SPEC 13.2).
    func isInUse(_ categoryID: Category.ID) -> Bool {
        transactions.contains { transaction in
            transaction.categoryId == categoryID
                || transaction.subtransactions.contains { $0.categoryId == categoryID }
        }
    }

    private func resolveGroupID(_ group: CategoryGroupChoice) async throws -> CategoryGroup.ID {
        switch group {
        case .existing(let id):
            return id
        case .new(let groupName):
            let created = try await client.createCategoryGroup(planID: plan.id, name: groupName)
            return created.id
        }
    }

    /// Categories and groups changed, and the month lists its categories too.
    private func reloadCategories() async throws {
        categoryGroups = try await client.categoryGroups(planID: plan.id)
        try await loadMonth()
    }

    // MARK: Budget

    /// Shows `month`, moved into the navigable range if it lies outside it
    /// (see `BudgetMonth.navigableMonths`). The caller loads it.
    func selectMonth(_ month: BudgetMonth) {
        selectedMonth = month.clamped(to: BudgetMonth.navigableMonths())
    }

    /// Loads `selectedMonth`. A response for a month no longer selected is
    /// dropped.
    func loadMonth() async throws {
        let requested = selectedMonth
        let loaded = try await client.month(planID: plan.id, month: requested)
        if requested == selectedMonth { month = loaded }
    }

    /// Any month's budget, leaving the Plan page's month as it is: the Plan
    /// page's copy when that month is loaded, and otherwise the server's.
    func monthBudget(for requested: BudgetMonth) async throws -> MonthBudget {
        if requested == selectedMonth, let month { return month }
        return try await client.month(planID: plan.id, month: requested)
    }

    /// After a change made elsewhere, such as a transaction, the Plan page
    /// may be showing the month. One not loaded yet is left for the Plan page
    /// to load when it's shown.
    private func reloadMonthIfLoaded() async throws {
        if month != nil { try await loadMonth() }
    }

    func setAssigned(_ assigned: Int, categoryID: Category.ID) async throws {
        _ = try await client.setAssigned(
            planID: plan.id, month: selectedMonth, categoryID: categoryID, assigned: assigned
        )
        try await reloadAfterBudgetChange()
    }

    /// Moves money in `month` between Ready to Assign and categories. It
    /// reads the month again first, so the check and the new `assigned`
    /// amounts don't rest on a stale copy. If the second change fails, the
    /// first is undone.
    func move(_ move: MoneyMove, in month: BudgetMonth) async throws {
        let current = try await client.month(planID: plan.id, month: month)
        if let problem = move.problem(in: current) {
            throw AssignError.moveNoLongerFits(problem)
        }
        var done: [AssignedChange] = []
        do {
            for change in move.changes(in: current) {
                _ = try await client.setAssigned(
                    planID: plan.id, month: month, categoryID: change.categoryID, assigned: change.new
                )
                done.append(change)
            }
        } catch {
            for change in done.reversed() {
                _ = try? await client.setAssigned(
                    planID: plan.id, month: month, categoryID: change.categoryID, assigned: change.old
                )
            }
            try? await reloadAfterBudgetChange()
            throw error
        }
        try await reloadAfterBudgetChange()
    }

    /// Adds each of the plan's amounts to its category's `assigned` in
    /// `month`. It stops at the first failure, keeping what was assigned,
    /// since each assignment stands on its own.
    func autoAssign(_ autoPlan: AutoAssignPlan, in month: BudgetMonth) async throws {
        let current = try await client.month(planID: plan.id, month: month)
        guard current.readyToAssign >= autoPlan.total else {
            throw AssignError.readyToAssignChanged
        }
        do {
            for assignment in autoPlan.assignments {
                guard let entry = current.entry(for: assignment.categoryID) else { continue }
                _ = try await client.setAssigned(
                    planID: plan.id, month: month, categoryID: assignment.categoryID,
                    assigned: entry.assigned + assignment.amount
                )
            }
        } catch {
            try? await reloadAfterBudgetChange()
            throw error
        }
        try await reloadAfterBudgetChange()
    }

    /// Sets or, with `nil`, removes a category's target (SPEC 18.4).
    func setTarget(_ target: TargetInput?, categoryID: Category.ID) async throws {
        _ = try await client.setTarget(planID: plan.id, categoryID: categoryID, target)
        try await reloadAfterBudgetChange()
    }

    /// Assigning or a target changes later months and the header, and targets
    /// are in the category list.
    private func reloadAfterBudgetChange() async throws {
        categoryGroups = try await client.categoryGroups(planID: plan.id)
        try await loadMonth()
    }

    // MARK: Names

    func payeeName(_ id: Payee.ID?) -> String {
        id.flatMap { payeesByID[$0]?.name } ?? ""
    }

    func categoryName(_ id: Category.ID?) -> String {
        guard let id else { return "" }
        if id == Category.readyToAssign { return "Ready to Assign" }
        return categoriesByID[id]?.name ?? ""
    }

    /// The category the payee's latest transaction used, to suggest for a new
    /// one, as YNAB does.
    func lastCategory(forPayee id: Payee.ID) -> Category.ID? {
        transactions.last { $0.payeeId == id && $0.categoryId != nil }?.categoryId
    }
}

/// Assigning that the month changed under.
enum AssignError: LocalizedError {
    case moveNoLongerFits(MoneyMove.Problem)
    case readyToAssignChanged

    var errorDescription: String? {
        switch self {
        case .moveNoLongerFits(.exceeds):
            "The month changed: the source no longer has that much. Check the amounts and try again."
        case .moveNoLongerFits:
            "The month changed. Check the categories and try again."
        case .readyToAssignChanged:
            "Ready to Assign is now less than the preview assigns. Close it and assign automatically again."
        }
    }
}

/// The group a new category goes in.
enum CategoryGroupChoice: Hashable, Sendable {
    case existing(CategoryGroup.ID)
    case new(String)
}
