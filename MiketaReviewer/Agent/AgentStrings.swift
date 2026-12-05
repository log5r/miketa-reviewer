import AgentKit
import Foundation
import WorkspaceKit

/// エージェントの対話パネルとメニューの文字列（NFR-10）
enum AgentStrings {
    static let menuTitle = String(localized: "Agent", comment: "Menu title for the agent commands")
    static let newSession = String(localized: "New Session", comment: "Agent menu item and button that start a new agent session")
    // セッションの一覧と再開（T69）
    static let resumeSession = String(
        localized: "Resume Session…",
        comment: "Agent menu item and button that show the list of agent sessions to resume"
    )
    static let resumeSessionTitle = String(localized: "Resume Session", comment: "Title of the sheet that lists agent sessions to resume")
    static let resume = String(localized: "Resume", comment: "Default button of the sheet that resumes the selected agent session")
    static let untitledSession = String(localized: "(Untitled)", comment: "Shown in the session list for an agent session without a title")
    static let sessionTitleColumn = String(localized: "Title", comment: "Column header of the agent session list: the first message")
    static let sessionDateColumn = String(localized: "Updated", comment: "Column header of the agent session list: when the session was last used")
    static let sessionOriginColumn = String(localized: "Created In", comment: "Column header of the agent session list: where the session was started")
    static let sessionOriginApp = String(localized: "This App", comment: "Agent session list: the session is known to this app")
    static let sessionOriginExternal = String(
        localized: "Elsewhere",
        comment: "Agent session list: the session was started outside this app, for example in Terminal"
    )
    static let noSessionsToResume = String(
        localized: "There are no sessions to resume.",
        comment: "Shown in the agent session list when it is empty"
    )
    static let openSessionFailed = String(localized: "The session couldn't be opened.", comment: "Agent panel notice when opening a session from the list failed")
    static let showInspector = String(
        localized: "Show Inspector",
        comment: "View menu item. AppKit changes it to Hide Inspector while the inspector is shown"
    )
    static let panelTitle = String(localized: "Agent", comment: "Accessibility label of the agent chat panel in the inspector")
    static let conversation = String(localized: "Conversation", comment: "Accessibility label of the agent conversation list")
    static let send = String(localized: "Send", comment: "Button that sends the message to the agent")
    static let messageField = String(localized: "Message", comment: "Accessibility label of the field for writing a message to the agent")
    static let messagePlaceholder = String(
        localized: "Ask Claude Code",
        comment: "Placeholder of the field for writing a message to the agent"
    )
    static let emptyConversation = String(
        localized: "Start a new session to work with Claude Code in this folder.",
        comment: "Shown in the agent panel when there is no conversation"
    )
    static let you = String(localized: "You", comment: "Accessibility label of a message the user sent to the agent")

    // MARK: - 状態

    static let restrictedTitle = String(localized: "Restricted Mode", comment: "Title of the agent panel notice in Restricted Mode")
    static let restrictedMessage = String(
        localized: "Agent sessions aren't available in Restricted Mode. Trust this folder to use the agent.",
        comment: "Message of the agent panel notice in Restricted Mode"
    )
    static let trustFolder = String(localized: "Trust Folder…", comment: "File menu item that switches the folder from Restricted Mode to trusted")
    static let checkAgain = String(localized: "Check Again", comment: "Button that looks for the agent command line tool again")
    static let detecting = String(localized: "Looking for Claude Code…", comment: "Shown in the agent panel while it looks for the claude command")
    static let unavailableTitle = String(localized: "The Agent Isn't Available", comment: "Title of the agent panel notice when no agent can be used")
    static let unavailableMessage = String(
        localized: "This window can't start agent sessions.",
        comment: "Message of the agent panel notice when no agent can be used"
    )
    static let notFoundTitle = String(localized: "Claude Code Isn't Installed", comment: "Title of the agent panel notice when the claude command is not found")
    static let notFoundMessage = String(
        localized: "Install Claude Code and make sure the claude command is in the PATH of your login shell, then check again.",
        comment: "Message of the agent panel notice when the claude command is not found"
    )
    static let invalidOverrideTitle = String(localized: "The Claude Code Path Isn't Valid", comment: "Title of the agent panel notice when the path set in Settings is wrong")

