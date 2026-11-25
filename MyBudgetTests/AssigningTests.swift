import Testing
@testable import MyBudget

struct AssigningTests {
    private static func entry(_ id: String, assigned: Int = 0, available: Int = 0, underfunded: Int? = nil) -> MonthCategory {
        MonthCategory(
            categoryId: id, assigned: assigned, activity: available - assigned, available: available,
            cashOverspending: 0, creditOverspending: 0, underfunded: underfunded
        )
    }

    private static func month(readyToAssign: Int, _ categories: [MonthCategory]) -> MonthBudget {
        MonthBudget(
            income: 0, cashAdvances: 0, assigned: 0, activity: 0, cashOverspendingLastMonth: 0,
            leftOverFromLastMonth: 0, assignedInFuture: 0, readyToAssign: readyToAssign,
            underfunded: 0, categories: categories
        )
    }

    private let month = Self.month(readyToAssign: 100_000, [
        Self.entry("GROCERIES", assigned: 400_000, available: 280_000),
        Self.entry("RENT", assigned: 1_200_000, available: 1_200_000),
        Self.entry("DINING", assigned: 50_000, available: -30_000),
    ])

    // MARK: Moving money

    @Test func movingFromReadyToAssignRaisesOnlyTheDestination() {
        let move = MoneyMove(amount: 60_000, from: Category.readyToAssign, to: "DINING")
        #expect(move.problem(in: month) == nil)
        #expect(move.changes(in: month) == [AssignedChange(categoryID: "DINING", old: 50_000, new: 110_000)])
    }

    @Test func movingToReadyToAssignLowersOnlyTheSource() {
        let move = MoneyMove(amount: 80_000, from: "GROCERIES", to: Category.readyToAssign)
        #expect(move.problem(in: month) == nil)
        #expect(move.changes(in: month) == [AssignedChange(categoryID: "GROCERIES", old: 400_000, new: 320_000)])
    }

    @Test func movingBetweenCategoriesLowersTheSourceFirst() {
        let move = MoneyMove(amount: 30_000, from: "RENT", to: "DINING")
        #expect(move.changes(in: month) == [
            AssignedChange(categoryID: "RENT", old: 1_200_000, new: 1_170_000),
            AssignedChange(categoryID: "DINING", old: 50_000, new: 80_000),
        ])
    }

    @Test func aMoveCantTakeMoreThanTheSourceHas() {
        #expect(MoneyMove(amount: 280_000, from: "GROCERIES", to: "DINING").problem(in: month) == nil)
        #expect(MoneyMove(amount: 280_001, from: "GROCERIES", to: "DINING").problem(in: month)
                == .exceeds(available: 280_000))
        #expect(MoneyMove(amount: 100_001, from: Category.readyToAssign, to: "DINING").problem(in: month)
                == .exceeds(available: 100_000))
        #expect(MoneyMove(amount: 1, from: "DINING", to: "RENT").problem(in: month)
                == .exceeds(available: -30_000))
        let short = Self.month(readyToAssign: -5_000, month.categories)
        #expect(MoneyMove(amount: 1, from: Category.readyToAssign, to: "RENT").problem(in: short)
                == .exceeds(available: -5_000))
    }

    @Test func aMoveNeedsAnAmountAndTwoDifferentEnds() {
        #expect(MoneyMove(amount: 0, from: Category.readyToAssign, to: "RENT").problem(in: month) == .noAmount)
        #expect(MoneyMove(amount: -1, from: Category.readyToAssign, to: "RENT").problem(in: month) == .noAmount)
        #expect(MoneyMove(amount: 1, from: "RENT", to: "RENT").problem(in: month) == .sameCategory)
        #expect(MoneyMove(amount: 1, from: Category.readyToAssign, to: Category.readyToAssign).problem(in: month)
                == .sameCategory)
        #expect(MoneyMove(amount: 1, from: "GONE", to: "RENT").problem(in: month) == .unknownCategory)
        #expect(MoneyMove(amount: 1, from: "RENT", to: "GONE").problem(in: month) == .unknownCategory)
    }

    // MARK: Assigning automatically

    @Test func fillsEveryTargetWhenThereIsEnough() {
        let plan = AutoAssignPlan(
            underfunded: [("A", 30_000), ("B", nil), ("C", 0), ("D", 50_000)], readyToAssign: 100_000
        )
        #expect(plan.assignments.map(\.categoryID) == ["A", "D"])
        #expect(plan.assignments.map(\.amount) == [30_000, 50_000])
        #expect(plan.stillUnderfunded == 0)
        #expect(plan.total == 80_000)
        #expect(plan.leftOver == 20_000)
    }

    @Test func fillsInOrderAndPartlyFundsTheLastOneReached() {
        let plan = AutoAssignPlan(
            underfunded: [("A", 60_000), ("B", 60_000), ("C", 10_000)], readyToAssign: 100_000
        )
        #expect(plan.assignments.map(\.amount) == [60_000, 40_000])
        #expect(plan.assignments.map(\.isPartial) == [false, true])
        #expect(plan.stillUnderfunded == 2)
        #expect(plan.leftOver == 0)
    }

    @Test func assignsNothingWithoutMoneyToAssign() {
        for readyToAssign in [0, -10_000] {
            let plan = AutoAssignPlan(underfunded: [("A", 60_000), ("B", 1)], readyToAssign: readyToAssign)
            #expect(plan.assignments.isEmpty)
            #expect(plan.stillUnderfunded == 2)
            #expect(plan.total == 0)
        }
    }
}
