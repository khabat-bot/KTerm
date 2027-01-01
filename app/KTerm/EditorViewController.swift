import UIKit

// Simple full-screen text editor for files inside Documents.
// Used by the `edit <file>` and `nano <file>` commands.
final class EditorViewController: UIViewController, UITextViewDelegate {
    private let fileURL: URL
    private var savedText: String
    var onFinish: ((String?) -> Void)?

    private let topBar = UIView()
    private let titleLabel = UILabel()
    private let positionLabel = UILabel()
    private let statusLabel = UILabel()
    private let saveButton = UIButton(type: .system)
    private let quitButton = UIButton(type: .system)
    private let textView = UITextView()

    private let background = UIColor(red: 0.04, green: 0.055, blue: 0.065, alpha: 1)
    private let barBackground = UIColor(red: 0.07, green: 0.09, blue: 0.105, alpha: 1)
    private let outputColor = UIColor(red: 0.84, green: 0.93, blue: 0.86, alpha: 1)
    private let accent = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 1)
    private var statusWorkItem: DispatchWorkItem?

    init(fileURL: URL, initialText: String) {
        self.fileURL = fileURL
        self.savedText = initialText
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = background
        buildViews()
        buildLayout()
        textView.text = savedText
        textView.delegate = self
        updateTitle()
        updatePosition()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        textView.becomeFirstResponder()
        setCursor(0)
    }

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let save = UIKeyCommand(title: "Save", action: #selector(ctrlS), input: "s", modifierFlags: .control)
        let quit = UIKeyCommand(title: "Quit", action: #selector(ctrlX), input: "x", modifierFlags: .control)
        let escape = UIKeyCommand(title: "Quit", action: #selector(escPressed), input: UIKeyCommand.inputEscape, modifierFlags: [])
        return [save, quit, escape]
    }

    // MARK: - Setup

    private func buildViews() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.backgroundColor = barBackground
        view.addSubview(topBar)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingMiddle
        topBar.addSubview(titleLabel)

        positionLabel.translatesAutoresizingMaskIntoConstraints = false
        positionLabel.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        positionLabel.textColor = accent
        topBar.addSubview(positionLabel)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        statusLabel.textColor = accent
        statusLabel.textAlignment = .right
        statusLabel.isHidden = true
        topBar.addSubview(statusLabel)

        for button in [saveButton, quitButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .semibold)
            button.setTitleColor(.white, for: .normal)
            button.backgroundColor = UIColor.white.withAlphaComponent(0.10)
            button.layer.cornerRadius = 6
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            topBar.addSubview(button)
        }
        saveButton.setTitle("Save", for: .normal)
        saveButton.accessibilityLabel = "Save file"
        saveButton.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        quitButton.setTitle("Quit", for: .normal)
        quitButton.accessibilityLabel = "Quit editor"
        quitButton.addTarget(self, action: #selector(quitTapped), for: .touchUpInside)

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .clear
        textView.textColor = outputColor
        textView.tintColor = accent
        textView.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.keyboardDismissMode = .interactive
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.keyboardType = .asciiCapable
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        textView.textContainer.lineFragmentPadding = 0
        textView.inputAccessoryView = makeKeyBar()
        view.addSubview(textView)
    }

    private func buildLayout() {
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: safe.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 52),

            titleLabel.topAnchor.constraint(equalTo: topBar.topAnchor, constant: 7),
            titleLabel.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusLabel.leadingAnchor, constant: -8),

            positionLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            positionLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            positionLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusLabel.leadingAnchor, constant: -8),

            quitButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -10),
            quitButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            quitButton.widthAnchor.constraint(equalToConstant: 56),
            quitButton.heightAnchor.constraint(equalToConstant: 34),

            saveButton.trailingAnchor.constraint(equalTo: quitButton.leadingAnchor, constant: -8),
            saveButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            saveButton.widthAnchor.constraint(equalToConstant: 56),
            saveButton.heightAnchor.constraint(equalToConstant: 34),

            statusLabel.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -8),
            statusLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8),

            textView.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }

    private func makeKeyButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle(title, for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .semibold)
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.7
        button.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        button.layer.cornerRadius = 6
        button.heightAnchor.constraint(equalToConstant: 34).isActive = true
        let width = max(36, CGFloat(title.count) * 10 + 16)
        button.widthAnchor.constraint(equalToConstant: width).isActive = true
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func makeKeyBar() -> UIView {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 46))
        scroll.backgroundColor = barBackground
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.autoresizingMask = [.flexibleWidth]

        let border = UIView()
        border.translatesAutoresizingMaskIntoConstraints = false
        border.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        scroll.addSubview(border)

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        scroll.addSubview(stack)

        let keys: [(String, () -> Void)] = [
            ("Tab", { [weak self] in self?.insertText("\t") }),
            ("←", { [weak self] in self?.moveCursor(-1) }),
            ("→", { [weak self] in self?.moveCursor(1) }),
            ("↑", { [weak self] in self?.moveVertical(-1) }),
            ("↓", { [weak self] in self?.moveVertical(1) }),
            ("↵", { [weak self] in self?.insertText("\n") }),
            ("⌫", { [weak self] in self?.deleteBackward() }),
            ("Del", { [weak self] in self?.deleteForward() }),
            ("#", { [weak self] in self?.insertText("#") }),
            ("{", { [weak self] in self?.insertText("{") }),
            ("}", { [weak self] in self?.insertText("}") }),
            ("(", { [weak self] in self?.insertText("(") }),
            (")", { [weak self] in self?.insertText(")") }),
            (";", { [weak self] in self?.insertText(";") }),
            ("\"", { [weak self] in self?.insertText("\"") }),
            ("'", { [weak self] in self?.insertText("'") }),
            ("\\", { [weak self] in self?.insertText("\\") }),
            ("<", { [weak self] in self?.insertText("<") }),
            (">", { [weak self] in self?.insertText(">") }),
            ("Ctrl-S", { [weak self] in _ = self?.saveFile() }),
            ("Ctrl-X", { [weak self] in self?.requestQuit() }),
            ("Esc", { [weak self] in self?.requestQuit() }),
        ]
        for (title, action) in keys {
            stack.addArrangedSubview(makeKeyButton(title, action: action))
        }

        NSLayoutConstraint.activate([
            border.topAnchor.constraint(equalTo: scroll.topAnchor),
            border.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            border.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            border.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),

            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
            stack.heightAnchor.constraint(equalToConstant: 34),
            scroll.contentLayoutGuide.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        return scroll
    }

    // MARK: - Cursor and text operations

    private func insertText(_ text: String) {
        textView.insertText(text)
        updatePosition()
    }

    private func cursorOffset() -> Int {
        guard let range = textView.selectedTextRange else { return 0 }
        return textView.offset(from: textView.beginningOfDocument, to: range.end)
    }

    private func setCursor(_ offset: Int) {
        let length = (textView.text as NSString).length
        let clamped = max(0, min(offset, length))
        guard let position = textView.position(from: textView.beginningOfDocument, offset: clamped) else { return }
        if let range = textView.textRange(from: position, to: position) {
            textView.selectedTextRange = range
        }
        updatePosition()
    }

    private func moveCursor(_ delta: Int) {
        setCursor(cursorOffset() + delta)
    }

    private func moveVertical(_ direction: Int) {
        let ns = textView.text as NSString
        let length = ns.length
        let offset = max(0, min(cursorOffset(), length))
        var lineStart = offset
        while lineStart > 0 && ns.character(at: lineStart - 1) != 10 {
            lineStart -= 1
        }
        let column = offset - lineStart
        if direction < 0 {
            guard lineStart > 0 else {
                setCursor(0)
                return
            }
            let previousLineEnd = lineStart - 1
            var previousStart = previousLineEnd
            while previousStart > 0 && ns.character(at: previousStart - 1) != 10 {
                previousStart -= 1
            }
            setCursor(previousStart + min(column, previousLineEnd - previousStart))
        } else {
            var lineEnd = offset
            while lineEnd < length && ns.character(at: lineEnd) != 10 {
                lineEnd += 1
            }
            guard lineEnd < length else { return }
            let nextStart = lineEnd + 1
            var nextEnd = nextStart
            while nextEnd < length && ns.character(at: nextEnd) != 10 {
                nextEnd += 1
            }
            setCursor(nextStart + min(column, nextEnd - nextStart))
        }
    }

    private func deleteBackward() {
        textView.deleteBackward()
        updatePosition()
    }

    private func deleteForward() {
        guard let selected = textView.selectedTextRange else { return }
        if !selected.isEmpty {
            textView.replace(selected, withText: "")
            updatePosition()
            return
        }
        guard let end = textView.position(from: selected.start, offset: 1),
              let range = textView.textRange(from: selected.start, to: end) else {
            return
        }
        textView.replace(range, withText: "")
        updatePosition()
    }

    private func updatePosition() {
        let ns = textView.text as NSString
        let offset = max(0, min(cursorOffset(), ns.length))
        var line = 1
        var lineStart = 0
        if offset > 0 {
            for index in 0..<offset {
                if ns.character(at: index) == 10 {
                    line += 1
                    lineStart = index + 1
                }
            }
        }
        let column = offset - lineStart + 1
        positionLabel.text = "Ln \(line), Col \(column)"
    }

    private var isDirty: Bool {
        (textView.text ?? "") != savedText
    }

    private func updateTitle() {
        let name = fileURL.lastPathComponent
        titleLabel.text = isDirty ? "\(name) *" : name
    }

    private func showStatus(_ message: String) {
        statusWorkItem?.cancel()
        statusLabel.text = message
        statusLabel.isHidden = false
        let item = DispatchWorkItem { [weak self] in
            self?.statusLabel.isHidden = true
        }
        statusWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    // MARK: - Save and quit

    @objc private func saveTapped() {
        _ = saveFile()
    }

    @objc private func quitTapped() {
        requestQuit()
    }

    @objc private func ctrlS() {
        _ = saveFile()
    }

    @objc private func ctrlX() {
        requestQuit()
    }

    @objc private func escPressed() {
        requestQuit()
    }

    @discardableResult
    private func saveFile() -> Bool {
        let text = textView.text ?? ""
        do {
            try Data(text.utf8).write(to: fileURL, options: .atomic)
            savedText = text
            updateTitle()
            showStatus("Saved")
            return true
        } catch {
            showAlert(title: "Could not save", message: error.localizedDescription)
            return false
        }
    }

    private func requestQuit() {
        if !isDirty {
            closeEditor(message: nil)
            return
        }
        let name = fileURL.lastPathComponent
        let alert = UIAlertController(
            title: "Unsaved changes",
            message: "Save changes to \(name) before quitting?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self] _ in
            guard let self = self else { return }
            if self.saveFile() {
                self.closeEditor(message: "Saved \(name)")
            }
        })
        alert.addAction(UIAlertAction(title: "Discard", style: .destructive) { [weak self] _ in
            self?.closeEditor(message: "Closed without saving \(name)")
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        present(alert, animated: true)
    }

    private func showAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func closeEditor(message: String?) {
        let callback = onFinish
        onFinish = nil
        dismiss(animated: true) {
            callback?(message)
        }
    }

    // MARK: - UITextViewDelegate

    func textViewDidChange(_ textView: UITextView) {
        updateTitle()
        updatePosition()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        updatePosition()
    }

    // MARK: - Presentation

    static func present(fileURL: URL, initialText: String, onFinish: @escaping (String?) -> Void) {
        DispatchQueue.main.async {
            guard let top = topViewController() else {
                onFinish("edit: could not open the editor.")
                return
            }
            let editor = EditorViewController(fileURL: fileURL, initialText: initialText)
            editor.onFinish = onFinish
            top.present(editor, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else {
            return nil
        }
        var top = window.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