    static func invalidOverrideMessage(path: String) -> String {
        String(
            localized: "The claude command set in Settings doesn't exist or can't be run: \(path)",
            comment: "Message of the agent panel notice when the path set in Settings is wrong. The argument is the path"
        )
    }

    static let versionUnknownTitle = String(localized: "Can't Check the Claude Code Version", comment: "Title of the agent panel notice when claude --version fails")
    static let versionUnknownMessage = String(
        localized: "Running “claude --version” failed or didn't finish in time.",
        comment: "Message of the agent panel notice when claude --version fails"
    )
    static let tooOldTitle = String(localized: "Claude Code Is Out of Date", comment: "Title of the agent panel notice when the claude command is too old")

    static func tooOldMessage(installed: String, minimum: String) -> String {
        String(
            localized: "Version \(installed) is installed. Update Claude Code to version \(minimum) or later, then check again.",
            comment: "Message of the agent panel notice when the claude command is too old. The arguments are versions"
        )
    }

    static let notLoggedInTitle = String(localized: "You're Not Logged In to Claude Code", comment: "Title of the agent panel notice when the user is not logged in")
    static let notLoggedInMessage = String(
        localized: "Run “claude” in Terminal and log in, then check again.",
        comment: "Message of the agent panel notice when the user is not logged in"
    )

    static func newerThanVerified(installed: String, verified: String) -> String {
        String(
            localized: "Claude Code \(installed) is newer than the versions this app was tested with (up to \(verified)). Some features may not work.",
            comment: "Warning in the agent panel when the claude command is newer than the tested versions. The arguments are versions"
        )
    }

    static let notRepository = String(
        localized: "This folder isn't a Git repository, so the changes the agent makes in each turn can't be recorded.",
        comment: "Notice in the agent panel when the workspace folder is not a Git repository"
    )
    static let startFailed = String(localized: "Couldn't start the agent session.", comment: "Shown in the agent panel when a session fails to start")
    static let sendFailed = String(localized: "Couldn't send the message.", comment: "Shown in the agent panel when a message fails to send")
    static let saveFailed = String(
        localized: "Some files couldn't be saved, so the message wasn't sent.",
        comment: "Shown in the agent panel when unsaved files could not be saved before sending"
    )
    static let stopFailed = String(localized: "Couldn't stop the turn.", comment: "Shown in the agent panel when interrupting a turn fails")
    static let stop = String(localized: "Stop", comment: "Button and menu item that stops a running operation (a fetch, pull, or push in the toolbar; the agent's turn in the agent panel and the Agent menu)")
    static let addSelectionToAgent = String(
        localized: "Add Selection to Agent",
        comment: "Agent menu item that attaches the selected lines of the editor or the diff to the message field"
    )
    static let addToAgentContext = String(
        localized: "Add to Agent Context",
        comment: "File tree context menu item that attaches the selected files and folders to the agent's message field"
    )
    static let resuming = String(localized: "Resuming the session…", comment: "Shown in the agent panel while it resumes the saved session")
    static let starting = String(localized: "Starting a new session…", comment: "Shown in the agent panel while it starts a new session")

    // MARK: - 会話の行

