import SwiftUI
import UniformTypeIdentifiers

/// An account's transactions, newest first, or every account's when
/// `accountID` is `nil`.
struct RegisterView: View {
    let plan: PlanModel
    let inbox: ImportInbox
    let accountID: Account.ID?
    @Binding var editor: TransactionEditor?

    @State private var selection = Set<Transaction.ID>()
    @State private var deleting: [Transaction]?
    @State private var actionError: String?
    @State private var choosingFile = false
    @State private var importing: ImportRequest?
    /// The transaction whose Category cell shows the category picker.
    @State private var picking: Transaction.ID?
    /// The New Category sheet the picker opened.
    @State private var newCategory: NewCategoryRequest?
    /// Lists only the transactions that need a category.
    @State private var onlyUncategorized = false

    var body: some View {
        VStack(spacing: 0) {
            if !waiting.isEmpty {
                PendingBanner(items: waiting) {
                    importing = ImportRequest(source: .pending(waiting[0]))
                }
                Divider()
            }
            if uncategorizedCount > 0 {
                NeedsCategoryBar(count: uncategorizedCount, showingOnly: $onlyUncategorized)
                Divider()
            }
            table
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                BalanceBar(plan: plan, accounts: accounts)
            }
            TrailingActionsSpacer()
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    choosingFile = true
                } label: {
                    Label("Import File", systemImage: "square.and.arrow.down")
                        .labelStyle(.titleAndIcon)
                        .brightToolbarLabel()
                }
                .help("Import an OFX or QFX file from your bank")
                .disabled(plan.accounts.isEmpty)

