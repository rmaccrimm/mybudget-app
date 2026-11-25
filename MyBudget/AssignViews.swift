import SwiftUI

/// Moves money between Ready to Assign and categories in the shown month.
/// Opened from the Assign menu's Manual (from Ready to Assign) or from a
/// category's positive Available (from that category); either end can be
/// changed. A move can't take more than the source has.
struct MoveMoneyPopover: View {
    let plan: PlanModel
    /// The visible groups, in page order: the categories to choose from.
    let groups: [CategoryGroup]
    var onDone: () -> Void

    @State private var amountText: String
    @State private var from: Category.ID
    @State private var to: Category.ID
    @State private var saving = false
    @State private var error: String?
    @FocusState private var amountFocused: Bool
    /// The month when the popover opened: the move happens there even if
    /// the page moves on.
    private let monthShown: BudgetMonth

    init(plan: PlanModel, groups: [CategoryGroup], from: Category.ID, onDone: @escaping () -> Void) {
        self.plan = plan
        self.groups = groups
        self.onDone = onDone
        monthShown = plan.selectedMonth
        _from = State(initialValue: from)
        _to = State(initialValue: from == Category.readyToAssign
            ? Self.firstCategory(in: groups) ?? Category.readyToAssign
            : Category.readyToAssign)
        // Offer everything the source has, as YNAB does.
        let available = plan.month.flatMap { MoneyMove.available(from, in: $0) } ?? 0
        _amountText = State(initialValue: available > 0
            ? Money.formatNumber(available, currencyCode: plan.currencyCode)
            : "")
    }

    private static func firstCategory(in groups: [CategoryGroup]) -> Category.ID? {
        groups.lazy.flatMap(\.categories).first { !$0.hidden }?.id
    }

    private var currency: String { plan.currencyCode }

    private var move: MoneyMove {
        MoneyMove(amount: Money.parse(amountText, currencyCode: currency) ?? 0, from: from, to: to)
    }

    private var problem: MoneyMove.Problem? {
        guard let month = plan.month else { return .unknownCategory }
        return move.problem(in: month)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Move Money").font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Amount").gridColumnAlignment(.trailing)
                    AmountField(
                        "Amount", text: $amountText, currencyCode: currency,
                        prompt: Money.formatNumber(0, currencyCode: currency), focus: $amountFocused
                    )
                    .frame(width: 140)
                }
                GridRow {
                    Text("From")
                    categoryPicker("From", selection: $from)
                }
                GridRow {
                    Text("To")
                    categoryPicker("To", selection: $to)
                }
            }

            if let message = problemMessage {
                Text(message).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onDone)
                    .keyboardShortcut(.cancelAction)
                Button("Move", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || saving)
            }
        }
        .padding(16)
        .frame(width: 340)
        .disabled(saving)
        .onAppear { amountFocused = true }
    }

    /// Says why Move is off, except for a missing amount, which is plain.
    private var problemMessage: String? {
        switch problem {
        case .sameCategory:
            "Choose a different category to move to."
        case .exceeds(let available):
            available > 0
                ? "\(plan.categoryName(from)) has only \(Money.format(available, currencyCode: currency, narrow: true))."
                : "\(plan.categoryName(from)) has no money to move."
        case .unknownCategory:
            "That category isn't in this month."
        case .noAmount, nil:
            nil
        }
    }

    private func categoryPicker(_ title: String, selection: Binding<Category.ID>) -> some View {
        Picker(title, selection: selection) {
            Text(label(name: "Ready to Assign", available: plan.month?.readyToAssign))
                .tag(Category.readyToAssign)
            ForEach(groups) { group in
                Section(group.name) {
                    ForEach(group.categories.filter { !$0.hidden }) { category in
                        Text(label(name: category.name, available: plan.month?.entry(for: category.id)?.available))
                            .tag(category.id)
                    }
                }
            }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity)
    }

    private func label(name: String, available: Int?) -> String {
        guard let available else { return name }
        return "\(name)  (\(Money.format(available, currencyCode: currency, narrow: true)))"
    }

    private func save() {
        guard problem == nil else { return }
        let move = move
        saving = true
        error = nil
        Task {
            do {
                try await plan.move(move, in: monthShown)
                onDone()
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}

/// Previews automatic assigning for the shown month before it's applied.
struct AutoAssignSheet: View {
    let plan: PlanModel
    let request: AutoAssignRequest

    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var error: String?

    private var currency: String { plan.currencyCode }
    private var autoPlan: AutoAssignPlan { request.plan }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Assign Automatically").font(.headline)
            Text("Fills underfunded targets for \(request.month.title) from Ready to Assign.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if autoPlan.assignments.isEmpty {
                Text(emptyMessage)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .foregroundStyle(.secondary)
            } else {
                table
            }

            VStack(alignment: .leading, spacing: 4) {
                if autoPlan.stillUnderfunded > 0 {
                    Label(stillUnderfundedMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if !autoPlan.assignments.isEmpty, autoPlan.leftOver > 0 {
                    Text("\(money(autoPlan.leftOver)) stays in Ready to Assign.")
                        .foregroundStyle(.secondary)
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Assign", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(autoPlan.assignments.isEmpty || saving)
            }
        }
        .padding(20)
        .frame(width: 460)
        .disabled(saving)
    }

    private var table: some View {
        VStack(spacing: 0) {
            row(Text("Category"), Text("Needed"), Text("Assign"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(autoPlan.assignments) { assignment in
                        row(
                            Text(plan.categoryName(assignment.categoryID)),
                            Text(money(assignment.underfunded)).foregroundStyle(.secondary),
                            Text(money(assignment.amount))
                                .foregroundStyle(assignment.isPartial ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                        )
                        .padding(.vertical, 4)
                        .help(assignment.isPartial ? "Only partly funded: Ready to Assign runs out" : "")
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            row(Text("Total"), Text(""), Text(money(autoPlan.total)))
                .fontWeight(.semibold)
                .padding(.top, 6)
        }
    }

    private func row(_ name: Text, _ needed: Text, _ assign: Text) -> some View {
        HStack(spacing: 12) {
            name.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            needed.monospacedDigit().frame(width: 100, alignment: .trailing)
            assign.monospacedDigit().frame(width: 100, alignment: .trailing)
        }
    }

    private var emptyMessage: String {
        autoPlan.readyToAssign <= 0
            ? "Ready to Assign has no money to assign."
            : "No targets are underfunded this month."
    }

    private var stillUnderfundedMessage: String {
        let count = autoPlan.stillUnderfunded
        return count == 1
            ? "1 target will remain underfunded."
            : "\(count) targets will remain underfunded."
    }

    private func money(_ amount: Int) -> String {
        Money.format(amount, currencyCode: currency, narrow: true)
    }

    private func save() {
        saving = true
        error = nil
        Task {
            do {
                try await plan.autoAssign(autoPlan, in: request.month)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}

/// An automatic assigning plan for a month, as the preview sheet shows it.
struct AutoAssignRequest: Identifiable {
    let id = UUID()
    let month: BudgetMonth
    let plan: AutoAssignPlan
}
