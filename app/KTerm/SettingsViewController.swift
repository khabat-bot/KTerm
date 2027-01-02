import UIKit

enum TerminalSettings {
    static let fontSizeKey = "KTerm.terminalFontSize"
    static let defaultFontSize: CGFloat = 17
    static let minFontSize: CGFloat = 1
    static let maxFontSize: CGFloat = 35

    static var fontSize: CGFloat {
        get {
            let stored = UserDefaults.standard.double(forKey: fontSizeKey)
            guard stored > 0 else { return defaultFontSize }
            return clamp(CGFloat(stored))
        }
        set {
            UserDefaults.standard.set(Double(clamp(newValue)), forKey: fontSizeKey)
        }
    }

    static func clamp(_ size: CGFloat) -> CGFloat {
        min(max(size, minFontSize), maxFontSize)
    }

    static func bodyFont(size: CGFloat) -> UIFont {
        UIFont(name: "Menlo-Regular", size: size)
            ?? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    static func promptFont(size: CGFloat) -> UIFont {
        UIFont(name: "Menlo-Bold", size: size)
            ?? UIFont.monospacedSystemFont(ofSize: size, weight: .bold)
    }
}

final class SettingsViewController: UIViewController {
    var onFontSizeChange: ((CGFloat) -> Void)?
    var onClose: (() -> Void)?

    private let background = UIColor(red: 0.035, green: 0.040, blue: 0.045, alpha: 1)
    private let cardBackground = UIColor(red: 0.08, green: 0.09, blue: 0.10, alpha: 1)
    private let accent = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 1)
    private let outputColor = UIColor(red: 0.88, green: 0.90, blue: 0.88, alpha: 1)
    private let inputColor = UIColor(red: 0.97, green: 0.98, blue: 0.97, alpha: 1)
    private let folderColor = UIColor(red: 0.40, green: 0.72, blue: 1.0, alpha: 1)
    private let promptTextColor = UIColor(red: 0.92, green: 0.94, blue: 0.92, alpha: 1)
    private let secondaryColor = UIColor(red: 0.62, green: 0.66, blue: 0.64, alpha: 1)

    private let valueLabel = UILabel()
    private let previewLabel = UILabel()
    private let minusButton = UIButton(type: .system)
    private let plusButton = UIButton(type: .system)
    private let resetButton = UIButton(type: .system)
    private var fontSize: CGFloat = TerminalSettings.fontSize
    private var initialDelayTimer: Timer?
    private var repeatTimer: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = background
        title = "Settings"

