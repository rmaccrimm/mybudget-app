import Foundation

/// A plan (SPEC section 4).
struct Plan: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var currencyCode: String
}

/// A typed client for the server's HTTP API (`spec/SPEC.md`).
struct APIClient: Sendable {
    struct ServerError: LocalizedError {
        let status: Int
        let message: String

        var errorDescription: String? { "\(message) (HTTP \(status))" }
    }

    let baseURL: URL
    var session: URLSession = .shared

    /// SPEC 2.1: `GET /health` returns 200 with the body `ok`.
    func health() async throws -> Bool {
        let (data, _) = try await send("GET", "health")
        return data == Data("ok".utf8)
    }

    /// SPEC 4.2: every plan, oldest first.
    func plans() async throws -> [Plan] {
        try decode(await send("GET", "plans").0)
    }

    /// SPEC 4.1. A `nil` currency code leaves the server's default (USD).
    func createPlan(name: String, currencyCode: String? = nil) async throws -> Plan {
        struct Body: Encodable { let name: String; let currencyCode: String? }
        return try decode(
            await send("POST", "plans", body: Body(name: name, currencyCode: currencyCode)).0
        )
    }

    /// SPEC 5.6: the plan's accounts, oldest first.
    func accounts(planID: Plan.ID) async throws -> [Account] {
        try decode(await send("GET", "plans/\(planID)/accounts").0)
    }

    /// SPEC 5.2.
    func createAccount(planID: Plan.ID, _ account: NewAccount) async throws -> Account {
        try decode(await send("POST", "plans/\(planID)/accounts", body: account).0)
    }

    /// SPEC 5.7 and 5.8.
    func updateAccount(
        planID: Plan.ID, accountID: Account.ID, _ patch: AccountPatch
    ) async throws -> Account {
        try decode(await send("PATCH", "plans/\(planID)/accounts/\(accountID)", body: patch).0)
    }

    /// SPEC 5.9: fails with 409 if the account has any transactions.
    func deleteAccount(planID: Plan.ID, accountID: Account.ID) async throws {
        _ = try await send("DELETE", "plans/\(planID)/accounts/\(accountID)")
    }

    /// SPEC 6.1: every payee, transfer payees included, oldest first.
    func payees(planID: Plan.ID) async throws -> [Payee] {
        try decode(await send("GET", "plans/\(planID)/payees").0)
    }

    /// SPEC 7.1: the internal `Credit Card Payments` group, then the plan's
    /// own groups, oldest first, each with its categories.
    func categoryGroups(planID: Plan.ID) async throws -> [CategoryGroup] {
        try decode(await send("GET", "plans/\(planID)/categories").0)
    }

    /// SPEC 7.3.
    func createCategoryGroup(planID: Plan.ID, name: String) async throws -> CategoryGroup {
        struct Body: Encodable { let name: String }
        return try decode(await send("POST", "plans/\(planID)/category_groups", body: Body(name: name)).0)
    }

    /// SPEC 7.10: moves a group to `position` among the plan's other own
    /// groups.
    func moveCategoryGroup(
        planID: Plan.ID, groupID: CategoryGroup.ID, position: Int
    ) async throws -> CategoryGroup {
        struct Body: Encodable { let position: Int }
        return try decode(
            await send(
                "PATCH", "plans/\(planID)/category_groups/\(groupID)", body: Body(position: position)
            ).0
        )
    }

    /// SPEC 7.5: a user category at the end of the group.
    func createCategory(
        planID: Plan.ID, groupID: CategoryGroup.ID, name: String, note: String? = nil
    ) async throws -> Category {
        struct Body: Encodable { let groupId: String; let name: String; let note: String? }
        return try decode(
            await send(
                "POST", "plans/\(planID)/categories",
                body: Body(groupId: groupID, name: name, note: note)
            ).0
        )
    }

    /// SPEC 7.6: changes only the fields the patch sets.
    func updateCategory(
        planID: Plan.ID, categoryID: Category.ID, _ patch: CategoryPatch
    ) async throws -> Category {
        try decode(await send("PATCH", "plans/\(planID)/categories/\(categoryID)", body: patch).0)
    }

    /// SPEC 13.1 to 13.3. With `reassignTo`, the category's transactions and
    /// assigned money move to that category. Without it, a category in use
    /// fails with 409.
    func deleteCategory(
        planID: Plan.ID, categoryID: Category.ID, reassignTo: Category.ID?
    ) async throws {
        let query = reassignTo.map { [URLQueryItem(name: "reassign_to", value: $0)] } ?? []
        _ = try await send("DELETE", "plans/\(planID)/categories/\(categoryID)", query: query)
    }

    /// SPEC 11.6.
    func month(planID: Plan.ID, month: BudgetMonth) async throws -> MonthBudget {
        try decode(await send("GET", "plans/\(planID)/months/\(month.key)").0)
    }

