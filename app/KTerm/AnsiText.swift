import UIKit

// Renders program output that contains ANSI SGR color sequences into
// colored text for the terminal view. State is kept between chunks so a
// sequence split across reads still renders correctly.
final class AnsiTextRenderer {
    private var pending = ""
    private var foreground: UIColor?
    private var background: UIColor?
    private var bold = false
    private var underline = false
    private var inverse = false

    func reset() {
        pending = ""
        resetStyle()
    }

    private func resetStyle() {
        foreground = nil
        background = nil
        bold = false
        underline = false
        inverse = false
    }

    func render(_ text: String, baseFont: UIFont, baseColor: UIColor) -> NSAttributedString {
        let combined = pending + text
        pending = ""
        let result = NSMutableAttributedString()
        var run = ""

        func flush() {
            guard !run.isEmpty else { return }
            result.append(NSAttributedString(string: run, attributes: currentAttributes(baseFont: baseFont, baseColor: baseColor)))
            run = ""
        }

        var index = combined.startIndex
        while index < combined.endIndex {
            let ch = combined[index]
            if ch == "\u{1B}" {
                let nextIndex = combined.index(after: index)
                guard nextIndex < combined.endIndex else {
                    pending = String(combined[index...])
                    break
                }
                let next = combined[nextIndex]
                if next == "[" {
                    var cursor = combined.index(after: nextIndex)
                    while cursor < combined.endIndex {
                        let scalar = combined[cursor].unicodeScalars.first?.value ?? 0
                        if scalar >= 0x40 && scalar <= 0x7E {
                            break
                        }
                        cursor = combined.index(after: cursor)
                    }
                    guard cursor < combined.endIndex else {
                        pending = String(combined[index...])
                        break
                    }
                    flush()
                    if combined[cursor] == "m" {
                        let paramStart = combined.index(after: nextIndex)
                        let params = cursor > paramStart ? String(combined[paramStart..<cursor]) : ""
                        applySGR(params)
                    }
                    index = combined.index(after: cursor)
                    continue
                } else if next == "]" {
                    var cursor = combined.index(after: nextIndex)
                    var found = false
                    while cursor < combined.endIndex {
                        let scalar = combined[cursor].unicodeScalars.first?.value ?? 0
                        if scalar == 0x07 {
                            cursor = combined.index(after: cursor)
                            found = true
                            break
                        }
                        if scalar == 0x1B {
                            let after = combined.index(after: cursor)
                            if after < combined.endIndex && combined[after] == "\\" {
                                cursor = combined.index(after: after)
                                found = true
                                break
                            }
                        }
                        cursor = combined.index(after: cursor)
                    }
                    guard found else {
                        pending = String(combined[index...])
                        break
                    }
                    flush()
                    index = cursor
                    continue
                } else if next == "(" || next == ")" || next == "*" || next == "+" || next == "#" || next == "%" || next == "-" || next == "." || next == "/" {
                    let after = combined.index(after: nextIndex)
                    guard after < combined.endIndex else {
                        pending = String(combined[index...])
                        break
                    }
                    flush()
                    index = combined.index(after: after)
                    continue
                } else {
                    flush()
                    index = combined.index(after: nextIndex)
                    continue
                }
            } else if ch == "\u{9B}" {
                var cursor = combined.index(after: index)
                while cursor < combined.endIndex {
                    let scalar = combined[cursor].unicodeScalars.first?.value ?? 0
                    if scalar >= 0x40 && scalar <= 0x7E {
                        break
                    }
                    cursor = combined.index(after: cursor)
                }
                guard cursor < combined.endIndex else {
                    pending = String(combined[index...])
                    break
                }
                flush()
                if combined[cursor] == "m" {
                    let paramStart = combined.index(after: index)
                    let params = cursor > paramStart ? String(combined[paramStart..<cursor]) : ""
                    applySGR(params)
                }
                index = combined.index(after: cursor)
                continue
            } else if ch == "\r" {
                index = combined.index(after: index)
                continue
            } else {
                run.append(ch)
                index = combined.index(after: index)
            }
        }
        flush()
        return result
    }

    private func currentAttributes(baseFont: UIFont, baseColor: UIColor) -> [NSAttributedString.Key: Any] {
        var fg = foreground ?? baseColor
        var bg = background
        if inverse {
            let oldFg = fg
            fg = bg ?? UIColor(red: 0.035, green: 0.040, blue: 0.045, alpha: 1)
            bg = oldFg
        }
        var attributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: fg,
        ]
        if let bg = bg {
            attributes[.backgroundColor] = bg
        }
        if underline {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }

