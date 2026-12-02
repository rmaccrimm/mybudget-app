import SwiftUI

/// The Imports page: the plan's monitored folder, what's wrong with it, and
/// the files waiting for review (SPEC section 19).
struct ImportsView: View {
    let plan: PlanModel
    let inbox: ImportInbox

    @State private var choosingFolder = false
    @State private var reviewing: ImportRequest?
    @State private var confirmingStop = false
    @State private var dismissing: [PendingImport]?
    @State private var chooseError: String?

    var body: some View {
        Group {
            if inbox.isMonitoring || !inbox.pending.isEmpty || !inbox.issues.isEmpty {
                content
            } else {
                ContentUnavailableView {
                    Label("No Monitored Folder", systemImage: "folder.badge.questionmark")
                } description: {
                    Text("Choose a folder, and the app makes a folder in it for each account. Drop statements from your bank (OFX or QFX files) into an account's folder, and they wait here for you to review and import them.")
                } actions: {
                    Button("Choose Folder…") { choosingFolder = true }
                }
            }
        }
        .toolbar { toolbar }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                do { try inbox.choose(url) } catch { chooseError = error.localizedDescription }
            case .failure(let error):
                chooseError = error.localizedDescription
            }
        }
        .sheet(item: $reviewing) { request in
            ImportSheet(plan: plan, request: request, suggestedAccountID: nil, inbox: inbox)
        }
        .confirmationDialog(
            "Stop monitoring this folder?", isPresented: $confirmingStop
        ) {
            Button("Stop Monitoring") { inbox.stopMonitoring() }
        } message: {
            Text("The folder and its files stay as they are, and files already waiting stay here.")
        }
        .confirmationDialog(
            dismissTitle,
            isPresented: Binding(get: { dismissing != nil }, set: { if !$0 { dismissing = nil } }),
            presenting: dismissing
        ) { items in
            Button("Dismiss", role: .destructive) {
                Task { await inbox.dismiss(items.map(\.id)) }
            }
        } message: { _ in
            Text("Dismissed files aren't imported, and the folder won't offer them again. To import one later, use Import File in its account.")
        }
        .alert(
            "Couldn't Monitor the Folder",
            isPresented: Binding(get: { chooseError != nil }, set: { if !$0 { chooseError = nil } }),
            presenting: chooseError
        ) { _ in
        } message: { message in
            Text(message)
        }
        .task { await inbox.refresh() }
    }

    private var dismissTitle: String {
        guard let dismissing else { return "" }
        return dismissing.count == 1 ? "Dismiss “\(dismissing[0].fileName)”?" : "Dismiss \(dismissing.count) files?"
    }

    /// The monitored folder's actions, titled like the register's, at the
    /// trailing edge. Choosing and stopping the folder are on the page.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        TrailingActionsSpacer()
        ToolbarItemGroup(placement: .primaryAction) {
            if inbox.isMonitoring {
                Button {
                    inbox.scheduleScan()
                } label: {
                    toolbarLabel("Check for New Files", systemImage: "arrow.clockwise")
                }
                .help("Look for new files in the monitored folder")
                .disabled(inbox.isScanning)

                Button {
                    inbox.reveal()
                } label: {
                    toolbarLabel("Show in Finder", systemImage: "folder")
                }
                .help("Open the monitored folder in Finder")
            }
        }
    }

    private func toolbarLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .brightToolbarLabel()
    }

    private var content: some View {
        Form {
            if let url = inbox.folderURL {
                Section {
                    LabeledContent("Monitored folder") {
                        HStack {
                            Text(url.path(percentEncoded: false).replacingOccurrences(
                                of: FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false),
                                with: "~/"
                            ))
                            .textSelection(.enabled)
                            .truncationMode(.middle)
                            Button("Stop Monitoring…") { confirmingStop = true }
                        }
                    }
                } footer: {
                    Text("Drop statements into an account's folder. Each new file waits here until you review it; a file with the same contents as one you've had is never offered twice.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if inbox.issues.isEmpty {
                // Monitoring stopped with files still waiting. (A folder that
                // can't be found has its own row under Needs Attention.)
                Section {
                    LabeledContent("Monitored folder") {
                        HStack {
                            Text("None").foregroundStyle(.secondary)
                            Button("Choose Folder…") { choosingFolder = true }
                        }
                    }
                }
            }

            if !inbox.issues.isEmpty || inbox.lastError != nil {
                Section("Needs Attention") {
                    ForEach(inbox.issues) { issue in
                        IssueRow(
                            issue: issue, plan: plan, inbox: inbox,
                            chooseFolder: { choosingFolder = true },
                            stopMonitoring: { confirmingStop = true }
                        )
                    }
                    if let error = inbox.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
            }

            Section {
                if inbox.pending.isEmpty {
                    Text(inbox.isMonitoring ? "No files are waiting. New ones show up here." : "No files are waiting.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(inbox.pending) { item in
                        PendingRow(item: item, plan: plan, counts: inbox.counts[item.id]) {
                            reviewing = ImportRequest(source: .pending(item))
                        } dismiss: {
                            dismissing = [item]
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Waiting for Review")
                    Spacer()
                    let stale = inbox.nothingNew
                    if !stale.isEmpty {
                        Button(stale.count == 1 ? "Dismiss 1 With Nothing New…" : "Dismiss \(stale.count) With Nothing New…") {
                            dismissing = stale
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }
        }
        .formStyle(.grouped)
        // A grouped form that reaches the toolbar hides the toolbar's
        // background until it scrolls, so the toolbar takes the page's color
        // and loses its divider, unlike on the Plan page and the register.
        // (toolbarBackgroundVisibility doesn't change that here.) A point of
        // space keeps the form clear of it; the divider covers that point.
        .padding(.top, 1)
    }
}

private struct PendingRow: View {
    let item: PendingImport
    let plan: PlanModel
    let counts: OutcomeCounts?
    let review: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "doc.text")
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName).lineLimit(1).truncationMode(.middle)
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let counts, counts.nothingNew, item.transactionCount > 0 {
                Text("Nothing new")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            Button("Dismiss", action: dismiss)
            Button("Review…", action: review)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: review)
    }

    private var details: String {
        var parts = [item.accountId.flatMap(plan.account(id:))?.name ?? "No account"]
        parts.append("received \(PlanDate.display(item.received))")
        parts.append(ImportSheet.count(item.transactionCount))
        if let counts, item.transactionCount > 0 { parts.append(counts.summary) }
        return parts.joined(separator: " · ")
    }
}

private struct IssueRow: View {
    let issue: FolderIssue
    let plan: PlanModel
    let inbox: ImportInbox
    let chooseFolder: () -> Void
    let stopMonitoring: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            actions
        }
    }

    private func name(_ id: Account.ID) -> String { plan.account(id: id)?.name ?? "An account" }

    private var title: String {
        switch issue {
        case .unavailable(let message): message
        case .missingFolder(let id, let folder): "\(name(id))'s folder, “\(folder)”, is missing"
        case .unknownFolder(let folder, _): "“\(folder)” isn't the folder of any account"
        case .looseFiles(let files):
            files.count == 1
                ? "“\(files[0])” isn't in an account's folder"
                : "\(files.count) statements aren't in an account's folder"
        case .unreadable(let path, _): "“\(path)” couldn't be read"
        case .failed(let message): message
        }
    }

    private var detail: String? {
        switch issue {
        case .missingFolder: "Files for this account won't be picked up until its folder is back."
        case .unknownFolder(_, let suggested):
            suggested.map { "If it's \(name($0))'s folder, rename it to use it." }
                ?? "Files in it aren't picked up. Rename it to an account's name, or remove it."
        case .looseFiles: "Move them into the folder of the account they belong to."
        case .unreadable(_, let message): message
        case .unavailable, .failed: nil
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch issue {
        case .unavailable:
            // The saved folder can't be found, so there's no folder row with
            // these buttons.
            Button("Stop Monitoring…", action: stopMonitoring)
            Button("Choose Folder…", action: chooseFolder)
        case .missingFolder(let id, _):
            Button("Create Folder") { inbox.createFolder(for: id) }
        case .unknownFolder(let folder, let suggested):
            if let suggested {
                Button("Use for \(name(suggested))") { inbox.useFolder(folder, for: suggested) }
            }
            Button("Show in Finder") { inbox.reveal(folder) }
        case .looseFiles(let files):
            Button("Show in Finder") { inbox.reveal(files.first) }
        case .unreadable(let path, _):
            Button("Show in Finder") { inbox.reveal(path) }
        case .failed:
            EmptyView()
        }
    }
}
