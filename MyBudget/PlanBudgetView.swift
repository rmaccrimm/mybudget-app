import SwiftUI

/// The Plan page: each category's target, assigned, activity and available
/// for the selected month, under Ready to Assign.
struct PlanBudgetView: View {
    let plan: PlanModel

    @State private var selectedCategoryID: Category.ID?
    @State private var targetEditor: Category?
    @State private var categoryEditor: CategoryEditor?
    @State private var deleting: Category?
    @State private var showingMonthPicker = false
    @State private var loadError: String?
    @State private var actionError: String?
    /// Where the Move Money popover is open: `Category.readyToAssign` for the
    /// header, or a category whose Available was clicked.
    @State private var moveSource: Category.ID?
    @State private var autoAssign: AutoAssignRequest?
    /// The category or group being dragged, and where dropping it now would
    /// put it.
    @State private var dragging: PlanDragItem?
    @State private var dropTarget: DropTarget?

    private struct DropTarget: Equatable {
        let row: PlanRowID
        let slot: DropSlot
    }

    private var currency: String { plan.currencyCode }

    /// The months the page can reach: back without limit, forward two months
    /// past the current one.
    private var navigable: ClosedRange<BudgetMonth> { BudgetMonth.navigableMonths() }

    var body: some View {
        main
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button {
                        plan.selectMonth(plan.selectedMonth.adding(months: -1))
                    } label: {
                        Image(systemName: "chevron.left").brightToolbarLabel()
                    }
                    .disabled(plan.selectedMonth <= navigable.lowerBound)
                    .help("Previous Month")

                    Button {
                        showingMonthPicker = true
                    } label: {
                        Text(plan.selectedMonth.title)
                            .font(.headline)
                            .monospacedDigit()
                            .frame(minWidth: 130)
                            .brightToolbarLabel()
                    }
                    .help("Choose a month")
                    .popover(isPresented: $showingMonthPicker, arrowEdge: .bottom) {
                        MonthPicker(selection: plan.selectedMonth, range: navigable) { month in
                            plan.selectMonth(month)
                            showingMonthPicker = false
                        }
                    }

                    Button {
                        plan.selectMonth(plan.selectedMonth.adding(months: 1))
                    } label: {
                        Image(systemName: "chevron.right").brightToolbarLabel()
                    }
                    .disabled(plan.selectedMonth >= navigable.upperBound)
                    .help("Next Month")
                }
                ToolbarItem(placement: .principal) {
                    if let month = plan.month {
                        HeaderBar(
                            month: month,
                            currencyCode: currency,
                            moving: movingBinding(Category.readyToAssign),
                            movePopover: { movePopover(from: Category.readyToAssign) },
                            onManual: { moveSource = Category.readyToAssign },
                            onAutomatic: showAutoAssign
                        )
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(action: addCategory) {
                        Text("New Category").brightToolbarLabel()
                    }
                        .help("Add a category")

                    Button {
                        targetEditor = selectedCategory
                    } label: {
                        Text("Set Target").brightToolbarLabel()
                    }
                    .disabled(selectedCategory == nil || selectedCategory?.paymentAccountId != nil)
                    .help("Set or remove the selected category's target")
                }
            }
            .task(id: plan.selectedMonth) { await load() }
            .sheet(item: $targetEditor) { category in
                TargetSheet(plan: plan, category: category)
            }
            .sheet(item: $categoryEditor) { editor in
                CategorySheet(plan: plan, editor: editor)
            }
            .sheet(item: $deleting) { category in
                DeleteCategorySheet(plan: plan, category: category)
            }
            .sheet(item: $autoAssign) { request in
                AutoAssignSheet(plan: plan, request: request)
            }
            .onChange(of: plan.selectedMonth) { moveSource = nil }
            .onChange(of: plan.categoryGroups) {
                // The selected category was deleted.
                if let id = selectedCategoryID, plan.categoriesByID[id] == nil {
                    selectedCategoryID = nil
                }
            }
            .alert(
                "Couldn't Change the Plan",
                isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
            ) {
            } message: {
                Text(actionError ?? "")
            }
    }

    /// The grid, under any error loading the month. Ready to Assign is in
    /// the toolbar.
    private var main: some View {
        VStack(spacing: 0) {
            if let loadError {
                Text(loadError).foregroundStyle(.red).padding(8)
            }
            table
        }
    }

    private func movingBinding(_ id: Category.ID) -> Binding<Bool> {
        Binding(
            get: { moveSource == id },
            set: { if !$0, moveSource == id { moveSource = nil } }
        )
    }

    private func movePopover(from source: Category.ID) -> MoveMoneyPopover {
        MoveMoneyPopover(plan: plan, groups: plan.visibleCategoryGroups, from: source) {
            moveSource = nil
        }
    }

    /// Fills underfunded targets in page order, the order the user sees and
    /// arranges by dragging.
    private func showAutoAssign() {
        guard let month = plan.month else { return }
        let underfunded = plan.visibleCategoryGroups
            .flatMap(\.categories)
            .map { (categoryID: $0.id, underfunded: month.entry(for: $0.id)?.underfunded) }
        autoAssign = AutoAssignRequest(
            month: plan.selectedMonth,
            plan: AutoAssignPlan(underfunded: underfunded, readyToAssign: month.readyToAssign)
        )
    }

    private func addCategory() {
        categoryEditor = .add(defaultGroup: selectedCategory?.groupId)
    }

    private var selectedCategory: Category? {
        selectedCategoryID.flatMap { plan.categoriesByID[$0] }
    }

    private func load() async {
        do {
            try await plan.loadMonth()
            loadError = nil
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            loadError = error.localizedDescription
        }
    }

    private var table: some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                ColumnHeader()
                if let uncategorized = plan.month?.uncategorizedToShow {
                    UncategorizedRow(entry: uncategorized, currencyCode: currency)
                    Divider()
                }
                ForEach(plan.visibleCategoryGroups) { group in
                    let categories = group.categories
                    Section {
                        ForEach(categories) { category in
                            CategoryRow(
                                category: category,
                                entry: plan.month?.entry(for: category.id),
                                currencyCode: currency,
                                selected: selectedCategoryID == category.id,
                                onSelect: { selectedCategoryID = category.id },
                                onTarget: { targetEditor = category },
                                onEdit: { categoryEditor = .edit(category) },
                                onDelete: { deleting = category },
                                onAssign: { amount in assign(amount, to: category) },
                                moving: movingBinding(category.id),
                                movePopover: { movePopover(from: category.id) },
                                onMove: { moveSource = category.id }
                            )
                            .modifier(reorderable(.category(category.id), dragging: .category(category.id)))
                            Divider()
                        }
                    } header: {
                        GroupRow(
                            name: group.name,
                            entries: categories.compactMap { plan.month?.entry(for: $0.id) },
                            currencyCode: currency,
                            // The payment group gets its categories from
                            // credit accounts only.
                            onAddCategory: group.internal
                                ? nil
                                : { categoryEditor = .add(defaultGroup: group.id) }
                        )
                        // Credit Card Payments stays first (SPEC 7.10).
                        .modifier(reorderable(.group(group.id), dragging: group.internal ? nil : .group(group.id)))
                    }
                }
            }
        }
    }

    // MARK: Reordering

    private func reorderable(_ row: PlanRowID, dragging item: PlanDragItem?) -> Reorderable {
        Reorderable(
            row: row,
            item: item,
            indicator: indicator(on: row),
            onDragStart: { dragging = $0 },
            onHover: hover,
            onExit: { if dropTarget?.row == $0 { dropTarget = nil } },
            onDrop: drop
        )
    }

    /// The move that dropping what's dragged on `row` would make, and where.
    private func move(onto row: PlanRowID, lowerHalf: Bool) -> (DropSlot, CategoryMove)? {
        guard let dragging,
              let slot = DropSlot.dropping(dragging, on: row, lowerHalf: lowerHalf, in: plan.visibleCategoryGroups),
              let move = CategoryMove(dropping: dragging, at: slot, in: plan.categoryGroups)
        else { return nil }
        return (slot, move)
    }

    /// Shows where a drop would go; returns whether it would do anything.
    private func hover(_ row: PlanRowID, lowerHalf: Bool) -> Bool {
        guard let (slot, _) = move(onto: row, lowerHalf: lowerHalf) else {
            dropTarget = nil
            return false
        }
        dropTarget = DropTarget(row: row, slot: slot)
        return true
    }

    private func drop(on row: PlanRowID, lowerHalf: Bool) -> Bool {
        defer {
            dropTarget = nil
            dragging = nil
        }
        guard let (_, move) = move(onto: row, lowerHalf: lowerHalf) else { return false }
        Task {
            do {
                try await plan.move(move)
            } catch {
                actionError = error.localizedDescription
            }
        }
        return true
    }

    /// The edge of `row` to draw the drop line on, if the drop goes there.
    private func indicator(on row: PlanRowID) -> VerticalEdge? {
        switch (dropTarget?.slot, row) {
        case (.before(let id)?, .category(let rowID)) where id == rowID: .top
        case (.after(let id)?, .category(let rowID)) where id == rowID: .bottom
        case (.startOf(let id)?, .group(let rowID)) where id == rowID: .bottom
        case (.beforeGroup(let id)?, .group(let rowID)) where id == rowID: .top
        case (.afterGroup(let id)?, .category(let rowID)):
            plan.visibleCategoryGroups.first { $0.id == id }?.categories.last?.id == rowID ? .bottom : nil
        default: nil
        }
    }

    private func assign(_ amount: Int, to category: Category) {
        Task {
            do {
                try await plan.setAssigned(amount, categoryID: category.id)
            } catch {
                actionError = error.localizedDescription
                try? await plan.loadMonth()
            }
        }
    }
}