    /// SPEC 11.2.
    func setAssigned(
        planID: Plan.ID, month: BudgetMonth, categoryID: Category.ID, assigned: Int
    ) async throws -> MonthCategory {
        try decode(
            await send(
                "PATCH", "plans/\(planID)/months/\(month.key)/categories/\(categoryID)",
                body: AssignedPatch(assigned: assigned)
            ).0
        )
    }

    /// SPEC 18.3, 18.4: sets a target, or removes it with `nil`.
    func setTarget(planID: Plan.ID, categoryID: Category.ID, _ target: TargetInput?) async throws -> Category {
        try decode(
            await send("PATCH", "plans/\(planID)/categories/\(categoryID)", body: TargetPatch(target: target)).0
        )
    }

    /// SPEC 8.5: the plan's transactions by date, oldest first within a date.
    func transactions(planID: Plan.ID) async throws -> [Transaction] {
        try decode(await send("GET", "plans/\(planID)/transactions").0)
    }

    /// SPEC 8.1. A transfer also creates its other half (SPEC 9.1).
    func createTransaction(planID: Plan.ID, _ transaction: NewTransaction) async throws -> Transaction {
        try decode(await send("POST", "plans/\(planID)/transactions", body: transaction).0)
    }

    /// SPEC 8.6. On a transfer, the other half may change too (SPEC 9.4, 9.5).
    func updateTransaction(
        planID: Plan.ID, transactionID: Transaction.ID, _ patch: TransactionPatch
    ) async throws -> Transaction {
        try decode(
            await send("PATCH", "plans/\(planID)/transactions/\(transactionID)", body: patch).0
        )
    }

    /// SPEC 8.7. Deleting either half of a transfer deletes both (SPEC 9.6).
    func deleteTransaction(planID: Plan.ID, transactionID: Transaction.ID) async throws {
        _ = try await send("DELETE", "plans/\(planID)/transactions/\(transactionID)")
    }

    /// The body of 17.1's endpoints: exactly one of `file` and
    /// `pendingImportId`, and `statements` when there are choices.
    struct ImportBody: Encodable {
        let file: String?
        let pendingImportId: String?
        let statements: [StatementOptions?]?

        init(_ source: ImportSource, statements: [StatementOptions?]?) {
            switch source {
            case .file(let data): (file, pendingImportId) = (data.base64EncodedString(), nil)
            case .pending(let id): (file, pendingImportId) = (nil, id)
            }
            self.statements = statements
        }
    }

    /// SPEC 17.6: what's in an OFX file, changing nothing. With `statements`,
    /// each transaction also says what importing it with those choices would
    /// do (SPEC 17.16).
    func previewImport(
        planID: Plan.ID, _ source: ImportSource, statements: [StatementOptions?]? = nil
    ) async throws -> ImportPreview {
        try decode(
            await send("POST", "plans/\(planID)/imports/preview", body: ImportBody(source, statements: statements)).0
        )
    }

    /// SPEC 17.7: imports an OFX file's statements, one entry per statement
    /// in the file, `nil` to skip one. Importing a pending import deletes it
    /// (SPEC 19.3).
    func importFile(
        planID: Plan.ID, _ source: ImportSource, statements: [StatementOptions?]
    ) async throws -> ImportResult {
        try decode(
            await send("POST", "plans/\(planID)/imports", body: ImportBody(source, statements: statements)).0
        )
    }

    /// SPEC 19.2: the plan's pending imports, oldest first.
    func pendingImports(planID: Plan.ID) async throws -> [PendingImport] {
        try decode(await send("GET", "plans/\(planID)/pending-imports").0)
    }

    /// SPEC 19.1: hands the server a file to keep until it's reviewed. It
    /// fails with 409 if the plan has had a file with the same bytes, and
    /// with 400 if the file isn't OFX.
    func addPendingImport(
        planID: Plan.ID, file: Data, fileName: String, accountID: Account.ID?
    ) async throws -> PendingImport {
        struct Body: Encodable { let file: String; let fileName: String; let accountId: String? }
        return try decode(
            await send(
                "POST", "plans/\(planID)/pending-imports",
                body: Body(file: file.base64EncodedString(), fileName: fileName, accountId: accountID)
            ).0
        )
    }

    /// SPEC 19.3: dismisses a pending import without importing it.
    func deletePendingImport(planID: Plan.ID, pendingImportID: PendingImport.ID) async throws {
        _ = try await send("DELETE", "plans/\(planID)/pending-imports/\(pendingImportID)")
    }

    // MARK: - Plumbing

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    /// Internal so the tests can check request bodies as they're sent.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    /// SPEC 3.2: error responses are `{"error": "..."}`.
    private struct ErrorBody: Decodable { let error: String }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        try Self.decoder.decode(T.self, from: data)
    }

    private func send(
        _ method: String, _ path: String, body: (some Encodable)? = nil as Never?,
        query: [URLQueryItem] = []
    ) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Self.encoder.encode(body)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? Self.decoder.decode(ErrorBody.self, from: data))?.error
            throw ServerError(
                status: http.statusCode,
                message: message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            )
        }
        return (data, http)
    }
}
