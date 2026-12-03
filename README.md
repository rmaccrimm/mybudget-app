# MyBudget macOS app

The native macOS client for the MyBudget server. It talks to the server over HTTP, using the same API a future web client will use (`../spec/SPEC.md`).

The app is outside the adversarial loop: neither agent can write here.

## Working on the app

Work directly on `main`. Don't create feature branches for app changes; commit to `main` and it stays the branch to merge into.

## Stack

The priorities are fast startup and first-class macOS support.

| Layer | Choice |
| --- | --- |
| Language | Swift 6 (language mode 6, strict concurrency) |
| UI | SwiftUI; AppKit through `NSViewRepresentable` only where SwiftUI falls short |
| Minimum macOS | 15.0 (built with the Xcode 26 SDK) |
| State | Observation (`@Observable`) |
| Networking | `URLSession` + `Codable`, async/await |
| Local storage | None in the app: the server keeps each plan in a SQLite file (SPEC section 15) |
| Project | Plain Xcode project; `MyBudget/` is a folder-synced group, so new files need no `project.pbxproj` edits |
| Dependencies | None |

Ruled out: Tauri and Electron (web view startup, not native), Flutter, Compose Multiplatform and Catalyst (not native AppKit/SwiftUI), and pure AppKit (no faster to launch, much slower to write).

Keep launch cheap: at launch the app starts the server and shows the window, nothing else. Avoid third-party packages, since each framework loaded adds launch time. Check launch time with Instruments' App Launch template.

## How the app runs the server

The server ships inside the app, at `MyBudget.app/Contents/MacOS/mybudget-server`.

- **Build:** the "Build and Embed Server" build phase runs `scripts/embed-server.sh`. It builds `../server` with cargo for each architecture in `ARCHS`, debug or release to match the Xcode configuration. It joins them with `lipo` and signs the result with `Config/Server.entitlements`, so the server inherits the app's sandbox. Cargo's output goes in Xcode's build folder, never in `server/target`.
- **Launch:** `ServerProcess` starts the server with `MYBUDGET_ADDR=127.0.0.1:0` (SPEC 1.2). It reads the `listening on <ip>:<port>` line (SPEC 1.3) for the base URL, then checks `GET /health`. The window opens immediately and shows "Starting server…" until then.
- **Data:** `MYBUDGET_DATA` points at `Application Support/MyBudget` in the app's container, `~/Library/Containers/local.mybudget.MyBudget/Data/Library/Application Support/MyBudget/`. The server creates it and keeps one file per plan there, named after the plan, such as `Household.sqlite` (SPEC 15.2). It saves each change before it answers (SPEC 15.5), so the app has nothing to save and nothing to lose in a crash. The server reads the folder only at startup (SPEC 15.11), so quit the app before adding, copying or removing plan files.
- **Stderr:** `ServerProcess` logs each line the server writes to stderr, such as a plan file it skipped at startup (SPEC 15.7). If the server exits before listening, for example because it can't use its data folder (SPEC 15.1), the window shows its message.
- **Quit:** the app sets `MYBUDGET_EXIT_ON_STDIN_EOF=1` and holds the only write end of the server's stdin. On quit it closes stdin, so the server finishes any save in progress and exits (SPEC 1.4), and it sends `SIGTERM` only if the server is still running a second later. The kernel closes the pipe if the app crashes, so the server never outlives it.
- **Reading stdout:** `ServerProcess` reads the server's stdout with `FileHandle.readabilityHandler` and keeps discarding it after the first line. Don't change this to `FileHandle.bytes`: its blocking `read` holds a Swift concurrency thread for the whole life of the server, and it hung the hosted tests.

The app is sandboxed (`Config/MyBudget.entitlements`), with network client access to reach the server and network server access so the server can listen. It has read-write access to files and folders the user picks, and app-scoped bookmarks, for Import File and the monitored folder. It's signed to run locally; set a team in Xcode to distribute it.

## Building and running

Requires Xcode 26 and a Rust toolchain in `~/.cargo/bin`. A Release build for both architectures also needs `rustup target add x86_64-apple-darwin`.

Open `MyBudget.xcodeproj` in Xcode and run the `MyBudget` scheme, or from the command line:

```sh
xcodebuild -project MyBudget.xcodeproj -scheme MyBudget -configuration Debug \
  -derivedDataPath build build
open build/Build/Products/Debug/MyBudget.app
```

