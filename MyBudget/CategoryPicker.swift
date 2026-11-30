import SwiftUI

/// Chooses a category in the register, in a popover on a transaction's
/// Category cell. It lists Ready to Assign, then the categories the Plan page
/// lists, in its order, each with what's available in the transaction's
/// month. It starts on the transaction's category, or on the one suggested
/// for it (`PlanModel.suggestedCategory(for:)`). Typing filters the list, the
/// arrow keys move the highlight, and Return or a click chooses.
struct CategoryPicker: View {
    let plan: PlanModel
    /// The transaction whose cell the popover is on. Its month, payee and
    /// category give the amounts and the first highlight.
    let transaction: Transaction
    /// How many transactions the choice goes to: more than 1 for a selection.
    let count: Int
    var onChoose: (Category.ID) -> Void
    /// Opens the New Category sheet, starting in the given group.
    var onNewCategory: (CategoryGroup.ID?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""
    @State private var highlighted: Category.ID?
    /// The transaction's month, once loaded, for the amounts.
    @State private var budget: MonthBudget?
    @FocusState private var filterFocused: Bool
    /// Says where the first highlight came from, when it's a suggestion.
    private let suggestionNote: String?

    init(
        plan: PlanModel, transaction: Transaction, count: Int,
        onChoose: @escaping (Category.ID) -> Void,
        onNewCategory: @escaping (CategoryGroup.ID?) -> Void
    ) {
        self.plan = plan
        self.transaction = transaction
        self.count = count
        self.onChoose = onChoose
        self.onNewCategory = onNewCategory
        // A suggestion the list leaves out, such as a hidden category, isn't
        // highlighted.
        let listed = Self.sections(groups: plan.visibleCategoryGroups, filter: "").flatMap(\.rows).map(\.id)
        let suggestion = plan.suggestedCategory(for: transaction).flatMap { listed.contains($0) ? $0 : nil }
        _highlighted = State(initialValue: suggestion)
        let fromPayee = transaction.categoryId == nil && suggestion != nil
            && suggestion == transaction.payeeId.flatMap(plan.lastCategory(forPayee:))
        suggestionNote = fromPayee ? "Last used for \(plan.payeeName(transaction.payeeId))" : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if count > 1 {
                    Text("Category for \(count) Transactions").font(.headline)
                }
                TextField("Filter", text: $filter, prompt: Text("Filter categories"))
                    .textFieldStyle(.roundedBorder)
                    .focused($filterFocused)
                    .onKeyPress(.downArrow) {
                        move(by: 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        move(by: -1)
                        return .handled
                    }
                    .onSubmit(chooseHighlighted)
                if let suggestionNote, filter.isEmpty {
                    Text(suggestionNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(10)
            Divider()
            list
            Divider()
            Button {
                onNewCategory(highlighted.flatMap { plan.categoriesByID[$0]?.groupId })
            } label: {
                Label("New Category…", systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .padding(10)
        }
        .frame(width: 300)
        .onAppear { filterFocused = true }
        .onExitCommand { dismiss() }
        .onChange(of: filter) { highlightFirstMatch() }
        .task { budget = try? await plan.monthBudget(for: month) }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(shownSections) { section in
                        Text(section.title)
                            .textCase(.uppercase)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                            .padding(.bottom, 2)
                        ForEach(section.rows) { row in
                            rowView(row).id(row.id)
                        }
                    }
                    if shownSections.isEmpty {
                        Text("No categories match “\(filter)”.")
                            .foregroundStyle(.secondary)
                            .padding(12)
                    } else if filter.isEmpty, plan.visibleCategoryGroups.allSatisfy(\.internal) {
                        Text("No categories yet. Add one with New Category.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                }
                .padding(.bottom, 6)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear {
                if let highlighted { proxy.scrollTo(highlighted, anchor: .center) }
            }
            .onChange(of: highlighted) {
                if let highlighted { proxy.scrollTo(highlighted) }
            }
        }
    }

    private func rowView(_ row: Row) -> some View {
        Button {
            onChoose(row.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .opacity(row.id == transaction.categoryId ? 1 : 0)
                Text(row.name).lineLimit(1)
                Spacer(minLength: 8)
                if let entry = entry(for: row.id) {
                    AvailablePill(entry: entry, currencyCode: plan.currencyCode)
                }
            }
            .frame(minHeight: 22)
            .padding(.horizontal, 6)
            .background {
                if row.id == highlighted {
                    RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.2))
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Data

    private var shownSections: [Section] {
        Self.sections(groups: plan.visibleCategoryGroups, filter: filter)
    }

    private var rowIDs: [Category.ID] {
        shownSections.flatMap(\.rows).map(\.id)
    }

    /// The transaction's month, whose amounts the list shows.
    private var month: BudgetMonth {
        BudgetMonth(key: String(transaction.date.prefix(7))) ?? plan.selectedMonth
    }

    /// The amount beside a row: Ready to Assign, or a category's Available.
    private func entry(for id: Category.ID) -> MonthCategory? {
        guard let budget else { return nil }
        guard id == Category.readyToAssign else { return budget.entry(for: id) }
        return MonthCategory(
            categoryId: id, assigned: 0, activity: 0, available: budget.readyToAssign,
            cashOverspending: 0, creditOverspending: 0
        )
    }

    // MARK: Keys

    private func move(by step: Int) {
        let ids = rowIDs
        guard !ids.isEmpty else { return }
        guard let highlighted, let index = ids.firstIndex(of: highlighted) else {
            self.highlighted = step > 0 ? ids.first : ids.last
            return
        }
        self.highlighted = ids[min(max(index + step, 0), ids.count - 1)]
    }

    private func chooseHighlighted() {
        if let highlighted, rowIDs.contains(highlighted) {
            onChoose(highlighted)
        }
    }

    /// While filtering, the highlight stays on its row if the row is still
    /// listed, and otherwise moves to the first row that is.
    private func highlightFirstMatch() {
        guard !filter.isEmpty else { return }
        if let highlighted, rowIDs.contains(highlighted) { return }
        highlighted = rowIDs.first
    }
}

extension CategoryPicker {
    struct Section: Identifiable, Equatable {
        let id: String
        let title: String
        let rows: [Row]
    }

    struct Row: Identifiable, Equatable {
        let id: Category.ID
        let name: String
    }

    /// Ready to Assign under Inflow, then each of `groups` except the
    /// internal one, whose payment categories a transaction can't have (SPEC
    /// 8.2). With a filter, a section whose title contains it keeps all its
    /// rows, the others keep the rows whose names contain it, and sections
    /// left with none are dropped. It's plain data work, so it needn't run
    /// on the main actor as the view does.
    nonisolated static func sections(groups: [CategoryGroup], filter: String) -> [Section] {
        let inflow = Section(id: "inflow", title: "Inflow", rows: [Row(id: Category.readyToAssign, name: "Ready to Assign")])
        let all = [inflow] + groups.filter { !$0.internal }.map { group in
            Section(id: group.id, title: group.name, rows: group.categories.map { Row(id: $0.id, name: $0.name) })
        }
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        return all.compactMap { section in
            if section.title.localizedStandardContains(query) { return section }
            let rows = section.rows.filter { $0.name.localizedStandardContains(query) }
            return rows.isEmpty ? nil : Section(id: section.id, title: section.title, rows: rows)
        }
    }
}