    /// ツール呼び出しの要約（T65）。`subject` はパス、コマンド、検索の語など。`name` はツールの名前
    static func toolSummary(_ kind: ToolKind, name: String, subject: String) -> String {
        if subject == name || subject.isEmpty {
            return String(localized: "Used \(name)", comment: "A tool call in the agent conversation. The argument is the tool name")
        }
        return switch kind {
        case .read:
            String(localized: "Read \(subject)", comment: "A tool call in the agent conversation. The argument is a file path")
        case .edit:
            String(localized: "Edited \(subject)", comment: "A tool call in the agent conversation. The argument is a file path")
        case .delete:
            String(localized: "Deleted \(subject)", comment: "A tool call in the agent conversation. The argument is a file path")
        case .move:
            String(localized: "Moved \(subject)", comment: "A tool call in the agent conversation. The argument is a file path")
        case .search:
            String(localized: "Searched for \(subject)", comment: "A tool call in the agent conversation. The argument is a search pattern")
        case .execute:
            String(localized: "Ran \(subject)", comment: "A tool call in the agent conversation. The argument is a shell command")
        case .think:
            String(localized: "Subtask: \(subject)", comment: "A tool call that runs a subagent in the agent conversation. The argument is its description")
        case .fetch:
            String(localized: "Fetched \(subject)", comment: "A tool call in the agent conversation. The argument is a URL or a search query")
        case .switchMode:
            String(localized: "Changed the mode (\(name))", comment: "A tool call in the agent conversation that changes the mode. The argument is the tool name")
        case .other:
            String(localized: "\(name): \(subject)", comment: "A tool call in the agent conversation. The arguments are the tool name and a short description")
        }
    }

    static let toolFailed = String(localized: "Failed", comment: "Appended to a tool call in the agent conversation when it failed")
    static let thought = String(localized: "Thinking", comment: "Title of a collapsed thinking row in the agent conversation")
    static let plan = String(localized: "Plan", comment: "Title of the plan (to-do list) in the agent conversation")
    static let showDetails = String(localized: "Show Details", comment: "Disclosure button that shows more details (Git's output in an error alert, a row in the agent conversation)")
    static let hideDetails = String(localized: "Hide Details", comment: "Accessibility label of the disclosure button of an expanded row in the agent conversation")
    static let truncated = String(localized: "(truncated)", comment: "Shown at the end of a long tool output in the agent conversation")

    static func planStatus(_ status: AgentPlan.Status) -> String {
        switch status {
        case .pending: String(localized: "Pending", comment: "Accessibility description of a plan item that hasn't started")
        case .inProgress: String(localized: "In Progress", comment: "Accessibility description of a plan item in progress")
        case .completed: String(localized: "Completed", comment: "Accessibility description of a completed plan item")
        }
    }

    static func permissionRequested(title: String) -> String {
        String(
            localized: "Permission requested: \(title)",
            comment: "A permission request in the agent conversation. The argument is a short description of the tool call"
        )
    }

    static func turnChangedFiles(_ count: Int) -> String {
        String(localized: "Files changed in this turn: \(count)", comment: "Summary at the end of an agent turn. The argument is a number of files")
    }

    static let turnNoChanges = String(
        localized: "No files changed in this turn.",
        comment: "Summary at the end of an agent turn when no files changed"
    )

    static func turnMoreFiles(_ count: Int) -> String {
        String(localized: "\(count) more files", comment: "In the summary at the end of an agent turn, after the first files. The argument is the number of files not shown")
    }

    static let turnHeadChanged = String(
        localized: "HEAD changed during this turn. The changes include those from commits or checkouts.",
        comment: "Note in the summary at the end of an agent turn when HEAD moved"
    )

    static func turnExcludedFiles(_ names: String, more: Int) -> String {
        if more > 0 {
            return String(
                localized: "Files left out of the record: \(names), and \(more) more",
                comment: "Note in the summary at the end of an agent turn. The first argument is a list of file paths; the second is the number of other files"
            )
        }
        return String(
            localized: "Files left out of the record: \(names)",
            comment: "Note in the summary at the end of an agent turn. The argument is a list of file paths"
        )
    }

    /// ターンの要約のファイルの状態の語
    static func turnFileKind(_ kind: TurnSummaryRecord.ChangedFile.Kind) -> String {
        switch kind {
        case .added: String(localized: "Added", comment: "Change status of a file")
        case .modified: String(localized: "Modified", comment: "Change status of a file")
        case .deleted: String(localized: "Deleted", comment: "Change status of a file")
        case .renamed: String(localized: "Renamed", comment: "Change status of a file")
        case .copied: String(localized: "Copied", comment: "Change status of a file")
        case .typeChanged: String(
            localized: "Type Changed", comment: "Change status of a file whose type changed, for example from a file to a symbolic link"
        )
        }
    }

