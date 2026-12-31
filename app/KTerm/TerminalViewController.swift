import UIKit

// Full-screen console built with UIKit so the keyboard, rotation, and scrolling
// behave reliably on every screen size.
final class TerminalViewController: UIViewController, UITextViewDelegate, UIScrollViewDelegate {
    private let model = ConsoleModel()

    private let textView = UITextView()
    private let inputBar = UIView()
    private let topBorder = UIView()
    private let promptLabel = UILabel()
    private let commandInput = UITextView()
    private let inputPlaceholder = UILabel()
    private let sendButton = UIButton(type: .system)
    private var inputHeightConstraint: NSLayoutConstraint?

    private let outputFont = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
    private let inputFont = UIFont.monospacedSystemFont(ofSize: 17, weight: .regular)
    private let promptFont = UIFont.monospacedSystemFont(ofSize: 17, weight: .bold)

    private let background = UIColor(red: 0.04, green: 0.055, blue: 0.065, alpha: 1)
    private let barBackground = UIColor(red: 0.07, green: 0.09, blue: 0.105, alpha: 1)
    private let outputColor = UIColor(red: 0.84, green: 0.93, blue: 0.86, alpha: 1)
    private let accent = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 1)

    private var outputText = ""
    private let maxOutputChars = 1_500_000
    private var stickToBottom = true
    private var scrollScheduled = false

    private let historyKey = "KTerm.commandHistory.v1"
    private let maxHistoryCount = 200
    private var commandHistory: [String] = []
    private var historyIndex: Int?
    private var historyDraft = ""

    private let commandNames = [
        "cat", "cd", "cert", "clear", "cp", "echo", "help", "host",
        "ls", "mkdir", "mv", "nslookup", "ping", "pwd", "rm", "run", "touch"
    ]

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = background
        loadHistory()
        buildViews()
        buildLayout()

        model.onAppend = { [weak self] text in
            self?.appendOutput(text)
        }
        model.onClear = { [weak self] in
            self?.clearOutput()
        }
        model.onRunningChange = { [weak self] running in
            self?.setRunning(running)
        }
        model.onPromptChange = { [weak self] in
            self?.refreshPrompt()
        }
        model.start()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        commandInput.becomeFirstResponder()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if stickToBottom {
            scrollToBottom(animated: false)
        }
    }

    // MARK: - Setup

    private func buildViews() {
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.showsVerticalScrollIndicator = true
        textView.indicatorStyle = .white
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.font = outputFont
        textView.textColor = outputColor
        textView.text = ""
        textView.delegate = self
        view.addSubview(textView)

        inputBar.translatesAutoresizingMaskIntoConstraints = false
        inputBar.backgroundColor = barBackground
        view.addSubview(inputBar)

        topBorder.translatesAutoresizingMaskIntoConstraints = false
        topBorder.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        inputBar.addSubview(topBorder)

        promptLabel.translatesAutoresizingMaskIntoConstraints = false
        promptLabel.font = promptFont
        promptLabel.textColor = accent
        promptLabel.text = model.promptText
        promptLabel.setContentHuggingPriority(.required, for: .horizontal)
        promptLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        inputBar.addSubview(promptLabel)

        inputPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        inputPlaceholder.font = inputFont
        inputPlaceholder.textColor = UIColor.white.withAlphaComponent(0.32)
        inputPlaceholder.text = model.placeholderText
        inputPlaceholder.isUserInteractionEnabled = false
        inputPlaceholder.lineBreakMode = .byTruncatingTail
        inputBar.addSubview(inputPlaceholder)

        commandInput.translatesAutoresizingMaskIntoConstraints = false
        commandInput.font = inputFont
        commandInput.textColor = .white
        commandInput.tintColor = accent
        commandInput.backgroundColor = .clear
        commandInput.isEditable = true
        commandInput.isSelectable = true
        commandInput.isScrollEnabled = false
        commandInput.showsVerticalScrollIndicator = false
        commandInput.alwaysBounceVertical = false
        commandInput.textContainerInset = UIEdgeInsets(top: 5, left: 0, bottom: 5, right: 0)
        commandInput.textContainer.lineFragmentPadding = 0
        commandInput.textContainer.widthTracksTextView = true
        commandInput.autocapitalizationType = .none
        commandInput.autocorrectionType = .no
        commandInput.spellCheckingType = .no
        commandInput.smartQuotesType = .no
        commandInput.smartDashesType = .no
        commandInput.smartInsertDeleteType = .no
        commandInput.keyboardType = .asciiCapable
        commandInput.returnKeyType = .send
        commandInput.delegate = self
        commandInput.inputAccessoryView = makeAccessoryBar()
        commandInput.text = ""
        inputBar.addSubview(commandInput)

        sendButton.translatesAutoresizingMaskIntoConstraints = false
        let symbol = UIImage(systemName: "arrow.up.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 28, weight: .regular))
        sendButton.setImage(symbol, for: .normal)
        sendButton.tintColor = accent
        sendButton.accessibilityLabel = "Send"
        sendButton.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        sendButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        inputBar.addSubview(sendButton)
    }

    private func makeAccessoryBar() -> UIView {
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 46))
        bar.backgroundColor = barBackground
        bar.autoresizingMask = [.flexibleWidth]

        let border = UIView()
        border.translatesAutoresizingMaskIntoConstraints = false
        border.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        bar.addSubview(border)

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 6
        stack.distribution = .fillEqually
        bar.addSubview(stack)

        let keys: [(String, Selector, String)] = [
            ("Esc", #selector(escTapped), "Escape"),
            ("Tab", #selector(tabTapped), "Tab complete"),
            ("Ctrl-C", #selector(ctrlCTapped), "Control C"),
            ("↑", #selector(historyUpTapped), "Previous command"),
            ("↓", #selector(historyDownTapped), "Next command"),
        ]
        for (title, action, label) in keys {
            let button = UIButton(type: .system)
            button.setTitle(title, for: .normal)
            button.setTitleColor(.white, for: .normal)
            button.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .semibold)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.7
            button.backgroundColor = UIColor.white.withAlphaComponent(0.08)
            button.layer.cornerRadius = 6
            button.accessibilityLabel = label
            button.addTarget(self, action: action, for: .touchUpInside)
            button.heightAnchor.constraint(equalToConstant: 34).isActive = true
            stack.addArrangedSubview(button)
        }

        NSLayoutConstraint.activate([
            border.topAnchor.constraint(equalTo: bar.topAnchor),
            border.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            border.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            border.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
        ])
        return bar
    }

    private func buildLayout() {
        let safe = view.safeAreaLayoutGuide
        let heightConstraint = commandInput.heightAnchor.constraint(equalToConstant: 34)
        inputHeightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: safe.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: inputBar.topAnchor),

            inputBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            inputBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            inputBar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),

            topBorder.topAnchor.constraint(equalTo: inputBar.topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: inputBar.leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: inputBar.trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),

            promptLabel.leadingAnchor.constraint(equalTo: inputBar.leadingAnchor, constant: 14),
            promptLabel.topAnchor.constraint(equalTo: inputBar.topAnchor, constant: 13),

            commandInput.topAnchor.constraint(equalTo: inputBar.topAnchor, constant: 8),
            commandInput.leadingAnchor.constraint(equalTo: promptLabel.trailingAnchor, constant: 8),
            commandInput.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
            commandInput.bottomAnchor.constraint(equalTo: inputBar.bottomAnchor, constant: -8),
            heightConstraint,

            inputPlaceholder.leadingAnchor.constraint(equalTo: commandInput.leadingAnchor),
            inputPlaceholder.trailingAnchor.constraint(equalTo: commandInput.trailingAnchor),
            inputPlaceholder.topAnchor.constraint(equalTo: commandInput.topAnchor, constant: 5),

            sendButton.trailingAnchor.constraint(equalTo: inputBar.trailingAnchor, constant: -12),
            sendButton.topAnchor.constraint(equalTo: inputBar.topAnchor, constant: 7),
            sendButton.widthAnchor.constraint(equalToConstant: 36),
            sendButton.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    private func updateInputHeight() {
        guard let heightConstraint = inputHeightConstraint else { return }
        let width = commandInput.bounds.width
        guard width > 0 else { return }
        let fitting = commandInput.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        let newHeight = min(max(34, fitting.height.rounded(.up)), 96)
        commandInput.isScrollEnabled = fitting.height > 96
        if abs(heightConstraint.constant - newHeight) > 0.5 {
            heightConstraint.constant = newHeight
        }
    }

    // MARK: - History

    private func loadHistory() {
        if let saved = UserDefaults.standard.stringArray(forKey: historyKey) {
            commandHistory = Array(saved.suffix(maxHistoryCount))
        }
    }

    private func saveHistory() {
        UserDefaults.standard.set(commandHistory, forKey: historyKey)
    }

    private func addHistory(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if commandHistory.last != trimmed {
            commandHistory.append(trimmed)
            if commandHistory.count > maxHistoryCount {
                commandHistory.removeFirst(commandHistory.count - maxHistoryCount)
            }
            saveHistory()
        }
        resetHistoryPosition()
    }

    private func resetHistoryPosition() {
        historyIndex = nil
        historyDraft = ""
    }

    @objc private func historyUpTapped() {
        guard !commandHistory.isEmpty else { return }
        if let index = historyIndex {
            if index > 0 {
                let newIndex = index - 1
                historyIndex = newIndex
                setInputText(commandHistory[newIndex])
            }
        } else {
            historyDraft = commandInput.text ?? ""
            let newIndex = commandHistory.count - 1
            historyIndex = newIndex
            setInputText(commandHistory[newIndex])
        }
    }

    @objc private func historyDownTapped() {
        guard let index = historyIndex else { return }
        if index < commandHistory.count - 1 {
            let newIndex = index + 1
            historyIndex = newIndex
            setInputText(commandHistory[newIndex])
        } else {
            historyIndex = nil
            setInputText(historyDraft)
            historyDraft = ""
        }
    }

    // MARK: - Input

    @objc private func sendTapped() {
        send()
    }

    private func send() {
        guard commandInput.markedTextRange == nil else { return }
        let line = commandInput.text ?? ""
        commandInput.text = ""
        resetHistoryPosition()
        inputPlaceholder.isHidden = false
        updateInputHeight()
        if line.contains("\u{3}") {
            model.interrupt()
            return
        }
        if !model.isBusy {
            addHistory(line)
        }
        model.submit(line)
        if !commandInput.isFirstResponder {
            commandInput.becomeFirstResponder()
        }
    }

    @objc private func ctrlCTapped() {
        clearInputLine()
        model.interrupt()
    }

    @objc private func escTapped() {
        if model.isProgramRunning {
            model.sendEscape()
        } else {
            clearInputLine()
        }
    }

    private func clearInputLine() {
        commandInput.text = ""
        resetHistoryPosition()
        inputPlaceholder.isHidden = false
        updateInputHeight()
        if !commandInput.isFirstResponder {
            commandInput.becomeFirstResponder()
        }
    }

    private func setInputText(_ text: String) {
        commandInput.text = text
        let end = commandInput.endOfDocument
        commandInput.selectedTextRange = commandInput.textRange(from: end, to: end)
        inputPlaceholder.isHidden = !text.isEmpty
        updateInputHeight()
    }

    // MARK: - Completion

    private struct CompletionContext {
        let rawStart: String.Index
        let prefix: String
        let quote: Character?
        let isFirstWord: Bool
    }

    @objc private func tabTapped() {
        guard commandInput.markedTextRange == nil else { return }
        if let selected = commandInput.selectedTextRange {
            if selected.start != commandInput.endOfDocument || selected.end != commandInput.endOfDocument {
                return
            }
        }
        let text = commandInput.text ?? ""
        let context = completionContext(for: text)
        if context.isFirstWord {
            let typed = context.prefix.lowercased()
            let matches = commandNames.filter { $0.hasPrefix(typed) }.sorted()
            guard !matches.isEmpty else { return }
            if matches.count == 1 {
                replaceToken(in: text, from: context.rawStart, with: matches[0] + " ")
            } else if let common = longestCommonPrefix(matches), common.count > context.prefix.count {
                replaceToken(in: text, from: context.rawStart, with: common)
            } else {
                model.showSystemLine(matches.joined(separator: "  "))
            }
            return
        }

        let matches = model.completionCandidates(for: context.prefix)
        guard !matches.isEmpty else { return }
        if matches.count == 1 {
            let value = matches[0]
            let isFolder = value.hasSuffix("/")
            let token = formatCompletion(value, wasQuoted: context.quote != nil, addSpace: !isFolder)
            replaceToken(in: text, from: context.rawStart, with: token)
            return
        }
        if let common = longestCommonPrefix(matches), common.count > context.prefix.count {
            let token = formatCompletion(common, wasQuoted: context.quote != nil, addSpace: false)
            replaceToken(in: text, from: context.rawStart, with: token)
        } else {
            model.showSystemLine(matches.joined(separator: "  "))
        }
    }

    private func completionContext(for text: String) -> CompletionContext {
        var i = text.startIndex
        var tokenStart: String.Index?
        var tokenContent = ""
        var tokenQuote: Character?
        var activeQuote: Character?
        var finishedWords = 0

        while i < text.endIndex {
            let c = text[i]
            if let q = activeQuote {
                if c == q {
                    activeQuote = nil
                } else if c == "\\" && q == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex {
                        tokenContent.append(text[next])
                        i = text.index(after: next)
                        continue
                    }
                } else {
                    tokenContent.append(c)
                }
                i = text.index(after: i)
                continue
            }
            if c == " " || c == "\t" {
                if tokenStart != nil {
                    finishedWords += 1
                    tokenStart = nil
                    tokenContent = ""
                    tokenQuote = nil
                }
                i = text.index(after: i)
                continue
            }
            if tokenStart == nil {
                tokenStart = i
                tokenContent = ""
                tokenQuote = nil
            }
            if c == "'" || c == "\"" {
                activeQuote = c
                if tokenQuote == nil { tokenQuote = c }
                i = text.index(after: i)
                continue
            }
            if c == "\\" {
                let next = text.index(after: i)
                if next < text.endIndex {
                    tokenContent.append(text[next])
                    i = text.index(after: next)
                } else {
                    i = next
                }
                continue
            }
            tokenContent.append(c)
            i = text.index(after: i)
        }

        let start = tokenStart ?? text.endIndex
        return CompletionContext(
            rawStart: start,
            prefix: tokenContent,
            quote: tokenQuote,
            isFirstWord: finishedWords == 0
        )
    }

    private func replaceToken(in text: String, from start: String.Index, with token: String) {
        let newText = String(text[..<start]) + token
        commandInput.text = newText
        let end = commandInput.endOfDocument
        commandInput.selectedTextRange = commandInput.textRange(from: end, to: end)
        inputPlaceholder.isHidden = !newText.isEmpty
        updateInputHeight()
    }

    private func formatCompletion(_ value: String, wasQuoted: Bool, addSpace: Bool) -> String {
        var token = value
        if wasQuoted || value.contains(" ") || value.contains("\t") {
            let escaped = value.replacingOccurrences(of: "\"", with: "\\\"")
            token = "\"" + escaped + "\""
        }
        if addSpace {
            token += " "
        }
        return token
    }

    private func longestCommonPrefix(_ values: [String]) -> String? {
        guard var prefix = values.first else { return nil }
        for value in values.dropFirst() {
            let lower = value.lowercased()
            while !prefix.isEmpty && !lower.hasPrefix(prefix.lowercased()) {
                prefix.removeLast()
            }
        }
        return prefix
    }

    private func refreshPrompt() {
        promptLabel.text = model.promptText
        inputPlaceholder.text = model.placeholderText
        inputPlaceholder.isHidden = !(commandInput.text ?? "").isEmpty
    }

    private func setRunning(_ running: Bool) {
        refreshPrompt()
    }

    // MARK: - Text view delegate

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        if textView === commandInput && text == "\n" {
            send()
            return false
        }
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        guard textView === commandInput else { return }
        inputPlaceholder.isHidden = !(commandInput.text ?? "").isEmpty
        updateInputHeight()
    }

    // MARK: - Output

    private func appendOutput(_ text: String) {
        guard !text.isEmpty else { return }
        outputText += text

        if outputText.count > maxOutputChars {
            let keep = maxOutputChars * 2 / 3
            var trimmed = String(outputText.suffix(keep))
            if let firstNewline = trimmed.firstIndex(of: "\n") {
                trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
            }
            outputText = trimmed
            textView.text = outputText
            textView.font = outputFont
            textView.textColor = outputColor
            scheduleScrollToBottom()
            return
        }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: outputFont,
            .foregroundColor: outputColor,
        ]
        textView.textStorage.beginEditing()
        textView.textStorage.append(NSAttributedString(string: text, attributes: attributes))
        textView.textStorage.endEditing()

        if stickToBottom {
            scheduleScrollToBottom()
        }
    }

    private func scheduleScrollToBottom() {
        guard stickToBottom, !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.scrollScheduled = false
            if self.stickToBottom {
                self.scrollToBottom(animated: false)
            }
        }
    }

    private func clearOutput() {
        outputText = ""
        textView.text = ""
        textView.font = outputFont
        textView.textColor = outputColor
        stickToBottom = true
    }

    private func maxContentOffsetY() -> CGFloat {
        let topInset = textView.adjustedContentInset.top
        let bottomInset = textView.adjustedContentInset.bottom
        let bottom = textView.contentSize.height - textView.bounds.height + bottomInset
        return max(-topInset, bottom)
    }

    private func isNearBottom() -> Bool {
        textView.contentOffset.y >= maxContentOffsetY() - 40
    }

    private func scrollToBottom(animated: Bool) {
        textView.layoutIfNeeded()
        let target = CGPoint(x: 0, y: maxContentOffsetY())
        if animated {
            textView.setContentOffset(target, animated: true)
        } else {
            textView.setContentOffset(target, animated: false)
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Only react to the user's own scrolling of the output view.
        guard scrollView === textView else { return }
        if scrollView.isTracking || scrollView.isDecelerating {
            stickToBottom = isNearBottom()
        }
    }
}
