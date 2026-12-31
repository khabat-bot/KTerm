import UIKit

// Full-screen console built with UIKit so the keyboard, rotation, and scrolling
// behave reliably on every screen size.
final class TerminalViewController: UIViewController, UITextFieldDelegate, UITextViewDelegate, UIScrollViewDelegate {
    private let model = ConsoleModel()

    private let textView = UITextView()
    private let inputBar = UIView()
    private let topBorder = UIView()
    private let promptLabel = UILabel()
    private let textField = UITextField()
    private let sendButton = UIButton(type: .system)

    private let outputFont = UIFont.monospacedSystemFont(ofSize: 15, weight: .regular)
    private let inputFont = UIFont.monospacedSystemFont(ofSize: 17, weight: .regular)
    private let promptFont = UIFont.monospacedSystemFont(ofSize: 17, weight: .bold)

    private let background = UIColor(red: 0.04, green: 0.055, blue: 0.065, alpha: 1)
    private let barBackground = UIColor(red: 0.07, green: 0.09, blue: 0.105, alpha: 1)
    private let outputColor = UIColor(red: 0.84, green: 0.93, blue: 0.86, alpha: 1)
    private let accent = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 1)

    private var outputText = ""
    private let maxOutputChars = 300_000
    private var stickToBottom = true

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = background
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
            guard let self = self else { return }
            self.promptLabel.text = self.model.promptText
        }
        model.start()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        textField.becomeFirstResponder()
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

        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.font = inputFont
        textField.textColor = .white
        textField.tintColor = accent
        textField.backgroundColor = .clear
        textField.borderStyle = .none
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.smartInsertDeleteType = .no
        textField.keyboardType = .asciiCapable
        textField.returnKeyType = .send
        textField.enablesReturnKeyAutomatically = false
        textField.delegate = self
        textField.placeholder = "type a command"
        textField.attributedPlaceholder = NSAttributedString(
            string: "type a command",
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.32), .font: inputFont]
        )
        inputBar.addSubview(textField)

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

    private func buildLayout() {
        let safe = view.safeAreaLayoutGuide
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
            promptLabel.centerYAnchor.constraint(equalTo: textField.centerYAnchor),

            textField.topAnchor.constraint(equalTo: inputBar.topAnchor, constant: 9),
            textField.leadingAnchor.constraint(equalTo: promptLabel.trailingAnchor, constant: 8),
            textField.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -8),
            textField.bottomAnchor.constraint(equalTo: inputBar.bottomAnchor, constant: -9),
            textField.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),

            sendButton.trailingAnchor.constraint(equalTo: inputBar.trailingAnchor, constant: -12),
            sendButton.centerYAnchor.constraint(equalTo: textField.centerYAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 36),
            sendButton.heightAnchor.constraint(equalToConstant: 36),
        ])
    }

    // MARK: - Input

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        send()
        return false
    }

    @objc private func sendTapped() {
        send()
    }

    private func send() {
        guard textField.markedTextRange == nil else { return }
        let line = textField.text ?? ""
        textField.text = ""
        model.submit(line)
        if !textField.isFirstResponder {
            textField.becomeFirstResponder()
        }
    }

    private func setRunning(_ running: Bool) {
        promptLabel.text = model.promptText
        let placeholder = running ? "input for program" : "type a command"
        textField.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.32), .font: inputFont]
        )
    }

    // MARK: - Output

    private func appendOutput(_ text: String) {
        guard !text.isEmpty else { return }
        outputText += text

        if outputText.count > maxOutputChars {
            outputText = String(outputText.suffix(maxOutputChars * 2 / 3))
            textView.text = outputText
            textView.font = outputFont
            textView.textColor = outputColor
            stickToBottom = true
            scrollToBottom(animated: false)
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
            scrollToBottom(animated: false)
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
        // Only react to the user's own scrolling, not to programmatic scrolls.
        if scrollView.isTracking || scrollView.isDecelerating {
            stickToBottom = isNearBottom()
        }
    }
}