    private func applySGR(_ paramString: String) {
        if paramString.isEmpty {
            resetStyle()
            return
        }
        let groups = paramString.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < groups.count {
            let group = groups[index]
            if group.contains(":") {
                applyColonGroup(group)
                index += 1
                continue
            }
            let value = group.isEmpty ? 0 : (Int(group) ?? 0)
            switch value {
            case 0:
                resetStyle()
            case 1:
                bold = true
            case 2:
                break
            case 4:
                underline = true
            case 7:
                inverse = true
            case 22:
                bold = false
            case 24:
                underline = false
            case 27:
                inverse = false
            case 30...37:
                foreground = AnsiTextRenderer.ansiColor(value - 30, bright: bold)
            case 39:
                foreground = nil
            case 40...47:
                background = AnsiTextRenderer.ansiColor(value - 40, bright: false)
            case 49:
                background = nil
            case 90...97:
                foreground = AnsiTextRenderer.ansiColor(value - 90, bright: true)
            case 100...107:
                background = AnsiTextRenderer.ansiColor(value - 100, bright: true)
            case 38, 48:
                let isForeground = value == 38
                if index + 1 < groups.count {
                    let mode = groupValue(groups[index + 1])
                    if mode == 5, index + 2 < groups.count {
                        let color = AnsiTextRenderer.color256(groupValue(groups[index + 2]))
                        if isForeground { foreground = color } else { background = color }
                        index += 2
                    } else if mode == 2 {
                        if index + 5 < groups.count && groups[index + 2].isEmpty {
                            let r = groupValue(groups[index + 3])
                            let g = groupValue(groups[index + 4])
                            let b = groupValue(groups[index + 5])
                            let color = AnsiTextRenderer.rgb(r, g, b)
                            if isForeground { foreground = color } else { background = color }
                            index += 5
                        } else if index + 4 < groups.count {
                            let r = groupValue(groups[index + 2])
                            let g = groupValue(groups[index + 3])
                            let b = groupValue(groups[index + 4])
                            let color = AnsiTextRenderer.rgb(r, g, b)
                            if isForeground { foreground = color } else { background = color }
                            index += 4
                        }
                    }
                }
            default:
                break
            }
            index += 1
        }
    }

    private func groupValue(_ group: String) -> Int {
        if group.isEmpty { return 0 }
        if let colon = group.firstIndex(of: ":") {
            return Int(group[..<colon]) ?? 0
        }
        return Int(group) ?? 0
    }

    private func applyColonGroup(_ group: String) {
        let parts = group.split(separator: ":", omittingEmptySubsequences: false).map { part -> Int in
            part.isEmpty ? 0 : (Int(part) ?? 0)
        }
        guard let code = parts.first else { return }
        switch code {
        case 4:
            if parts.count >= 2 {
                underline = parts[1] != 0
            }
        case 38, 48:
            guard parts.count >= 2 else { return }
            let isForeground = code == 38
            let mode = parts[1]
            if mode == 5, parts.count >= 3 {
                let color = AnsiTextRenderer.color256(parts[parts.count - 1])
                if isForeground { foreground = color } else { background = color }
            } else if mode == 2, parts.count >= 5 {
                let r = parts[parts.count - 3]
                let g = parts[parts.count - 2]
                let b = parts[parts.count - 1]
                let color = AnsiTextRenderer.rgb(r, g, b)
                if isForeground { foreground = color } else { background = color }
            }
        default:
            applySGR(String(code))
        }
    }

    private static let normalColors: [UIColor] = [
        UIColor(red: 0.17, green: 0.17, blue: 0.19, alpha: 1),
        UIColor(red: 0.94, green: 0.34, blue: 0.34, alpha: 1),
        UIColor(red: 0.36, green: 0.85, blue: 0.45, alpha: 1),
        UIColor(red: 0.95, green: 0.82, blue: 0.35, alpha: 1),
        UIColor(red: 0.38, green: 0.62, blue: 1.00, alpha: 1),
        UIColor(red: 0.85, green: 0.45, blue: 0.95, alpha: 1),
        UIColor(red: 0.32, green: 0.88, blue: 0.90, alpha: 1),
        UIColor(red: 0.85, green: 0.88, blue: 0.86, alpha: 1),
    ]

    private static let brightColors: [UIColor] = [
        UIColor(red: 0.45, green: 0.47, blue: 0.50, alpha: 1),
        UIColor(red: 1.00, green: 0.48, blue: 0.48, alpha: 1),
        UIColor(red: 0.48, green: 0.96, blue: 0.55, alpha: 1),
        UIColor(red: 1.00, green: 0.92, blue: 0.48, alpha: 1),
        UIColor(red: 0.52, green: 0.72, blue: 1.00, alpha: 1),
        UIColor(red: 0.93, green: 0.58, blue: 1.00, alpha: 1),
        UIColor(red: 0.44, green: 0.96, blue: 0.98, alpha: 1),
        UIColor(red: 0.97, green: 0.98, blue: 0.97, alpha: 1),
    ]

    private static func ansiColor(_ index: Int, bright: Bool) -> UIColor {
        let table = bright ? brightColors : normalColors
        let clamped = max(0, min(table.count - 1, index))
        return table[clamped]
    }

    private static func color256(_ code: Int) -> UIColor {
        let value = max(0, min(255, code))
        if value < 8 {
            return ansiColor(value, bright: false)
        }
        if value < 16 {
            return ansiColor(value - 8, bright: true)
        }
        if value < 232 {
            let cube = value - 16
            let levels: [CGFloat] = [0, 95.0 / 255.0, 135.0 / 255.0, 175.0 / 255.0, 215.0 / 255.0, 255.0 / 255.0]
            let r = cube / 36
            let g = (cube / 6) % 6
            let b = cube % 6
            return UIColor(red: levels[r], green: levels[g], blue: levels[b], alpha: 1)
        }
        let gray = CGFloat(8 + (value - 232) * 10) / 255.0
        return UIColor(red: gray, green: gray, blue: gray, alpha: 1)
    }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> UIColor {
        UIColor(
            red: CGFloat(max(0, min(255, r))) / 255.0,
            green: CGFloat(max(0, min(255, g))) / 255.0,
            blue: CGFloat(max(0, min(255, b))) / 255.0,
            alpha: 1
        )
    }
}
