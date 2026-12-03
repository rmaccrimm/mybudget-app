import Foundation
import UniformTypeIdentifiers

/// What `POST /plans/{plan_id}/imports/preview` finds in a file (SPEC 17.6).
struct ImportPreview: Decodable, Sendable {
    let statements: [StatementPreview]
}

/// One statement in an OFX file (SPEC 17.6).
struct StatementPreview: Decodable, Hashable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case bank
        case creditCard = "credit_card"
    }

    let type: Kind
    let bankId: String?
    let accountNumber: String?
    let accountType: String?
    let currencyCode: String?
    let startDate: String?
    let endDate: String?
    let ledgerBalance: Int?
    let ledgerBalanceDate: String?
    /// What the last import of this statement's account used (SPEC 17.13).
    let accountId: Account.ID?
    let swapPayeeMemo: Bool
    let invertAmounts: Bool
    let transactions: [BankTransaction]

    /// The account number as a statement shows it: the last four digits.
    var maskedAccountNumber: String? {
        guard let accountNumber else { return nil }
        return accountNumber.count > 4 ? "••••" + accountNumber.suffix(4) : accountNumber
    }
}

/// A bank transaction as the file has it, before any options (SPEC 17.6).
struct BankTransaction: Decodable, Hashable, Sendable {
    let importId: String
    let type: String?
    let date: String
    let amount: Int
    let name: String?
    let memo: String?
    /// What importing it would do, when the preview was given choices (SPEC
    /// 17.16).
    let outcome: ImportOutcome?

    /// The payee, memo and amount the import will use (SPEC 17.8).
    func applying(_ options: StatementOptions) -> (payee: String?, memo: String?, amount: Int) {
        (
            options.swapPayeeMemo ? memo : name,
            options.swapPayeeMemo ? name : memo,
            options.invertAmounts ? -amount : amount
        )
    }
}

/// What an import would do with one bank transaction (SPEC 17.16).
struct ImportOutcome: Decodable, Hashable, Sendable {
    enum Status: String, Decodable, Sendable {
        case new
        case matched
        case duplicate
        /// Dated before the account's starting balance, which already counts
        /// it, so it's skipped (SPEC 17.17).
        case beforeStart = "before_start"
    }

    let status: Status
    /// The transaction it would match or duplicates, if it's already there.
    let transactionId: Transaction.ID?
}

/// How many of a statement's transactions an import would add, match or
/// skip (SPEC 17.16).
struct OutcomeCounts: Hashable, Sendable {
    var new = 0
    var matched = 0
    var duplicates = 0
    /// Skipped as dated before the account's starting balance (SPEC 17.17).
    var beforeStart = 0

    init(_ transactions: [BankTransaction] = []) {
        for transaction in transactions {
            switch transaction.outcome?.status {
            case .new: new += 1
            case .matched: matched += 1
            case .duplicate: duplicates += 1
            case .beforeStart: beforeStart += 1
            case nil: break
            }
        }
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        var sum = lhs
        sum.new += rhs.new
        sum.matched += rhs.matched
        sum.duplicates += rhs.duplicates
        sum.beforeStart += rhs.beforeStart
        return sum
    }

    /// Whether importing would change nothing: every transaction is already
    /// in the plan, or skipped as dated before the starting balance.
    var nothingNew: Bool { new == 0 && matched == 0 }

    /// Such as "2 new · 1 matched · 9 already imported · 3 before starting
    /// balance".
    var summary: String {
        var parts: [String] = []
        if new > 0 { parts.append("\(new) new") }
        if matched > 0 { parts.append("\(matched) matched") }
        if duplicates > 0 { parts.append("\(duplicates) already imported") }
        if beforeStart > 0 { parts.append("\(beforeStart) before starting balance") }
        return parts.isEmpty ? "No transactions" : parts.joined(separator: " · ")
    }
}

