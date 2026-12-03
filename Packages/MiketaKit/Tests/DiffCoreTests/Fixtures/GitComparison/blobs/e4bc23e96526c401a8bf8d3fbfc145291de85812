import AppKit

/// エディタの代わりに出す案内（設計書 8.1）。バイナリ（仕様 ED-06）、読めないテキスト（計画 8.3 の G1 の暫定）、
/// 開けなかったときに使う。中身は `DocumentPresentation` が決める。
///
/// ファイルのアイコン、見出し、説明と、ファイルに対する操作（「クイックルック」「デフォルトのアプリで開く」）を
/// 中央に縦に並べる。クイックルックのパネルは応答者の連鎖から制御する相手を探すので、このビューは最初の応答者になれる。
final class FileNoticeView: NSView {
    static let quickLookButtonIdentifier = "file-notice-quick-look"
    static let openWithDefaultAppButtonIdentifier = "file-notice-open-with-default-app"

    let notice: FileNotice
    let iconView: NSImageView
    let titleField: NSTextField
    let messageField: NSTextField
    /// 「クイックルック」。ファイルに対する操作を出さない案内では nil
    let quickLookButton: NSButton?
    /// 「デフォルトのアプリで開く」。ファイルに対する操作を出さない案内では nil
    let openWithDefaultAppButton: NSButton?

    private let onQuickLook: @MainActor () -> Void
    private let onOpenWithDefaultApp: @MainActor () -> Void

    init(
        notice: FileNotice,
        icon: NSImage,
        onQuickLook: @escaping @MainActor () -> Void,
        onOpenWithDefaultApp: @escaping @MainActor () -> Void
    ) {
        self.notice = notice
        self.onQuickLook = onQuickLook
        self.onOpenWithDefaultApp = onOpenWithDefaultApp
        iconView = NSImageView(image: icon)
        titleField = NSTextField(wrappingLabelWithString: notice.title)
        messageField = NSTextField(wrappingLabelWithString: notice.message)
        if notice.offersFileActions {
            quickLookButton = NSButton(title: FileCommandTitles.quickLook, target: nil, action: nil)
            openWithDefaultAppButton = NSButton(
                title: String(localized: "Open with Default App", comment: "Button shown for a file that can't be shown in the editor. Opens the file in the app that macOS uses for its type"),
                target: nil, action: nil
            )
        } else {
            quickLookButton = nil
            openWithDefaultAppButton = nil
        }
        super.init(frame: .zero)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 64),
            iconView.heightAnchor.constraint(equalToConstant: 64),
        ])

        titleField.font = .preferredFont(forTextStyle: .title3)
        titleField.textColor = .labelColor
        titleField.alignment = .center
        titleField.isSelectable = true
        messageField.font = .preferredFont(forTextStyle: .body)
        messageField.textColor = .secondaryLabelColor
        messageField.alignment = .center
        messageField.isSelectable = true
        for field in [titleField, messageField] {
            field.preferredMaxLayoutWidth = 420
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        var views: [NSView] = [iconView, titleField, messageField]
        if let quickLookButton, let openWithDefaultAppButton {
            quickLookButton.target = self
            quickLookButton.action = #selector(quickLook(_:))
            quickLookButton.setAccessibilityIdentifier(Self.quickLookButtonIdentifier)
            openWithDefaultAppButton.target = self
            openWithDefaultAppButton.action = #selector(openWithDefaultApp(_:))
            openWithDefaultAppButton.setAccessibilityIdentifier(Self.openWithDefaultAppButtonIdentifier)
            let buttons = NSStackView(views: [quickLookButton, openWithDefaultAppButton])
            buttons.orientation = .horizontal
            buttons.spacing = 12
            views.append(buttons)
        }

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(12, after: iconView)
        stack.setCustomSpacing(16, after: messageField)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -20),
        ])

        // VoiceOver では案内を 1 つのグループとして見出しから読み、ボタンを順にたどる
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(notice.title)
        setAccessibilityHelp(notice.message)
        setAccessibilityIdentifier(notice.kind.accessibilityIdentifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// クイックルックのパネルを制御するために、最初の応答者になれる
    override var acceptsFirstResponder: Bool { true }

    override var isFlipped: Bool { true }

    @objc private func quickLook(_ sender: Any?) {
        onQuickLook()
    }

    @objc private func openWithDefaultApp(_ sender: Any?) {
        onOpenWithDefaultApp()
    }

    /// Space でクイックルックを開閉する（Finder と同じ）。ファイルに対する操作を出す案内のときだけ
    override func keyDown(with event: NSEvent) {
        if quickLookButton != nil, event.charactersIgnoringModifiers == " ",
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            onQuickLook()
            return
        }
        super.keyDown(with: event)
    }
}

/// 読み込み中の表示（設計書 8.1）。0.3 秒たっても読み終わらなければ回る印を出す（速い読み込みでちらつかせない）
///
/// 待ちは注入できる（`Sleep`）。テストは手で進める待ちを渡し、実時間に依存せずに確かめる。
final class DocumentLoadingView: NSView {
    static let accessibilityIdentifierValue = "document-loading"
    /// 印を出すまでの時間の既定値
    static let defaultDelay: Duration = .milliseconds(300)

    /// 指定した時間だけ待つ。待ちを止めたら（Task のキャンセル）投げてよい
    typealias Sleep = @MainActor (Duration) async throws -> Void
    /// 実時間で待つ
    static let taskSleep: Sleep = { duration in
        try await Task.sleep(for: duration)
    }

    let indicator = NSProgressIndicator()
    private var revealTask: Task<Void, Never>?

    init(delay: Duration = DocumentLoadingView.defaultDelay, sleep: @escaping Sleep = DocumentLoadingView.taskSleep) {
        super.init(frame: .zero)
        indicator.style = .spinning
        indicator.controlSize = .regular
        indicator.isDisplayedWhenStopped = false
        indicator.isHidden = true
        indicator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(indicator)
        NSLayoutConstraint.activate([
            indicator.centerXAnchor.constraint(equalTo: centerXAnchor),
            indicator.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Loading…", comment: "Accessibility label of the view shown in a tab while the file is being read"))
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
        revealTask = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            // 待ちの間に止めた（読み終えた）なら出さない
            guard !Task.isCancelled else { return }
            self?.revealIndicator()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        revealTask?.cancel()
    }

    /// 印を出しているか
    var isShowingIndicator: Bool {
        !indicator.isHidden
    }

    /// 印を出す待ちを止める（読み終えて、この表示を外すとき）
    func cancelReveal() {
        revealTask?.cancel()
    }

    /// 印を出すかどうかが決まるまで待つ（テスト用。待ちが終わるか止まった後に返る）
    func waitForReveal() async {
        await revealTask?.value
    }

    private func revealIndicator() {
        indicator.isHidden = false
        indicator.startAnimation(nil)
    }
}