private enum Column {
    static let amount: CGFloat = 92
    static let target: CGFloat = 230
    /// Between columns.
    static let spacing: CGFloat = 8
    /// How far a category's name sits in from its group's.
    static let indent: CGFloat = 20
}

/// A Plan page row that can be dragged, if `item` is set, and dropped on.
/// While a drop on it would go next to it, a line marks the edge it goes on.
private struct Reorderable: ViewModifier {
    let row: PlanRowID
    let item: PlanDragItem?
    let indicator: VerticalEdge?
    var onDragStart: (PlanDragItem) -> Void
    /// The pointer is over the row, in its lower half or not. Returns whether
    /// a drop there would do anything.
    var onHover: (PlanRowID, Bool) -> Bool
    var onExit: (PlanRowID) -> Void
    var onDrop: (PlanRowID, Bool) -> Bool

    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        draggable(content)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
            .overlay(alignment: indicator == .top ? .top : .bottom) {
                if indicator != nil {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(height: 2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.planItem], delegate: Delegate(row: row, height: height, modifier: self))
    }

    @ViewBuilder
    private func draggable(_ content: Content) -> some View {
        if let item {
            content.onDrag {
                onDragStart(item)
                // The page keeps what's dragged; the item only has to be one
                // of its own, so nothing outside the app takes the drop.
                let provider = NSItemProvider()
                provider.registerDataRepresentation(for: .planItem, visibility: .ownProcess) { load in
                    load(Data(), nil)
                    return nil
                }
                return provider
            }
        } else {
            content
        }
    }