        let done = UIBarButtonItem(title: "Done", style: .done, target: self, action: #selector(doneTapped))
        done.tintColor = accent
        navigationItem.rightBarButtonItem = done

        let titleLabel = UILabel()
        titleLabel.text = "Font size"
        titleLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        valueLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        valueLabel.textColor = accent
        valueLabel.textAlignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        valueLabel.accessibilityLabel = "Font size"

        configureStepButton(minusButton, symbol: "minus", label: "Decrease font size", action: #selector(minusDown))
        configureStepButton(plusButton, symbol: "plus", label: "Increase font size", action: #selector(plusDown))

        let row = UIStackView(arrangedSubviews: [titleLabel, valueLabel, minusButton, plusButton])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8

        resetButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.setTitle("Reset to \(Int(TerminalSettings.defaultFontSize)) pt", for: .normal)
        resetButton.setTitleColor(accent, for: .normal)
        resetButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        resetButton.contentHorizontalAlignment = .leading
        resetButton.heightAnchor.constraint(equalToConstant: 44).isActive = true
        resetButton.addTarget(self, action: #selector(resetTapped), for: .touchUpInside)

        let cardStack = UIStackView(arrangedSubviews: [row, resetButton])
        cardStack.axis = .vertical
        cardStack.spacing = 0

        let fontCard = UIView()
        fontCard.translatesAutoresizingMaskIntoConstraints = false
        fontCard.backgroundColor = cardBackground
        fontCard.layer.cornerRadius = 12
        fontCard.addSubview(cardStack)
        cardStack.translatesAutoresizingMaskIntoConstraints = false

        let previewTitle = UILabel()
        previewTitle.text = "Preview"
        previewTitle.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        previewTitle.textColor = secondaryColor

        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.numberOfLines = 1
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let previewCard = UIView()
        previewCard.translatesAutoresizingMaskIntoConstraints = false
        previewCard.backgroundColor = cardBackground
        previewCard.layer.cornerRadius = 12
        previewCard.clipsToBounds = true
        previewCard.addSubview(previewLabel)

        let noteLabel = UILabel()
        noteLabel.text = "Tap − or + (hold to repeat), 1–35 pt. Applies to the terminal text, prompt, and layout. Saved for the next launch."
        noteLabel.font = UIFont.systemFont(ofSize: 13)
        noteLabel.textColor = secondaryColor
        noteLabel.numberOfLines = 0

        let versionLabel = UILabel()
        versionLabel.text = "KTerm \(KTermBuildInfo.version)"
        versionLabel.font = UIFont.systemFont(ofSize: 13)
        versionLabel.textColor = secondaryColor
        versionLabel.numberOfLines = 0
        versionLabel.accessibilityLabel = "App version \(KTermBuildInfo.version)"

        let content = UIStackView(arrangedSubviews: [fontCard, previewTitle, previewCard, noteLabel, versionLabel])
        content.axis = .vertical
        content.spacing = 12
        content.setCustomSpacing(24, after: fontCard)
        content.setCustomSpacing(8, after: previewTitle)
        content.setCustomSpacing(16, after: previewCard)
        content.setCustomSpacing(20, after: noteLabel)
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: safe.topAnchor, constant: 16),
            content.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            content.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -16),

            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            cardStack.topAnchor.constraint(equalTo: fontCard.topAnchor, constant: 4),
            cardStack.leadingAnchor.constraint(equalTo: fontCard.leadingAnchor, constant: 16),
            cardStack.trailingAnchor.constraint(equalTo: fontCard.trailingAnchor, constant: -16),
            cardStack.bottomAnchor.constraint(equalTo: fontCard.bottomAnchor, constant: -4),

            previewCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 64),
            previewLabel.leadingAnchor.constraint(equalTo: previewCard.leadingAnchor, constant: 16),
            previewLabel.trailingAnchor.constraint(equalTo: previewCard.trailingAnchor, constant: -16),
            previewLabel.topAnchor.constraint(greaterThanOrEqualTo: previewCard.topAnchor, constant: 16),
            previewLabel.bottomAnchor.constraint(lessThanOrEqualTo: previewCard.bottomAnchor, constant: -16),
            previewLabel.centerYAnchor.constraint(equalTo: previewCard.centerYAnchor),
        ])

        updateUI()
    }

    deinit {
        stopRepeating()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopRepeating()
    }

    private func configureStepButton(_ button: UIButton, symbol: String, label: String, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        button.tintColor = .white
        button.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        button.layer.cornerRadius = 10
        button.accessibilityLabel = label
        button.accessibilityHint = "Tap once, or press and hold to repeat"
        button.widthAnchor.constraint(equalToConstant: 44).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        button.addTarget(self, action: action, for: .touchDown)
        button.addTarget(self, action: #selector(stepEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    private func updateUI() {
        let size = fontSize
        valueLabel.text = "\(Int(size)) pt"
        valueLabel.accessibilityValue = "\(Int(size)) points"

        let atMin = size <= TerminalSettings.minFontSize + 0.01
        let atMax = size >= TerminalSettings.maxFontSize - 0.01
        minusButton.isEnabled = !atMin
        plusButton.isEnabled = !atMax
        minusButton.alpha = atMin ? 0.4 : 1
        plusButton.alpha = atMax ? 0.4 : 1

        resetButton.isHidden = abs(size - TerminalSettings.defaultFontSize) < 0.01
        previewLabel.attributedText = makePreview(size: size)
    }

    private func makePreview(size: CGFloat) -> NSAttributedString {
        let promptFont = TerminalSettings.promptFont(size: size)
        let bodyFont = TerminalSettings.bodyFont(size: size)
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: "user@kterm", attributes: [.font: promptFont, .foregroundColor: accent]))
        result.append(NSAttributedString(string: ":", attributes: [.font: promptFont, .foregroundColor: promptTextColor]))
        result.append(NSAttributedString(string: "Documents", attributes: [.font: promptFont, .foregroundColor: folderColor]))
        result.append(NSAttributedString(string: "$ ", attributes: [.font: promptFont, .foregroundColor: accent]))
        result.append(NSAttributedString(string: "echo hello", attributes: [.font: bodyFont, .foregroundColor: inputColor]))
        return result
    }

    @objc private func minusDown() {
        startRepeating(step: -1)
    }

    @objc private func plusDown() {
        startRepeating(step: 1)
    }

    @objc private func stepEnded() {
        stopRepeating()
    }

    @objc private func resetTapped() {
        stopRepeating()
        setFontSize(TerminalSettings.defaultFontSize)
    }

    private func startRepeating(step: Int) {
        stopRepeating()
        applyStep(step)
        let delay = Timer(timeInterval: 0.40, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            let timer = Timer(timeInterval: 0.07, repeats: true) { [weak self] _ in
                self?.applyStep(step)
            }
            self.repeatTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        initialDelayTimer = delay
        RunLoop.main.add(delay, forMode: .common)
    }

    private func stopRepeating() {
        initialDelayTimer?.invalidate()
        initialDelayTimer = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    private func applyStep(_ step: Int) {
        let next = TerminalSettings.clamp(fontSize + CGFloat(step))
        guard abs(next - fontSize) > 0.01 else {
            if next <= TerminalSettings.minFontSize || next >= TerminalSettings.maxFontSize {
                stopRepeating()
            }
            return
        }
        fontSize = next
        TerminalSettings.fontSize = next
        updateUI()
        onFontSizeChange?(next)
        if next <= TerminalSettings.minFontSize || next >= TerminalSettings.maxFontSize {
            stopRepeating()
        }
    }

    private func setFontSize(_ size: CGFloat) {
        let clamped = TerminalSettings.clamp(size)
        guard abs(clamped - fontSize) > 0.01 else { return }
        fontSize = clamped
        TerminalSettings.fontSize = clamped
        updateUI()
        onFontSizeChange?(clamped)
    }

    @objc private func doneTapped() {
        stopRepeating()
        onFontSizeChange?(fontSize)
        dismiss(animated: true) { [weak self] in
            self?.onClose?()
        }
    }
}
