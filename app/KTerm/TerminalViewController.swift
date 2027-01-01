import UIKit
import CoreText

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

// Full-screen terminal. Output, the prompt, and the line being typed all live
// in one text view, so the typed line sits at the end of the output.
final class TerminalViewController: UIViewController, UITextViewDelegate, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIAdaptivePresentationControllerDelegate {
    private let model = ConsoleModel()

    private let textView = UITextView()
    private let ctrlButton = TerminalKeyButton(type: .custom)
    private let settingsButton = UIButton(type: .system)

    private var fontSize: CGFloat = TerminalSettings.fontSize
    private var bodyFont: UIFont { TerminalSettings.bodyFont(size: fontSize) }
    private var promptFont: UIFont { TerminalSettings.promptFont(size: fontSize) }

    private let background = UIColor(red: 0.035, green: 0.040, blue: 0.045, alpha: 1)
    private let barBackground = UIColor(red: 0.06, green: 0.07, blue: 0.08, alpha: 1)
    private let outputColor = UIColor(red: 0.88, green: 0.90, blue: 0.88, alpha: 1)
    private let inputColor = UIColor(red: 0.97, green: 0.98, blue: 0.97, alpha: 1)
    private let errorColor = UIColor(red: 1.0, green: 0.38, blue: 0.38, alpha: 1)
    private let accent = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 1)
    private let folderColor = UIColor(red: 0.40, green: 0.72, blue: 1.0, alpha: 1)
    private let promptTextColor = UIColor(red: 0.92, green: 0.94, blue: 0.92, alpha: 1)

    private var inputAttributes: [NSAttributedString.Key: Any] {
        [
            .font: bodyFont,
            .foregroundColor: inputColor,
        ]
    }
    private let ansiRenderer = AnsiTextRenderer()
    private var lastReportedColumns = 0
    private var lastReportedRows = 0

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
            self?.ansiRenderer.reset()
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
        updateTerminalSize()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateTerminalSize()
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
        textView.inputAssistantItem.leadingBarButtonGroups = []
        textView.inputAssistantItem.trailingBarButtonGroups = []
        textView.keyboardType = .asciiCapable
        textView.returnKeyType = .send
        textView.delegate = self
        textView.inputAccessoryView = makeAccessoryBar()
        textView.text = ""
        textView.typingAttributes = inputAttributes
        view.addSubview(textView)

        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        if let gear = UIImage(systemName: "gearshape.fill", withConfiguration: symbolConfig) {
            settingsButton.setImage(gear, for: .normal)
        } else {
            settingsButton.setTitle("Aa", for: .normal)
            settingsButton.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        }
        settingsButton.tintColor = .white
        settingsButton.setTitleColor(.white, for: .normal)
        settingsButton.backgroundColor = barBackground.withAlphaComponent(0.88)
        settingsButton.layer.cornerRadius = 18
        settingsButton.layer.borderWidth = 0.5
        settingsButton.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        settingsButton.accessibilityLabel = "Settings"
        settingsButton.addTarget(self, action: #selector(settingsTapped), for: .touchUpInside)
        view.addSubview(settingsButton)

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
            settingsButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            settingsButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
            settingsButton.widthAnchor.constraint(equalToConstant: 36),
            settingsButton.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    // MARK: - Settings and terminal size

    @objc private func settingsTapped() {
        let settings = SettingsViewController()
        settings.onFontSizeChange = { [weak self] size in
            self?.applyFontSize(size)
        }
        settings.onClose = { [weak self] in
            self?.finishSettingsPresentation()
        }
        let nav = UINavigationController(rootViewController: settings)
        nav.overrideUserInterfaceStyle = .dark
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true) { [weak self, weak nav] in
            nav?.presentationController?.delegate = self
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishSettingsPresentation()
    }

    private func finishSettingsPresentation() {
        ensureFirstResponder()
        view.layoutIfNeeded()
        updateTerminalSize(force: true)
    }

    private func applyFontSize(_ size: CGFloat) {
        let clamped = TerminalSettings.clamp(size)
        guard abs(clamped - fontSize) > 0.01 else { return }
        fontSize = clamped
        TerminalSettings.fontSize = clamped

        let storage = textView.textStorage
        let fullRange = NSRange(location: 0, length: storage.length)
        var boldRanges: [NSRange] = []
        if fullRange.length > 0 {
            storage.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
                guard let font = value as? UIFont else { return }
                let isBold = font.fontName.localizedCaseInsensitiveContains("Bold")
                    || font.fontDescriptor.symbolicTraits.contains(.traitBold)
                if isBold {
                    boldRanges.append(range)
                }
            }
        }

        isMutatingText = true
        storage.beginEditing()
        if fullRange.length > 0 {
            storage.addAttribute(.font, value: bodyFont, range: fullRange)
            for range in boldRanges {
                storage.addAttribute(.font, value: promptFont, range: range)
            }
        }
        storage.endEditing()
        isMutatingText = false
        textView.font = bodyFont
        textView.typingAttributes = inputAttributes
        textView.setNeedsLayout()
        view.layoutIfNeeded()
        updateTerminalSize(force: true)
        scrollCursorIntoViewIfNeeded()
    }

    private func updateTerminalSize(force: Bool = false) {
        guard let size = computedTerminalSize() else { return }
        if !force && size.columns == lastReportedColumns && size.rows == lastReportedRows {
            return
        }
        lastReportedColumns = size.columns
        lastReportedRows = size.rows
        model.setTerminalSize(columns: size.columns, rows: size.rows)
    }

    private func computedTerminalSize() -> (columns: Int, rows: Int)? {
        let bounds = textView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let font = bodyFont
        let glyphWidth = glyphAdvanceWidth(for: font)
        let lineHeight = font.lineHeight
        guard glyphWidth > 0, lineHeight > 0 else { return nil }
        let insets = textView.textContainerInset
        let padding = textView.textContainer.lineFragmentPadding
        let availableWidth = bounds.width - insets.left - insets.right - padding * 2
        let availableHeight = bounds.height - insets.top - insets.bottom
        guard availableWidth > 0, availableHeight > 0 else { return nil }
        let columns = max(1, Int(floor(availableWidth / glyphWidth)))
        let rows = max(1, Int(floor(availableHeight / lineHeight)))
        return (columns, rows)
    }

    private func glyphAdvanceWidth(for font: UIFont) -> CGFloat {
        let ctFont = font as CTFont
        var character = ("M" as NSString).character(at: 0)
        var glyph: CGGlyph = 0
        if CTFontGetGlyphsForCharacters(ctFont, &character, &glyph, 1) {
            var advance = CGSize.zero
            _ = CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
            if advance.width > 0 {
                return advance.width
            }
        }
        return ("M" as NSString).size(withAttributes: [.font: font]).width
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
            return ansiRenderer.render(text, baseFont: bodyFont, baseColor: outputColor)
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
        ansiRenderer.reset()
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

    // MARK: - Text selection and taps

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer.view === textView else { return true }
        return !pointIsOnText(touch.location(in: textView))
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc private func terminalTapped(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, !tailDetached else { return }
        let point = gesture.location(in: textView)
        guard !pointIsOnText(point) else { return }
        moveCursorToInputLine()
    }

    private func pointIsOnText(_ point: CGPoint) -> Bool {
        // Use UIKit's hit test directly; glyph rectangles can miss taps near character edges.
        textView.characterRange(at: point) != nil
    }

    private func moveCursorToInputLine() {
        let length = inputLength()
        let offset = max(0, min(lastCursorOffset, length))
        setSelection(NSRange(location: inputStart + offset, length: 0))
        textView.typingAttributes = inputAttributes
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
        updateTerminalSize(force: true)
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
        if selection.length > 0 || selection.location < inputStart {
            stickToBottom = false
        } else if selection.location <= inputStart + inputLength() {
            lastCursorOffset = selection.location - inputStart
            textView.typingAttributes = inputAttributes
        }
    }

    // MARK: - Output

    private func appendOutput(_ text: String, style: TerminalOutputStyle) {
        guard !text.isEmpty else { return }
        let attributed = attributedOutput(text, style: style)
        let storage = textView.textStorage
        let oldSelection = textView.selectedRange
        let wasAtBottom = stickToBottom
        let insertionPoint = committedLength
        let delta = attributed.length

        isMutatingText = true
        storage.beginEditing()
        storage.insert(attributed, at: insertionPoint)
        storage.endEditing()
        committedLength += delta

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
        textView.contentOffset.y >= maxContentOffsetY() - 8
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

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === textView else { return }
        stickToBottom = false
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === textView else { return }
        if scrollView.isDragging || scrollView.isDecelerating {
            stickToBottom = !hasActiveSelection && isNearBottom()
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === textView else { return }
        if !decelerate {
            stickToBottom = !hasActiveSelection && isNearBottom()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === textView else { return }
        stickToBottom = !hasActiveSelection && isNearBottom()
    }
}
