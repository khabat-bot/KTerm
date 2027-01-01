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

final class SettingsViewController: UIViewController, UIPickerViewDataSource, UIPickerViewDelegate {
    var onFontSizeChange: ((CGFloat) -> Void)?
    var onClose: (() -> Void)?

    private let background = UIColor(red: 0.035, green: 0.040, blue: 0.045, alpha: 1)
    private let cardBackground = UIColor(red: 0.08, green: 0.09, blue: 0.10, alpha: 1)
    private let accent = UIColor(red: 0.35, green: 0.90, blue: 0.52, alpha: 1)
    private let outputColor = UIColor(red: 0.88, green: 0.90, blue: 0.88, alpha: 1)
    private let secondaryColor = UIColor(red: 0.62, green: 0.66, blue: 0.64, alpha: 1)

    private let valueLabel = UILabel()
    private let picker = UIPickerView()
    private let previewLabel = UILabel()
    private var fontSize: CGFloat = TerminalSettings.fontSize

    private var sizeRows: Int {
        Int(TerminalSettings.maxFontSize - TerminalSettings.minFontSize) + 1
    }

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

        picker.dataSource = self
        picker.delegate = self
        picker.accessibilityLabel = "Terminal font size"
        picker.translatesAutoresizingMaskIntoConstraints = false
        picker.heightAnchor.constraint(equalToConstant: 180).isActive = true

        previewLabel.text = "user@kterm$ hello"
        previewLabel.textColor = outputColor
        previewLabel.numberOfLines = 0
        previewLabel.lineBreakMode = .byCharWrapping

        let stack = UIStackView(arrangedSubviews: [titleRow, picker, previewLabel])
        stack.axis = .vertical
        stack.spacing = 12

        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = cardBackground
        card.layer.cornerRadius = 14
        card.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let noteLabel = UILabel()
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.text = "Choose a size from 1 pt to 35 pt. Applied to the terminal text, prompt, and layout. The size is saved and restored when KTerm opens again."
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

        let selectedRow = max(0, min(sizeRows - 1, Int(fontSize) - Int(TerminalSettings.minFontSize)))
        picker.selectRow(selectedRow, inComponent: 0, animated: false)
        updateLabels()
    }

    func numberOfComponents(in pickerView: UIPickerView) -> Int {
        1
    }

    func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
        sizeRows
    }

    func pickerView(
        _ pickerView: UIPickerView,
        attributedTitleForRow row: Int,
        forComponent component: Int
    ) -> NSAttributedString? {
        let size = TerminalSettings.minFontSize + CGFloat(row)
        return NSAttributedString(
            string: "\(Int(size)) pt",
            attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 18, weight: .medium),
                .foregroundColor: UIColor.white,
            ]
        )
    }

    func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
        let size = TerminalSettings.clamp(TerminalSettings.minFontSize + CGFloat(row))
        guard abs(size - fontSize) > 0.01 else { return }
        fontSize = size
        TerminalSettings.fontSize = size
        updateLabels()
        onFontSizeChange?(size)
    }

    private func updateLabels() {
        let size = fontSize
        valueLabel.text = "\(Int(size)) pt"
        picker.accessibilityValue = "\(Int(size)) points"
        previewLabel.font = TerminalSettings.bodyFont(size: size)
    }

    @objc private func doneTapped() {
        onFontSizeChange?(fontSize)
        dismiss(animated: true) { [weak self] in
            self?.onClose?()
        }
    }
}