    private struct Delegate: DropDelegate {
        let row: PlanRowID
        let height: CGFloat
        let modifier: Reorderable

        private func lowerHalf(_ info: DropInfo) -> Bool { info.location.y > height / 2 }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            DropProposal(operation: modifier.onHover(row, lowerHalf(info)) ? .move : .forbidden)
        }

        func dropExited(info: DropInfo) { modifier.onExit(row) }

        func performDrop(info: DropInfo) -> Bool { modifier.onDrop(row, lowerHalf(info)) }
    }
}

private struct ColumnHeader: View {
    var body: some View {
        HStack(spacing: Column.spacing) {
            Text("Category").frame(maxWidth: .infinity, alignment: .leading)
            Text("Target").frame(width: Column.target, alignment: .leading)
            Text("Assigned").frame(width: Column.amount, alignment: .trailing)
            Text("Activity").frame(width: Column.amount, alignment: .trailing)
            Text("Available").frame(width: Column.amount, alignment: .trailing)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

private struct GroupRow: View {
    let name: String
    let entries: [MonthCategory]
    let currencyCode: String
    /// Adds a category to this group; `nil` for a group the user can't add to.
    var onAddCategory: (() -> Void)?

    var body: some View {
        HStack(spacing: Column.spacing) {
            HStack(spacing: 5) {
                Text(name).font(.headline)
                if let onAddCategory {
                    Button(action: onAddCategory) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.borderless)
                    .help("Add a category to \(name)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer().frame(width: Column.target)
            amount(entries.reduce(0) { $0 + $1.assigned })
            amount(entries.reduce(0) { $0 + $1.activity })
            amount(entries.reduce(0) { $0 + $1.available }, red: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func amount(_ value: Int, red: Bool = false) -> some View {
        Text(Money.format(value, currencyCode: currencyCode, narrow: true))
            .monospacedDigit()
            .fontWeight(.semibold)
            .foregroundStyle(red && value < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            .frame(width: Column.amount, alignment: .trailing)
    }
}

private struct CategoryRow: View {
    let category: Category
    let entry: MonthCategory?
    let currencyCode: String
    let selected: Bool
    var onSelect: () -> Void
    var onTarget: () -> Void
    var onEdit: () -> Void
    var onDelete: () -> Void
    var onAssign: (Int) -> Void
    @Binding var moving: Bool
    var movePopover: () -> MoveMoneyPopover
    /// Opens Move Money from this category; offered while it has money.
    var onMove: () -> Void

    private var isPayment: Bool { category.paymentAccountId != nil }

    var body: some View {
        HStack(spacing: Column.spacing) {
            Text(category.name)
                .lineLimit(1)
                .padding(.leading, Column.indent)
                .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if !isPayment, let status = entry?.targetStatus(currencyCode: currencyCode) {
                    Button(action: onTarget) {
                        switch status {
                        case .underfunded(let text):
                            Text(text).foregroundStyle(.yellow)
                        case .funded:
                            Text("Funded").foregroundStyle(.green)
                        }
                    }
                    .buttonStyle(.plain)
                    .lineLimit(1)
                    .help("Edit the target")
                } else {
                    // The toolbar's Set Target covers categories without one.
                    Text("")
                }
            }
            .font(.callout)
            .frame(width: Column.target, alignment: .leading)

            if let entry {
                AssignedField(value: entry.assigned, currencyCode: currencyCode, onCommit: onAssign)
                    .frame(width: Column.amount)
                Text(Money.format(entry.activity, currencyCode: currencyCode, narrow: true))
                    .monospacedDigit()
                    .frame(width: Column.amount, alignment: .trailing)
                available(entry)
                    .frame(width: Column.amount, alignment: .trailing)
            } else {
                Spacer().frame(width: Column.amount * 3 + Column.spacing * 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .background(selected ? AnyShapeStyle(.selection.opacity(0.25)) : AnyShapeStyle(.clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            // Payment categories go only with their account (SPEC 13.1).
            if !isPayment {
                Button("Edit Category…", action: onEdit)
                Button("Set Target…", action: onTarget)
                Divider()
                Button("Delete Category…", role: .destructive, action: onDelete)
            }
        }
    }
}

private extension CategoryRow {
    /// A positive amount is a button that opens Move Money.
    @ViewBuilder
    func available(_ entry: MonthCategory) -> some View {
        if entry.available > 0 {
            Button(action: onMove) {
                AvailablePill(entry: entry, currencyCode: currencyCode, emphasized: moving)
            }
            .buttonStyle(.plain)
            .help("Move money from \(category.name)")
            .popover(isPresented: $moving, arrowEdge: .bottom, content: movePopover)
        } else {
            AvailablePill(entry: entry, currencyCode: currencyCode)
        }
    }
}

/// An Available amount as the Plan page shows it. Money left is a green
/// pill. Overspending is a red pill when any of it is cash, since that comes
/// out of Ready to Assign, and an orange one with a card when it's all on
/// credit. Anything else is plain text.
struct AvailablePill: View {
    let entry: MonthCategory
    let currencyCode: String
    /// A stronger green, as while Move Money is open from it.
    var emphasized = false

    var body: some View {
        let amount = entry.available
        let text = Text(Money.format(amount, currencyCode: currencyCode, narrow: true)).monospacedDigit()
        let overspending = entry.overspending
        if amount > 0 {
            pill(text, fill: .green, opacity: emphasized ? 0.35 : 0.18)
        } else if case .credit = overspending {
            pill(Text("\(Image(systemName: "creditcard")) \(text)"), fill: .orange)
                .foregroundStyle(.orange)
                .help(overspending.help(currencyCode: currencyCode) ?? "")
        } else if overspending != .none {
            pill(text, fill: .red)
                .foregroundStyle(.red)
                .help(overspending.help(currencyCode: currencyCode) ?? "")
        } else {
            text.foregroundStyle(amount < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
        }
    }

    private func pill(_ text: Text, fill: Color, opacity: Double = 0.18) -> some View {
        text
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .background(Capsule().fill(fill.opacity(opacity)))
    }
}

/// Transactions with no category, as one more row above the groups (SPEC
/// 16.3). Nothing can be assigned to it (SPEC 16.2), so it has no target or
/// Assigned amount, and no Move Money.
private struct UncategorizedRow: View {
    let entry: MonthCategory
    let currencyCode: String

    var body: some View {
        HStack(spacing: Column.spacing) {
            Label("Uncategorized", systemImage: "exclamationmark.triangle.fill")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.yellow)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer().frame(width: Column.target + Column.spacing + Column.amount)
            Text(Money.format(entry.activity, currencyCode: currencyCode, narrow: true))
                .monospacedDigit()
                .frame(width: Column.amount, alignment: .trailing)
            AvailablePill(entry: entry, currencyCode: currencyCode)
                .frame(width: Column.amount, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .help("Transactions with no category. Choose one in the Category column of an account's register.")
    }
}

/// A category's assigned amount, edited in place and saved on Return or when
/// focus leaves. Text that isn't an amount goes back to the saved one.
private struct AssignedField: View {
    let value: Int
    let currencyCode: String
    var onCommit: (Int) -> Void

    /// Ahead of `value` after a change, until the server's answer arrives.
    @State private var text: String
    @FocusState private var focused: Bool

    init(value: Int, currencyCode: String, onCommit: @escaping (Int) -> Void) {
        self.value = value
        self.currencyCode = currencyCode
        self.onCommit = onCommit
        _text = State(initialValue: Money.formatNumber(value, currencyCode: currencyCode))
    }

    var body: some View {
        AmountField("Assigned", text: $text, currencyCode: currencyCode, focus: $focused) { amount in
            guard let amount else {
                show(value)
                return
            }
            show(amount)
            if amount != value { onCommit(amount) }
        }
        .onChange(of: value) { if !focused { show(value) } }
    }

    private func show(_ amount: Int) {
        text = Money.formatNumber(amount, currencyCode: currencyCode)
    }
}

/// Ready to Assign and the Assign menu, in the middle of the Plan page's
/// toolbar.
private struct HeaderBar: View {
    let month: MonthBudget
    let currencyCode: String
    @Binding var moving: Bool
    var movePopover: () -> MoveMoneyPopover
    var onManual: () -> Void
    var onAutomatic: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Ready to Assign").font(.caption).foregroundStyle(.secondary)
                Text(Money.format(month.readyToAssign, currencyCode: currencyCode, narrow: true))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(month.readyToAssign < 0 ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            }
            AssignMenu(onManual: onManual, onAutomatic: onAutomatic)
                .help("Move money from Ready to Assign, or fill underfunded targets")
                .popover(isPresented: $moving, arrowEdge: .bottom, content: movePopover)
        }
        .fixedSize()
    }
}

/// The Assign menu: a rounded rectangle shaped like the toolbar's buttons,
/// filled with the accent color like the month picker's selected month, with
/// no arrow.
private struct AssignMenu: View {
    var onManual: () -> Void
    var onAutomatic: () -> Void

    @State private var hovering = false

    private static let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

    var body: some View {
        Menu {
            Button("Manual…", action: onManual)
            Button("Automatic…", action: onAutomatic)
        } label: {
            Text("Assign")
                .font(.title3.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .background {
                    Self.shape.fill(Color.accentColor.opacity(hovering ? 0.85 : 1))
                }
                .contentShape(Self.shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
    }
}

// MARK: - Previews

/// Sample rows for each kind of Available amount: money left, nothing,
/// cash overspending, credit overspending and both.
private struct OverspendingPreview: View {
    private let plan = PlanModel(
        plan: Plan(id: "PREVIEW", name: "Preview", currencyCode: "USD"),
        client: APIClient(baseURL: URL(string: "http://127.0.0.1:1")!)
    )

    private static let rows: [(name: String, payment: Bool, entry: MonthCategory)] = [
        ("Visa", true, entry(assigned: 200_000, activity: 100_000, available: 300_000)),
        ("Rent", false, entry(assigned: 1_200_000, activity: 0, available: 1_200_000)),
        ("Savings", false, entry(assigned: 0, activity: 0, available: 0)),
        ("Dining Out", false, entry(assigned: 50_000, activity: -80_000, available: -30_000, cash: 30_000)),
        ("Groceries", false, entry(assigned: 300_000, activity: -350_000, available: -50_000, credit: 50_000)),
        ("Gas", false, entry(assigned: 50_000, activity: -120_000, available: -70_000, cash: 30_000, credit: 40_000)),
    ]

    private static func entry(
        assigned: Int, activity: Int, available: Int, cash: Int = 0, credit: Int = 0
    ) -> MonthCategory {
        MonthCategory(categoryId: "", assigned: assigned, activity: activity, available: available,
                      cashOverspending: cash, creditOverspending: credit)
    }

    var body: some View {
        VStack(spacing: 0) {
            ColumnHeader()
            Divider()
            ForEach(Self.rows, id: \.name) { row in
                CategoryRow(
                    category: Category(id: row.name, groupId: "GROUP", name: row.name, hidden: false,
                                       note: nil, paymentAccountId: row.payment ? "VISA" : nil),
                    entry: row.entry,
                    currencyCode: "USD",
                    selected: false,
                    onSelect: {}, onTarget: {}, onEdit: {}, onDelete: {}, onAssign: { _ in },
                    moving: .constant(false),
                    movePopover: { MoveMoneyPopover(plan: plan, groups: [], from: row.name, onDone: {}) },
                    onMove: {}
                )
                Divider()
            }
        }
        .frame(width: 720)
        .padding(.vertical, 8)
    }
}

#Preview("Overspending, light") {
    OverspendingPreview().preferredColorScheme(.light)
}

#Preview("Overspending, dark") {
    OverspendingPreview().preferredColorScheme(.dark)
}
