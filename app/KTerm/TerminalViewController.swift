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

// Floating Copy button shown while text is selected. It lives outside the
// scrollable text view so it stays reachable while dragging handles or when
// the selection has been scrolled off screen.
private final class TerminalCopyMenuView: UIView {
    static let preferredSize = CGSize(width: 86, height: 40)
    let copyButton = UIButton(type: .system)
    private var feedbackWorkItem: DispatchWorkItem?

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
        copyButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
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
        feedbackWorkItem?.cancel()
        copyButton.setTitle("Copied", for: .normal)
        let work = DispatchWorkItem { [weak self] in
            self?.copyButton.setTitle("Copy", for: .normal)
        }
        feedbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: work)
    }
}

// ANSI SGR state for program output. The stream renderer keeps an incomplete
// escape sequence across chunk boundaries so split sequences do not leak as
// raw text.
private struct TerminalAnsiStyle {
    var foreground: UIColor?
    var background: UIColor?
    var bold = false
    var faint = false
    var italic = false
    var underline = false
    var strikethrough = false
    var reverse = false

    mutating func reset() {
        foreground = nil
        background = nil
        bold = false
        faint = false
        italic = false
        underline = false
        strikethrough = false
        reverse = false
    }
}

private enum TerminalAnsiPalette {
    static let normal: [UIColor] = [
        UIColor(red: 0.24, green: 0.26, blue: 0.28, alpha: 1),
        UIColor(red: 0.87, green: 0.32, blue: 0.32, alpha: 1),
        UIColor(red: 0.48, green: 0.78, blue: 0.39, alpha: 1),
        UIColor(red: 0.90, green: 0.76, blue: 0.42, alpha: 1),
        UIColor(red: 0.38, green: 0.58, blue: 0.90, alpha: 1),
        UIColor(red: 0.76, green: 0.45, blue: 0.86, alpha: 1),
        UIColor(red: 0.35, green: 0.75, blue: 0.78, alpha: 1),
        UIColor(red: 0.80, green: 0.82, blue: 0.80, alpha: 1),
    ]

    static let bright: [UIColor] = [
        UIColor(red: 0.45, green: 0.49, blue: 0.52, alpha: 1),
        UIColor(red: 1.00, green: 0.45, blue: 0.45, alpha: 1),
        UIColor(red: 0.70, green: 0.92, blue: 0.55, alpha: 1),
        UIColor(red: 1.00, green: 0.86, blue: 0.48, alpha: 1),
        UIColor(red: 0.55, green: 0.74, blue: 1.00, alpha: 1),
        UIColor(red: 0.90, green: 0.60, blue: 0.98, alpha: 1),
        UIColor(red: 0.55, green: 0.88, blue: 0.93, alpha: 1),
        UIColor(red: 0.97, green: 0.98, blue: 0.97, alpha: 1),
    ]

    static func color256(_ value: Int) -> UIColor {
        let index = max(0, min(value, 255))
        if index < 8 { return normal[index] }
        if index < 16 { return bright[index - 8] }
        if index < 232 {
            let cube = index - 16
            let levels: [CGFloat] = [0, 95.0 / 255.0, 135.0 / 255.0, 175.0 / 255.0, 215.0 / 255.0, 1]
            return UIColor(
                red: levels[cube / 36],
                green: levels[(cube / 6) % 6],
                blue: levels[cube % 6],
                alpha: 1
            )
        }
        let gray = CGFloat(8 + (index - 232) * 10) / 255.0
        return UIColor(white: gray, alpha: 1)
    }

    static func rgb(_ r: Int, _ g: Int, _ b: Int) -> UIColor {
        UIColor(
            red: CGFloat(max(0, min(255, r))) / 255.0,
            green: CGFloat(max(0, min(255, g))) / 255.0,
            blue: CGFloat(max(0, min(255, b))) / 255.0,
            alpha: 1
        )
    }
}

private final class TerminalAnsiRenderer {
    private var style = TerminalAnsiStyle()
    private var pending = ""

    func reset() {
        style.reset()
        pending = ""
    }

    func render(
        _ text: String,
        regularFont: UIFont,
        boldFont: UIFont,
        defaultForeground: UIColor,
        defaultBackground: UIColor
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let combined = pending + text
        pending = ""
        var index = combined.startIndex
        while index < combined.endIndex {
            let character = combined[index]
            if character == "\u{1B}" {
                let next = combined.index(after: index)
                guard next < combined.endIndex else {
                    pending = String(combined[index...])
                    break
                }
                let code = combined[next]
                if code == "[" {
                    let parsed = parseCSI(in: combined, start: combined.index(after: next))
                    if let end = parsed.end {
                        if let params = parsed.parameters {
                            applySGR(params)
                        }
                        index = end
                    } else {
                        pending = String(combined[index...])
                        break
                    }
                } else if code == "]" {
                    let end = parseOSC(in: combined, start: combined.index(after: next))
                    if let end = end {
                        index = end
                    } else {
                        pending = String(combined[index...])
                        break
                    }
                } else if code == "(" || code == ")" || code == "*" || code == "+" || code == "#" || code == "%" || code == "-" || code == "." || code == "/" {
                    let after = combined.index(after: next)
                    guard after < combined.endIndex else {
                        pending = String(combined[index...])
                        break
                    }
                    index = combined.index(after: after)
                } else {
                    index = combined.index(after: next)
                }
            } else if character == "\u{9B}" {
                let parsed = parseCSI(in: combined, start: combined.index(after: index))
                if let end = parsed.end {
                    if let params = parsed.parameters {
                        applySGR(params)
                    }
                    index = end
                } else {
                    pending = String(combined[index...])
                    break
                }
            } else {
                var plainEnd = combined.index(after: index)
                while plainEnd < combined.endIndex {
                    let nextCharacter = combined[plainEnd]
                    if nextCharacter == "\u{1B}" || nextCharacter == "\u{9B}" { break }
                    plainEnd = combined.index(after: plainEnd)
                }
                let plain = String(combined[index..<plainEnd])
                if !plain.isEmpty {
                    result.append(NSAttributedString(
                        string: plain,
                        attributes: makeAttributes(
                            regularFont: regularFont,
                            boldFont: boldFont,
                            defaultForeground: defaultForeground,
                            defaultBackground: defaultBackground
                        )
                    ))
                }
                index = plainEnd
            }
        }
        return result
    }

    private func parseCSI(in text: String, start: String.Index) -> (end: String.Index?, parameters: String?) {
        var scan = start
        while scan < text.endIndex {
            guard let scalar = text[scan].unicodeScalars.first else {
                scan = text.index(after: scan)
                continue
            }
            let value = scalar.value
            if value >= 0x40 && value <= 0x7E {
                let finalByte = text[scan]
                let end = text.index(after: scan)
                if finalByte == "m" {
                    return (end, String(text[start..<scan]))
                }
                return (end, nil)
            }
            scan = text.index(after: scan)
        }
        return (nil, nil)
    }