    static let showSessionChanges = String(
        localized: "Show Changes in This Session",
        comment: "Button under the summary at the end of an agent turn that opens the changes of the whole session"
    )
    static let noSessionChanges = String(
        localized: "No files changed in this session.",
        comment: "Shown when the user asks for the changes of the whole agent session and nothing changed"
    )
    static let sessionChangesFailed = String(
        localized: "Couldn't compare the changes in this session.",
        comment: "Shown when the changes of the whole agent session could not be compared"
    )

    static let turnNotRecorded = String(
        localized: "The changes in this turn weren't recorded.",
        comment: "Summary at the end of an agent turn when the changes could not be recorded"
    )
    static let turnComparisonFailed = String(
        localized: "The changes in this turn couldn't be compared.",
        comment: "Summary at the end of an agent turn when the comparison failed"
    )

    static func turnFailed(message: String?) -> String {
        if let message, !message.isEmpty {
            return String(localized: "The turn ended with an error: \(message)", comment: "Notice in the agent conversation. The argument is the error message")
        }
        return String(localized: "The turn ended with an error.", comment: "Notice in the agent conversation when a turn failed without a message")
    }

    static func sessionTerminated(_ termination: AgentTermination) -> String {
        switch termination.reason {
        case .exited(let code):
            String(localized: "Claude Code quit unexpectedly (exit code \(code)).", comment: "Notice in the agent conversation. The argument is an exit code")
        case .signaled(let signal):
            String(localized: "Claude Code quit unexpectedly (signal \(signal)).", comment: "Notice in the agent conversation. The argument is a signal number")
        case .connectionFailed, .closed:
            String(localized: "The connection to Claude Code was lost.", comment: "Notice in the agent conversation when the connection to the agent was lost")
        }
    }

    // MARK: - 権限要求（T67。AG-06）

    static let allowOnce = String(localized: "Allow Once", comment: "Button and Agent menu item that allows the agent's pending permission request this time only")
    static let allowAlways = String(
        localized: "Always Allow",
        comment: "Button and Agent menu item that allows the agent's pending permission request and similar ones for the rest of the session"
    )
    static let deny = String(
        localized: "Deny…",
        comment: "Button and Agent menu item that denies the agent's pending permission request. Opens an alert to give a reason"
    )
    static let denyConfirm = String(localized: "Deny", comment: "Default button of the alert that denies the agent's permission request")
    static let denyTitle = String(localized: "Deny this request?", comment: "Title of the alert that denies the agent's permission request")
    static let denyMessage = String(
        localized: "You can tell the agent why. It reads your reason and continues the turn.",
        comment: "Message of the alert that denies the agent's permission request"
    )
    static let denyReasonPlaceholder = String(
        localized: "Reason (optional)",
        comment: "Placeholder of the text field for the reason in the alert that denies the agent's permission request"
    )
    static let cancel = String(localized: "Cancel", comment: "Button that closes an alert without doing anything")
    static let permissionAllowed = String(localized: "Allowed once", comment: "State of a permission request in the agent conversation")
    static let permissionAllowedAlways = String(
        localized: "Allowed for this session",
        comment: "State of a permission request in the agent conversation that was always allowed"
    )
    static let permissionDenied = String(localized: "Denied", comment: "State of a permission request in the agent conversation")
    static func permissionDenied(reason: String) -> String {
        String(localized: "Denied: \(reason)", comment: "State of a denied permission request in the agent conversation. The argument is the reason the user gave")
    }
    static let permissionWithdrawn = String(
        localized: "No longer needed",
        comment: "State of a permission request in the agent conversation that the agent withdrew"
    )
    static let respondFailed = String(
        localized: "Couldn't send your answer to the agent.",
        comment: "Shown in the agent panel when the answer to a permission request fails to send"
    )

    // MARK: - モードとモデル（T67。AG-08、AG-09）

