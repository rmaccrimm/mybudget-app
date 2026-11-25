import Foundation

/// Moving money between Ready to Assign and categories within one month.
/// The server has no move: Ready to Assign is what isn't assigned (SPEC
/// 11.7), so a move lowers the source's `assigned` and raises the
/// destination's (SPEC 11.2). Ready to Assign is `Category.readyToAssign`,
/// and has no `assigned` to change.
struct MoneyMove: Equatable, Sendable {
    var amount: Int
    var from: Category.ID
    var to: Category.ID

    enum Problem: Equatable {
        /// The amount is missing, zero or negative.
        case noAmount
        case sameCategory
        /// The source has less than the amount: its `available`, or Ready to
        /// Assign. The user asked for moves never to overdraw the source.
        case exceeds(available: Int)
        /// The month doesn't list the category.
        case unknownCategory
    }

    /// Why the move can't be made in `month`, or `nil` if it can.
    func problem(in month: MonthBudget) -> Problem? {
        guard amount > 0 else { return .noAmount }
        guard from != to else { return .sameCategory }
        if to != Category.readyToAssign, month.entry(for: to) == nil { return .unknownCategory }
        guard let available = Self.available(from, in: month) else { return .unknownCategory }
        guard amount <= available else { return .exceeds(available: available) }
        return nil
    }

    /// What `id` has to give: a category's `available`, or Ready to Assign.
    static func available(_ id: Category.ID, in month: MonthBudget) -> Int? {
        id == Category.readyToAssign ? month.readyToAssign : month.entry(for: id)?.available
    }

    /// The `assigned` amounts to set, source first: if the second request
    /// fails, the money has gone back to Ready to Assign rather than been
    /// counted twice.
    func changes(in month: MonthBudget) -> [AssignedChange] {
        var changes: [AssignedChange] = []
        if from != Category.readyToAssign, let entry = month.entry(for: from) {
            changes.append(AssignedChange(categoryID: from, old: entry.assigned, new: entry.assigned - amount))
        }
        if to != Category.readyToAssign, let entry = month.entry(for: to) {
            changes.append(AssignedChange(categoryID: to, old: entry.assigned, new: entry.assigned + amount))
        }
        return changes
    }
}

/// One category's `assigned` for a month, before and after a change.
struct AssignedChange: Equatable, Sendable {
    let categoryID: Category.ID
    let old: Int
    let new: Int
}

/// Automatic assigning: fills each underfunded target (SPEC 18.5) in turn
/// from Ready to Assign until it runs out. The last one reached may be
/// filled only in part; whatever is left after every target stays in Ready
/// to Assign.
struct AutoAssignPlan: Equatable, Sendable {
    struct Assignment: Equatable, Sendable, Identifiable {
        let categoryID: Category.ID
        /// What the target asked for.
        let underfunded: Int
        /// What it gets: `underfunded`, or less when the money ran out.
        let amount: Int

        var id: Category.ID { categoryID }
        var isPartial: Bool { amount < underfunded }
    }

    let readyToAssign: Int
    let assignments: [Assignment]
    /// Underfunded targets that won't be fully funded, including any filled
    /// in part and any the money didn't reach.
    let stillUnderfunded: Int

    /// - Parameter underfunded: Each category's `underfunded`, in the order
    ///   to fill them. Categories asking for nothing are skipped.
    init(underfunded: [(categoryID: Category.ID, underfunded: Int?)], readyToAssign: Int) {
        self.readyToAssign = readyToAssign
        var remaining = max(0, readyToAssign)
        var assignments: [Assignment] = []
        var stillUnderfunded = 0
        for (id, need) in underfunded {
            guard let need, need > 0 else { continue }
            let amount = min(need, remaining)
            if amount > 0 {
                assignments.append(Assignment(categoryID: id, underfunded: need, amount: amount))
                remaining -= amount
            }
            if amount < need { stillUnderfunded += 1 }
        }
        self.assignments = assignments
        self.stillUnderfunded = stillUnderfunded
    }

    var total: Int { assignments.reduce(0) { $0 + $1.amount } }
    /// Ready to Assign once the plan is applied.
    var leftOver: Int { readyToAssign - total }
}
