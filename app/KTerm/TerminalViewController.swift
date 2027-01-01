import UIKit

// Extra-key button that clearly shows press and sticky (Ctrl) state.
private final class TerminalKeyButton: UIButton {
    private let normalBackground = UIColor.white.withAlphaComponent(0.10)
    private let pressedBackground = UIColor.white.withAlphaComponent(0.34)
    private let activeBackground = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 0.95)
    private let activeTitleColor = UIColor(red: 0.02, green: 0.05, blue: 0.03, alpha: 1)

    override var isHighlighted: Bool {
        didSet { applyStyle() }
    }

    override var isSelected: Bool {
        didSet { applyStyle() }
    }

    func applyStyle() {
        if isSelected {
            backgroundColor = isHighlighted
                ? activeBackground.withAlphaComponent(0.80)
                : activeBackground
            setTitleColor(activeTitleColor, for: .normal)
            setTitleColor(activeTitleColor, for: .highlighted)
        } else {
            backgroundColor = isHighlighted ? pressedBackground : normalBackground
            setTitleColor(.white, for: .normal)
            setTitleColor(.white, for: .highlighted)
        }
    }
}

// Floating Copy menu shown while text is selected. It lives outside the
// scrollable text view so it stays reachable while dragging or scrolling.
private final class TerminalCopyMenuView: UIView {
    static let preferredSize = CGSize(width: 88, height: 40)
    let copyButton = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 0.97)
        layer.cornerRadius = 12
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)

        copyButton.translatesAutoresizingMaskIntoConstraints = false
        copyButton.setTitle("Copy", for: .normal)
        copyButton.setTitleColor(.white, for: .normal)
        copyButton.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        copyButton.accessibilityLabel = "Copy selected text"
        addSubview(copyButton)

        NSLayoutConstraint.activate([
            copyButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            copyButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            copyButton.topAnchor.constraint(equalTo: topAnchor),
            copyButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var canBecomeFirstResponder: Bool { false }

    func flashCopied() {
        copyButton.setTitle("Copied", for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.copyButton.setTitle("Copy", for: .normal)
        }
    }
}

// Full-screen terminal. Output, the prompt, and the line being typed all live
// in one text view, so the typed line sits at the end of the output.
final class TerminalViewController: UIViewController, UITextViewDelegate, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let model = ConsoleModel()

    private let textView = UITextView()
    private let ctrlButton = TerminalKeyButton(type: .custom)
    private let copyMenuView = TerminalCopyMenuView()

    private struct SelectionAnchors {
        let first: CGRect
        let last: CGRect
        let minX: CGFloat
        let maxX: CGFloat
    }

    private var selectionAnchorCache: (range: NSRange, anchors: SelectionAnchors)?
    private var lastLayoutWidth: CGFloat = 0
    private var pendingTapResolution: DispatchWorkItem?
    private var pendingCursorSnap: DispatchWorkItem?
    private var isPreservingSelectionScroll = false

    private let bodyFont: UIFont = UIFont(name: "Menlo-Regular", size: 17) ?? UIFont.monospacedSystemFont(ofSize: 17, weight: .regular)
    private let promptFont: UIFont = UIFont(name: "Menlo-Bold", size: 17) ?? UIFont.monospacedSystemFont(ofSize: 17, weight: .bold)

    private let background = UIColor(red: 0.035, green: 0.040, blue: 0.045, alpha: 1)
    private let barBackground = UIColor(red: 0.06, green: 0.07, blue: 0.08, alpha: 1)
    private let outputColor = UIColor(red: 0.88, green: 0.90, blue: 0.88, alpha: 1)
    private let inputColor = UIColor(red: 0.97, green: 0.98, blue: 0.97, alpha: 1)
    private let errorColor = UIColor(red: 1.0, green: 0.38, blue: 0.38, alpha: 1)
    private let accent = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 1)
    private let folderColor = UIColor(red: 0.40, green: 0.72, blue: 1.0, alpha: 1)
    private let promptTextColor = UIColor(red: 0.92, green: 0.94, blue: 0.92, alpha: 1)

    private lazy var inputAttributes: [NSAttributedString.Key: Any] = [
        .font: bodyFont,
        .foregroundColor: inputColor,
    ]

    // Text storage layout:
    // [0 ..< committedLength)            output
    // [committedLength ..< inputStart)   prompt
    // [inputStart ..< end)               the editable input line
    private var committedLength = 0
    private var promptLength = 0
    private var tailAttached = false
    private var tailDetached = false
    private var isMutatingText = false
    private var pendingStyleRange: NSRange?
    private var lastCursorOffset = 0

    private let maxOutputChars = 1_500_000
    private let maxInputUnits = 8_000
    private var stickToBottom = true
    private var scrollScheduled = false

    private let historyKey = "KTerm.commandHistory.v1"
    private let maxHistoryCount = 200
    private var commandHistory: [String] = []
    private var historyIndex: Int?
    private var historyDraft = ""

    private var ctrlPending = false

    private let commandNames = [
        "cat", "cd", "cert", "clear", "cp", "echo", "help", "host",
        "ls", "mkdir", "mv", "nslookup", "ping", "pwd", "rm", "run", "touch"
    ]

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = background
        loadHistory()
        buildViews()
        buildLayout()

        model.onAppend = { [weak self] text, style in
            self?.appendOutput(text, style: style)
        }
        model.onClear = { [weak self] in
            self?.handleModelClear()
        }
        model.onRunningChange = { [weak self] _ in
            self?.refreshPrompt()
        }
        model.onPromptChange = { [weak self] in
            self?.refreshPrompt()
        }
        renderTail(prompt: model.promptText, input: "", cursorOffset: 0)
        model.start()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = textView.bounds.width
        if abs(width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = width
            selectionAnchorCache = nil
        }
        if stickToBottom && !hasActiveSelection {
            scrollToBottom(animated: false)
        }
        syncCopyMenu()
    }

    // MARK: - Setup

    private func buildViews() {
        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.backgroundColor = background
        textView.isEditable = true
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.showsVerticalScrollIndicator = true
        textView.indicatorStyle = .white
        textView.contentInsetAdjustmentBehavior = .never
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.font = bodyFont
        textView.textColor = outputColor
        textView.tintColor = accent
        textView.keyboardAppearance = .dark
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        if #available(iOS 17.0, *) {
            textView.inlinePredictionType = .no
        }
        if #available(iOS 18.0, *) {
            textView.writingToolsBehavior = .none
            textView.mathExpressionCompletionType = .no
        }
        if #available(iOS 27.0, *) {
            // grammarCheckingType is new in iOS 27; set it by name so older SDKs build.
            if textView.responds(to: Selector(("grammarCheckingType"))) {
                textView.setValue(NSNumber(value: 1), forKey: "grammarCheckingType")
            }
        }
        textView.inputAssistantItem.leadingBarButtonGroups = []
        textView.inputAssistantItem.trailingBarButtonGroups = []
        textView.keyboardType = .asciiCapable
        textView.returnKeyType = .send
        textView.delegate = self
        textView.inputAccessoryView = makeAccessoryBar()
        textView.text = ""
        textView.typingAttributes = inputAttributes
        view.addSubview(textView)

        copyMenuView.copyButton.addTarget(self, action: #selector(copySelectionTapped), for: .touchUpInside)
        view.addSubview(copyMenuView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(terminalTapped(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        textView.addGestureRecognizer(tap)
    }

    private func configureKeyButton(_ button: TerminalKeyButton, title: String, action: Selector, label: String) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.65
        button.layer.cornerRadius = 7
        button.accessibilityLabel = label
        button.addTarget(self, action: action, for: .touchUpInside)
        button.applyStyle()
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
    }

    private func makeAccessoryBar() -> UIView {
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 56))
        bar.backgroundColor = barBackground
        bar.autoresizingMask = [.flexibleWidth]

        let border = UIView()
        border.translatesAutoresizingMaskIntoConstraints = false
        border.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        bar.addSubview(border)

        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 4
        stack.distribution = .fillEqually
        bar.addSubview(stack)

        let keys: [(title: String, action: Selector, label: String)] = [
            ("Ctrl", #selector(ctrlTapped), "Control modifier"),
            ("Esc", #selector(escTapped), "Escape"),
            ("←", #selector(leftTapped), "Cursor left"),
            ("↑", #selector(historyUpTapped), "Previous command"),
            ("↓", #selector(historyDownTapped), "Next command"),
            ("→", #selector(rightTapped), "Cursor right"),
            ("Tab", #selector(tabTapped), "Tab complete"),
            ("Paste", #selector(pasteTapped), "Paste clipboard"),
        ]
        for (title, action, label) in keys {
            let button: TerminalKeyButton
            if title == "Ctrl" {
                button = ctrlButton
            } else {
                button = TerminalKeyButton(type: .custom)
            }
            configureKeyButton(button, title: title, action: action, label: label)
            stack.addArrangedSubview(button)
        }

        NSLayoutConstraint.activate([
            border.topAnchor.constraint(equalTo: bar.topAnchor),
            border.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            border.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            border.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
        ])
        return bar
    }

    private func buildLayout() {
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: safe.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
    }

    // MARK: - Prompt and tail

    private var inputStart: Int {
        committedLength + promptLength
    }

    private var hasActiveSelection: Bool {
        textView.selectedRange.length > 0
    }

    private func inputLength() -> Int {
        max(0, textView.textStorage.length - inputStart)
    }

    private func currentInputText() -> String {
        let length = inputLength()
        guard length > 0 else { return "" }
        let fragment = textView.textStorage.attributedSubstring(
            from: NSRange(location: inputStart, length: length)
        )
        return fragment.string
    }

    private func currentCursorOffset() -> Int {
        let length = inputLength()
        let selection = textView.selectedRange
        return max(0, min(selection.location - inputStart, length))
    }

    private func styledPrompt(_ prompt: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let symbolAttrs: [NSAttributedString.Key: Any] = [
            .font: promptFont,
            .foregroundColor: promptTextColor,
        ]
        if prompt.hasPrefix("user@kterm:") {
            let user = "user@kterm"
            result.append(NSAttributedString(string: user, attributes: [
                .font: promptFont,
                .foregroundColor: accent,
            ]))
            let rest = String(prompt.dropFirst(user.count))
            if let dollar = rest.firstIndex(of: "$") {
                let folderPart = String(rest[..<dollar])
                let suffix = String(rest[dollar...])
                if folderPart.hasPrefix(":") {
                    result.append(NSAttributedString(string: ":", attributes: symbolAttrs))
                    let folder = String(folderPart.dropFirst())
                    result.append(NSAttributedString(string: folder, attributes: [
                        .font: promptFont,
                        .foregroundColor: folderColor,
                    ]))
                } else {
                    result.append(NSAttributedString(string: folderPart, attributes: symbolAttrs))
                }
                result.append(NSAttributedString(string: suffix, attributes: symbolAttrs))
            } else {
                result.append(NSAttributedString(string: rest, attributes: symbolAttrs))
            }
        } else if prompt.hasSuffix("> ") {
            let head = String(prompt.dropLast(2))
            if !head.isEmpty {
                result.append(NSAttributedString(string: head, attributes: [
                    .font: promptFont,
                    .foregroundColor: folderColor,
                ]))
            }
            result.append(NSAttributedString(string: "> ", attributes: [
                .font: promptFont,
                .foregroundColor: accent,
            ]))
        } else {
            result.append(NSAttributedString(string: prompt, attributes: symbolAttrs))
        }
        return result
    }

    private func attributedOutput(_ text: String, style: TerminalOutputStyle) -> NSAttributedString {
        switch style {
        case .error:
            return NSAttributedString(string: text, attributes: [
                .font: bodyFont,
                .foregroundColor: errorColor,
            ])
        case .promptEcho:
            let prompt = model.promptText
            if text.hasPrefix(prompt) {
                let result = NSMutableAttributedString()
                result.append(styledPrompt(prompt))
                let rest = String(text.dropFirst(prompt.count))
                result.append(NSAttributedString(string: rest, attributes: [
                    .font: bodyFont,
                    .foregroundColor: outputColor,
                ]))
                return result
            }
            return NSAttributedString(string: text, attributes: [
                .font: bodyFont,
                .foregroundColor: outputColor,
            ])
        case .normal:
            return NSAttributedString(string: text, attributes: [
                .font: bodyFont,
                .foregroundColor: outputColor,
            ])
        }
    }

    private func renderTail(prompt: String, input: String, cursorOffset: Int?) {
        guard !tailDetached else { return }
        let storage = textView.textStorage
        let oldSelection = textView.selectedRange
        let oldInputStart = inputStart
        let oldCursorOffset = lastCursorOffset
        isMutatingText = true
        storage.beginEditing()
        if storage.length > committedLength {
            storage.deleteCharacters(in: NSRange(location: committedLength, length: storage.length - committedLength))
        } else if committedLength > storage.length {
            committedLength = storage.length
        }
        let promptAttr = styledPrompt(prompt)
        let inputAttr = NSAttributedString(string: input, attributes: inputAttributes)
        storage.append(promptAttr)
        storage.append(inputAttr)
        storage.endEditing()
        promptLength = promptAttr.length
        tailAttached = true
        let inputUnits = inputAttr.length
        var desiredSelection: NSRange
        var newCursorOffset: Int
        if oldSelection.length > 0 {
            let oldEnd = oldSelection.location + oldSelection.length
            if oldEnd <= committedLength {
                desiredSelection = oldSelection
                newCursorOffset = oldCursorOffset
            } else {
                let relStart = max(0, min(oldSelection.location - oldInputStart, inputUnits))
                let relEnd = max(relStart, min(oldEnd - oldInputStart, inputUnits))
                desiredSelection = NSRange(location: inputStart + relStart, length: relEnd - relStart)
                newCursorOffset = relStart
            }
        } else {
            let clamped = max(0, min(cursorOffset ?? inputUnits, inputUnits))
            desiredSelection = NSRange(location: inputStart + clamped, length: 0)
            newCursorOffset = clamped
        }
        lastCursorOffset = max(0, min(newCursorOffset, inputUnits))
        if textView.selectedRange != desiredSelection {
            setSelection(desiredSelection)
        }
        isMutatingText = false
        textView.typingAttributes = inputAttributes
        selectionAnchorCache = nil
        syncCopyMenu()
        scheduleCursorSnapIfNeeded()
        if stickToBottom && !hasActiveSelection {
            scheduleScrollToBottom()
        }
    }

    private func removeTail() {
        let storage = textView.textStorage
        if storage.length > committedLength {
            isMutatingText = true
            storage.deleteCharacters(in: NSRange(location: committedLength, length: storage.length - committedLength))
            isMutatingText = false
        } else if committedLength > storage.length {
            committedLength = storage.length
        }
        promptLength = 0
        tailAttached = false
    }

    private func detachTailForAction() {
        removeTail()
        tailDetached = true
        selectionAnchorCache = nil
        cancelPendingCursorSnap()
        hideCopyMenu()
        if textView.selectedRange.length > 0 {
            setSelection(NSRange(location: textView.textStorage.length, length: 0))
        }
    }

    private func attachFreshTail(input: String = "", cursorOffset: Int? = nil) {
        tailDetached = false
        renderTail(prompt: model.promptText, input: input, cursorOffset: cursorOffset)
    }

    private func refreshPrompt() {
        guard !tailDetached else { return }
        let input = tailAttached ? currentInputText() : ""
        let cursor = tailAttached ? currentCursorOffset() : input.utf16.count
        renderTail(prompt: model.promptText, input: input, cursorOffset: cursor)
    }

    private func handleModelClear() {
        let hadTail = tailAttached && !tailDetached
        let input = hadTail ? currentInputText() : ""
        let cursor = hadTail ? currentCursorOffset() : 0
        isMutatingText = true
        textView.textStorage.setAttributedString(NSAttributedString())
        committedLength = 0
        promptLength = 0
        tailAttached = false
        isMutatingText = false
        if !tailDetached {
            renderTail(prompt: model.promptText, input: input, cursorOffset: cursor)
        }
        selectionAnchorCache = nil
        hideCopyMenu()
        stickToBottom = true
    }

    // MARK: - Selection and input editing

    private func setSelection(_ range: NSRange) {
        let length = textView.textStorage.length
        let location = max(0, min(range.location, length))
        let maxLen = length - location
        let len = max(0, min(range.length, maxLen))
        let target = NSRange(location: location, length: len)
        if textView.selectedRange != target {
            textView.selectedRange = target
        }
    }

    private func replaceInput(range: NSRange, with text: String, cursor: Int) {
        let absLocation = inputStart + range.location
        let length = textView.textStorage.length
        let clampedLocation = max(inputStart, min(absLocation, length))
        let clampedLength = max(0, min(range.length, length - clampedLocation))
        isMutatingText = true
        textView.textStorage.beginEditing()
        textView.textStorage.replaceCharacters(
            in: NSRange(location: clampedLocation, length: clampedLength),
            with: NSAttributedString(string: text, attributes: inputAttributes)
        )
        textView.textStorage.endEditing()
        let clampedCursor = max(0, min(cursor, text.utf16.count))
        lastCursorOffset = clampedCursor
        setSelection(NSRange(location: inputStart + clampedCursor, length: 0))
        isMutatingText = false
        textView.typingAttributes = inputAttributes
        selectionAnchorCache = nil
        syncCopyMenu()
        scrollCursorIntoViewIfNeeded()
    }

    private func setInputText(_ text: String, cursorOffset: Int? = nil) {
        let length = inputLength()
        let safeText = String(text.prefix(maxInputUnits))
        replaceInput(
            range: NSRange(location: 0, length: length),
            with: safeText,
            cursor: cursorOffset ?? safeText.utf16.count
        )
    }

    private func clearInputLine() {
        resetHistoryPosition()
        setInputText("", cursorOffset: 0)
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
    }

    private func moveInputCursor(to offset: Int) {
        let length = inputLength()
        let target = max(0, min(offset, length))
        lastCursorOffset = target
        setSelection(NSRange(location: inputStart + target, length: 0))
        textView.typingAttributes = inputAttributes
        scrollCursorIntoViewIfNeeded()
    }

    private func moveInputCursor(by delta: Int) {
        let length = inputLength()
        let selection = textView.selectedRange
        let relStart = max(0, min(selection.location - inputStart, length))
        let relEnd = max(relStart, min(selection.location + selection.length - inputStart, length))
        if delta < 0 {
            if relStart != relEnd {
                moveInputCursor(to: relStart)
                return
            }
            guard relStart > 0 else { return }
            let ns = currentInputText() as NSString
            let range = ns.rangeOfComposedCharacterSequence(at: relStart - 1)
            moveInputCursor(to: range.location)
        } else {
            if relStart != relEnd {
                moveInputCursor(to: relEnd)
                return
            }
            guard relEnd < length else { return }
            let ns = currentInputText() as NSString
            let range = ns.rangeOfComposedCharacterSequence(at: relEnd)
            moveInputCursor(to: range.location + range.length)
        }
    }

    private func deleteInput(range: NSRange, cursor: Int) {
        replaceInput(range: range, with: "", cursor: cursor)
    }

    private func cleanedInputText(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(min(raw.utf16.count, maxInputUnits * 2 + 256))
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                result += " "
            } else if scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F) {
                result += String(scalar)
            }
        }
        return result
    }

    private func prefixByUTF16(_ text: String, maxUnits: Int) -> (text: String, truncated: Bool) {
        guard maxUnits > 0 else { return ("", !text.isEmpty) }
        if text.utf16.count <= maxUnits {
            return (text, false)
        }
        var result = ""
        result.reserveCapacity(maxUnits)
        var units = 0
        for character in text {
            let characterUnits = String(character).utf16.count
            if units + characterUnits > maxUnits {
                return (result, true)
            }
            result.append(character)
            units += characterUnits
        }
        return (result, true)
    }

    private func inputSelectionAbsRange() -> NSRange {
        let start = inputStart
        let end = textView.textStorage.length
        let selection = textView.selectedRange
        let selectionEnd = selection.location + selection.length
        if selectionEnd <= start {
            if selection.location < start {
                return NSRange(location: min(start + lastCursorOffset, end), length: 0)
            }
            return NSRange(location: start, length: 0)
        }
        let location = max(start, min(selection.location, end))
        let clampedEnd = max(location, min(selectionEnd, end))
        return NSRange(location: location, length: clampedEnd - location)
    }

    // Replace an absolute range inside the input line, cap it, and keep the UI responsive
    // even for very large clipboard text.
    private func insertInputReplacing(absRange: NSRange, rawText: String, showLimitMessage: Bool) {
        let start = inputStart
        let end = textView.textStorage.length
        let location = max(start, min(absRange.location, end))
        let clampedLength = max(0, min(absRange.length, end - location))
        let relLocation = location - start
        let currentLength = max(0, end - start)
        let available = max(0, maxInputUnits - (currentLength - clampedLength))

        let scanLimit = maxInputUnits * 2 + 256
        let candidate: String
        var rawWasLonger = false
        if let limitIndex = rawText.index(rawText.startIndex, offsetBy: scanLimit, limitedBy: rawText.endIndex) {
            candidate = String(rawText[..<limitIndex])
            rawWasLonger = true
        } else {
            candidate = rawText
        }
        let cleaned = cleanedInputText(candidate)
        let capped = prefixByUTF16(cleaned, maxUnits: available)
        let truncated = rawWasLonger || capped.truncated
        replaceInput(
            range: NSRange(location: relLocation, length: clampedLength),
            with: capped.text,
            cursor: relLocation + capped.text.utf16.count
        )
        if truncated && showLimitMessage {
            model.showSystemLine("[Input line limited to \(maxInputUnits) characters.]")
        }
    }

    private func applyInputAttributes(to range: NSRange) {
        let storage = textView.textStorage
        let length = storage.length
        let location = max(inputStart, min(range.location, length))
        let clampedLength = min(range.length, length - location)
        guard clampedLength > 0 else { return }
        isMutatingText = true
        storage.beginEditing()
        storage.addAttributes(inputAttributes, range: NSRange(location: location, length: clampedLength))
        storage.endEditing()
        isMutatingText = false
    }

    // MARK: - Text selection, copy menu, and taps

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc private func terminalTapped(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        if textView.isDecelerating { return }
        let point = gesture.location(in: textView)
        pendingTapResolution?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingTapResolution = nil
            self?.resolveTerminalTap(at: point)
        }
        pendingTapResolution = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func resolveTerminalTap(at pointInTextView: CGPoint) {
        guard !tailDetached else { return }
        let selection = textView.selectedRange
        if selection.length > 0 {
            if isPointNearSelection(pointInTextView, range: selection) {
                return
            }
        } else if selection.location >= inputStart {
            return
        }
        moveCursorToInputLine()
    }

    private func moveCursorToInputLine() {
        cancelPendingCursorSnap()
        let length = inputLength()
        let offset = max(0, min(lastCursorOffset, length))
        setSelection(NSRange(location: inputStart + offset, length: 0))
        textView.typingAttributes = inputAttributes
        syncCopyMenu()
    }

    private func cancelPendingCursorSnap() {
        pendingCursorSnap?.cancel()
        pendingCursorSnap = nil
    }

    private func scheduleCursorSnapIfNeeded() {
        cancelPendingCursorSnap()
        let selection = textView.selectedRange
        guard selection.length == 0, selection.location < inputStart, !tailDetached else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingCursorSnap = nil
            guard !self.tailDetached else { return }
            let current = self.textView.selectedRange
            guard current.length == 0, current.location < self.inputStart else { return }
            self.moveCursorToInputLine()
        }
        pendingCursorSnap = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func isPointNearSelection(_ point: CGPoint, range: NSRange) -> Bool {
        guard let anchors = selectionAnchors(for: range) else { return false }
        let edgePadding: CGFloat = 6
        let inBounds = point.x >= anchors.minX - edgePadding
            && point.x <= anchors.maxX + edgePadding
            && point.y >= anchors.first.minY - edgePadding
            && point.y <= anchors.last.maxY + edgePadding
        if inBounds, textView.characterRange(at: point) != nil {
            return true
        }
        // Touching either selection handle should keep the selection intact.
        let radiusSquared: CGFloat = 38 * 38
        let startDX = point.x - anchors.first.minX
        let startDY = point.y - anchors.first.midY
        if startDX * startDX + startDY * startDY <= radiusSquared {
            return true
        }
        let endDX = point.x - anchors.last.maxX
        let endDY = point.y - anchors.last.midY
        return endDX * endDX + endDY * endDY <= radiusSquared
    }

    @objc private func copySelectionTapped() {
        let range = textView.selectedRange
        let storage = textView.textStorage
        let location = max(0, min(range.location, storage.length))
        let length = max(0, min(range.length, storage.length - location))
        guard length > 0 else {
            hideCopyMenu()
            return
        }
        let selected = storage.attributedSubstring(
            from: NSRange(location: location, length: length)
        ).string
        UIPasteboard.general.string = selected
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        copyMenuView.flashCopied()
        syncCopyMenu()
    }

    private func syncCopyMenu() {
        guard tailAttached, !tailDetached else {
            hideCopyMenu()
            return
        }
        let range = textView.selectedRange
        guard range.length > 0 else {
            hideCopyMenu()
            return
        }
        layoutCopyMenu(for: range)
    }

    private func hideCopyMenu() {
        if !copyMenuView.isHidden {
            copyMenuView.isHidden = true
        }
    }

    private func layoutCopyMenu(for range: NSRange) {
        let size = TerminalCopyMenuView.preferredSize
        let visible = textView.frame
        guard visible.width > size.width + 16, visible.height > size.height + 16 else {
            hideCopyMenu()
            return
        }
        var centerX = visible.midX
        var menuY = visible.minY + 8
        if let anchors = selectionAnchors(for: range) {
            let firstView = textView.convert(anchors.first, to: view)
            let lastView = textView.convert(anchors.last, to: view)
            let firstVisible = firstView.maxY > visible.minY && firstView.minY < visible.maxY
            let lastVisible = lastView.maxY > visible.minY && lastView.minY < visible.maxY
            let margin: CGFloat = 8
            if firstVisible {
                centerX = firstView.midX
                let aboveY = firstView.minY - size.height - margin
                if aboveY >= visible.minY + 4 {
                    menuY = aboveY
                } else if lastVisible {
                    let belowY = lastView.maxY + margin
                    if belowY + size.height <= visible.maxY - 4 {
                        menuY = belowY
                    } else {
                        menuY = visible.minY + margin
                    }
                } else {
                    menuY = visible.minY + margin
                }
            } else if lastVisible {
                centerX = lastView.midX
                let belowY = lastView.maxY + margin
                if belowY + size.height <= visible.maxY - 4 {
                    menuY = belowY
                } else {
                    menuY = visible.maxY - size.height - margin
                }
            } else if lastView.maxY <= visible.minY {
                // Selection scrolled above the visible area: stay reachable at the top.
                centerX = visible.midX
                menuY = visible.minY + margin
            } else if firstView.minY >= visible.maxY {
                // Selection scrolled below the visible area: stay reachable at the bottom.
                centerX = visible.midX
                menuY = visible.maxY - size.height - margin
            } else {
                // Selection covers the visible area.
                centerX = visible.midX
                menuY = visible.minY + margin
            }
        }
        let marginX: CGFloat = 8
        let safeFrame = view.safeAreaLayoutGuide.layoutFrame
        let minX = max(visible.minX, safeFrame.minX) + marginX
        let maxX = min(visible.maxX, safeFrame.maxX) - size.width - marginX
        let rawX = centerX - size.width / 2
        let x: CGFloat
        if minX <= maxX {
            x = max(minX, min(rawX, maxX))
        } else {
            x = max(visible.minX + marginX, min(rawX, visible.maxX - size.width - marginX))
        }
        let y = max(visible.minY + 4, min(menuY, visible.maxY - size.height - 4))
        let newFrame = CGRect(x: x, y: y, width: size.width, height: size.height)
        if copyMenuView.frame != newFrame {
            copyMenuView.frame = newFrame
        }
        if copyMenuView.isHidden {
            copyMenuView.isHidden = false
        }
    }

    private func selectionAnchors(for range: NSRange) -> SelectionAnchors? {
        if let cache = selectionAnchorCache, cache.range == range {
            return cache.anchors
        }
        guard range.length > 0, let selectedRange = textView.selectedTextRange else { return nil }
        let rects = textView.selectionRects(for: selectedRange)
            .map { $0.rect }
            .filter { !$0.isNull && !$0.isInfinite && $0.width > 0.5 && $0.height > 0.5 }
        guard let first = rects.min(by: { $0.minY < $1.minY }),
              let last = rects.max(by: { $0.maxY < $1.maxY }) else {
            return nil
        }
        var minX = first.minX
        var maxX = first.maxX
        for rect in rects {
            minX = min(minX, rect.minX)
            maxX = max(maxX, rect.maxX)
        }
        let anchors = SelectionAnchors(first: first, last: last, minX: minX, maxX: maxX)
        selectionAnchorCache = (range: range, anchors: anchors)
        return anchors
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

    private func historyUp() {
        guard !commandHistory.isEmpty else { return }
        if let index = historyIndex {
            if index > 0 {
                let newIndex = index - 1
                historyIndex = newIndex
                setInputText(commandHistory[newIndex])
            }
        } else {
            historyDraft = currentInputText()
            let newIndex = commandHistory.count - 1
            historyIndex = newIndex
            setInputText(commandHistory[newIndex])
        }
    }

    private func historyDown() {
        guard let index = historyIndex else { return }
        if index < commandHistory.count - 1 {
            let newIndex = index + 1
            historyIndex = newIndex
            setInputText(commandHistory[newIndex])
        } else {
            historyIndex = nil
            let draft = historyDraft
            historyDraft = ""
            setInputText(draft)
        }
    }

    // MARK: - Key actions

    private func send() {
        clearCtrlPending()
        guard textView.markedTextRange == nil else { return }
        let line = currentInputText()
        resetHistoryPosition()
        if line.contains("\u{3}") {
            interruptPressed()
            return
        }
        if !model.isBusy {
            addHistory(line)
        }
        stickToBottom = true
        detachTailForAction()
        model.submit(line)
        attachFreshTail()
        ensureFirstResponder()
    }

    private func interruptPressed() {
        clearCtrlPending()
        resetHistoryPosition()
        stickToBottom = true
        detachTailForAction()
        model.interrupt()
        attachFreshTail()
        ensureFirstResponder()
    }

    @objc private func ctrlTapped() {
        setCtrlPending(!ctrlPending)
        ensureFirstResponder()
    }

    private func setCtrlPending(_ pending: Bool) {
        ctrlPending = pending
        ctrlButton.isSelected = pending
    }

    private func clearCtrlPending() {
        if ctrlPending {
            setCtrlPending(false)
        }
    }

    @objc private func escTapped() {
        clearCtrlPending()
        if model.isProgramRunning {
            model.sendEscape()
        } else {
            clearInputLine()
        }
        ensureFirstResponder()
    }

    @objc private func leftTapped() {
        clearCtrlPending()
        moveInputCursor(by: -1)
        ensureFirstResponder()
    }

    @objc private func rightTapped() {
        clearCtrlPending()
        moveInputCursor(by: 1)
        ensureFirstResponder()
    }

    @objc private func historyUpTapped() {
        clearCtrlPending()
        historyUp()
        ensureFirstResponder()
    }

    @objc private func historyDownTapped() {
        clearCtrlPending()
        historyDown()
        ensureFirstResponder()
    }

    @objc private func pasteTapped() {
        clearCtrlPending()
        guard let raw = UIPasteboard.general.string, !raw.isEmpty else {
            ensureFirstResponder()
            return
        }
        let range = inputSelectionAbsRange()
        insertInputReplacing(absRange: range, rawText: raw, showLimitMessage: true)
        ensureFirstResponder()
    }

    private func ensureFirstResponder() {
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
    }

    // MARK: - Control shortcuts

    private func handleControlCharacter(_ scalar: UnicodeScalar) -> Bool {
        switch scalar {
        case "a", "A":
            moveInputCursor(to: 0)
            return true
        case "e", "E":
            moveInputCursor(to: inputLength())
            return true
        case "b", "B":
            moveInputCursor(by: -1)
            return true
        case "f", "F":
            moveInputCursor(by: 1)
            return true
        case "c", "C":
            interruptPressed()
            return true
        case "d", "D":
            controlDeleteForward()
            return true
        case "l", "L":
            controlClearScreen()
            return true
        case "w", "W":
            controlDeleteWordBefore()
            return true
        case "u", "U":
            controlDeleteToStart()
            return true
        case "k", "K":
            controlDeleteToEnd()
            return true
        case "p", "P":
            historyUp()
            return true
        case "n", "N":
            historyDown()
            return true
        default:
            if model.isProgramRunning {
                model.sendControlByte(UInt8(scalar.value & 0x1F))
            }
            return true
        }
    }

    private func runControlShortcut(_ character: UnicodeScalar) {
        clearCtrlPending()
        _ = handleControlCharacter(character)
        ensureFirstResponder()
    }

    @objc private func ctrlAPressed() { runControlShortcut("a") }
    @objc private func ctrlBPressed() { runControlShortcut("b") }
    @objc private func ctrlCPressed() { runControlShortcut("c") }
    @objc private func ctrlDPressed() { runControlShortcut("d") }
    @objc private func ctrlEPressed() { runControlShortcut("e") }
    @objc private func ctrlFPressed() { runControlShortcut("f") }
    @objc private func ctrlKPressed() { runControlShortcut("k") }
    @objc private func ctrlLPressed() { runControlShortcut("l") }
    @objc private func ctrlNPressed() { runControlShortcut("n") }
    @objc private func ctrlPPressed() { runControlShortcut("p") }
    @objc private func ctrlUPressed() { runControlShortcut("u") }
    @objc private func ctrlWPressed() { runControlShortcut("w") }

    private func controlDeleteForward() {
        let length = inputLength()
        if length == 0 {
            model.showSystemLine("[EOF] End of input. Type help for commands.")
            return
        }
        let cursor = currentCursorOffset()
        guard cursor < length else { return }
        let ns = currentInputText() as NSString
        let range = ns.rangeOfComposedCharacterSequence(at: cursor)
        deleteInput(range: range, cursor: cursor)
    }

    private func controlDeleteWordBefore() {
        let length = inputLength()
        guard length > 0 else { return }
        let cursor = currentCursorOffset()
        guard cursor > 0 else { return }
        let ns = currentInputText() as NSString
        var index = cursor
        while index > 0 {
            let range = ns.rangeOfComposedCharacterSequence(at: index - 1)
            let piece = ns.substring(with: range)
            if piece.trimmingCharacters(in: .whitespaces).isEmpty {
                index = range.location
            } else {
                break
            }
        }
        while index > 0 {
            let range = ns.rangeOfComposedCharacterSequence(at: index - 1)
            let piece = ns.substring(with: range)
            if piece.trimmingCharacters(in: .whitespaces).isEmpty {
                break
            }
            index = range.location
        }
        deleteInput(range: NSRange(location: index, length: cursor - index), cursor: index)
    }

    private func controlDeleteToStart() {
        let cursor = currentCursorOffset()
        guard cursor > 0 else { return }
        deleteInput(range: NSRange(location: 0, length: cursor), cursor: 0)
    }

    private func controlDeleteToEnd() {
        let length = inputLength()
        let cursor = currentCursorOffset()
        guard cursor < length else { return }
        deleteInput(range: NSRange(location: cursor, length: length - cursor), cursor: cursor)
    }

    private func controlClearScreen() {
        let input = currentInputText()
        let cursor = currentCursorOffset()
        isMutatingText = true
        textView.textStorage.setAttributedString(NSAttributedString())
        committedLength = 0
        promptLength = 0
        tailAttached = false
        isMutatingText = false
        stickToBottom = true
        renderTail(prompt: model.promptText, input: input, cursorOffset: cursor)
    }

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let controlKeys: [(String, Selector, String)] = [
            ("a", #selector(ctrlAPressed), "Start of line"),
            ("b", #selector(ctrlBPressed), "Back one character"),
            ("c", #selector(ctrlCPressed), "Cancel or stop"),
            ("d", #selector(ctrlDPressed), "Delete forward or end"),
            ("e", #selector(ctrlEPressed), "End of line"),
            ("f", #selector(ctrlFPressed), "Forward one character"),
            ("k", #selector(ctrlKPressed), "Delete to end of line"),
            ("l", #selector(ctrlLPressed), "Clear screen"),
            ("n", #selector(ctrlNPressed), "Next history"),
            ("p", #selector(ctrlPPressed), "Previous history"),
            ("u", #selector(ctrlUPressed), "Delete to start of line"),
            ("w", #selector(ctrlWPressed), "Delete word before cursor"),
        ]
        var commands: [UIKeyCommand] = []
        for (key, action, title) in controlKeys {
            let command = UIKeyCommand(title: title, action: action, input: key, modifierFlags: .control)
            command.wantsPriorityOverSystemBehavior = true
            commands.append(command)
        }
        let plainKeys: [(String, Selector, String)] = [
            (UIKeyCommand.inputLeftArrow, #selector(leftTapped), "Cursor left"),
            (UIKeyCommand.inputRightArrow, #selector(rightTapped), "Cursor right"),
            (UIKeyCommand.inputUpArrow, #selector(historyUpTapped), "Previous command"),
            (UIKeyCommand.inputDownArrow, #selector(historyDownTapped), "Next command"),
            (UIKeyCommand.inputEscape, #selector(escTapped), "Escape"),
            ("\t", #selector(tabTapped), "Tab complete"),
        ]
        for (input, action, title) in plainKeys {
            let command = UIKeyCommand(title: title, action: action, input: input, modifierFlags: [])
            command.wantsPriorityOverSystemBehavior = true
            commands.append(command)
        }
        return commands
    }

    // MARK: - Completion

    private struct CompletionContext {
        let rawStart: String.Index
        let prefix: String
        let quote: Character?
        let isFirstWord: Bool
    }

    @objc private func tabTapped() {
        clearCtrlPending()
        guard textView.markedTextRange == nil else { return }
        let length = inputLength()
        let selection = textView.selectedRange
        guard selection.length == 0, selection.location == inputStart + length else {
            ensureFirstResponder()
            return
        }
        let text = currentInputText()
        let context = completionContext(for: text)
        if context.isFirstWord {
            let typed = context.prefix.lowercased()
            let matches = commandNames.filter { $0.hasPrefix(typed) }.sorted()
            guard !matches.isEmpty else {
                ensureFirstResponder()
                return
            }
            if matches.count == 1 {
                replaceToken(in: text, from: context.rawStart, with: matches[0] + " ")
            } else if let common = longestCommonPrefix(matches), common.count > context.prefix.count {
                replaceToken(in: text, from: context.rawStart, with: common)
            } else {
                model.showSystemLine(matches.joined(separator: "  "))
            }
            ensureFirstResponder()
            return
        }

        let matches = model.completionCandidates(for: context.prefix)
        guard !matches.isEmpty else {
            ensureFirstResponder()
            return
        }
        if matches.count == 1 {
            let value = matches[0]
            let isFolder = value.hasSuffix("/")
            let token = formatCompletion(value, wasQuoted: context.quote != nil, addSpace: !isFolder)
            replaceToken(in: text, from: context.rawStart, with: token)
            ensureFirstResponder()
            return
        }
        if let common = longestCommonPrefix(matches), common.count > context.prefix.count {
            let token = formatCompletion(common, wasQuoted: context.quote != nil, addSpace: false)
            replaceToken(in: text, from: context.rawStart, with: token)
        } else {
            model.showSystemLine(matches.joined(separator: "  "))
        }
        ensureFirstResponder()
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
        setInputText(newText)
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

    // MARK: - Text view delegate

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        guard textView === self.textView else { return true }
        if textView.markedTextRange != nil {
            return true
        }
        if text == "\n" {
            send()
            return false
        }
        if text == "\t" {
            tabTapped()
            return false
        }
        if ctrlPending, text.utf16.count == 1, let scalar = text.unicodeScalars.first,
           scalar != "\n", scalar != "\r", scalar != "\t" {
            clearCtrlPending()
            _ = handleControlCharacter(scalar)
            ensureFirstResponder()
            return false
        }
        if ctrlPending {
            clearCtrlPending()
        }

        let start = inputStart
        let end = textView.textStorage.length
        if range.location < start {
            let rangeEnd = range.location + range.length
            if rangeEnd <= start {
                if text.isEmpty {
                    return false
                }
                let location = min(start + lastCursorOffset, end)
                insertInputReplacing(
                    absRange: NSRange(location: location, length: 0),
                    rawText: text,
                    showLimitMessage: true
                )
                return false
            }
            let clampedEnd = max(start, min(rangeEnd, end))
            insertInputReplacing(
                absRange: NSRange(location: start, length: clampedEnd - start),
                rawText: text,
                showLimitMessage: text.utf16.count > 256
            )
            return false
        }

        var safeRange = range
        if safeRange.location > end {
            safeRange.location = end
            safeRange.length = 0
        }
        if safeRange.location + safeRange.length > end {
            safeRange.length = max(0, end - safeRange.location)
        }

        let replacementUnits = text.utf16.count
        if replacementUnits > 256 || text.contains("\n") || text.contains("\r") {
            insertInputReplacing(absRange: safeRange, rawText: text, showLimitMessage: true)
            return false
        }
        let resultingLength = inputLength() - safeRange.length + replacementUnits
        if resultingLength > maxInputUnits {
            insertInputReplacing(absRange: safeRange, rawText: text, showLimitMessage: true)
            return false
        }
        pendingStyleRange = NSRange(location: safeRange.location, length: replacementUnits)
        textView.typingAttributes = inputAttributes
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        guard textView === self.textView, !isMutatingText else { return }
        if let range = pendingStyleRange {
            pendingStyleRange = nil
            applyInputAttributes(to: range)
        }
        let selection = textView.selectedRange
        if selection.length == 0, selection.location >= inputStart {
            lastCursorOffset = max(0, min(selection.location - inputStart, inputLength()))
        }
        syncCopyMenu()
        if !hasActiveSelection {
            if selection.length == 0, selection.location >= inputStart {
                if stickToBottom {
                    scheduleScrollToBottom()
                }
                scrollCursorIntoViewIfNeeded()
            }
        }
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        guard textView === self.textView, !isMutatingText, !tailDetached else { return }
        let selection = textView.selectedRange
        if selection.length == 0 {
            if selection.location >= inputStart && selection.location <= inputStart + inputLength() {
                lastCursorOffset = selection.location - inputStart
                textView.typingAttributes = inputAttributes
            }
        }
        syncCopyMenu()
        scheduleCursorSnapIfNeeded()
    }

    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        // The terminal presents its own persistent Copy menu instead.
        return UIMenu(children: [])
    }

    @available(iOS 26.0, *)
    func textView(
        _ textView: UITextView,
        editMenuForTextInRanges ranges: [NSValue],
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        return UIMenu(children: [])
    }

    // MARK: - Output

    private func appendOutput(_ text: String, style: TerminalOutputStyle) {
        guard !text.isEmpty else { return }
        let attributed = attributedOutput(text, style: style)
        let storage = textView.textStorage
        let oldSelection = textView.selectedRange
        let hadRangedSelection = oldSelection.length > 0
        let savedContentOffset = textView.contentOffset
        let wasAtBottom = stickToBottom
        let insertionPoint = committedLength
        let delta = attributed.length

        isMutatingText = true
        storage.beginEditing()
        storage.insert(attributed, at: insertionPoint)
        storage.endEditing()
        committedLength += delta
        if hadRangedSelection && textView.contentOffset != savedContentOffset {
            isPreservingSelectionScroll = true
            textView.setContentOffset(savedContentOffset, animated: false)
            isPreservingSelectionScroll = false
        }

        if tailAttached {
            var desired = oldSelection
            let selectionStart = oldSelection.location
            let selectionEnd = oldSelection.location + oldSelection.length
            if oldSelection.length == 0 {
                if selectionStart >= insertionPoint {
                    desired = NSRange(location: selectionStart + delta, length: 0)
                }
            } else if selectionEnd <= insertionPoint {
                desired = oldSelection
            } else if selectionStart >= insertionPoint {
                desired = NSRange(location: selectionStart + delta, length: oldSelection.length)
            } else {
                desired = NSRange(location: selectionStart, length: oldSelection.length + delta)
            }
            if textView.selectedRange != desired {
                setSelection(desired)
            }
            if desired.length == 0 && desired.location >= inputStart {
                lastCursorOffset = max(0, min(desired.location - inputStart, inputLength()))
            }
        }
        isMutatingText = false
        syncCopyMenu()
        trimOutputIfNeeded()
        if wasAtBottom && !hasActiveSelection {
            scheduleScrollToBottom()
        }
    }

    private func trimOutputIfNeeded() {
        guard !hasActiveSelection else { return }
        guard committedLength > maxOutputChars else { return }
        let target = maxOutputChars * 2 / 3
        let dropCount = committedLength - target
        let ns = textView.textStorage.string as NSString
        let searchRange = NSRange(location: 0, length: min(dropCount, ns.length))
        let newlineRange = ns.range(of: "\n", options: [], range: searchRange)
        var removeLength = dropCount
        if newlineRange.location != NSNotFound {
            removeLength = newlineRange.location + newlineRange.length
        }
        removeLength = max(0, min(removeLength, committedLength))
        guard removeLength > 0 else { return }
        let savedCursor = currentCursorOffset()
        isMutatingText = true
        textView.textStorage.deleteCharacters(in: NSRange(location: 0, length: removeLength))
        committedLength -= removeLength
        if tailAttached {
            lastCursorOffset = savedCursor
            setSelection(NSRange(location: committedLength + promptLength + savedCursor, length: 0))
        }
        isMutatingText = false
        selectionAnchorCache = nil
    }

    private func scheduleScrollToBottom() {
        guard stickToBottom, !hasActiveSelection, !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.scrollScheduled = false
            if self.stickToBottom && !self.hasActiveSelection {
                self.scrollToBottom(animated: false)
            }
        }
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

    private func scrollCursorIntoViewIfNeeded() {
        guard tailAttached, !tailDetached else { return }
        let selection = textView.selectedRange
        guard selection.length == 0, selection.location >= inputStart else { return }
        let length = textView.textStorage.length
        let location = min(max(0, inputStart + lastCursorOffset), length)
        textView.scrollRangeToVisible(NSRange(location: location, length: 0))
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Only react to the user's own scrolling.
        guard scrollView === textView else { return }
        if isPreservingSelectionScroll {
            return
        }
        if scrollView.isTracking || scrollView.isDecelerating {
            stickToBottom = isNearBottom()
        }
        if hasActiveSelection {
            syncCopyMenu()
        }
    }
}
