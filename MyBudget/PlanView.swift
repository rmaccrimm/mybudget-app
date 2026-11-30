import SwiftUI

/// What the sidebar can select.
enum SidebarItem: Hashable {
    case plan
    case allAccounts
    case imports
    case account(Account.ID)
}

/// An open plan: accounts in the sidebar, transactions in the detail.
struct PlanView: View {
    let plan: PlanModel

    @State private var inbox: ImportInbox
    @State private var selection: SidebarItem? = .plan
    @State private var addingAccount = false
    @State private var editor: TransactionEditor?

    init(plan: PlanModel) {
        self.plan = plan
        _inbox = State(initialValue: ImportInbox(plan: plan))
    }

    var body: some View {
        NavigationSplitView {
            AccountSidebar(plan: plan, inbox: inbox, selection: $selection, addingAccount: $addingAccount)
                .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 400)
        } detail: {
            if selection == .plan || selection == nil {
                PlanBudgetView(plan: plan)
            } else if selection == .imports {
                ImportsView(plan: plan, inbox: inbox)
            } else {
                RegisterView(plan: plan, inbox: inbox, accountID: selectedAccountID, editor: $editor)
            }
        }
        // The month's totals, beside the Plan page, in an inspector so the
        // toolbar stops where they start.
        .inspector(isPresented: .constant(isPlanPage)) {
            Group {
                if let month = plan.month {
                    MonthSidebar(month: month, title: plan.selectedMonth.title, currencyCode: plan.currencyCode)
                }
            }
            .inspectorColumnWidth(min: 230, ideal: 230, max: 320)
        }
        .navigationTitle(plan.plan.name)
        .navigationSubtitle(subtitle)
        .sheet(isPresented: $addingAccount) {
            AddAccountSheet(plan: plan) { account in
                selection = .account(account.id)
            }
        }
        .sheet(item: $editor) { editor in
            TransactionSheet(plan: plan, editor: editor)
        }
        .focusedSceneValue(\.newAccount, PlanAction { addingAccount = true })
        .focusedSceneValue(
            \.newTransaction,
            plan.accounts.isEmpty ? nil : PlanAction { editor = .add(selectedAccountID) }
        )
        .onChange(of: plan.accounts) {
            // The selected account was deleted.
            if case .account(let id) = selection, plan.account(id: id) == nil {
                selection = .plan
            }
            // A new or renamed account gets its folder.
            inbox.scheduleScan()
        }
        // Watches the monitored folder while the plan is open.
        .task { await inbox.run() }
        .focusedSceneValue(\.showImports, PlanAction { selection = .imports })
    }

    private var isPlanPage: Bool { selection == .plan || selection == nil }

    private var selectedAccountID: Account.ID? {
        if case .account(let id) = selection { id } else { nil }
    }

    private var subtitle: String {
        switch selection {
        case .account(let id): plan.account(id: id)?.name ?? ""
        case .plan, nil: "Plan"
        case .allAccounts: "All Accounts"
        case .imports: "Imports"
        }
    }
}

/// Lets a menu bar command, such as New Account, reach the focused window.
struct PlanAction {
    let perform: @MainActor () -> Void
    @MainActor func callAsFunction() { perform() }
}

extension FocusedValues {
    @Entry var newAccount: PlanAction?
    @Entry var newTransaction: PlanAction?
    @Entry var showImports: PlanAction?
}

/// File menu commands: add a transaction or an account, switch plans, or go
/// back to the plan chooser.
struct PlanCommands: Commands {
    let app: AppModel
    @FocusedValue(\.newAccount) private var newAccount
    @FocusedValue(\.newTransaction) private var newTransaction
    @FocusedValue(\.showImports) private var showImports

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Transaction…") { newTransaction?() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(newTransaction == nil)

            Button("New Account…") { newAccount?() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(newAccount == nil)

            Divider()

            Button("Imports and Monitored Folder") { showImports?() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(showImports == nil)

            Divider()

            Menu("Switch Plan") {
                ForEach(app.plans) { plan in
                    Toggle(plan.name, isOn: Binding(
                        get: { app.openPlan?.plan.id == plan.id },
                        set: { _ in Task { try? await app.open(plan) } }
                    ))
                }
            }
            .disabled(app.plans.isEmpty)

            Button("All Plans…") { app.closePlan() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(app.openPlan == nil)
        }
    }
}
