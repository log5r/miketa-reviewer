import AppKit
import SwiftUI

/// ウェルカムウィンドウの中身（WS-04）。Xcode のウェルカムウィンドウに倣い、左にアプリの名前と「フォルダを開く…」、
/// 右に最近のフォルダの一覧を置く。フォルダのドロップは、外側の `FolderDropView` が受ける。
///
/// キーボード: 一覧に初めからフォーカスがあり、矢印で選び、Return（またはダブルクリック）で開く。
/// Tab で「フォルダを開く…」に移る（フルキーボードアクセスがオンのとき）。
struct WelcomeView: View {
    @Bindable var model: WelcomeModel
    let appName: String
    let versionText: String?

    @FocusState private var isListFocused: Bool

    /// UI テストで使う識別子（NFR-09）
    enum Identifier {
        static let openFolderButton = "welcome-open-folder"
        static let recentFolderList = "welcome-recent-folders"
        static let recentFolderRow = "welcome-recent-folder"
        static let noRecentFolders = "welcome-no-recent-folders"
    }

    /// 左と右の幅、全体の高さ
    static let introductionWidth: CGFloat = 400
    static let recentFoldersWidth: CGFloat = 300
    static let width = introductionWidth + recentFoldersWidth
    static let height: CGFloat = 400

    var body: some View {
        HStack(spacing: 0) {
            introduction
                .frame(width: Self.introductionWidth)
            recentFolders
                .frame(width: Self.recentFoldersWidth)
        }
        .frame(height: Self.height)
        .overlay {
            if model.isDropTargeted {
                // ドロップできることを示す枠（フォルダのときだけ出る）
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - 左: アプリの名前と操作

    private var introduction: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 32)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 128, height: 128)
                .accessibilityHidden(true)
            Text(appName)
                .font(.system(size: 36))
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)
            if let versionText {
                Text(versionText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            Spacer(minLength: 24)
            Button {
                model.chooseFolder()
            } label: {
                Label(WelcomeStrings.openFolder, systemImage: "folder")
                    .frame(minWidth: 200)
            }
            .controlSize(.large)
            .accessibilityIdentifier(Identifier.openFolderButton)
            Text(WelcomeStrings.dropHint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 10)
            Spacer(minLength: 32)
        }
        .padding(.horizontal, 32)
        .frame(maxHeight: .infinity)
    }

    // MARK: - 右: 最近のフォルダ

    @ViewBuilder
    private var recentFolders: some View {
        if model.recentFolders.isEmpty {
            Text(WelcomeStrings.noRecentFolders)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background.secondary)
                .accessibilityIdentifier(Identifier.noRecentFolders)
        } else {
            List(selection: $model.selection) {
                ForEach(model.recentFolders) { item in
                    RecentFolderRow(item: item)
                        .tag(item.id)
                }
            }
            .listStyle(.sidebar)
            // ダブルクリックと Return で開く。項目のコンテキストメニューは出さない
            .contextMenu(forSelectionType: RecentFolderItem.ID.self) { _ in
                EmptyView()
            } primaryAction: { ids in
                if let id = ids.first {
                    model.openRecentFolder(id: id)
                }
            }
            .focused($isListFocused)
            .accessibilityLabel(WelcomeStrings.recentFolders)
            .accessibilityIdentifier(Identifier.recentFolderList)
            .task {
                // ウィンドウが初めのフォーカスを決めた後に移す。`onAppear` で移すと、その後でウィンドウが
                // 初めのフォーカスを「フォルダを開く…」に置き直す（macOS 27.0.1 の UI テストで見つけた。`defaultFocus` でも直らない）
                await Task.yield()
                isListFocused = true
            }
        }
    }
}

/// 最近のフォルダの 1 行。アイコン、名前、パス
private struct RecentFolderRow: View {
    let item: RecentFolderItem

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: item.icon(size: 32))
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(item.abbreviatedPath)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 3)
        .help(item.abbreviatedPath)
        // VoiceOver は名前を読み、値としてパスを読む
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
        .accessibilityValue(item.abbreviatedPath)
        .accessibilityIdentifier(WelcomeView.Identifier.recentFolderRow)
    }
}

/// ウェルカムウィンドウの文字列（NFR-10）
enum WelcomeStrings {
    static var openFolder: String {
        String(localized: "Open Folder…", comment: "Button in the welcome window that shows the panel to choose a folder")
    }

    static var dropHint: String {
        String(localized: "You can also drag a folder here to open it.", comment: "Hint below the Open Folder button in the welcome window")
    }

    static var noRecentFolders: String {
        String(localized: "No Recent Folders", comment: "Shown in the welcome window when there are no recent folders")
    }

    static var recentFolders: String {
        String(localized: "Recent Folders", comment: "Accessibility label of the recent folders list in the welcome window")
    }

    /// ウィンドウのタイトルとウィンドウメニューの項目
    static func windowTitle(appName: String) -> String {
        String(localized: "Welcome to \(appName)", comment: "Title of the welcome window and the Window menu item that shows it. The argument is the app name")
    }

    /// バージョンの表示。`version` がなければ nil、`build` がなければバージョンだけ
    static func versionText(version: String?, build: String?) -> String? {
        guard let version, !version.isEmpty else { return nil }
        guard let build, !build.isEmpty else {
            return String(localized: "Version \(version)", comment: "Version shown in the welcome window. The argument is the version")
        }
        return String(localized: "Version \(version) (\(build))", comment: "Version shown in the welcome window. The arguments are the version and the build number")
    }
}
