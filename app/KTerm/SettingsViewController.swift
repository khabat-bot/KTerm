import UIKit

enum TerminalSettings {
    static let fontSizeKey = "KTerm.terminalFontSize"
    static let defaultFontSize: CGFloat = 17
    static let minFontSize: CGFloat = 10
    static let maxFontSize: CGFloat = 28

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
    private let secondaryColor = UIColor(red: 0.62, green: 0.66, blue: 0.64, alpha: 1)

    private let valueLabel = UILabel()
    private let slider = UISlider()
    private let previewLabel = UILabel()
    private var fontSize: CGFloat = TerminalSettings.fontSize

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = background
        title = "Settings"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(doneTapped)
        )
        navigationItem.rightBarButtonItem?.accessibilityLabel = "Done"
        navigationItem.rightBarButtonItem?.tintColor = accent

        let titleLabel = UILabel()
        titleLabel.text = "Terminal font size"
        titleLabel.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = .white

        valueLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        valueLabel.textColor = accent
        valueLabel.textAlignment = .right

        let titleRow = UIStackView(arrangedSubviews: [titleLabel, valueLabel])
        titleRow.axis = .horizontal
        titleRow.alignment = .center
        titleRow.spacing = 8
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        slider.minimumValue = Float(TerminalSettings.minFontSize)
        slider.maximumValue = Float(TerminalSettings.maxFontSize)
        slider.isContinuous = true
        slider.minimumTrackTintColor = accent
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.20)
        slider.addTarget(self, action: #selector(sliderChanged(_:)), for: .valueChanged)
        slider.accessibilityLabel = "Terminal font size"

        let minLabel = UILabel()
        minLabel.text = "\(Int(TerminalSettings.minFontSize)) pt"
        minLabel.font = UIFont.systemFont(ofSize: 13)
        minLabel.textColor = secondaryColor
        let maxLabel = UILabel()
        maxLabel.text = "\(Int(TerminalSettings.maxFontSize)) pt"
        maxLabel.font = UIFont.systemFont(ofSize: 13)
        maxLabel.textColor = secondaryColor
        maxLabel.textAlignment = .right

        let rangeRow = UIStackView(arrangedSubviews: [minLabel, maxLabel])
        rangeRow.axis = .horizontal
        rangeRow.distribution = .equalSpacing

        previewLabel.text = "user@kterm:Documents$ hello"
        previewLabel.textColor = outputColor
        previewLabel.numberOfLines = 1
        previewLabel.adjustsFontSizeToFitWidth = true
        previewLabel.minimumScaleFactor = 0.5

        let stack = UIStackView(arrangedSubviews: [titleRow, slider, rangeRow, previewLabel])
        stack.axis = .vertical
        stack.spacing = 12
        stack.setCustomSpacing(18, after: rangeRow)

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = cardBackground
        card.layer.cornerRadius = 14
        card.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let noteLabel = UILabel()
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.text = "Applied to the terminal text, prompt, and layout. The size is saved and restored when KTerm opens again."
        noteLabel.font = UIFont.systemFont(ofSize: 13)
        noteLabel.textColor = secondaryColor
        noteLabel.numberOfLines = 0
        view.addSubview(noteLabel)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: safe.topAnchor, constant: 24),
            card.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
            noteLabel.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 14),
            noteLabel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            noteLabel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24),
        ])

        updateLabels()
    }

    @objc private func sliderChanged(_ sender: UISlider) {
        let rounded = TerminalSettings.clamp(CGFloat(sender.value.rounded()))
        if abs(sender.value - Float(rounded)) > 0.001 {
            sender.setValue(Float(rounded), animated: false)
        }
        guard abs(rounded - fontSize) > 0.01 else { return }
        fontSize = rounded
        TerminalSettings.fontSize = rounded
        updateLabels()
        onFontSizeChange?(rounded)
    }

    private func updateLabels() {
        let size = fontSize
        valueLabel.text = "\(Int(size)) pt"
        slider.value = Float(size)
        slider.accessibilityValue = "\(Int(size)) points"
        previewLabel.font = TerminalSettings.bodyFont(size: size)
    }

    @objc private func doneTapped() {
        onFontSizeChange?(fontSize)
        dismiss(animated: true) { [weak self] in
            self?.onClose?()
        }
    }
}