    static let permissionMode = String(localized: "Permission Mode", comment: "Accessibility label of the pop-up button that chooses the agent's permission mode")
    static let model = String(localized: "Model", comment: "Accessibility label of the pop-up button that chooses the agent's model")
    static let reasoningEffort = String(
        localized: "Reasoning Effort",
        comment: "Accessibility label of the pop-up button that chooses how much the agent's model reasons"
    )
    static let effortFixed = String(
        localized: "The reasoning effort can't be changed during this session.",
        comment: "Tooltip of the disabled reasoning effort pop-up button in the agent panel"
    )
    static let modeFixed = String(
        localized: "The permission mode can't be changed now.",
        comment: "Tooltip of the disabled permission mode pop-up button in the agent panel"
    )
    static let modeChangeFailed = String(localized: "Couldn't change the permission mode.", comment: "Shown in the agent panel when switching the permission mode fails")
    static let modelChangeFailed = String(localized: "Couldn't change the model.", comment: "Shown in the agent panel when switching the model fails")

    /// 権限モードの表示名。知っている Claude Code のモードは訳し、知らないものは CLI の名前か ID
    static func modeName(_ id: AgentModeID, name: String?) -> String {
        switch id.rawValue {
        case "default": String(localized: "Ask for Permission", comment: "Agent permission mode that asks before each tool that needs permission (Claude Code's default)")
        case "acceptEdits": String(localized: "Accept Edits", comment: "Agent permission mode that allows file edits without asking")
        case "plan": String(localized: "Plan Mode", comment: "Agent permission mode that only plans and doesn't change files")
        case "auto": String(localized: "Auto", comment: "Agent permission mode that decides permissions automatically without asking")
        case "dontAsk": String(localized: "Don't Ask", comment: "Agent permission mode that denies anything not allowed beforehand instead of asking")
        case "bypassPermissions": String(localized: "Bypass Permissions", comment: "Agent permission mode that skips all permission checks")
        default: name ?? id.rawValue
        }
    }

    static func skipModeTitle(_ mode: String) -> String {
        String(
            localized: "Switch to “\(mode)”?",
            comment: "Title of the warning before switching to an agent permission mode that skips permission prompts. The argument is the mode name"
        )
    }
    static let skipModeMessage = String(
        localized: "In this mode, the agent edits files and runs commands without asking you first. Use it only in a folder you trust and whose changes you can undo.",
        comment: "Message of the warning before switching to an agent permission mode that skips permission prompts"
    )
    /// 権限モード、モデル、推論の強さの今の値が分からないとき（CLI の既定）
    static let defaultChoice = String(
        localized: "Default", comment: "Item of the agent's permission mode, model, or reasoning effort pop-up button when the current value is the CLI's default and unknown"
    )
    static let skipModeConfirm = String(localized: "Switch", comment: "Button of the warning that switches to an agent permission mode that skips permission prompts")

    // MARK: - 編集の提案（T68。AG-07）

    static let showDiff = String(localized: "Show Diff", comment: "Button that shows a diff: computes a large file's diff in a diff tab, or opens the agent's proposed file edit in a diff tab")
    static let approve = String(localized: "Approve", comment: "Button that approves the agent's proposed file edit")
    static let editAndApprove = String(
        localized: "Edit and Approve…", comment: "Button that opens an editor to change the agent's proposed file edit before approving it"
    )
    static let reviseTitle = String(localized: "Edit the proposed change", comment: "Title of the sheet that edits the agent's proposed file edit before approving it")

    /// 「編集して承認…」のシートの説明。Write は全文、Edit は置換の後の文字列を直す
    static func reviseMessage(name: String, isWholeFile: Bool) -> String {
        isWholeFile
            ? String(
                localized: "Edit the contents the agent writes to “\(name)”, then approve.",
                comment: "Message of the sheet that edits the agent's proposed file contents. The argument is a file name"
            )
            : String(
                localized: "Edit the text that replaces the original in “\(name)”, then approve.",
                comment: "Message of the sheet that edits the replacement text of the agent's proposed edit. The argument is a file name"
            )
    }
}
