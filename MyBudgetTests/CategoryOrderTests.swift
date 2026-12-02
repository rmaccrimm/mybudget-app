import Foundation
import Testing
@testable import MyBudget

/// Dragging categories and groups on the Plan page (SPEC 7.9, 7.10).
struct CategoryOrderTests {
    private static func category(_ id: String, hidden: Bool = false, payment: Bool = false) -> MyBudget.Category {
        MyBudget.Category(
            id: id, groupId: "", name: id.capitalized, hidden: hidden, note: nil,
            paymentAccountId: payment ? "\(id)-account" : nil
        )
    }

    private static func group(
        _ id: String, internal isInternal: Bool = false, hidden: Bool = false, _ categories: [MyBudget.Category]
    ) -> CategoryGroup {
        var categories = categories
        for index in categories.indices { categories[index].groupId = id }
        return CategoryGroup(id: id, name: id.capitalized, hidden: hidden, internal: isInternal, categories: categories)
    }

    /// Every group, as the server lists them. The page doesn't show `old`,
    /// `archive` or `empty`.
    private static let groups = [
        group("ccp", internal: true, [category("visa", payment: true), category("amex", payment: true)]),
        group("bills", [category("rent"), category("old", hidden: true), category("power"), category("water")]),
        group("archive", hidden: true, [category("x")]),
        group("everyday", [category("groceries"), category("gas")]),
        group("empty", [category("y", hidden: true)]),
        group("fun", [category("games")]),
    ]

    private static var visible: [CategoryGroup] { CategoryGroup.visible(groups) }

    private static func move(_ item: PlanDragItem, _ slot: DropSlot) -> CategoryMove? {
        CategoryMove(dropping: item, at: slot, in: groups)
    }

    private static func layout(_ groups: [CategoryGroup]) -> [String] {
        groups.map { "\($0.id): " + $0.categories.map(\.id).joined(separator: " ") }
    }

    // MARK: Where a drop goes

    @Test func aCategoryGoesBeforeOrAfterTheRowByItsHalf() {
        let item = PlanDragItem.category("water")
        #expect(DropSlot.dropping(item, on: .category("rent"), lowerHalf: false, in: Self.visible) == .before("rent"))
        #expect(DropSlot.dropping(item, on: .category("rent"), lowerHalf: true, in: Self.visible) == .after("rent"))
        #expect(DropSlot.dropping(item, on: .group("fun"), lowerHalf: true, in: Self.visible) == .startOf("fun"))
    }

    @Test func aGroupGoesToTheNearerEndOfTheGroupUnderThePointer() {
        let item = PlanDragItem.group("fun")
        // Bills shows its header, rent, power and water: four rows.
        #expect(DropSlot.dropping(item, on: .group("bills"), lowerHalf: false, in: Self.visible) == .beforeGroup("bills"))
        #expect(DropSlot.dropping(item, on: .category("rent"), lowerHalf: true, in: Self.visible) == .beforeGroup("bills"))
        #expect(DropSlot.dropping(item, on: .category("power"), lowerHalf: false, in: Self.visible) == .afterGroup("bills"))
        #expect(DropSlot.dropping(item, on: .category("water"), lowerHalf: true, in: Self.visible) == .afterGroup("bills"))
        // Credit Card Payments stays first.
        #expect(DropSlot.dropping(item, on: .group("ccp"), lowerHalf: false, in: Self.visible) == .afterGroup("ccp"))
    }

    // MARK: Categories

    @Test func movesACategoryWithinItsGroupCountingHiddenOnes() {
        // Bills holds rent, old (hidden), power and water.
        #expect(Self.move(.category("water"), .before("rent")) == .category("water", groupID: "bills", position: 0))
        #expect(Self.move(.category("rent"), .after("power")) == .category("rent", groupID: "bills", position: 2))
        #expect(Self.move(.category("rent"), .after("water")) == .category("rent", groupID: "bills", position: 3))
        #expect(Self.move(.category("water"), .startOf("bills")) == .category("water", groupID: "bills", position: 0))
    }

    @Test func movesACategoryToAnotherGroup() {
        #expect(Self.move(.category("rent"), .before("gas")) == .category("rent", groupID: "everyday", position: 1))
        #expect(Self.move(.category("rent"), .after("gas")) == .category("rent", groupID: "everyday", position: 2))
        #expect(Self.move(.category("rent"), .startOf("fun")) == .category("rent", groupID: "fun", position: 0))
        #expect(
            Self.layout(CategoryMove.category("rent", groupID: "everyday", position: 1).applied(to: Self.groups))
                == [
                    "ccp: visa amex", "bills: old power water", "archive: x", "everyday: groceries rent gas",
                    "empty: y", "fun: games",
                ]
        )
        let moved = CategoryMove.category("rent", groupID: "fun", position: 0).applied(to: Self.groups)
        #expect(moved.flatMap(\.categories).first { $0.id == "rent" }?.groupId == "fun")
    }

    @Test func aDropThatChangesNothingIsNoMove() {
        #expect(Self.move(.category("rent"), .before("rent")) == nil)
        #expect(Self.move(.category("rent"), .after("rent")) == nil)
        #expect(Self.move(.category("rent"), .startOf("bills")) == nil)
        // Before power is after old, where rent already is.
        #expect(Self.move(.category("rent"), .before("power")) == nil)
        #expect(Self.move(.category("power"), .after("old")) == nil)
    }

    @Test func paymentCategoriesStayInCreditCardPayments() {
        #expect(Self.move(.category("amex"), .before("visa")) == .category("amex", groupID: "ccp", position: 0))
        #expect(Self.move(.category("visa"), .before("rent")) == nil)
        #expect(Self.move(.category("visa"), .startOf("fun")) == nil)
        #expect(Self.move(.category("rent"), .after("visa")) == nil)
        #expect(Self.move(.category("rent"), .startOf("ccp")) == nil)
    }

    // MARK: Groups

    @Test func movesAGroupAmongTheOwnGroupsCountingHiddenOnes() {
        // The own groups are bills, archive (hidden), everyday, empty and fun.
        #expect(Self.move(.group("fun"), .beforeGroup("bills")) == .group("fun", position: 0))
        #expect(Self.move(.group("fun"), .afterGroup("ccp")) == .group("fun", position: 0))
        #expect(Self.move(.group("bills"), .afterGroup("everyday")) == .group("bills", position: 2))
        #expect(Self.move(.group("bills"), .afterGroup("fun")) == .group("bills", position: 4))
        #expect(
            Self.layout(CategoryMove.group("fun", position: 0).applied(to: Self.groups)).map { $0.prefix(while: { $0 != ":" }) }
                == ["ccp", "fun", "bills", "archive", "everyday", "empty"]
        )
    }

    @Test func aGroupDropThatChangesNothingIsNoMove() {
        #expect(Self.move(.group("bills"), .beforeGroup("bills")) == nil)
        #expect(Self.move(.group("bills"), .afterGroup("bills")) == nil)
        #expect(Self.move(.group("bills"), .afterGroup("ccp")) == nil)
        #expect(Self.move(.group("everyday"), .afterGroup("archive")) == nil)
        #expect(Self.move(.group("ccp"), .afterGroup("fun")) == nil)
        #expect(Self.move(.group("fun"), .before("rent")) == nil)
        #expect(Self.move(.category("rent"), .afterGroup("fun")) == nil)
    }
}