/// A file waiting in the plan for the user to review it (SPEC section 19).
struct PendingImport: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let fileName: String
    /// The account whose folder it came from, or `nil` once that account is
    /// deleted (SPEC 19.5).
    let accountId: Account.ID?
    let received: String
    let sha256: String
    let transactionCount: Int
}

/// Where an import's file comes from (SPEC 17.1): its bytes, or a pending
/// import the server already holds.
enum ImportSource: Hashable, Sendable {
    case file(Data)
    case pending(PendingImport.ID)
}

/// One statement's choices in the import sheet: no account means don't
/// import it.
struct StatementChoice: Hashable, Sendable {
    var accountID: Account.ID?
    var swapPayeeMemo: Bool
    var invertAmounts: Bool

    var options: StatementOptions? {
        accountID.map {
            StatementOptions(accountId: $0, swapPayeeMemo: swapPayeeMemo, invertAmounts: invertAmounts)
        }
    }

    /// The choices the sheet starts with. A file with one statement goes into
    /// `suggested`, the account whose register or folder it came from, ahead
    /// of the account its statements went into last time (SPEC 17.13); in a
    /// file with several, each remembered account comes first and the rest
    /// are left for the user. `exists` says whether an account is still in
    /// the plan.
    static func defaults(
        for preview: ImportPreview, suggested: Account.ID?, exists: (Account.ID) -> Bool
    ) -> [StatementChoice] {
        let suggested = suggested.flatMap { exists($0) ? $0 : nil }
        return preview.statements.map { statement in
            let remembered = statement.accountId.flatMap { exists($0) ? $0 : nil }
            let account = preview.statements.count == 1 ? (suggested ?? remembered) : remembered
            return StatementChoice(
                accountID: account,
                swapPayeeMemo: statement.swapPayeeMemo,
                invertAmounts: statement.invertAmounts
            )
        }
    }
}

/// One entry of `statements` in `POST /plans/{plan_id}/imports` (SPEC
/// 17.7). A statement that isn't imported is sent as `null`.
struct StatementOptions: Encodable, Hashable, Sendable {
    var accountId: Account.ID
    var swapPayeeMemo = false
    var invertAmounts = false
}

/// What `POST /plans/{plan_id}/imports` did (SPEC 17.7): one entry per
/// statement, `nil` for one that was skipped.
struct ImportResult: Decodable, Sendable {
    let statements: [StatementResult?]
}

struct StatementResult: Decodable, Hashable, Sendable {
    let accountId: Account.ID
    let imported: [Transaction]
    let matched: [Transaction]
    let duplicates: [DuplicateTransaction]
    /// Bank transactions skipped as dated before the account's starting
    /// balance (SPEC 17.17), as the file has them, like `duplicates` without
    /// `transaction_id`. Empty from a server that predates the clause.
    let beforeStart: [SkippedTransaction]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountId = try container.decode(Account.ID.self, forKey: .accountId)
        imported = try container.decode([Transaction].self, forKey: .imported)
        matched = try container.decode([Transaction].self, forKey: .matched)
        duplicates = try container.decode([DuplicateTransaction].self, forKey: .duplicates)
        beforeStart = try container.decodeIfPresent([SkippedTransaction].self, forKey: .beforeStart) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case accountId, imported, matched, duplicates, beforeStart
    }
}

/// A bank transaction an import skipped, as the file has it (SPEC 17.8).
struct SkippedTransaction: Decodable, Hashable, Sendable {
    let id: String
    let date: String
    let amount: Int
    let payeeName: String?
    let memo: String?
}

/// A bank transaction skipped because the account already has it (SPEC 17.9).
struct DuplicateTransaction: Decodable, Hashable, Sendable {
    let id: String
    let date: String
    let amount: Int
    let payeeName: String?
    let memo: String?
    let transactionId: Transaction.ID?
}

extension UTType {
    /// OFX statements, and QFX, Quicken's flavor of them (SPEC section 17).
    /// Few Macs declare these types, so they're looked up by extension.
    static let bankStatements: [UTType] = ["ofx", "qfx"].compactMap { UTType(filenameExtension: $0) }
}
