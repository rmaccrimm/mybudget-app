import Foundation
import UniformTypeIdentifiers

/// Reordering the Plan page by drag and drop (SPEC 7.9, 7.10). The page
/// shows only visible categories and groups (`CategoryGroup.visible`), but
/// the server counts places among all of them, hidden ones included. So a
/// drop is first named by what the page shows (`DropSlot`), then turned into
/// the server's places (`CategoryMove`) against every group.

/// What's being dragged on the Plan page.
enum PlanDragItem: Hashable, Sendable {
    case category(Category.ID)
    case group(CategoryGroup.ID)
}

/// A row of the Plan page that takes drops: a group's header, or a category.
enum PlanRowID: Hashable, Sendable {
    case group(CategoryGroup.ID)
    case category(Category.ID)
}

/// Where a drop puts the dragged item, named by its visible neighbours.
enum DropSlot: Hashable, Sendable {
    /// A category goes just before or after this category.
    case before(Category.ID)
    case after(Category.ID)
    /// A category goes first in this group.
    case startOf(CategoryGroup.ID)
    /// A group goes just before or after this group.
    case beforeGroup(CategoryGroup.ID)
    case afterGroup(CategoryGroup.ID)

    /// Where dropping `item` on `row` puts it, with the pointer in the row's
    /// lower half or not. A category goes before or after the category under
    /// the pointer, by the half it's in, or first in a group when dropped on
    /// its header. A group goes before or after the group under the pointer,
    /// at whichever end of it is nearer, and always after `Credit Card
    /// Payments`, which stays first (SPEC 7.10).
    ///
    /// - Parameter visible: The groups as the page shows them.
    static func dropping(
        _ item: PlanDragItem, on row: PlanRowID, lowerHalf: Bool, in visible: [CategoryGroup]
    ) -> DropSlot? {
        switch (item, row) {
        case (.category, .group(let id)):
            return .startOf(id)
        case (.category, .category(let id)):
            return lowerHalf ? .after(id) : .before(id)
        case (.group, _):
            guard let group = visible.first(where: { $0.rows.contains(row) }) else { return nil }
            if group.internal { return .afterGroup(group.id) }
            let rows = group.rows
            guard let index = rows.firstIndex(of: row) else { return nil }
            // Counted in half rows from the top of the header.
            let halves = 2 * index + (lowerHalf ? 1 : 0)
            return halves < rows.count ? .beforeGroup(group.id) : .afterGroup(group.id)
        }
    }
}

extension CategoryGroup {
    /// The group's rows on the Plan page: its header, then its categories.
    var rows: [PlanRowID] {
        [.group(id)] + categories.map { .category($0.id) }
    }
}

/// A move the server makes (SPEC 7.9, 7.10).
enum CategoryMove: Equatable, Sendable {
    /// A category to `position` among the other categories of `groupID`.
    case category(Category.ID, groupID: CategoryGroup.ID, position: Int)
    /// A group to `position` among the plan's other own groups.
    case group(CategoryGroup.ID, position: Int)

    /// The move that drops `item` at `slot`, or `nil` when the drop isn't
    /// allowed or wouldn't change what the page shows, such as a category
    /// dropped next to itself or moved only past hidden ones. Payment
    /// categories stay in `Credit Card Payments`, and user categories stay
    /// out of it (SPEC 7.5, 7.6).
    ///
    /// - Parameter groups: Every group, hidden ones included, in the
    ///   server's order (SPEC 7.1).
    init?(dropping item: PlanDragItem, at slot: DropSlot, in groups: [CategoryGroup]) {
        switch item {
        case .category(let id):
            guard let source = groups.first(where: { $0.categories.contains { $0.id == id } }),
                  let category = source.categories.first(where: { $0.id == id }) else { return nil }
            let target: CategoryGroup
            let position: Int
            switch slot {
            case .startOf(let groupID):
                guard let group = groups.first(where: { $0.id == groupID }) else { return nil }
                (target, position) = (group, 0)
            case .before(let neighbour), .after(let neighbour):
                guard neighbour != id,
                      let group = groups.first(where: { $0.categories.contains { $0.id == neighbour } })
                else { return nil }
                let others = group.categories.filter { $0.id != id }
                guard let index = others.firstIndex(where: { $0.id == neighbour }) else { return nil }
                target = group
                if case .after = slot { position = index + 1 } else { position = index }
            case .beforeGroup, .afterGroup:
                return nil
            }
            guard target.internal == (category.paymentAccountId != nil) else { return nil }
            self = .category(id, groupID: target.id, position: position)

        case .group(let id):
            let own = groups.filter { !$0.internal }
            guard own.contains(where: { $0.id == id }) else { return nil }
            let others = own.filter { $0.id != id }
            let position: Int
            switch slot {
            case .beforeGroup(let neighbour), .afterGroup(let neighbour):
                if groups.first(where: { $0.id == neighbour })?.internal == true {
                    position = 0
                } else {
                    guard let index = others.firstIndex(where: { $0.id == neighbour }) else { return nil }
                    if case .afterGroup = slot { position = index + 1 } else { position = index }
                }
            case .before, .after, .startOf:
                return nil
            }
            self = .group(id, position: position)
        }
        let page = { (groups: [CategoryGroup]) in CategoryGroup.visible(groups).flatMap(\.rows) }
        guard page(applied(to: groups)) != page(groups) else { return nil }
    }

    /// `groups` with the move made, as the server will list them (SPEC 7.1),
    /// so the page can show it before the server answers.
    func applied(to groups: [CategoryGroup]) -> [CategoryGroup] {
        switch self {
        case .category(let id, let groupID, let position):
            var result = groups
            guard let source = result.firstIndex(where: { $0.categories.contains { $0.id == id } }),
                  let target = result.firstIndex(where: { $0.id == groupID }),
                  var category = result[source].categories.first(where: { $0.id == id })
            else { return groups }
            result[source].categories.removeAll { $0.id == id }
            category.groupId = groupID
            result[target].categories.insert(category, at: min(position, result[target].categories.count))
            return result
        case .group(let id, let position):
            var own = groups.filter { !$0.internal }
            guard let index = own.firstIndex(where: { $0.id == id }) else { return groups }
            let group = own.remove(at: index)
            own.insert(group, at: min(position, own.count))
            return groups.filter(\.internal) + own
        }
    }
}

extension UTType {
    /// A category or group dragged on the Plan page. It never leaves the app
    /// (declared in `Config/Info.plist`).
    static let planItem = UTType(exportedAs: "local.mybudget.MyBudget.plan-item")
}