    private func parseOSC(in text: String, start: String.Index) -> String.Index? {
        var scan = start
        while scan < text.endIndex {
            let character = text[scan]
            if character == "\u{07}" {
                return text.index(after: scan)
            }
            if character == "\u{1B}" {
                let after = text.index(after: scan)
                if after < text.endIndex, text[after] == "\\" {
                    return text.index(after: after)
                }
            }
            scan = text.index(after: scan)
        }
        return nil
    }

    private func applySGR(_ parameters: String) {
        if parameters.isEmpty {
            style.reset()
            return
        }
        let rawParts = parameters.split(separator: ";", omittingEmptySubsequences: false)
        var codes: [Int] = []
        codes.reserveCapacity(rawParts.count)
        for part in rawParts {
            if part.isEmpty {
                codes.append(0)
            } else {
                codes.append(Int(String(part)) ?? 0)
            }
        }
        var index = 0
        while index < codes.count {
            let code = codes[index]
            switch code {
            case 0:
                style.reset()
            case 1:
                style.bold = true
            case 2:
                style.faint = true
            case 3:
                style.italic = true
            case 4:
                style.underline = true
            case 7:
                style.reverse = true
            case 9:
                style.strikethrough = true
            case 21, 22:
                style.bold = false
                style.faint = false
            case 23:
                style.italic = false
            case 24:
                style.underline = false
            case 27:
                style.reverse = false
            case 29:
                style.strikethrough = false
            case 30...37:
                style.foreground = TerminalAnsiPalette.normal[code - 30]
            case 39:
                style.foreground = nil
            case 40...47:
                style.background = TerminalAnsiPalette.normal[code - 40]
            case 49:
                style.background = nil
            case 90...97:
                style.foreground = TerminalAnsiPalette.bright[code - 90]
            case 100...107:
                style.background = TerminalAnsiPalette.bright[code - 100]
            case 38, 48:
                let isForeground = code == 38
                if index + 1 < codes.count {
                    let mode = codes[index + 1]
                    if mode == 5, index + 2 < codes.count {
                        let color = TerminalAnsiPalette.color256(codes[index + 2])
                        if isForeground { style.foreground = color } else { style.background = color }
                        index += 2
                    } else if mode == 2, index + 4 < codes.count {
                        let color = TerminalAnsiPalette.rgb(codes[index + 2], codes[index + 3], codes[index + 4])
                        if isForeground { style.foreground = color } else { style.background = color }
                        index += 4
                    } else {
                        index += 1
                    }
                }
            default:
                break
            }
            index += 1
        }
    }