Run the tests with ⌘U in Xcode, or:

```sh
xcodebuild test -project MyBudget.xcodeproj -scheme MyBudget -derivedDataPath build
```

`MyBudgetTests` uses Swift Testing and runs inside the app. The tests start the bundled server, so they cover the build phase, signing and sandbox as well as the client. When the app only hosts the tests, it doesn't start a server of its own. The tests share the app's container, so each server they start keeps its data in memory or in its own temporary folder, never in the app's saved plans.

The app logs to the unified log under subsystem `local.mybudget.MyBudget`:

```sh
log show --last 5m --info --predicate 'subsystem == "local.mybudget.MyBudget"'
```

## The window

- **Plan chooser:** at launch the window lists the plans. Double-click one or press Open; New Plan… names a plan and picks its currency, and Show in Finder selects the highlighted plan's SQLite file. Every launch starts here, even with only one plan. File ▸ Switch Plan changes plans, and File ▸ All Plans… (⇧⌘O) goes back to the chooser.
- **Plan:** the sidebar's Plan item shows each category's target, assigned, activity and available for the month. The toolbar's left end steps through months, and the month title opens a calendar to jump to one. Ready to Assign and the Assign menu sit in the middle of the toolbar. Months go back without limit and forward two months past the current one. New Category in the toolbar, or the + beside a group's name, adds one; right-click a category to edit it (name, note, group), set its target or delete it. Deleting asks what to move its transactions and assigned money to. A category in use must be moved, and an unused one can return its money to Ready to Assign. While the month has transactions without a category, or uncategorized money carried in from an earlier month (SPEC 16.2), a yellow Uncategorized row heads the list with their activity and available (SPEC 16.3). Nothing can be assigned to it; give the transactions categories in the register.
- **Arranging the Plan page:** categories sit indented under their group's name. Drag a category to move it within its group, or into another group, which reassigns it; drag a group's name to move the whole group. A line shows where the drop goes, and a drop that would change nothing shows none. Credit Card Payments stays first, and its payment categories can be reordered but stay in it. The server keeps the order (SPEC 7.9, 7.10), counting hidden categories and groups, so a drop is placed next to the visible row it lands on. Assign ▸ Automatic fills underfunded targets in the page's order, top to bottom, so the categories above get Ready to Assign first.
- **Sidebar:** Plan, All Accounts and Imports, then the accounts in collapsible groups (Cash, Credit, Tracking, Closed), each with its total. Empty groups are hidden, and a group's expanded state is remembered. Accounts are in the server's order, oldest first.
- **Add Account** (at the bottom of the sidebar, or File ▸ New Account…, ⇧⌘N) asks for a name, type, balance, date and note. For credit cards, lines of credit and liabilities it asks for the amount owed and sends it negated.
- **Right-click an account** to edit its name and note, close or reopen it, or delete it. The server only closes an account with a zero balance (SPEC 5.8), so Close Account is disabled until then, and only deletes one with no transactions (SPEC 5.9).
- **Register:** the selected account's transactions, newest first (the server's order, SPEC 8.5, reversed), with Date, Payee, Category, Memo, Outflow, Inflow and a cleared column. The toolbar's left end shows the account's cleared, uncleared and working balances, as the server reports them (SPEC 5.4). All Accounts shows every account's transactions with an Account column. There's no running balance. A transaction that needs a category (SPEC 16.1), such as an import from a payee with no history (SPEC 17.12), shows Uncategorized in yellow. A bar above the register counts them, and Show Only These lists only them until none are left.
- **Add Transaction** (the toolbar's +, or File ▸ New Transaction…, ⌘N) asks for the account, date, payee, category, outflow or inflow, memo, cleared and flag. The payee field completes from the plan's payees. A name it doesn't know creates a payee (SPEC 6.5), and `Transfer : <account>` makes a transfer (SPEC 9.1). A known payee brings the category of its last transaction. Save and Add Another (⌘↩) saves and empties the sheet for the next transaction, keeping the account and date, with the cursor back in Payee. The category is required in budget accounts (SPEC 8.2), not needed in tracking accounts or for a transfer between two budget accounts (SPEC 9.3), and the + beside it creates a category, in a new group if need be.
- **Editing:** double-click a transaction, or press Return, to edit it in the same sheet. The sheet sends only the fields that changed (SPEC 8.6), so an unchanged transfer keeps its other half. Click the cleared column to clear or unclear a transaction. Right-click for Mark as Cleared/Uncleared, Flag and Delete, which act on every selected transaction; the Delete key deletes too, after asking. Deleting a transfer deletes both halves (SPEC 9.6).
- **Choosing a category:** click a transaction's Category cell for a popover that lists Ready to Assign and the Plan page's categories, in its order, each with what's available in the transaction's month. Payment categories aren't listed, since a transaction can't have one (SPEC 8.2). The highlight starts on the transaction's category; for an uncategorized one, on the category the payee last had ("Last used for …"), or on Ready to Assign for money into a cash account with nothing to go on, as an import would (SPEC 17.12). Type to filter by category or group name; ↑ and ↓ move the highlight, Return or a click chooses, and Esc closes. With several transactions selected, a choice from one of their cells goes to all of them that take a category. Once an uncategorized transaction has a category, the popover moves to the next uncategorized one down, wrapping to the top. New Category… opens the Plan page's New Category sheet, starting in the highlighted category's group, and gives the transaction the new category.
- **After a change** the app reloads the accounts, transactions and payees, since a transfer also edits its other half and a payee name may create a payee. It reloads the Plan page's month too, once that has been loaded, so its activity, available amounts and Ready to Assign follow a transaction or account added while the Plan page shows.
- **Import File** (the register's toolbar) previews an OFX or QFX file's statements (SPEC 17.6) and asks which account each goes into, starting from the account the statement went into last time (SPEC 17.13). Once an account is chosen, each transaction is marked New, Matched or Already imported, from the server's dry run (SPEC 17.16), which reruns as the options change. Transactions dated before the account's starting balance are always skipped, since the starting balance already counts them (SPEC 17.17); they're greyed out with a minus mark, and the result counts them.
- **Monitored folder:** File ▸ Imports and Monitored Folder (⇧⌘I), or the Imports item in the sidebar, picks a folder for the plan. The app makes a folder in it for each open account, named after the account, and renames it when the account is renamed. Statements dropped into an account's folder are sent to the server as pending imports (SPEC section 19), which change nothing until they're reviewed. The Imports page lists them with what importing each would do ("2 new · 9 already imported"), and the register of an account with files waiting shows a banner. Review opens the import sheet with the folder's account chosen; Dismiss File drops a file without importing it. Either way the server keeps the file's fingerprint and never takes the same bytes twice (SPEC 19.4), so files can stay in the folder, be overwritten or be deleted. The Imports page also warns about an account folder that's missing (Create Folder), a folder that isn't any account's (Use for… when one account's folder is missing), statements outside any account's folder, and files the server couldn't read. While a folder is monitored, the toolbar has Check for New Files and Show in Finder. Stop Monitoring… is beside the folder's path on the page; Choose Folder… is on the page when no folder is set, and both are beside the warning when the saved folder can't be found.
- **How the folder is watched:** the server runs in the app's sandbox and can't reach a folder the user picks, so the app does it (`ImportInbox`), only for the open plan: an FSEvents stream on the folder, and a full check when the plan opens, when the Mac wakes, when its accounts change and every five minutes. A file changed in the last two seconds waits for the next check, in case it's still being written. Only `.ofx` and `.qfx` files directly in an account's folder are picked up. The folder is saved as a security-scoped bookmark in user defaults (`MonitoredFolder.<plan id>`), with the name of each account's folder.
- **Amounts:** every amount field (a category's assigned amount, a transaction's amount, an account's balance and a target) takes a number or a calculation, such as `12.50+3*2`: `+`, `-`, `*`, `/` and parentheses up to 10 deep, in at most 200 characters. Return or leaving the field replaces it with the result, rounded half away from zero to the currency's smallest unit (cents for dollars), which is what's saved. In a sheet, Return also saves. The currency symbol sits beside the number, not in the text, and greys out while editing.

To look at the UI with data without touching your saved plans, launch a Debug build with `MYBUDGET_SAMPLE_DATA=1`. The server then keeps everything in memory, and the app adds and opens a sample plan, which is gone at the next launch. It has last month in full and this month up to today: pay, bills, everyday spending and card payments, each month's assignments, a target on every category, overspending last month and a few targets short this month:

```sh
open --env MYBUDGET_SAMPLE_DATA=1 build/Build/Products/Debug/MyBudget.app
```

## Layout

| Path | What |
| --- | --- |
| `MyBudget/MyBudgetApp.swift` | App entry point; the app delegate owns the server's lifetime |
| `MyBudget/ServerProcess.swift` | Starts the bundled server and reads its address |
| `MyBudget/APIClient.swift` | Typed client for the HTTP API |
| `MyBudget/AppModel.swift` | Observable app state: the server, the plans and the open plan |
| `MyBudget/PlanModel.swift` | The open plan's accounts, transactions, payees and categories; changes go to the server first |
| `MyBudget/Budget.swift` | Months, targets, month entries and their request bodies (SPEC sections 11 and 18) |
| `MyBudget/PlanBudgetView.swift` | The Plan page: month controls and Ready to Assign in the toolbar, and the category table |
| `MyBudget/TargetSheet.swift` | The Set Target sheet |
| `MyBudget/CategoryOrder.swift` | Dragging categories and groups on the Plan page: where a drop goes and the move the server makes (SPEC 7.9, 7.10) |
| `MyBudget/CategorySheets.swift` | The New/Edit Category sheet and the Delete Category sheet, which moves a category's transactions and money to another category |
| `MyBudget/MonthPicker.swift` | The calendar popover behind the Plan page's month title |
| `MyBudget/Account.swift` | Account types, sidebar groups and request bodies (SPEC section 5) |
| `MyBudget/Transaction.swift` | Transactions, payees, categories, their request bodies, the category rule and the register's order (SPEC sections 6 to 10) |
| `MyBudget/Money.swift` | Formats and parses amounts in milliunits (SPEC 3.7) |
| `MyBudget/AmountFormula.swift` | Evaluates the calculations amount fields accept |
| `MyBudget/AmountField.swift` | The field every amount is typed in, with the currency symbol beside it |
| `MyBudget/ContentView.swift` | The window: server state, then the plan chooser or the open plan |
| `MyBudget/PlanChooser.swift` | Lists plans to open, and the New Plan sheet |
| `MyBudget/PlanView.swift` | The open plan's split view, and the File menu commands |
| `MyBudget/AccountSidebar.swift` | Accounts in collapsible Cash, Credit, Tracking and Closed groups |
| `MyBudget/AccountSheets.swift` | The Add Account and Edit Account sheets |
| `MyBudget/RegisterView.swift` | An account's transactions, with the balances in the toolbar |
| `MyBudget/CategoryPicker.swift` | The popover on a register row's Category cell |
| `MyBudget/TransactionSheet.swift` | The Add and Edit Transaction sheet |
| `MyBudget/Import.swift` | Import previews, outcomes, pending imports and their request bodies (SPEC sections 17 and 19) |
| `MyBudget/ImportSheet.swift` | The import sheet, for a picked file or a pending import |
| `MyBudget/ImportInbox.swift` | The open plan's pending imports, and watching its monitored folder |
| `MyBudget/FolderLayout.swift` | Account folder names, renames and warnings, worked out from listings |
| `MyBudget/ImportsView.swift` | The Imports page |
| `MyBudget/ComboBox.swift` | `NSComboBox` for SwiftUI, for the payee field |
| `MyBudgetTests/` | Unit and integration tests (Swift Testing) |
| `Config/` | Entitlements for the app and the bundled server, and `Info.plist` keys merged into the generated one (the Plan page's drag type) |
| `scripts/embed-server.sh` | The build phase that builds and embeds the server |

## Known gaps

- An account with a non-zero balance can't be closed. YNAB offers to add a balancing transaction first; that waits for the transaction register.
- Accounts can't be reordered; the sidebar follows the server's order.
- Transactions are entered in a sheet, not in the register row itself as in YNAB.
- Split transactions (SPEC section 10) are shown, as "Split (n)" with the parts in a tooltip, but can't be created, and an existing split's amount and categories can't be changed.
- There's no reconciling yet: a reconciled transaction shows a lock, and the app never sets one.
- Only the open plan's monitored folder is watched. Files dropped for another plan are picked up when it's opened.
- The app loads every transaction of the plan at once. The server has no paging, which is fine for years of manual entries but may need it once files are imported.
- While a drag scrolls the Plan page, the drop line stays where it was until the pointer moves again; the drop itself goes where the pointer is.
- The Plan page doesn't hide categories yet, and doesn't show hidden ones. Groups can't be renamed, hidden or deleted from the app.
