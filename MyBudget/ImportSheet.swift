import SwiftUI

/// A file to import: one the user picked, or one waiting in the plan from
/// its monitored folder (SPEC section 19).
struct ImportRequest: Identifiable {
    enum Source {
        case file(URL)
        case pending(PendingImport)
    }

    let id = UUID()
    let source: Source

    var fileName: String {
        switch source {
        case .file(let url): url.lastPathComponent
        case .pending(let item): item.fileName
        }
    }
}

/// Imports an OFX or QFX file (SPEC section 17): previews its statements,
/// lets the user pick an account and options for each, shows what importing
/// would do (SPEC 17.16), imports them, and says what happened. A pending
/// import can be dismissed instead, and Cancel leaves it waiting.
struct ImportSheet: View {
    let plan: PlanModel
    let request: ImportRequest
    /// The register's account, suggested for a file with one statement.
    /// A pending import suggests the account whose folder it came from.
    let suggestedAccountID: Account.ID?
    /// Told when a pending import is imported or dismissed.
    var inbox: ImportInbox?

    @Environment(\.dismiss) private var dismiss
    @State private var source: ImportSource?
    @State private var preview: ImportPreview?
    @State private var choices: [StatementChoice] = []
    /// The preview again with `choices`, saying what each transaction would
    /// do, for the choices it was asked with.
    @State private var dryRun: (choices: [StatementChoice], preview: ImportPreview)?
    @State private var result: ImportResult?
    @State private var loadError: String?
    @State private var importError: String?
    @State private var importing = false

    private var fileName: String { request.fileName }

    private var pendingImport: PendingImport? {
        if case .pending(let item) = request.source { item } else { nil }
    }

    var body: some View {
        Group {
            if let preview, let result {
                results(preview, result)
            } else if let preview {
                form(preview)
            } else if let loadError {
                ContentUnavailableView {
                    Label("Couldn't Read \(fileName)", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                }
                .padding()
            } else {
                ProgressView("Reading \(fileName)…").padding(40)
            }
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .task { await load() }
        .task(id: choices) { await runDryRun() }
        .toolbar { toolbar }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if result != nil {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            if let pendingImport {
                ToolbarItem(placement: .destructiveAction) {
                    Button("Dismiss File") { runDismiss(pendingImport) }
                        .disabled(importing)
                        .help("Don't import this file. It won't be picked up again.")
                }
            }
            if preview != nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import", action: runImport)
                        .disabled(importing || choices.allSatisfy { $0.accountID == nil })
                }
            }
        }
    }

    // MARK: Choosing