    private func makeAttributes(
        regularFont: UIFont,
        boldFont: UIFont,
        defaultForeground: UIColor,
        defaultBackground: UIColor
    ) -> [NSAttributedString.Key: Any] {
        var foreground = style.foreground ?? defaultForeground
        var background = style.background
        if style.reverse {
            let swappedForeground = style.background ?? defaultBackground
            let swappedBackground = style.foreground ?? defaultForeground
            foreground = swappedForeground
            background = swappedBackground
        }
        if style.faint {
            foreground = foreground.withAlphaComponent(0.6)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: style.bold ? boldFont : regularFont,
            .foregroundColor: foreground,
        ]
        if let background = background {
            attributes[.backgroundColor] = background
        }
        if style.italic {
            attributes[.obliqueness] = 0.18
        }
        if style.underline {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.strikethrough {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }
}

// Full-screen terminal. Output, the prompt, and the line being typed all live
// in one text view, so the typed line sits at the end of the output.
final class TerminalViewController: UIViewController, UITextViewDelegate, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIAdaptivePresentationControllerDelegate {
    private let model = ConsoleModel()

    private let textView = UITextView()
    private let ctrlButton = TerminalKeyButton(type: .custom)
    private let copyMenuView = TerminalCopyMenuView()
    private let showKeyboardButton = UIButton(type: .system)
    private let ansiRenderer = TerminalAnsiRenderer()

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
    private var lastReportedColumns = 0
    private var lastReportedRows = 0

    // Text storage layout:
    // [0 ..< committedLength)            output
    // [committedLength ..< inputStart)   prompt
    // [inputStart ..< end)               the editable input line
    private var committedLength = 0
    private var committedNewlines = 0
    private var promptLength = 0
    private var tailAttached = false
    private var tailDetached = false
    private var isMutatingText = false
    private var pendingStyleRange: NSRange?
    private var lastCursorOffset = 0

    private let maxOutputChars = 100_000
    private let floodMaxOutputChars = 2_048
    private let maxOutputLines = 1_500
    private let floodMaxOutputLines = 200
    private let maxInputUnits = 8_000
    private var stickToBottom = true
    private var scrollScheduled = false

    private var queuedOutput: [(text: String, style: TerminalOutputStyle, flood: Bool)] = []
    private var queuedOutputChars = 0
    private var pendingTailRefresh = false
    private var pendingAnsiReset = false
    private var selectionSettleWorkItem: DispatchWorkItem?
    private var lastSelectionLength = 0

    private var cutBuffer = ""
    private var reverseSearchActive = false
    private var reverseSearchQuery = ""
    private var reverseSearchSavedInput = ""
    private var reverseSearchSavedCursor = 0
    private var reverseSearchMatchIndex: Int?

    private let historyKey = "KTerm.commandHistory.v1"
    private let maxHistoryCount = 200
    private var commandHistory: [String] = []
    private var historyIndex: Int?
    private var historyDraft = ""

    private var ctrlPending = false
    private var interactiveMode = false
    private var savedInteractiveStorage: NSAttributedString?
    private var savedCommittedLength = 0
    private var savedCommittedNewlines = 0
    private var savedStickToBottom = true
    private var pendingInteractiveRender = false

    private var completionDisplayRange: NSRange?

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = background
        loadHistory()
        buildViews()
        buildLayout()

        model.onAppend = { [weak self] text, style, flood in
            self?.appendOutput(text, style: style, flood: flood)
        }
        model.onClear = { [weak self] in
            self?.handleModelClear()
        }
        model.onRunningChange = { [weak self] running in
            self?.handleRunningChange(running)
        }
        model.onPromptChange = { [weak self] in
            self?.refreshPrompt()
        }
        model.onInteractiveChange = { [weak self] active in
            self?.handleInteractiveChange(active)
        }
        model.onScreenUpdate = { [weak self] emulator in
            self?.renderInteractiveScreen(emulator)
        }
        renderTail(prompt: model.promptText, input: "", cursorOffset: 0)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardDidShow(_:)),
            name: UIResponder.keyboardDidShowNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardDidHide(_:)),
            name: UIResponder.keyboardDidHideNotification,
            object: nil
        )
        model.start()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func keyboardDidShow(_ notification: Notification) {
        suppressKeyboardExtras()
        syncCopyMenu()
        showKeyboardButton.isHidden = true
        view.layoutIfNeeded()
        updateTerminalSize(force: true)
    }

    @objc private func keyboardDidHide(_ notification: Notification) {
        syncCopyMenu()
        showKeyboardButton.isHidden = false
        view.layoutIfNeeded()
        updateTerminalSize(force: true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        suppressKeyboardExtras()
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
        showKeyboardButton.isHidden = textView.isFirstResponder
        syncCopyMenu()
        updateTerminalSize()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncCopyMenu()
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
        suppressKeyboardExtras()
        textView.delegate = self
        textView.inputAccessoryView = makeAccessoryBar()
        textView.text = ""
        textView.typingAttributes = inputAttributes
        view.addSubview(textView)

        showKeyboardButton.translatesAutoresizingMaskIntoConstraints = false
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
        if let keyboardIcon = UIImage(systemName: "keyboard", withConfiguration: symbolConfig) {
            showKeyboardButton.setImage(keyboardIcon, for: .normal)
        } else {
            showKeyboardButton.setTitle("Show", for: .normal)
            showKeyboardButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        }
        showKeyboardButton.tintColor = .white
        showKeyboardButton.backgroundColor = barBackground.withAlphaComponent(0.92)
        showKeyboardButton.layer.cornerRadius = 12
        showKeyboardButton.layer.borderWidth = 0.5
        showKeyboardButton.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        showKeyboardButton.accessibilityLabel = "Show keyboard"
        showKeyboardButton.isHidden = true
        showKeyboardButton.addTarget(self, action: #selector(showKeyboardTapped), for: .touchUpInside)
        view.addSubview(showKeyboardButton)

        copyMenuView.copyButton.addTarget(self, action: #selector(copySelectionTapped), for: .touchUpInside)
        copyMenuView.isHidden = true
        view.addSubview(copyMenuView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(terminalTapped(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = self
        textView.addGestureRecognizer(tap)
    }

    private func suppressKeyboardExtras() {
        if textView.autocapitalizationType != .none { textView.autocapitalizationType = .none }
        if textView.autocorrectionType != .no { textView.autocorrectionType = .no }
        if textView.spellCheckingType != .no { textView.spellCheckingType = .no }
        if textView.smartQuotesType != .no { textView.smartQuotesType = .no }
        if textView.smartDashesType != .no { textView.smartDashesType = .no }
        if textView.smartInsertDeleteType != .no { textView.smartInsertDeleteType = .no }
        if textView.textContentType != nil { textView.textContentType = nil }
        if #available(iOS 17.0, *) {
            if textView.inlinePredictionType != .no { textView.inlinePredictionType = .no }
        }
        if #available(iOS 18.0, *) {
            if textView.writingToolsBehavior != .none { textView.writingToolsBehavior = .none }
            if textView.mathExpressionCompletionType != .no { textView.mathExpressionCompletionType = .no }
        }
        if !textView.inputAssistantItem.leadingBarButtonGroups.isEmpty {
            textView.inputAssistantItem.leadingBarButtonGroups = []
        }
        if !textView.inputAssistantItem.trailingBarButtonGroups.isEmpty {
            textView.inputAssistantItem.trailingBarButtonGroups = []
        }
        if textView.keyboardType != .asciiCapable { textView.keyboardType = .asciiCapable }
        if textView.returnKeyType != .send { textView.returnKeyType = .send }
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
            ("Hide", #selector(hideKeyboardTapped), "Hide keyboard"),
            ("Settings", #selector(settingsTapped), "Settings"),
        ]
        for (title, action, label) in keys {
            let button: TerminalKeyButton
            if title == "Ctrl" {
                button = ctrlButton
            } else {
                button = TerminalKeyButton(type: .custom)
            }
            let isSettings = title == "Settings"
            configureKeyButton(button, title: isSettings ? "" : title, action: action, label: label)
            if isSettings {
                let symbolConfig = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                if let gear = UIImage(systemName: "gearshape.fill", withConfiguration: symbolConfig) {
                    button.setImage(gear, for: .normal)
                    button.tintColor = .white
                } else {
                    button.setTitle("Aa", for: .normal)
                }
            }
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
            showKeyboardButton.widthAnchor.constraint(equalToConstant: 44),
            showKeyboardButton.heightAnchor.constraint(equalToConstant: 44),
            showKeyboardButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            showKeyboardButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -16),
        ])
    }

    // MARK: - Keyboard

    @objc private func hideKeyboardTapped() {
        clearCtrlPending()
        textView.resignFirstResponder()
    }

    @objc private func showKeyboardTapped() {
        clearCtrlPending()
        view.layoutIfNeeded()
        if textView.becomeFirstResponder() {
            showKeyboardButton.isHidden = true
        }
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
        clearCompletionDisplay()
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

    // MARK: - Completion display

    private func clearCompletionDisplay() {
        guard let range = completionDisplayRange else { return }
        completionDisplayRange = nil
        let storage = textView.textStorage
        if range.location < storage.length {
            let clamped = NSRange(location: range.location, length: min(range.length, storage.length - range.location))
            let wasMutating = isMutatingText
            isMutatingText = true
            storage.beginEditing()
            storage.deleteCharacters(in: clamped)
            storage.endEditing()
            isMutatingText = wasMutating
        }
        let inputEnd = inputStart + inputLength()
        if textView.selectedRange.location > inputEnd {
            setSelection(NSRange(location: inputEnd, length: 0))
        }
        if stickToBottom && !hasActiveSelection {
            scheduleScrollToBottom()
        } else {
            scrollCursorIntoViewIfNeeded()
        }
    }

    // Show completion matches below the input line as terminal text. The list
    // lives at the end of the text storage until the next edit, so it looks
    // like shell completion instead of a floating view.
    private func showCompletionList(_ candidates: [String]) {
        guard !candidates.isEmpty else {
            clearCompletionDisplay()
            return
        }
        guard !tailDetached, tailAttached else { return }
        clearCompletionDisplay()
        let font = bodyFont
        let measureAttributes: [NSAttributedString.Key: Any] = [.font: font]
        let gapColumns = 2
        let glyphWidth = max(1, glyphAdvanceWidth(for: font))
        let horizontalInsets = textView.textContainerInset.left + textView.textContainerInset.right + textView.textContainer.lineFragmentPadding * 2
        let availableWidth = max(glyphWidth, textView.bounds.width - horizontalInsets)
        let widths = candidates.map { ($0 as NSString).size(withAttributes: measureAttributes).width }
        let widest = widths.max() ?? 0
        let gapWidth = CGFloat(gapColumns) * glyphWidth
        let cellWidth = widest + gapWidth
        let columns = max(1, min(candidates.count, Int(floor((availableWidth + gapWidth) / max(1, cellWidth)))))
        let rowCount = (candidates.count + columns - 1) / columns
        let block = NSMutableAttributedString()
        let separatorAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: outputColor,
        ]
        block.append(NSAttributedString(string: "\n", attributes: separatorAttributes))
        for row in 0..<rowCount {
            for column in 0..<columns {
                let index = row * columns + column
                guard index < candidates.count else { break }
                let item = candidates[index]
                let color = item.hasSuffix("/") ? folderColor : outputColor
                block.append(NSAttributedString(string: item, attributes: [
                    .font: font,
                    .foregroundColor: color,
                ]))
                if column < columns - 1 && index < candidates.count - 1 {
                    let spaces = max(gapColumns, Int(ceil((cellWidth - widths[index]) / glyphWidth)))
                    block.append(NSAttributedString(
                        string: String(repeating: " ", count: spaces),
                        attributes: separatorAttributes
                    ))
                }
            }
            if row < rowCount - 1 {
                block.append(NSAttributedString(string: "\n", attributes: separatorAttributes))
            }
        }
        let storage = textView.textStorage
        let location = storage.length
        isMutatingText = true
        storage.beginEditing()
        storage.append(block)
        storage.endEditing()
        completionDisplayRange = NSRange(location: location, length: block.length)
        isMutatingText = false
        textView.typingAttributes = inputAttributes
        if stickToBottom && !hasActiveSelection {
            scheduleScrollToBottom()
        } else {
            scrollCursorIntoViewIfNeeded()
        }
    }

    // MARK: - Prompt and tail

    private var inputStart: Int {
        committedLength + promptLength
    }

    private var hasActiveSelection: Bool {
        textView.selectedRange.length > 0
    }

    private func inputLength() -> Int {
        max(0, textView.textStorage.length - inputStart - (completionDisplayRange?.length ?? 0))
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
        if prompt.hasPrefix("(reverse-i-search)") || prompt.hasPrefix("(failed reverse-i-search)") {
            let failed = prompt.hasPrefix("(failed reverse-i-search)")
            result.append(NSAttributedString(string: prompt, attributes: [
                .font: promptFont,
                .foregroundColor: failed ? errorColor : folderColor,
            ]))
            return result
        }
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
            return ansiRenderer.render(
                text,
                regularFont: bodyFont,
                boldFont: promptFont,
                defaultForeground: outputColor,
                defaultBackground: background
            )
        }
    }

    private func renderTail(prompt: String, input: String, cursorOffset: Int?) {
        guard !tailDetached else { return }
        let storage = textView.textStorage
        let oldSelection = textView.selectedRange
        let oldInputStart = inputStart
        let oldCursorOffset = lastCursorOffset
        completionDisplayRange = nil
        isMutatingText = true
        storage.beginEditing()
        if storage.length > committedLength {
            storage.deleteCharacters(in: NSRange(location: committedLength, length: storage.length - committedLength))
        } else if committedLength > storage.length {
            committedLength = storage.length
            committedNewlines = newlineCount(in: storage.string)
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
        syncCopyMenu()
        if stickToBottom && !hasActiveSelection {
            scheduleScrollToBottom()
        }
    }

    private func removeTail() {
        completionDisplayRange = nil
        let storage = textView.textStorage
        if storage.length > committedLength {
            isMutatingText = true
            storage.deleteCharacters(in: NSRange(location: committedLength, length: storage.length - committedLength))
            isMutatingText = false
        } else if committedLength > storage.length {
            committedLength = storage.length
            committedNewlines = newlineCount(in: storage.string)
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
        if hasActiveSelection {
            pendingTailRefresh = true
            return
        }
        if reverseSearchActive {
            renderReverseSearchDisplay()
            return
        }
        let input = tailAttached ? currentInputText() : ""
        let cursor = tailAttached ? currentCursorOffset() : input.utf16.count
        renderTail(prompt: model.promptText, input: input, cursorOffset: cursor)
    }

    private func handleRunningChange(_ running: Bool) {
        if !running {
            if hasActiveSelection || !queuedOutput.isEmpty {
                pendingAnsiReset = true
            } else {
                ansiRenderer.reset()
            }
        }
        refreshPrompt()
    }

    // MARK: - Interactive full-screen programs

    private func handleInteractiveChange(_ active: Bool) {
        if active {
            guard !interactiveMode else { return }
            collapseSelectionForAction()
            hideCopyMenu()
            cancelSelectionSettle()
            if tailAttached {
                removeTail()
            }
            savedInteractiveStorage = NSAttributedString(attributedString: textView.textStorage)
            savedCommittedLength = committedLength
            savedCommittedNewlines = committedNewlines
            savedStickToBottom = stickToBottom
            interactiveMode = true
            pendingInteractiveRender = false
            tailDetached = true
            isMutatingText = true
            textView.textStorage.setAttributedString(NSAttributedString())
            committedLength = 0
            committedNewlines = 0
            promptLength = 0
            tailAttached = false
            isMutatingText = false
            textView.tintColor = .clear
            textView.isScrollEnabled = false
            textView.selectedRange = NSRange(location: 0, length: 0)
            textView.setContentOffset(.zero, animated: false)
            ensureFirstResponder()
            view.layoutIfNeeded()
            updateTerminalSize(force: true)
        } else {
            guard interactiveMode else { return }
            interactiveMode = false
            pendingInteractiveRender = false
            textView.isScrollEnabled = true
            textView.tintColor = accent
            isMutatingText = true
            if let saved = savedInteractiveStorage {
                textView.textStorage.setAttributedString(saved)
            } else {
                textView.textStorage.setAttributedString(NSAttributedString())
            }
            let savedLength = min(savedCommittedLength, textView.textStorage.length)
            if savedLength < textView.textStorage.length {
                textView.textStorage.deleteCharacters(in: NSRange(location: savedLength, length: textView.textStorage.length - savedLength))
            }
            committedLength = savedLength
            committedNewlines = savedCommittedNewlines
            promptLength = 0
            tailAttached = false
            tailDetached = false
            lastCursorOffset = 0
            savedInteractiveStorage = nil
            isMutatingText = false
            stickToBottom = savedStickToBottom
            ansiRenderer.reset()
            attachFreshTail()
            if stickToBottom {
                scheduleScrollToBottom()
            }
            ensureFirstResponder()
            view.layoutIfNeeded()
            updateTerminalSize(force: true)
        }
    }

    private func interactiveColor(_ color: TerminalColor?) -> UIColor? {
        switch color {
        case .none:
            return nil
        case .some(.indexed(let value)):
            return TerminalAnsiPalette.color256(value)
        case .some(.rgb(let r, let g, let b)):
            return TerminalAnsiPalette.rgb(r, g, b)
        }
    }

    private func interactiveAttributes(
        style: TerminalStyle,
        regularFont: UIFont,
        boldFont: UIFont
    ) -> [NSAttributedString.Key: Any] {
        var foreground = interactiveColor(style.foreground) ?? outputColor
        var backgroundColor = interactiveColor(style.background) ?? background
        if style.inverse {
            swap(&foreground, &backgroundColor)
        }
        if style.dim {
            foreground = foreground.withAlphaComponent(0.65)
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: style.bold ? boldFont : regularFont,
            .foregroundColor: foreground,
            .backgroundColor: backgroundColor,
        ]
        if style.italic {
            attributes[.obliqueness] = 0.18
        }
        if style.underline {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.strikethrough {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }

    private func renderInteractiveScreen(_ emulator: TerminalEmulator) {
        guard interactiveMode else { return }
        let regularFont = bodyFont
        let boldFont = promptFont
        let result = NSMutableAttributedString()
        var runText = ""
        var runStyle: TerminalStyle?

        func appendRun() {
            guard !runText.isEmpty, let style = runStyle else {
                runText = ""
                runStyle = nil
                return
            }
            result.append(NSAttributedString(
                string: runText,
                attributes: interactiveAttributes(style: style, regularFont: regularFont, boldFont: boldFont)
            ))
            runText = ""
            runStyle = nil
        }

        for row in 0..<emulator.rows {
            for column in 0..<emulator.columns {
                let cell = emulator.cell(row: row, column: column)
                var style = cell.style
                if emulator.cursorVisible && emulator.cursorRow == row && emulator.cursorColumn == column {
                    style.inverse.toggle()
                }
                if runStyle == nil || runStyle! != style {
                    appendRun()
                    runStyle = style
                }
                runText.append(cell.character)
            }
            appendRun()
            if row < emulator.rows - 1 {
                result.append(NSAttributedString(string: "\n", attributes: [
                    .font: regularFont,
                    .foregroundColor: outputColor,
                    .backgroundColor: background,
                ]))
            }
        }

        isMutatingText = true
        textView.textStorage.beginEditing()
        textView.textStorage.setAttributedString(result)
        textView.textStorage.endEditing()
        committedLength = textView.textStorage.length
        committedNewlines = 0
        promptLength = 0
        tailAttached = false
        isMutatingText = false
        textView.typingAttributes = [
            .font: regularFont,
            .foregroundColor: outputColor,
            .backgroundColor: background,
        ]
        if textView.selectedRange.length != 0 {
            textView.selectedRange = NSRange(location: 0, length: 0)
        }
        textView.setContentOffset(.zero, animated: false)
    }

    private func handleModelClear() {
        cancelSelectionSettle()
        let hadTail = tailAttached && !tailDetached
        let input = hadTail ? currentInputText() : ""
        let cursor = hadTail ? currentCursorOffset() : 0
        clearCompletionDisplay()
        queuedOutput.removeAll(keepingCapacity: false)
        queuedOutputChars = 0
        pendingTailRefresh = false
        pendingAnsiReset = false
        ansiRenderer.reset()
        isMutatingText = true
        textView.textStorage.setAttributedString(NSAttributedString())
        committedLength = 0
        committedNewlines = 0
        promptLength = 0
        tailAttached = false
        isMutatingText = false
        if !tailDetached {
            renderTail(prompt: model.promptText, input: input, cursorOffset: cursor)
        }
        stickToBottom = true
        hideCopyMenu()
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
        clearCompletionDisplay()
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
        syncCopyMenu()
        scheduleSelectionSettleIfNeeded()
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
        clearCompletionDisplay()
        resetHistoryPosition()
        setInputText("", cursorOffset: 0)
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
    }

    private func moveInputCursor(to offset: Int) {
        clearCompletionDisplay()
        let length = inputLength()
        let target = max(0, min(offset, length))
        lastCursorOffset = target
        setSelection(NSRange(location: inputStart + target, length: 0))
        textView.typingAttributes = inputAttributes
        syncCopyMenu()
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
        let end = inputStart + inputLength()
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
        let end = inputStart + inputLength()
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

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer.view === textView else { return true }
        let point = touch.location(in: textView)
        if pointIsOnText(point) { return false }
        if hasActiveSelection && pointIsNearSelection(point) { return false }
        return true
    }

    private func pointIsNearSelection(_ point: CGPoint) -> Bool {
        guard let selectedRange = textView.selectedTextRange else { return false }
        let rects = textView.selectionRects(for: selectedRange)
            .map { $0.rect }
            .filter { !$0.isNull && !$0.isInfinite && $0.width > 0.5 && $0.height > 0.5 }
        guard let first = rects.min(by: { $0.minY < $1.minY }),
              let last = rects.max(by: { $0.maxY < $1.maxY }) else {
            return false
        }
        let radiusSquared: CGFloat = 34 * 34
        let start = CGPoint(x: first.minX, y: first.maxY)
        let end = CGPoint(x: last.maxX, y: last.maxY)
        let startDX = point.x - start.x
        let startDY = point.y - start.y
        if startDX * startDX + startDY * startDY <= radiusSquared { return true }
        let endDX = point.x - end.x
        let endDY = point.y - end.y
        return endDX * endDX + endDY * endDY <= radiusSquared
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
        if reverseSearchActive {
            cancelReverseSearch()
        }
        moveCursorToInputLine()
    }

    private func pointIsOnText(_ point: CGPoint) -> Bool {
        guard textView.bounds.contains(point), textView.textStorage.length > 0 else { return false }
        let container = textView.textContainer
        let layoutManager = textView.layoutManager
        let containerPoint = CGPoint(
            x: point.x - textView.textContainerInset.left,
            y: point.y - textView.textContainerInset.top
        )
        let glyphIndex = layoutManager.glyphIndex(for: containerPoint, in: container, fractionOfDistanceThroughGlyph: nil)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return false }
        let candidateIndices = [glyphIndex, glyphIndex - 1, glyphIndex + 1].filter {
            $0 >= 0 && $0 < layoutManager.numberOfGlyphs
        }
        for candidate in candidateIndices {
            let rect = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: candidate, length: 1),
                in: container
            )
            if rect.insetBy(dx: -2, dy: -2).contains(containerPoint) {
                return true
            }
        }
        return false
    }

    private func moveCursorToInputLine() {
        cancelSelectionSettle()
        clearCompletionDisplay()
        let length = inputLength()
        let offset = max(0, min(lastCursorOffset, length))
        setSelection(NSRange(location: inputStart + offset, length: 0))
        textView.typingAttributes = inputAttributes
        flushDeferredUpdatesIfReady()
        ensureFirstResponder()
        scrollCursorIntoViewIfNeeded()
        syncCopyMenu()
    }

    @objc private func copySelectionTapped() {
        let range = textView.selectedRange
        let storage = textView.textStorage
        let location = max(0, min(range.location, storage.length))
        let length = max(0, min(range.length, storage.length - location))
        guard length > 0 else {
            syncCopyMenu()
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
        let range = textView.selectedRange
        guard range.length > 0, textView.selectedTextRange != nil else {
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
        let visible = textView.convert(textView.bounds, to: view)
        guard visible.width >= size.width + 8, visible.height >= size.height + 8 else {
            hideCopyMenu()
            return
        }
        let selectedRects = selectionRects(for: range)
            .map { textView.convert($0, to: view) }
            .filter { !$0.isNull && !$0.isInfinite && $0.width > 0.5 && $0.height > 0.5 }
        let visibleRects = selectedRects.filter { $0.maxY > visible.minY && $0.minY < visible.maxY }
        let margin: CGFloat = 8
        var origin = CGPoint(x: visible.midX - size.width / 2, y: visible.minY + margin)
        if let firstVisible = visibleRects.min(by: { $0.minY < $1.minY }),
           let lastVisible = visibleRects.max(by: { $0.maxY < $1.maxY }) {
            let aboveY = firstVisible.minY - size.height - margin
            let belowY = lastVisible.maxY + bodyFont.lineHeight + margin
            if aboveY >= visible.minY + 4 {
                origin = CGPoint(x: firstVisible.midX - size.width / 2, y: aboveY)
            } else if belowY + size.height <= visible.maxY - 4 {
                origin = CGPoint(x: lastVisible.midX - size.width / 2, y: belowY)
            } else {
                origin = CGPoint(x: visible.maxX - size.width - margin, y: visible.minY + margin)
            }
        } else if let first = selectedRects.min(by: { $0.minY < $1.minY }), first.maxY <= visible.minY {
            origin = CGPoint(x: visible.midX - size.width / 2, y: visible.minY + margin)
        } else {
            origin = CGPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - margin)
        }
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let minX = max(visible.minX, safe.minX) + margin
        let maxX = min(visible.maxX, safe.maxX) - size.width - margin
        if minX <= maxX {
            origin.x = max(minX, min(origin.x, maxX))
        } else {
            origin.x = max(visible.minX + margin, min(origin.x, visible.maxX - size.width - margin))
        }
        origin.y = max(visible.minY + 4, min(origin.y, visible.maxY - size.height - 4))
        let frame = CGRect(origin: origin, size: size)
        if copyMenuView.frame != frame {
            copyMenuView.frame = frame
        }
        if copyMenuView.isHidden {
            copyMenuView.isHidden = false
        }
    }

    private func selectionRects(for range: NSRange) -> [CGRect] {
        guard range.length > 0, let selectedRange = textView.selectedTextRange else { return [] }
        return textView.selectionRects(for: selectedRange)
            .map { $0.rect }
            .filter { !$0.isNull && !$0.isInfinite && $0.width > 0.5 && $0.height > 0.5 }
    }

    private func cancelSelectionSettle() {
        selectionSettleWorkItem?.cancel()
        selectionSettleWorkItem = nil
    }

    private func scheduleSelectionSettleIfNeeded() {
        guard !queuedOutput.isEmpty || pendingTailRefresh else { return }
        cancelSelectionSettle()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.selectionSettleWorkItem = nil
            self.flushDeferredUpdatesIfReady()
        }
        selectionSettleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func collapseSelectionForAction() {
        if hasActiveSelection {
            cancelSelectionSettle()
            let offset = max(0, min(lastCursorOffset, inputLength()))
            setSelection(NSRange(location: inputStart + offset, length: 0))
        }
        flushDeferredUpdatesIfReady()
    }

    private func flushDeferredUpdatesIfReady() {
        guard !hasActiveSelection else { return }
        cancelSelectionSettle()
        if !queuedOutput.isEmpty {
            let items = queuedOutput
            queuedOutput.removeAll(keepingCapacity: true)
            queuedOutputChars = 0
            for item in items {
                appendOutputNow(item.text, style: item.style, flood: item.flood)
            }
        }
        if pendingTailRefresh {
            pendingTailRefresh = false
            refreshPrompt()
        }
        if pendingAnsiReset {
            pendingAnsiReset = false
            ansiRenderer.reset()
        }
        syncCopyMenu()
    }

    private func trimQueuedOutput(limit: Int) {
        while queuedOutputChars > limit && queuedOutput.count > 1 {
            let removed = queuedOutput.removeFirst()
            queuedOutputChars -= removed.text.utf16.count
        }
    }

    // MARK: - Reverse history search

    private func reverseSearchDisplayInput() -> String {
        if let index = reverseSearchMatchIndex, commandHistory.indices.contains(index) {
            return commandHistory[index]
        }
        return reverseSearchSavedInput
    }

    @discardableResult
    private func updateReverseSearchMatchIndex() -> Bool {
        if commandHistory.isEmpty {
            reverseSearchMatchIndex = nil
            return false
        }
        if reverseSearchQuery.isEmpty {
            reverseSearchMatchIndex = commandHistory.count - 1
            return true
        }
        for index in commandHistory.indices.reversed() {
            if commandHistory[index].contains(reverseSearchQuery) {
                reverseSearchMatchIndex = index
                return true
            }
        }
        reverseSearchMatchIndex = nil
        return false
    }

    private func reverseSearchPromptText() -> String {
        let label = reverseSearchMatchIndex != nil ? "(reverse-i-search)" : "(failed reverse-i-search)"
        return "\(label)'\(reverseSearchQuery)': "
    }

    private func renderReverseSearchDisplay() {
        guard reverseSearchActive else { return }
        let displayed = reverseSearchDisplayInput()
        renderTail(
            prompt: reverseSearchPromptText(),
            input: displayed,
            cursorOffset: displayed.utf16.count
        )
        textView.typingAttributes = inputAttributes
        scrollCursorIntoViewIfNeeded()
        syncCopyMenu()
    }

    private func enterReverseSearch() {
        if reverseSearchActive {
            reverseSearchCycleOlder()
            return
        }
        let savedInput = currentInputText()
        let savedCursor: Int
        if !hasActiveSelection, textView.selectedRange.location >= inputStart {
            savedCursor = currentCursorOffset()
        } else {
            savedCursor = max(0, min(lastCursorOffset, inputLength()))
        }
        collapseSelectionForAction()
        reverseSearchActive = true
        reverseSearchQuery = ""
        reverseSearchSavedInput = savedInput
        reverseSearchSavedCursor = savedCursor
        reverseSearchMatchIndex = nil
        updateReverseSearchMatchIndex()
        renderReverseSearchDisplay()
    }

    private func cancelReverseSearch() {
        guard reverseSearchActive else { return }
        let savedInput = reverseSearchSavedInput
        let savedCursor = reverseSearchSavedCursor
        reverseSearchActive = false
        reverseSearchQuery = ""
        reverseSearchSavedInput = ""
        reverseSearchSavedCursor = 0
        reverseSearchMatchIndex = nil
        renderTail(prompt: model.promptText, input: savedInput, cursorOffset: savedCursor)
        textView.typingAttributes = inputAttributes
        scrollCursorIntoViewIfNeeded()
        syncCopyMenu()
    }

    private func acceptReverseSearchForSend() {
        guard reverseSearchActive else { return }
        let line = reverseSearchDisplayInput()
        reverseSearchActive = false
        reverseSearchQuery = ""
        reverseSearchSavedInput = ""
        reverseSearchSavedCursor = 0
        reverseSearchMatchIndex = nil
        renderTail(prompt: model.promptText, input: line, cursorOffset: line.utf16.count)
        textView.typingAttributes = inputAttributes
    }

    private func reverseSearchCycleOlder() {
        guard reverseSearchActive, !commandHistory.isEmpty else { return }
        let start = (reverseSearchMatchIndex ?? commandHistory.count) - 1
        if start >= 0 {
            for index in stride(from: start, through: 0, by: -1) {
                if reverseSearchQuery.isEmpty || commandHistory[index].contains(reverseSearchQuery) {
                    reverseSearchMatchIndex = index
                    break
                }
            }
        }
        renderReverseSearchDisplay()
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
        clearCompletionDisplay()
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
        clearCompletionDisplay()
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
        clearCompletionDisplay()
        guard textView.markedTextRange == nil else { return }
        if model.isInteractiveProgramRunning {
            model.sendReturn()
            ensureFirstResponder()
            return
        }
        if reverseSearchActive {
            acceptReverseSearchForSend()
        }
        collapseSelectionForAction()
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
        clearCompletionDisplay()
        if reverseSearchActive {
            cancelReverseSearch()
            ensureFirstResponder()
            return
        }
        collapseSelectionForAction()
        resetHistoryPosition()
        stickToBottom = true
        if model.isProgramRunning {
            model.interrupt()
            ensureFirstResponder()
            return
        }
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
        if reverseSearchActive {
            cancelReverseSearch()
            ensureFirstResponder()
            return
        }
        if completionDisplayRange != nil {
            clearCompletionDisplay()
            ensureFirstResponder()
            return
        }
        if model.isProgramRunning {
            model.sendEscape()
        } else {
            clearInputLine()
        }
        ensureFirstResponder()
    }

    @objc private func leftTapped() {
        clearCtrlPending()
        if model.isInteractiveProgramRunning {
            model.sendArrowKey(.left)
            ensureFirstResponder()
            return
        }
        if reverseSearchActive { cancelReverseSearch() }
        moveInputCursor(by: -1)
        ensureFirstResponder()
    }

    @objc private func rightTapped() {
        clearCtrlPending()
        if model.isInteractiveProgramRunning {
            model.sendArrowKey(.right)
            ensureFirstResponder()
            return
        }
        if reverseSearchActive { cancelReverseSearch() }
        moveInputCursor(by: 1)
        ensureFirstResponder()
    }

    @objc private func historyUpTapped() {
        clearCtrlPending()
        if model.isInteractiveProgramRunning {
            model.sendArrowKey(.up)
            ensureFirstResponder()
            return
        }
        if reverseSearchActive { cancelReverseSearch() }
        historyUp()
        ensureFirstResponder()
    }

    @objc private func historyDownTapped() {
        clearCtrlPending()
        if model.isInteractiveProgramRunning {
            model.sendArrowKey(.down)
            ensureFirstResponder()
            return
        }
        if reverseSearchActive { cancelReverseSearch() }
        historyDown()
        ensureFirstResponder()
    }

    @objc private func pasteTapped() {
        clearCtrlPending()
        clearCompletionDisplay()
        if reverseSearchActive { cancelReverseSearch() }
        guard let raw = UIPasteboard.general.string, !raw.isEmpty else {
            ensureFirstResponder()
            return
        }
        if model.isInteractiveProgramRunning {
            model.sendText(raw)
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
        if model.isInteractiveProgramRunning {
            if scalar == "c" || scalar == "C" {
                clearCtrlPending()
                model.interrupt()
                return true
            }
            model.sendControlByte(UInt8(scalar.value & 0x1F))
            return true
        }
        if reverseSearchActive {
            switch scalar {
            case "c", "C":
                cancelReverseSearch()
            case "r", "R":
                reverseSearchCycleOlder()
            default:
                break
            }
            return true
        }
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
        case "y", "Y":
            controlPasteCut()
            return true
        case "r", "R":
            enterReverseSearch()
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
    @objc private func ctrlRPressed() { runControlShortcut("r") }
    @objc private func ctrlUPressed() { runControlShortcut("u") }
    @objc private func ctrlWPressed() { runControlShortcut("w") }
    @objc private func ctrlYPressed() { runControlShortcut("y") }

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
        let range = NSRange(location: index, length: cursor - index)
        if range.length > 0 {
            cutBuffer = ns.substring(with: range)
        }
        deleteInput(range: range, cursor: index)
    }

    private func controlDeleteToStart() {
        let cursor = currentCursorOffset()
        guard cursor > 0 else { return }
        let ns = currentInputText() as NSString
        let range = NSRange(location: 0, length: cursor)
        cutBuffer = ns.substring(with: range)
        deleteInput(range: range, cursor: 0)
    }

    private func controlDeleteToEnd() {
        let length = inputLength()
        let cursor = currentCursorOffset()
        guard cursor < length else { return }
        let ns = currentInputText() as NSString
        let range = NSRange(location: cursor, length: length - cursor)
        cutBuffer = ns.substring(with: range)
        deleteInput(range: range, cursor: cursor)
    }

    private func controlPasteCut() {
        guard !cutBuffer.isEmpty else { return }
        let range = inputSelectionAbsRange()
        insertInputReplacing(absRange: range, rawText: cutBuffer, showLimitMessage: true)
    }

    private func controlClearScreen() {
        cancelSelectionSettle()
        let input = currentInputText()
        let cursor = currentCursorOffset()
        clearCompletionDisplay()
        queuedOutput.removeAll(keepingCapacity: false)
        queuedOutputChars = 0
        pendingTailRefresh = false
        pendingAnsiReset = false
        ansiRenderer.reset()
        hideCopyMenu()
        isMutatingText = true
        textView.textStorage.setAttributedString(NSAttributedString())
        committedLength = 0
        committedNewlines = 0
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
            ("r", #selector(ctrlRPressed), "Reverse history search"),
            ("u", #selector(ctrlUPressed), "Delete to start of line"),
            ("w", #selector(ctrlWPressed), "Delete word before cursor"),
            ("y", #selector(ctrlYPressed), "Paste cut text"),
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
        if model.isInteractiveProgramRunning {
            model.sendTabKey()
            ensureFirstResponder()
            return
        }
        if reverseSearchActive {
            cancelReverseSearch()
            ensureFirstResponder()
            return
        }
        let length = inputLength()
        let selection = textView.selectedRange
        guard selection.length == 0, selection.location == inputStart + length else {
            ensureFirstResponder()
            return
        }
        let text = currentInputText()
        let context = completionContext(for: text)
        if context.isFirstWord && !isPathCompletion(context.prefix) {
            let matches = model.commandCompletions(for: context.prefix)
            guard !matches.isEmpty else {
                clearCompletionDisplay()
                ensureFirstResponder()
                return
            }
            if matches.count == 1 {
                clearCompletionDisplay()
                replaceToken(in: text, from: context.rawStart, with: matches[0] + " ")
            } else {
                if let common = longestCommonPrefix(matches), common.count > context.prefix.count {
                    replaceToken(in: text, from: context.rawStart, with: common)
                }
                showCompletionList(matches)
            }
            ensureFirstResponder()
            return
        }

        let matches = model.completionCandidates(for: context.prefix)
        guard !matches.isEmpty else {
            clearCompletionDisplay()
            ensureFirstResponder()
            return
        }
        if matches.count == 1 {
            clearCompletionDisplay()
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
        }
        showCompletionList(matches)
        ensureFirstResponder()
    }

    private func isPathCompletion(_ prefix: String) -> Bool {
        prefix.hasPrefix("./")
            || prefix.hasPrefix("../")
            || prefix.hasPrefix("/")
            || prefix.hasPrefix("~")
            || prefix.contains("/")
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
        if model.isInteractiveProgramRunning {
            if text == "\n" || text == "\r" {
                clearCtrlPending()
                model.sendReturn()
                ensureFirstResponder()
                return false
            }
            if text == "\t" {
                clearCtrlPending()
                model.sendTabKey()
                ensureFirstResponder()
                return false
            }
            if ctrlPending, text.utf16.count == 1, let scalar = text.unicodeScalars.first {
                clearCtrlPending()
                _ = handleControlCharacter(scalar)
                ensureFirstResponder()
                return false
            }
            if ctrlPending {
                clearCtrlPending()
            }
            if text.isEmpty {
                model.sendBackspace()
                ensureFirstResponder()
                return false
            }
            model.sendText(text)
            ensureFirstResponder()
            return false
        }
        if textView.markedTextRange != nil {
            return true
        }
        if text != "\t" {
            clearCompletionDisplay()
        }
        if reverseSearchActive {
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
            if text == "\n" || text == "\r" {
                send()
                return false
            }
            if text == "\t" {
                return false
            }
            if text.isEmpty {
                if !reverseSearchQuery.isEmpty {
                    reverseSearchQuery.removeLast()
                    updateReverseSearchMatchIndex()
                }
                renderReverseSearchDisplay()
                return false
            }
            let cleaned = cleanedInputText(text)
            if !cleaned.isEmpty {
                reverseSearchQuery += cleaned
                updateReverseSearchMatchIndex()
            }
            renderReverseSearchDisplay()
            return false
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
        let end = inputStart + inputLength()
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

    func textViewDidBeginEditing(_ textView: UITextView) {
        guard textView === self.textView else { return }
        suppressKeyboardExtras()
        syncCopyMenu()
    }

    func textViewDidChange(_ textView: UITextView) {
        guard textView === self.textView, !isMutatingText else { return }
        suppressKeyboardExtras()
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
        syncCopyMenu()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        guard textView === self.textView, !isMutatingText, !tailDetached else { return }
        let selection = textView.selectedRange
        let hadSelection = lastSelectionLength > 0
        let hasSelection = selection.length > 0
        lastSelectionLength = selection.length
        if hasSelection || selection.location < inputStart {
            stickToBottom = false
        } else if selection.location <= inputStart + inputLength() {
            lastCursorOffset = selection.location - inputStart
            textView.typingAttributes = inputAttributes
        }
        if hadSelection != hasSelection {
            suppressKeyboardExtras()
        }
        if hasSelection {
            cancelSelectionSettle()
            syncCopyMenu()
        } else {
            syncCopyMenu()
            scheduleSelectionSettleIfNeeded()
        }
    }

    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        guard textView === self.textView else { return nil }
        // The terminal shows its own persistent Copy button instead of a menu
        // that disappears when the selection scrolls off screen.
        return UIMenu(children: [])
    }

    @available(iOS 26.0, *)
    func textView(
        _ textView: UITextView,
        editMenuForTextInRanges ranges: [NSValue],
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        guard textView === self.textView else { return nil }
        return UIMenu(children: [])
    }

    // MARK: - Output

    private func appendOutput(_ text: String, style: TerminalOutputStyle, flood: Bool = false) {
        guard !text.isEmpty, !interactiveMode else { return }
        if hasActiveSelection {
            queuedOutput.append((text: text, style: style, flood: flood))
            queuedOutputChars += text.utf16.count
            let limit = flood ? floodMaxOutputChars : maxOutputChars
            if queuedOutputChars > limit {
                trimQueuedOutput(limit: limit)
            }
            return
        }
        appendOutputNow(text, style: style, flood: flood)
    }

    private func appendOutputNow(_ text: String, style: TerminalOutputStyle, flood: Bool = false) {
        guard !text.isEmpty else { return }
        clearCompletionDisplay()
        if interactiveMode { return }
        if style != .normal {
            ansiRenderer.reset()
        }
        let limit = flood ? floodMaxOutputChars : maxOutputChars
        let lineLimit = flood ? floodMaxOutputLines : maxOutputLines
        let boundedText: String
        if text.utf16.count > limit {
            boundedText = String(text.suffix(limit / 2))
        } else {
            boundedText = text
        }
        let attributed = attributedOutput(boundedText, style: style)
        guard attributed.length > 0 else { return }
        let storage = textView.textStorage
        let oldSelection = textView.selectedRange
        let wasAtBottom = stickToBottom
        let insertionPoint = committedLength
        let delta = attributed.length
        let addedNewlines = newlineCount(in: attributed.string)

        isMutatingText = true
        storage.beginEditing()
        storage.insert(attributed, at: insertionPoint)
        storage.endEditing()
        committedLength += delta
        committedNewlines += addedNewlines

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
        trimOutputIfNeeded(limit: limit, lineLimit: lineLimit)
        syncCopyMenu()
        if wasAtBottom && !hasActiveSelection {
            scheduleScrollToBottom()
        }
    }

    private func newlineCount(in text: String) -> Int {
        var count = 0
        for byte in text.utf8 where byte == 0x0A {
            count += 1
        }
        return count
    }

    private func trimOutputIfNeeded(limit: Int? = nil, lineLimit: Int? = nil) {
        guard !hasActiveSelection else { return }
        let cap = limit ?? maxOutputChars
        let lineCap = lineLimit ?? maxOutputLines
        let overChars = committedLength > cap
        let overLines = committedNewlines > lineCap
        guard overChars || overLines else { return }
        var dropCount = overChars ? committedLength - cap / 2 : 0
        if overLines {
            // Drop roughly enough characters to bring the line count down by half.
            let surplus = committedNewlines - lineCap / 2
            if surplus > 0 {
                let proportion = min(1.0, Double(surplus) / Double(max(1, committedNewlines)))
                dropCount = max(dropCount, Int(Double(committedLength) * proportion))
            }
        }
        dropCount = max(1, min(dropCount, max(0, committedLength - 1)))
        let ns = textView.textStorage.string as NSString
        let searchRange = NSRange(location: 0, length: min(dropCount, ns.length))
        // Delete up to the newest newline in the dropped prefix; searching
        // forward would only remove the first line and let output grow forever.
        let newlineRange = ns.range(of: "\n", options: [.backwards], range: searchRange)
        var removeLength = dropCount
        if newlineRange.location != NSNotFound {
            removeLength = newlineRange.location + newlineRange.length
        }
        removeLength = max(0, min(removeLength, committedLength))
        guard removeLength > 0 else { return }
        let removedNewlines = newlineCount(in: ns.substring(with: NSRange(location: 0, length: removeLength)))
        let savedCursor = currentCursorOffset()
        isMutatingText = true
        textView.textStorage.beginEditing()
        textView.textStorage.deleteCharacters(in: NSRange(location: 0, length: removeLength))
        textView.textStorage.endEditing()
        committedLength -= removeLength
        committedNewlines = max(0, committedNewlines - removedNewlines)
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
        if hasActiveSelection {
            syncCopyMenu()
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
