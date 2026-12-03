import Foundation

/// Finds a plan's SQLite file in the server's data directory. The API doesn't
/// report it, but SPEC 15.2 says how the server names it: the plan's safe
/// name (15.3), with the first 8 characters of its id, or the whole id, in
/// parentheses when a plainer name was taken.
enum PlanFile {
    /// The names the plan's file can have, most specific first, so a
    /// suffixed file wins over a plain one that may be another plan's.
    static func candidateNames(for plan: Plan) -> [String] {
        let base = FolderLayout.safeName(plan.name, empty: "Plan")
        return [
            "\(base) (\(plan.id)).sqlite",
            "\(base) (\(plan.id.prefix(8))).sqlite",
            "\(base).sqlite",
        ]
    }

    /// The plan's file, if one of its possible names is in `directory`.
    static func url(for plan: Plan, in directory: URL) -> URL? {
        candidateNames(for: plan)
            .map { directory.appending(path: $0, directoryHint: .notDirectory) }
            .first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }
}
