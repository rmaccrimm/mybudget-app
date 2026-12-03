import AppKit
import Observation
import os

private let log = Logger(subsystem: "local.mybudget.MyBudget", category: "server")

/// The app's state: the connection to the bundled server, its plans, and the
/// plan the window has open.
@MainActor
@Observable
final class AppModel {
    enum Connection {
        case starting
        case connected(URL)
        case failed(String)
    }

    private(set) var connection: Connection = .starting
    private(set) var plans: [Plan] = []
    /// The plan the window shows. `nil` shows the plan chooser.
    private(set) var openPlan: PlanModel?

    @ObservationIgnored private let server: ServerProcess
    @ObservationIgnored private var client: APIClient?

    init() {
        server = ServerProcess(dataDirectory: Self.usesSampleData ? nil : ServerProcess.defaultDataDirectory)
    }

    /// Whether this launch shows a throwaway sample plan instead of the saved
    /// plans: `open --env MYBUDGET_SAMPLE_DATA=1 MyBudget.app`, Debug builds only.
    private static var usesSampleData: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["MYBUDGET_SAMPLE_DATA"] == "1"
        #else
        false
        #endif
    }

    func start() async {
        do {
            let url = try await server.start()
            let client = APIClient(baseURL: url)
            guard try await client.health() else {
                throw APIClient.ServerError(status: 200, message: "GET /health didn't return ok")
            }
            plans = try await client.plans()
            #if DEBUG
            if Self.usesSampleData {
                let sample = try await Self.addSampleData(client)
                plans = [sample]
            }
            #endif
            self.client = client
            connection = .connected(url)
            log.info("Connected to \(url.absoluteString, privacy: .public), \(self.plans.count) plans")
        } catch {
            server.stop()
            log.error("Server failed: \(error.localizedDescription, privacy: .public)")
            connection = .failed(error.localizedDescription)
            return
        }

        // Saved plans always start at the chooser; only sample data opens
        // straight away.
        if Self.usesSampleData, let sample = plans.first {
            try? await open(sample)
        }
    }

    func stop() {
        server.stop()
    }

    func createPlan(name: String, currencyCode: String) async throws -> Plan {
        let client = try requireClient()
        let plan = try await client.createPlan(name: name, currencyCode: currencyCode)
        plans.append(plan)
        return plan
    }

    /// Loads the plan's accounts, then shows it.
    func open(_ plan: Plan) async throws {
        let model = PlanModel(plan: plan, client: try requireClient())
        try await model.reload()
        openPlan = model
        log.info("Opened plan \(plan.id, privacy: .public)")
    }

    /// Whether plans are saved to files that Finder can show. Sample data
    /// lives only in the server's memory.
    var hasPlanFiles: Bool { server.dataDirectory != nil }

    /// Selects the plan's SQLite file in Finder, or opens the data directory
    /// if the file can't be found under any name the server gives it.
    func revealInFinder(_ plan: Plan) {
        guard let directory = server.dataDirectory else { return }
        if let file = PlanFile.url(for: plan, in: directory) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            log.error("No file found for plan \(plan.id, privacy: .public)")
            NSWorkspace.shared.open(directory)
        }
    }

    /// Goes back to the plan chooser.
    func closePlan() {
        openPlan = nil
    }

    #if DEBUG
    /// A plan to look at the UI with. The server keeps it only in memory, so
    /// it never mixes with the saved plans and each launch starts it afresh.
    /// It has last month in full and this month up to today: pay, bills,
    /// everyday spending and card payments, each month's assignments, and a
    /// target on every category from this month, the earliest a target can
    /// start (SPEC 18.3).
    private static func addSampleData(_ client: APIClient) async throws -> Plan {
        let plan = try await client.createPlan(name: "Household")
        let thisMonth = BudgetMonth.current(), lastMonth = thisMonth.adding(months: -1)
        let today = Calendar.current.component(.day, from: .now)
        func date(_ month: BudgetMonth, _ day: Int) -> String { month.key + String(format: "-%02d", day) }

        let accounts: [(String, AccountType, Int)] = [
            ("Everyday Checking", .checking, 2_534_120),
            ("Emergency Fund", .savings, 8_000_000),
            ("Wallet", .cash, 62_000),
            ("Visa", .creditCard, -412_870),
            ("Home Equity Line", .lineOfCredit, 0),
            ("House", .otherAsset, 350_000_000),
            ("Car Loan", .otherLiability, -14_250_000),
            ("Old Savings", .savings, 0),
        ]
        var created: [String: Account] = [:]
        for (name, type, balance) in accounts {
            let account = try await client.createAccount(planID: plan.id, NewAccount(
                name: name, type: type, startingBalance: balance,
                startingDate: balance == 0 ? nil : date(lastMonth, 1)
            ))
            created[name] = account
            if name == "Old Savings" {
                _ = try await client.updateAccount(
                    planID: plan.id, accountID: account.id, AccountPatch(closed: true)
                )
            }
        }
        let checking = created["Everyday Checking"]!, savings = created["Emergency Fund"]!
        let wallet = created["Wallet"]!, visa = created["Visa"]!, carLoan = created["Car Loan"]!

        // Bills are set aside in full each month and everyday spending refills
        // to a level. Last month Utilities runs over on checking, and Dining
        // Out and Clothing on the card, so the Plan page shows cash and credit
        // overspending there. This month leaves Groceries, Gas, Household,
        // Clothing and Gifts short of their targets, for Assign ▸ Automatic.
        func setAside(_ amount: Int, by day: Int? = nil) -> TargetInput {
            TargetInput(type: .setAside, amount: amount, byDate: day, startMonth: thisMonth.key)
        }
        func refill(_ amount: Int) -> TargetInput {
            TargetInput(type: .refill, amount: amount, byDate: nil, startMonth: thisMonth.key)
        }
        // Group, category, last month's assigned, this month's, target.
        let budget: [(String, String, Int, Int, TargetInput)] = [
            ("Bills", "Rent", 1_400_000, 1_400_000, setAside(1_400_000, by: 1)),
            ("Bills", "Utilities", 100_000, 120_000, setAside(120_000)),
            ("Bills", "Phone", 55_000, 55_000, setAside(55_000, by: 12)),
            ("Bills", "Internet", 70_000, 70_000, setAside(70_000, by: 18)),
            ("Bills", "Car Insurance", 95_000, 95_000, setAside(95_000, by: 5)),
            ("Bills", "Car Payment", 325_000, 325_000, setAside(325_000, by: 10)),
            ("Everyday", "Groceries", 550_000, 500_000, refill(600_000)),
            ("Everyday", "Dining Out", 100_000, 150_000, refill(150_000)),
            ("Everyday", "Gas", 160_000, 160_000, refill(180_000)),
            ("Everyday", "Household", 60_000, 50_000, refill(80_000)),
            ("Lifestyle", "Streaming", 32_000, 32_000, setAside(32_000, by: 9)),
            ("Lifestyle", "Fun Money", 60_000, 100_000, refill(100_000)),
            ("Lifestyle", "Clothing", 50_000, 0, setAside(50_000)),
            ("Savings", "Emergency Fund", 8_000_000, 200_000, setAside(200_000)),
            ("Savings", "Vacation", 250_000, 250_000, setAside(250_000)),
            ("Savings", "Car Maintenance", 60_000, 60_000, setAside(60_000)),
            ("Savings", "Gifts", 100_000, 100_000, setAside(150_000, by: 15)),
        ]
        var groups: [String: CategoryGroup.ID] = [:]
        var categories: [String: Category.ID] = [:]
        for (group, name, lastAssigned, thisAssigned, target) in budget {
            if groups[group] == nil {
                groups[group] = try await client.createCategoryGroup(planID: plan.id, name: group).id
            }
            let id = try await client.createCategory(planID: plan.id, groupID: groups[group]!, name: name).id
            categories[name] = id
            _ = try await client.setAssigned(planID: plan.id, month: lastMonth, categoryID: id, assigned: lastAssigned)
            _ = try await client.setAssigned(planID: plan.id, month: thisMonth, categoryID: id, assigned: thisAssigned)
            _ = try await client.setTarget(planID: plan.id, categoryID: id, target)
        }
        // The card's starting balance is debt from before the plan, which
        // changes nothing (SPEC 12.6), so last month sets money aside for it
        // as SPEC 12.7 does, and pays it off.
        if let payment = try await client.categoryGroups(planID: plan.id)
            .flatMap(\.categories).first(where: { $0.paymentAccountId == visa.id }) {
            _ = try await client.setAssigned(planID: plan.id, month: lastMonth, categoryID: payment.id, assigned: 412_870)
        }

        let salary = Category.readyToAssign
        func to(_ account: Account) -> PayeeChoice { .existing(account.transferPayeeId) }
        typealias Entry = (day: Int, account: Account, amount: Int, payee: PayeeChoice, category: String?, memo: String?)
        let lastMonthEntries: [Entry] = [
            (1, checking, 2_150_000, .named("Employer"), nil, "Salary"),
            (1, checking, -1_400_000, .named("Landlord"), "Rent", nil),
            (3, checking, -86_420, .named("Corner Shop"), "Groceries", "Weekly shop"),
            (4, visa, -48_300, .named("Shell"), "Gas", nil),
            (5, checking, -95_000, .named("Northside Insurance"), "Car Insurance", nil),
            (6, visa, -42_500, .named("Noodle Bar"), "Dining Out", "Lunch with Sam"),
            (7, wallet, -18_000, .named("Farmers Market"), "Groceries", nil),
            (9, visa, -15_990, .named("Streamly"), "Streaming", nil),
            (9, visa, -10_990, .named("Tune Box"), "Streaming", nil),
            (10, checking, -325_000, to(carLoan), "Car Payment", nil),
            (10, checking, -132_180, .named("FreshMart"), "Groceries", nil),
            (12, checking, -55_000, .named("Mobile Co"), "Phone", nil),
            (13, visa, -24_000, .named("Cinema"), "Fun Money", "Movie night"),
            (14, visa, -51_200, .named("Shell"), "Gas", nil),
            (15, checking, 2_150_000, .named("Employer"), nil, "Salary"),
            (16, checking, -200_000, to(savings), nil, nil),
            (17, checking, -118_640, .named("FreshMart"), "Groceries", nil),
            (18, checking, -70_000, .named("City Fiber"), "Internet", nil),
            (19, visa, -36_470, .named("Hardware Store"), "Household", nil),
            (20, checking, -412_870, to(visa), nil, nil),
            (20, checking, -61_300, .named("Power Co"), "Utilities", nil),
            (21, checking, -42_150, .named("Water Board"), "Utilities", nil),
            (22, visa, -27_800, .named("Taco Stand"), "Dining Out", nil),
            (23, wallet, -4_500, .named("Coffee Corner"), "Fun Money", nil),
            (24, checking, -141_060, .named("FreshMart"), "Groceries", nil),
            (25, visa, -64_990, .named("Thread & Co"), "Clothing", nil),
            (26, checking, -38_200, .named("Pizza Place"), "Dining Out", nil),
            (27, visa, -46_750, .named("Shell"), "Gas", nil),
        ]
        let thisMonthEntries: [Entry] = [
            (1, checking, 2_150_000, .named("Employer"), nil, "Salary"),
            (1, checking, -1_400_000, .named("Landlord"), "Rent", nil),
            (3, checking, -91_370, .named("Corner Shop"), "Groceries", "Weekly shop"),
            (4, visa, -50_100, .named("Shell"), "Gas", nil),
            (5, checking, -95_000, .named("Northside Insurance"), "Car Insurance", nil),
            (8, checking, -124_550, .named("FreshMart"), "Groceries", nil),
            (9, visa, -15_990, .named("Streamly"), "Streaming", nil),
            (9, visa, -10_990, .named("Tune Box"), "Streaming", nil),
            (10, checking, -325_000, to(carLoan), "Car Payment", nil),
            (11, visa, -36_400, .named("Noodle Bar"), "Dining Out", nil),
            (12, checking, -55_000, .named("Mobile Co"), "Phone", nil),
            (14, visa, -45_000, .named("Gift Shop"), "Gifts", "Birthday present"),
            (15, checking, 2_150_000, .named("Employer"), nil, "Salary"),
            (16, checking, -200_000, to(savings), nil, nil),
            (17, checking, -109_820, .named("FreshMart"), "Groceries", nil),
            (18, checking, -70_000, .named("City Fiber"), "Internet", nil),
            (20, checking, -368_990, to(visa), nil, nil),
            (21, checking, -58_900, .named("Power Co"), "Utilities", nil),
            (22, visa, -47_600, .named("Shell"), "Gas", nil),
            (24, checking, -152_330, .named("FreshMart"), "Groceries", nil),
            (26, visa, -28_000, .named("Cinema"), "Fun Money", nil),
            (27, visa, -22_180, .named("Hardware Store"), "Household", nil),
            (28, wallet, -19_600, .named("Taco Stand"), "Dining Out", nil),
        ]
        // The last few days haven't cleared yet.
        let clearedBefore = PlanDate.string(from: Calendar.current.date(byAdding: .day, value: -3, to: .now)!)
        func add(_ date: String, _ account: Account, _ amount: Int, _ payee: PayeeChoice, _ category: Category.ID?, _ memo: String?) async throws {
            _ = try await client.createTransaction(planID: plan.id, NewTransaction(
                accountId: account.id, date: date, amount: amount, payee: payee,
                categoryId: category, memo: memo,
                cleared: date < clearedBefore ? .cleared : .uncleared, flagColor: nil
            ))
        }
        for (month, entries) in [(lastMonth, lastMonthEntries), (thisMonth, thisMonthEntries)] {
            // Only the days up to today happen.
            for entry in entries where month < thisMonth || entry.day <= today {
                // Pay goes to Ready to Assign; transfers between budget
                // accounts take no category (SPEC 9.3).
                let category = entry.category.map { categories[$0]! } ?? (entry.amount > 0 ? salary : nil)
                try await add(date(month, entry.day), entry.account, entry.amount, entry.payee, category, entry.memo)
            }
        }
        // Waiting for a category, as imports from new payees do (SPEC 16.1,
        // 17.12). Corner Shop's has a suggestion; New Cafe's and Bookshop's
        // don't.
        let uncategorized: [(Int, Account, Int, String)] = [
            (-2, checking, -18_750, "New Cafe"),
            (-1, visa, -34_990, "Bookshop"),
            (-1, checking, -9_200, "New Cafe"),
            (0, checking, -52_180, "Corner Shop"),
        ]
        for (days, account, amount, payee) in uncategorized {
            let day = PlanDate.string(from: Calendar.current.date(byAdding: .day, value: days, to: .now)!)
            try await add(day, account, amount, .named(payee), nil, nil)
        }
        return plan
    }
    #endif

    private func requireClient() throws -> APIClient {
        guard let client else { throw NotConnected() }
        return client
    }

    struct NotConnected: LocalizedError {
        var errorDescription: String? { "The server isn't running." }
    }
}