    private func form(_ preview: ImportPreview) -> some View {
        Form {
            ForEach(Array(preview.statements.enumerated()), id: \.offset) { index, statement in
                Section {
                    statementChoices(statement, $choices[index])
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        if index == 0 {
                            Text(pendingImport == nil ? "Import \(fileName)" : "Review \(fileName)")
                                .font(.headline)
                            if let pendingImport {
                                Text(pendingDetails(pendingImport)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer().frame(height: 6)
                        }
                        Text(Self.title(statement)).font(.subheadline.weight(.semibold))
                        Text(details(statement, index)).font(.caption).foregroundStyle(.secondary)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let currency = statement.currencyCode,
                           currency.caseInsensitiveCompare(plan.currencyCode) != .orderedSame {
                            Text("This statement is in \(currency), but the plan uses \(plan.currencyCode). Amounts are imported as they are, without converting them.")
                        }
                        if let warning = folderWarning(statement) {
                            Text(warning)
                        }
                    }
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let importError {
                Section {
                    Text(importError).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(importing)
    }

    @ViewBuilder
    private func statementChoices(_ statement: StatementPreview, _ choice: Binding<StatementChoice>) -> some View {
        Picker("Import into", selection: choice.accountID) {
            Text("Don't Import").tag(Account.ID?.none)
            ForEach(AccountGroup.grouped(plan.accounts), id: \.group) { group, accounts in
                Section(group.title) {
                    ForEach(accounts) { account in
                        Label(account.name, systemImage: account.type.systemImage)
                            .tag(Account.ID?.some(account.id))
                    }
                }
            }
        }
        if choice.wrappedValue.accountID != nil {
            Toggle(isOn: choice.swapPayeeMemo) {
                Text("Swap payee and memo")
                Text("For banks that put the merchant in the memo.")
            }
            Toggle(isOn: choice.invertAmounts) {
                Text("Reverse inflows and outflows")
                Text("For banks that write spending as a positive amount.")
            }
            if !statement.transactions.isEmpty {
                DisclosureGroup(Self.count(statement.transactions.count)) {
                    transactionList(statement.transactions, outcomes(of: statement), choice.wrappedValue)
                }
            }
        }
    }

    private func transactionList(
        _ transactions: [BankTransaction], _ outcomes: [ImportOutcome?], _ choice: StatementChoice
    ) -> some View {
        let options = choice.options ?? StatementOptions(accountId: "")
        return ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(Array(transactions.enumerated()), id: \.offset) { index, transaction in
                    ImportTransactionRow(
                        transaction: transaction,
                        outcome: index < outcomes.count ? outcomes[index] : nil,
                        options: options,
                        currencyCode: plan.currencyCode
                    )
                }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: 220)
    }

    // MARK: Results

    private func results(_ preview: ImportPreview, _ result: ImportResult) -> some View {
        Form {
            ForEach(Array(zip(preview.statements, result.statements).enumerated()), id: \.offset) { index, pair in
                let (statement, outcome) = pair
                Section {
                    if let outcome {
                        LabeledContent("Added", value: "\(outcome.imported.count)")
                        LabeledContent("Matched to transactions you entered", value: "\(outcome.matched.count)")
                        LabeledContent("Already imported, skipped", value: "\(outcome.duplicates.count)")
                        if !outcome.beforeStart.isEmpty {
                            LabeledContent("Before starting balance, skipped", value: "\(outcome.beforeStart.count)")
                        }
                        if let ledger = statement.ledgerBalance,
                           let account = plan.account(id: outcome.accountId) {
                            let bank = choices[index].invertAmounts ? -ledger : ledger
                            LabeledContent(
                                statement.ledgerBalanceDate.map { "Bank's balance on \(PlanDate.display($0))" }
                                    ?? "Bank's balance",
                                value: Money.format(bank, currencyCode: plan.currencyCode)
                            )
                            LabeledContent(
                                "\(account.name)'s cleared balance",
                                value: Money.format(account.clearedBalance, currencyCode: plan.currencyCode)
                            )
                        }
                    } else {
                        Text("Not imported").foregroundStyle(.secondary)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        if index == 0 {
                            Text("Imported \(fileName)").font(.headline).padding(.bottom, 6)
                        }
                        Text(header(statement, outcome)).font(.subheadline.weight(.semibold))
                    }
                } footer: {
                    if let outcome, !outcome.matched.isEmpty || !outcome.beforeStart.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            if !outcome.matched.isEmpty {
                                Text("Matched transactions keep what you entered and are now cleared.")
                            }
                            if !outcome.beforeStart.isEmpty {
                                Text("Transactions dated before the account's starting balance are skipped, since the starting balance already counts them.")
                            }
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func header(_ statement: StatementPreview, _ outcome: StatementResult?) -> String {
        guard let account = outcome.flatMap({ plan.account(id: $0.accountId) }) else {
            return Self.title(statement)
        }
        return "\(Self.title(statement)) → \(account.name)"
    }

    // MARK: Text

    /// Such as "Checking ••••6789" or "Credit Card ••••1234".
    static func title(_ statement: StatementPreview) -> String {
        let kind = switch statement.type {
        case .creditCard: "Credit Card"
        case .bank: statement.accountType.map { $0.capitalized } ?? "Bank Account"
        }
        return [kind, statement.maskedAccountNumber].compactMap(\.self).joined(separator: " ")
    }

    private func details(_ statement: StatementPreview, _ index: Int) -> String {
        var parts: [String] = []
        switch (statement.startDate, statement.endDate) {
        case let (start?, end?): parts.append("\(PlanDate.display(start)) – \(PlanDate.display(end))")
        case let (start?, nil): parts.append("From \(PlanDate.display(start))")
        case let (nil, end?): parts.append("To \(PlanDate.display(end))")
        case (nil, nil): break
        }
        parts.append(Self.count(statement.transactions.count))
        if choices.indices.contains(index), choices[index].accountID != nil,
           let dryRun, dryRun.choices == choices, dryRun.preview.statements.indices.contains(index) {
            parts.append(OutcomeCounts(dryRun.preview.statements[index].transactions).summary)
        }
        return parts.joined(separator: " · ")
    }

    private func pendingDetails(_ item: PendingImport) -> String {
        let folder = item.accountId.flatMap(plan.account(id:)).map { "From the \($0.name) folder" }
            ?? "From the monitored folder"
        return "\(folder) · received \(PlanDate.display(item.received))"
    }

    /// A file from an account's folder whose statement went into another
    /// account last time (SPEC 17.13) may be in the wrong folder.
    private func folderWarning(_ statement: StatementPreview) -> String? {
        guard let folderAccount = pendingImport?.accountId,
              let remembered = statement.accountId, remembered != folderAccount,
              let last = plan.account(id: remembered),
              let folder = plan.account(id: folderAccount) else { return nil }
        return "This file is in \(folder.name)'s folder, but this account's statements went into \(last.name) last time."
    }

    /// Each transaction's outcome under the current choices, once the dry
    /// run for them is back.
    private func outcomes(of statement: StatementPreview) -> [ImportOutcome?] {
        guard let preview, let index = preview.statements.firstIndex(of: statement),
              let dryRun, dryRun.choices == choices, dryRun.preview.statements.indices.contains(index)
        else { return [] }
        return dryRun.preview.statements[index].transactions.map(\.outcome)
    }

    static func count(_ n: Int) -> String {
        n == 1 ? "1 transaction" : "\(n) transactions"
    }

    // MARK: Actions

    private func load() async {
        guard preview == nil else { return }
        do {
            let source: ImportSource
            switch request.source {
            case .file(let url):
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                source = .file(try Data(contentsOf: url))
            case .pending(let item):
                source = .pending(item.id)
            }
            let preview = try await plan.previewImport(source)
            self.source = source
            choices = StatementChoice.defaults(
                for: preview, suggested: pendingImport?.accountId ?? suggestedAccountID,
                exists: { plan.account(id: $0) != nil }
            )
            self.preview = preview
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// Asks what importing with the current choices would do. Toggling an
    /// option reruns it, after a moment, so quick changes ask once.
    private func runDryRun() async {
        guard let source, result == nil, choices.contains(where: { $0.accountID != nil }) else { return }
        let asked = choices
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled,
              let preview = try? await plan.previewImport(source, statements: asked.map(\.options)),
              !Task.isCancelled else { return }
        dryRun = (asked, preview)
    }

    private func runDismiss(_ item: PendingImport) {
        importing = true
        Task {
            defer { importing = false }
            await inbox?.dismiss([item.id])
            dismiss()
        }
    }

    private func runImport() {
        guard let source else { return }
        importing = true
        importError = nil
        Task {
            defer { importing = false }
            do {
                result = try await plan.importFile(source, statements: choices.map(\.options))
                if pendingImport != nil { await inbox?.refresh() }
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

/// One bank transaction in the import sheet's list, as the import will
/// write it, marked with what importing it would do.
struct ImportTransactionRow: View {
    let transaction: BankTransaction
    let outcome: ImportOutcome?
    let options: StatementOptions
    let currencyCode: String

    var body: some View {
        let shown = transaction.applying(options)
        HStack(alignment: .firstTextBaseline) {
            OutcomeTag(outcome: outcome)
            // Some locales' numeric dates, such as 2026-10-05, are wider than
            // the column: widen it rather than wrap.
            Text(PlanDate.display(transaction.date))
                .monospacedDigit()
                .fixedSize()
                .frame(minWidth: 72, alignment: .leading)
            VStack(alignment: .leading, spacing: 0) {
                Text(shown.payee ?? "No payee")
                    .foregroundStyle(shown.payee == nil ? .secondary : .primary)
                if let memo = shown.memo {
                    Text(memo).font(.caption).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer()
            Text(Money.format(shown.amount, currencyCode: currencyCode))
                .monospacedDigit()
                .foregroundStyle(shown.amount < 0 ? Color.primary : Color.green)
        }
        .opacity(Self.opacity(outcome))
    }

    /// Rows the import will skip are dimmed: duplicates, and more so those
    /// dated before the starting balance (SPEC 17.17), which never get in.
    static func opacity(_ outcome: ImportOutcome?) -> Double {
        switch outcome?.status {
        case .duplicate: 0.5
        case .beforeStart: 0.4
        case .new, .matched, nil: 1
        }
    }
}

/// What importing a bank transaction would do (SPEC 17.16), as a small
/// mark beside it.
private struct OutcomeTag: View {
    let outcome: ImportOutcome?

    var body: some View {
        Group {
            switch outcome?.status {
            case .new:
                Image(systemName: "plus.circle.fill").foregroundStyle(.green).help("New: will be added")
            case .matched:
                Image(systemName: "link.circle.fill").foregroundStyle(.blue)
                    .help("Matches a transaction you entered, which will be cleared")
            case .duplicate:
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary).help("Already imported: will be skipped")
            case .beforeStart:
                Image(systemName: "minus.circle").foregroundStyle(.secondary)
                    .help("Dated before this account's starting balance: will be skipped")
            case nil:
                Color.clear
            }
        }
        .frame(width: 14)
    }
}