                Button {
                    editor = .add(accountID)
                } label: {
                    Label("Add Transaction", systemImage: "plus")
                        .labelStyle(.titleAndIcon)
                        .brightToolbarLabel()
                }
                .help("Add Transaction (⌘N)")
                .disabled(plan.accounts.isEmpty)
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: UTType.bankStatements) { result in
            switch result {
            case .success(let url): importing = ImportRequest(source: .file(url))
            case .failure(let error): actionError = error.localizedDescription
            }
        }
        .sheet(item: $importing) { request in
            ImportSheet(plan: plan, request: request, suggestedAccountID: accountID, inbox: inbox)
        }
        .sheet(item: $newCategory) { request in
            CategorySheet(plan: plan, editor: .add(defaultGroup: request.defaultGroup)) { category in
                choose(category.id, from: request.transaction, advancing: false)
            }
        }
        .onChange(of: accountID) {
            selection = []
            picking = nil
        }
        .onChange(of: plan.transactions) {
            selection.formIntersection(plan.transactions.map(\.id))
        }
        .onChange(of: uncategorizedCount) {
            if uncategorizedCount == 0 { onlyUncategorized = false }
        }
        .confirmationDialog(
            deletingTitle,
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { transactions in
            Button("Delete", role: .destructive) {
                run { try await plan.delete(transactions) }
            }
        } message: { transactions in
            if transactions.contains(where: \.isTransfer) {
                Text("Deleting a transfer also deletes its other half.")
            }
        }
        .alert(
            "Couldn't Change the Transactions",
            isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } }),
            presenting: actionError
        ) { _ in
        } message: { message in
            Text(message)
        }
    }

    private var table: some View {
        ScrollViewReader { proxy in
            transactionTable
                // The next transaction the picker moves to may be off screen.
                .onChange(of: picking) {
                    if let picking { proxy.scrollTo(picking) }
                }
        }
    }

    private var transactionTable: some View {
        Table(rows, selection: $selection) {
            TableColumn("") { transaction in
                FlagMark(color: transaction.flagColor)
            }
            .width(16)

            if accountID == nil {
                TableColumn("Account") { transaction in
                    Text(plan.account(id: transaction.accountId)?.name ?? "")
                }
                .width(min: 70, ideal: 100)
            }

            TableColumn("Date") { transaction in
                Text(PlanDate.display(transaction.date)).monospacedDigit()
            }
            .width(min: 76, ideal: 84)

            TableColumn("Payee") { transaction in
                Text(plan.payeeName(transaction.payeeId))
            }
            .width(min: 80, ideal: 110)

            TableColumn("Category") { transaction in
                CategoryCell(
                    plan: plan,
                    transaction: transaction,
                    picking: pickingBinding(transaction.id),
                    picker: { picker(for: transaction) }
                )
            }
            .width(min: 80, ideal: 120)

            TableColumn("Memo") { transaction in
                Text(transaction.memo ?? "").foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 180)

            TableColumn("Outflow") { transaction in
                AmountCell(amount: transaction.amount < 0 ? -transaction.amount : nil, currencyCode: plan.currencyCode)
            }
            .width(min: 90, ideal: 110)
            .alignment(.trailing)

            TableColumn("Inflow") { transaction in
                AmountCell(amount: transaction.amount > 0 ? transaction.amount : nil, currencyCode: plan.currencyCode)
            }
            .width(min: 90, ideal: 110)
            .alignment(.trailing)

            TableColumn("") { transaction in
                ClearedButton(state: transaction.cleared) {
                    toggleCleared([transaction])
                }
            }
            .width(24)
        }
        .contextMenu(forSelectionType: Transaction.ID.self) { ids in
            menu(for: transactions(ids))
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first {
                editor = .edit(id)
            }
        }
        .onDeleteCommand {
            let selected = transactions(selection)
            if !selected.isEmpty { deleting = selected }
        }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView {
                    Label("No Transactions", systemImage: "list.bullet.rectangle")
                } description: {
                    Text(plan.accounts.isEmpty
                         ? "Add an account first."
                         : "Add what you've spent and received to see it here.")
                } actions: {
                    if !plan.accounts.isEmpty {
                        HStack {
                            Button("Add Transaction") { editor = .add(accountID) }
                            Button("Import File…") { choosingFile = true }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func menu(for transactions: [Transaction]) -> some View {
        if transactions.count == 1, let transaction = transactions.first {
            Button("Edit Transaction…") { editor = .edit(transaction.id) }
            Divider()
        }
        if !transactions.isEmpty {
            let changeable = transactions.filter { $0.cleared != .reconciled }
            Button("Mark as Cleared") { setCleared(changeable, .cleared) }
                .disabled(!changeable.contains { $0.cleared == .uncleared })
            Button("Mark as Uncleared") { setCleared(changeable, .uncleared) }
                .disabled(!changeable.contains { $0.cleared == .cleared })
            Menu("Flag") {
                ForEach(FlagColor.allCases) { color in
                    Button(color.title) { setFlag(transactions, color) }
                }
                Divider()
                Button("Remove Flag") { setFlag(transactions, nil) }
            }
            Divider()
            Button(transactions.count == 1 ? "Delete Transaction…" : "Delete \(transactions.count) Transactions…",
                   role: .destructive) {
                deleting = transactions
            }
        }
    }

    // MARK: Data

    /// Files from this account's monitored folder waiting for review.
    private var waiting: [PendingImport] {
        accountID.map(inbox.pending(for:)) ?? []
    }

    /// The account's transactions, or every account's.
    private var register: [Transaction] {
        Transaction.register(plan.transactions, accountID: accountID)
    }

    /// What the table lists: the register, or only what needs a category.
    private var rows: [Transaction] {
        onlyUncategorized ? register.filter(plan.isUncategorized) : register
    }

    /// Transactions in the register that need a category (SPEC 16.1).
    private var uncategorizedCount: Int {
        register.count(where: plan.isUncategorized)
    }

    /// The accounts whose balances the bar adds up.
    private var accounts: [Account] {
        guard let accountID else { return plan.accounts }
        return plan.account(id: accountID).map { [$0] } ?? []
    }

    /// In the register's order.
    private func transactions(_ ids: Set<Transaction.ID>) -> [Transaction] {
        rows.filter { ids.contains($0.id) }
    }

    private var deletingTitle: String {
        guard let deleting else { return "" }
        return deleting.count == 1 ? "Delete this transaction?" : "Delete \(deleting.count) transactions?"
    }

    // MARK: Actions

    /// The cleared button switches between cleared and uncleared. A
    /// reconciled transaction stays as it is.
    private func toggleCleared(_ transactions: [Transaction]) {
        run {
            try await plan.update(transactions) { transaction in
                switch transaction.cleared {
                case .uncleared: TransactionPatch(cleared: .cleared)
                case .cleared: TransactionPatch(cleared: .uncleared)
                case .reconciled: nil
                }
            }
        }
    }

    private func setCleared(_ transactions: [Transaction], _ state: ClearedState) {
        run {
            try await plan.update(transactions) { $0.cleared == state ? nil : TransactionPatch(cleared: state) }
        }
    }

    private func setFlag(_ transactions: [Transaction], _ color: FlagColor?) {
        run {
            try await plan.update(transactions) {
                $0.flagColor == color ? nil : TransactionPatch(flagColor: .some(color))
            }
        }
    }

    // MARK: Choosing categories

    private func pickingBinding(_ id: Transaction.ID) -> Binding<Bool> {
        Binding(
            get: { picking == id },
            set: { if $0 { picking = id } else if picking == id { picking = nil } }
        )
    }

    private func picker(for transaction: Transaction) -> CategoryPicker {
        CategoryPicker(
            plan: plan,
            transaction: transaction,
            count: targets(for: transaction).count,
            onChoose: { choose($0, from: transaction, advancing: true) },
            onNewCategory: { group in
                picking = nil
                newCategory = NewCategoryRequest(transaction: transaction, defaultGroup: group)
            }
        )
    }

    /// What a choice in the picker on `transaction` goes to: every selected
    /// row when it's one of several selected, and otherwise it alone. Rows
    /// that don't take a category are left out.
    private func targets(for transaction: Transaction) -> [Transaction] {
        let chosen = selection.count > 1 && selection.contains(transaction.id)
            ? transactions(selection)
            : [transaction]
        return chosen.filter(plan.takesCategory)
    }

    /// Gives the picker's transactions the category. If `transaction`, the
    /// one the picker was on, had none and `advancing` is set, the picker
    /// then opens on the next transaction that needs one: below it, then
    /// from the top.
    private func choose(_ categoryID: Category.ID, from transaction: Transaction, advancing: Bool) {
        let targets = targets(for: transaction)
        let advance = advancing && plan.isUncategorized(transaction)
        let upcoming = Transaction.rows(after: transaction.id, in: rows)
        picking = nil
        run {
            try await plan.setCategory(categoryID, on: targets)
            guard advance else { return }
            let needing = Set(rows.filter(plan.isUncategorized).map(\.id))
            picking = upcoming.first(where: needing.contains)
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await work()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }
}

/// Cleared, uncleared and working balances (SPEC 5.4), as YNAB shows them
/// above a register.
/// Above an account's register: files from its monitored folder that are
/// waiting, which the register won't show until they're imported.
private struct PendingBanner: View {
    let items: [PendingImport]
    let review: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down.fill").foregroundStyle(.tint)
            Text(items.count == 1
                 ? "“\(items[0].fileName)” is waiting for review."
                 : "\(items.count) files from this account's folder are waiting for review.")
            Spacer()
            Button(items.count == 1 ? "Review…" : "Review Oldest…", action: review)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.tint.opacity(0.08))
    }
}

/// Cleared + Uncleared = Working Balance, at the left of the register's
/// toolbar.
private struct BalanceBar: View {
    let plan: PlanModel
    let accounts: [Account]

    var body: some View {
        HStack(spacing: 14) {
            figure("Cleared", accounts.reduce(0) { $0 + $1.clearedBalance })
            Text("+").foregroundStyle(.tertiary)
            figure("Uncleared", accounts.reduce(0) { $0 + $1.unclearedBalance })
            Text("=").foregroundStyle(.tertiary)
            figure("Working Balance", accounts.reduce(0) { $0 + $1.balance })
        }
        .fixedSize()
    }

    private func figure(_ title: String, _ amount: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Money.format(amount, currencyCode: plan.currencyCode))
                .font(.headline)
                .monospacedDigit()
                .foregroundStyle(amount < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Above the register when transactions in it need a category: how many,
/// and a switch to list only them.
private struct NeedsCategoryBar: View {
    let count: Int
    @Binding var showingOnly: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(count == 1 ? "1 transaction needs a category." : "\(count) transactions need a category.")
            Spacer()
            Button(showingOnly ? "Show All" : "Show Only These") { showingOnly.toggle() }
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.yellow.opacity(0.08))
    }
}

/// The New Category sheet opened from the category picker: the transaction
/// the picker was on, and the group the sheet starts in.
private struct NewCategoryRequest: Identifiable {
    let id = UUID()
    let transaction: Transaction
    let defaultGroup: CategoryGroup.ID?
}

/// A transaction's category. Where the transaction takes one, the cell is a
/// button that opens the category picker, and a missing one shows as
/// Uncategorized in yellow (SPEC 16.1).
private struct CategoryCell: View {
    let plan: PlanModel
    let transaction: Transaction
    @Binding var picking: Bool
    var picker: () -> CategoryPicker

    var body: some View {
        if transaction.isSplit {
            Text("Split (\(transaction.subtransactions.count))")
                .foregroundStyle(.secondary)
                .help(transaction.subtransactions.map {
                    "\(plan.categoryName($0.categoryId)): \(Money.format($0.amount, currencyCode: plan.currencyCode))"
                }.joined(separator: "\n"))
        } else if plan.takesCategory(transaction) {
            Button {
                picking = true
            } label: {
                label
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose a category")
            .popover(isPresented: $picking, arrowEdge: .bottom, content: picker)
        } else if transaction.isTransfer {
            Text("Transfer").foregroundStyle(.secondary)
        } else {
            Text(plan.categoryName(transaction.categoryId))
        }
    }

    @ViewBuilder
    private var label: some View {
        if transaction.categoryId == nil {
            Label("Uncategorized", systemImage: "exclamationmark.triangle.fill")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.yellow)
        } else {
            Text(plan.categoryName(transaction.categoryId))
        }
    }
}

private struct AmountCell: View {
    let amount: Int?
    let currencyCode: String

    var body: some View {
        if let amount {
            Text(Money.format(amount, currencyCode: currencyCode)).monospacedDigit()
        }
    }
}

private struct FlagMark: View {
    let color: FlagColor?

    var body: some View {
        if let color {
            Image(systemName: "flag.fill")
                .foregroundStyle(color.color)
                .help("\(color.title) flag")
        }
    }
}

/// YNAB's "C" column: green when cleared, a lock once reconciled.
private struct ClearedButton: View {
    let state: ClearedState
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            switch state {
            case .uncleared:
                Image(systemName: "c.circle").foregroundStyle(.tertiary)
            case .cleared:
                Image(systemName: "c.circle.fill").foregroundStyle(.green)
            case .reconciled:
                Image(systemName: "lock.fill").foregroundStyle(.green)
            }
        }
        .buttonStyle(.borderless)
        .disabled(state == .reconciled)
        .help(help)
    }

    private var help: String {
        switch state {
        case .uncleared: "Uncleared: click to mark as cleared"
        case .cleared: "Cleared: click to mark as uncleared"
        case .reconciled: "Reconciled"
        }
    }
}
