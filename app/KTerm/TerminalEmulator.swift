import Foundation

// Colors and attributes a terminal cell keeps while a full-screen program
// (vim, nano) redraws the screen. TerminalViewController turns these into
// attributed text with the terminal palette.
enum TerminalColor: Equatable {
    case indexed(Int)
    case rgb(Int, Int, Int)
}

struct TerminalStyle: Equatable {
    var foreground: TerminalColor?
    var background: TerminalColor?
    var bold = false
    var dim = false
    var italic = false
    var underline = false
    var inverse = false
    var strikethrough = false
}

struct TerminalCell: Equatable {
    var character: Character
    var style: TerminalStyle

    init(character: Character = " ", style: TerminalStyle = TerminalStyle()) {
        self.character = character
        self.style = style
    }
}

// A small VT-style screen buffer for interactive full-screen programs.
// It handles cursor movement, scrolling regions, erase/insert/delete,
// SGR colors, application cursor keys, and the alternate screen.
final class TerminalEmulator {
    private enum ParseState {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
        case charset
    }

    private(set) var rows: Int
    private(set) var columns: Int
    private var cells: [[TerminalCell]]
    private(set) var cursorRow = 0
    private(set) var cursorColumn = 0
    private(set) var cursorVisible = true
    private(set) var applicationCursorKeys = false
    private(set) var usingAlternateScreen = false
    private(set) var wrapMode = true

    private var scrollTop = 0
    private var scrollBottom: Int
    private var savedRow = 0
    private var savedColumn = 0
    private var currentStyle = TerminalStyle()
    private var state: ParseState = .ground
    private var csiBuffer = ""
    private var pendingWrap = false
    private var lineDrawing = false
    private var responses = ""

    private let lineDrawingMap: [Unicode.Scalar: Character] = [
        "q": "─", "x": "│", "l": "┌", "k": "┐", "m": "└", "j": "┘",
        "t": "├", "u": "┤", "w": "┬", "v": "┴", "n": "┼",
        "a": "▒", "b": "␉", "c": "␌", "d": "␍", "e": "␊", "f": "°",
        "g": "±", "h": "░", "i": "␋", "o": "⎺", "p": "⎻", "r": "⎼",
        "s": "⎽", "y": "≤", "z": "≥", "{": "π", "|": "≠", "}": "£",
        "~": "·", "_": " ", "`": "◆",
    ]

    init(rows: Int, columns: Int) {
        let safeRows = max(1, rows)
        let safeColumns = max(1, columns)
        self.rows = safeRows
        self.columns = safeColumns
        self.scrollBottom = safeRows - 1
        self.cells = TerminalEmulator.emptyGrid(rows: safeRows, columns: safeColumns)
    }

    private static func emptyGrid(rows: Int, columns: Int) -> [[TerminalCell]] {
        return Array(repeating: Array(repeating: TerminalCell(), count: columns), count: rows)
    }

    func resize(rows: Int, columns: Int) {
        let newRows = max(1, rows)
        let newColumns = max(1, columns)
        if newRows == self.rows && newColumns == self.columns { return }
        var next = TerminalEmulator.emptyGrid(rows: newRows, columns: newColumns)
        for row in 0..<min(self.rows, newRows) {
            for column in 0..<min(self.columns, newColumns) {
                next[row][column] = cells[row][column]
            }
        }
        self.rows = newRows
        self.columns = newColumns
        self.cells = next
        cursorRow = min(cursorRow, newRows - 1)
        cursorColumn = min(cursorColumn, newColumns - 1)
        scrollTop = 0
        scrollBottom = newRows - 1
        pendingWrap = false
    }

    func cell(row: Int, column: Int) -> TerminalCell {
        guard row >= 0, row < rows, column >= 0, column < columns else {
            return TerminalCell()
        }
        return cells[row][column]
    }

    func takeResponses() -> String? {
        guard !responses.isEmpty else { return nil }
        let text = responses
        responses = ""
        return text
    }

    func feed(_ text: String) {
        for scalar in text.unicodeScalars {
            handle(scalar)
        }
    }

    private func handle(_ scalar: Unicode.Scalar) {
        switch state {
        case .ground:
            handleGround(scalar)
        case .escape:
            handleEscape(scalar)
        case .csi:
            handleCSI(scalar)
        case .osc:
            if scalar == "\u{7}" {
                state = .ground
            } else if scalar == "\u{1b}" {
                state = .oscEscape
            }
        case .oscEscape:
            if scalar == "\\" {
                state = .ground
            } else if scalar != "\u{1b}" {
                state = .osc
            }
        case .charset:
            if scalar == "0" {
                lineDrawing = true
            } else if scalar == "B" || scalar == "A" {
                lineDrawing = false
            }
            state = .ground
        }
    }

    private func handleGround(_ scalar: Unicode.Scalar) {
        switch scalar {
        case "\u{1b}":
            state = .escape
        case "\r":
            cursorColumn = 0
            pendingWrap = false
        case "\n":
            lineFeed()
            pendingWrap = false
        case "\u{8}":
            if cursorColumn > 0 { cursorColumn -= 1 }
            pendingWrap = false
        case "\t":
            let next = ((cursorColumn / 8) + 1) * 8
            cursorColumn = min(columns - 1, next)
            pendingWrap = false
        case "\u{7}":
            break
        default:
            let value = scalar.value
            if value >= 0x20 && value != 0x7F {
                put(scalar)
            }
        }
    }

    private func handleEscape(_ scalar: Unicode.Scalar) {
        switch scalar {
        case "[":
            csiBuffer = ""
            state = .csi
        case "]":
            state = .osc
        case "(", ")", "*", "+":
            state = .charset
        case "7":
            savedRow = cursorRow
            savedColumn = cursorColumn
            state = .ground
        case "8":
            cursorRow = min(max(0, savedRow), rows - 1)
            cursorColumn = min(max(0, savedColumn), columns - 1)
            pendingWrap = false
            state = .ground
        case "D":
            lineFeed()
            state = .ground
        case "E":
            cursorColumn = 0
            lineFeed()
            state = .ground
        case "M":
            reverseIndex()
            state = .ground
        case "c":
            reset()
            state = .ground
        case "=", ">":
            state = .ground
        default:
            state = .ground
        }
    }

    private func handleCSI(_ scalar: Unicode.Scalar) {
        let value = scalar.value
        if value >= 0x40 && value <= 0x7E {
            let final = scalar
            let parameters = csiBuffer
            csiBuffer = ""
            state = .ground
            applyCSI(final, parameters)
        } else {
            if csiBuffer.count < 128 {
                csiBuffer.unicodeScalars.append(scalar)
            }
        }
    }

    private func parseParams(_ raw: String) -> [Int] {
        if raw.isEmpty { return [] }
        return raw.split(separator: ";", omittingEmptySubsequences: false).map { part in
            let text = part.findFirstNumberPrefix()
            return Int(text) ?? 0
        }
    }

    private func param(_ values: [Int], _ index: Int, default defaultValue: Int) -> Int {
        guard index < values.count else { return defaultValue }
        let value = values[index]
        return value == 0 ? defaultValue : value
    }

    private func applyCSI(_ final: Unicode.Scalar, _ raw: String) {
        var privateRaw = raw
        var isPrivate = false
        if privateRaw.hasPrefix("?") {
            isPrivate = true
            privateRaw.removeFirst()
        } else if privateRaw.hasPrefix(">") || privateRaw.hasPrefix("!") {
            privateRaw.removeFirst()
        }
        let values = parseParams(privateRaw)
        switch final {
        case "A":
            cursorRow = max(scrollTop, cursorRow - param(values, 0, default: 1))
            pendingWrap = false
        case "B":
            cursorRow = min(scrollBottom, cursorRow + param(values, 0, default: 1))
            pendingWrap = false
        case "C":
            cursorColumn = min(columns - 1, cursorColumn + param(values, 0, default: 1))
            pendingWrap = false
        case "D":
            cursorColumn = max(0, cursorColumn - param(values, 0, default: 1))
            pendingWrap = false
        case "E":
            cursorRow = min(rows - 1, cursorRow + param(values, 0, default: 1))
            cursorColumn = 0
            pendingWrap = false
        case "F":
            cursorRow = max(0, cursorRow - param(values, 0, default: 1))
            cursorColumn = 0
            pendingWrap = false
        case "G", "`":
            cursorColumn = min(columns - 1, max(0, param(values, 0, default: 1) - 1))
            pendingWrap = false
        case "d":
            cursorRow = min(rows - 1, max(0, param(values, 0, default: 1) - 1))
            pendingWrap = false
        case "H", "f":
            cursorRow = min(rows - 1, max(0, param(values, 0, default: 1) - 1))
            cursorColumn = min(columns - 1, max(0, param(values, 1, default: 1) - 1))
            pendingWrap = false
        case "J":
            eraseDisplay(values.first ?? 0)
            pendingWrap = false
        case "K":
            eraseLine(values.first ?? 0)
            pendingWrap = false
        case "L":
            insertLines(param(values, 0, default: 1))
        case "M":
            deleteLines(param(values, 0, default: 1))
        case "P":
            deleteCharacters(param(values, 0, default: 1))
        case "@":
            insertCharacters(param(values, 0, default: 1))
        case "X":
            eraseCharacters(param(values, 0, default: 1))
        case "S":
            scrollUp(param(values, 0, default: 1))
        case "T":
            scrollDown(param(values, 0, default: 1))
        case "r":
            let top = max(0, param(values, 0, default: 1) - 1)
            let bottom = min(rows - 1, max(top, param(values, 1, default: rows) - 1))
            scrollTop = top
            scrollBottom = bottom
            cursorRow = scrollTop
            cursorColumn = 0
            pendingWrap = false
        case "m":
            applySGR(raw)
        case "h", "l":
            let enabled = final == "h"
            if isPrivate {
                for mode in values {
                    switch mode {
                    case 1:
                        applicationCursorKeys = enabled
                    case 25:
                        cursorVisible = enabled
                    case 7:
                        wrapMode = enabled
                    case 47, 1047, 1049:
                        let wasAlt = usingAlternateScreen
                        usingAlternateScreen = enabled
                        if enabled && !wasAlt {
                            clearAll()
                            cursorRow = 0
                            cursorColumn = 0
                            pendingWrap = false
                        }
                    default:
                        break
                    }
                }
            }
        case "n":
            if values.first == 6 {
                responses += "\u{1b}[\(cursorRow + 1);\(cursorColumn + 1)R"
            }
        case "s":
            savedRow = cursorRow
            savedColumn = cursorColumn
        case "u":
            cursorRow = min(max(0, savedRow), rows - 1)
            cursorColumn = min(max(0, savedColumn), columns - 1)
            pendingWrap = false
        default:
            break
        }
    }

    private func applySGR(_ raw: String) {
        let groups = raw.isEmpty ? ["0"] : raw.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < groups.count {
            let group = groups[index]
            if group.contains(":") {
                applyColonSGR(group)
                index += 1
                continue
            }
            let code = group.isEmpty ? 0 : (Int(group) ?? 0)
            switch code {
            case 0:
                currentStyle = TerminalStyle()
            case 1:
                currentStyle.bold = true
            case 2:
                currentStyle.dim = true
            case 3:
                currentStyle.italic = true
            case 4:
                currentStyle.underline = true
            case 7:
                currentStyle.inverse = true
            case 9:
                currentStyle.strikethrough = true
            case 21, 22:
                currentStyle.bold = false
                currentStyle.dim = false
            case 23:
                currentStyle.italic = false
            case 24:
                currentStyle.underline = false
            case 27:
                currentStyle.inverse = false
            case 29:
                currentStyle.strikethrough = false
            case 30...37:
                currentStyle.foreground = .indexed(code - 30)
            case 38:
                index = applyExtendedColor(groups: groups, index: index, foreground: true)
            case 39:
                currentStyle.foreground = nil
            case 40...47:
                currentStyle.background = .indexed(code - 40)
            case 48:
                index = applyExtendedColor(groups: groups, index: index, foreground: false)
            case 49:
                currentStyle.background = nil
            case 90...97:
                currentStyle.foreground = .indexed(code - 90 + 8)
            case 100...107:
                currentStyle.background = .indexed(code - 100 + 8)
            default:
                break
            }
            index += 1
        }
    }

    private func applyExtendedColor(groups: [String], index: Int, foreground: Bool) -> Int {
        guard index + 1 < groups.count else { return index }
        let mode = Int(groups[index + 1]) ?? 0
        if mode == 5, index + 2 < groups.count {
            let value = Int(groups[index + 2]) ?? 0
            let color = TerminalColor.indexed(value)
            if foreground { currentStyle.foreground = color } else { currentStyle.background = color }
            return index + 2
        }
        if mode == 2, index + 4 < groups.count {
            let r = Int(groups[index + 2]) ?? 0
            let g = Int(groups[index + 3]) ?? 0
            let b = Int(groups[index + 4]) ?? 0
            let color = TerminalColor.rgb(r, g, b)
            if foreground { currentStyle.foreground = color } else { currentStyle.background = color }
            return index + 4
        }
        return index
    }

    private func applyColonSGR(_ group: String) {
        let parts = group.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        guard let code = parts.first else { return }
        if code == 38 || code == 48 {
            let foreground = code == 38
            if parts.count >= 3 && parts[1] == 5 {
                let color = TerminalColor.indexed(parts[parts.count - 1])
                if foreground { currentStyle.foreground = color } else { currentStyle.background = color }
            } else if parts.count >= 6 && parts[1] == 2 {
                let r = parts[parts.count - 3]
                let g = parts[parts.count - 2]
                let b = parts[parts.count - 1]
                let color = TerminalColor.rgb(r, g, b)
                if foreground { currentStyle.foreground = color } else { currentStyle.background = color }
            }
        } else if code == 4, parts.count >= 2 {
            currentStyle.underline = parts[1] != 0
        } else {
            applySGR(String(code))
        }
    }

    private func put(_ scalar: Unicode.Scalar) {
        if pendingWrap {
            pendingWrap = false
            cursorColumn = 0
            lineFeed()
        }
        let mapped: Character
        if lineDrawing, let replacement = lineDrawingMap[scalar] {
            mapped = replacement
        } else {
            mapped = Character(String(scalar))
        }
        cells[cursorRow][cursorColumn] = TerminalCell(character: mapped, style: currentStyle)
        if cursorColumn >= columns - 1 {
            if wrapMode {
                pendingWrap = true
            }
        } else {
            cursorColumn += 1
        }
    }

    private func lineFeed() {
        if cursorRow == scrollBottom {
            scrollUp(1)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        if cursorRow == scrollTop {
            scrollDown(1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func scrollUp(_ count: Int) {
        let amount = max(1, min(count, scrollBottom - scrollTop + 1))
        guard scrollTop <= scrollBottom, scrollBottom < rows else { return }
        for _ in 0..<amount {
            for row in scrollTop..<scrollBottom {
                cells[row] = cells[row + 1]
            }
            cells[scrollBottom] = Array(repeating: TerminalCell(), count: columns)
        }
    }

    private func scrollDown(_ count: Int) {
        let amount = max(1, min(count, scrollBottom - scrollTop + 1))
        guard scrollTop <= scrollBottom, scrollBottom < rows else { return }
        for _ in 0..<amount {
            if scrollBottom > scrollTop {
                for row in stride(from: scrollBottom, to: scrollTop, by: -1) {
                    cells[row] = cells[row - 1]
                }
            }
            cells[scrollTop] = Array(repeating: TerminalCell(), count: columns)
        }
    }

    private func insertLines(_ count: Int) {
        guard cursorRow >= scrollTop, cursorRow <= scrollBottom else { return }
        let amount = max(1, min(count, scrollBottom - cursorRow + 1))
        for _ in 0..<amount {
            for row in stride(from: scrollBottom, to: cursorRow, by: -1) {
                cells[row] = cells[row - 1]
            }
            cells[cursorRow] = Array(repeating: TerminalCell(), count: columns)
        }
        cursorColumn = 0
        pendingWrap = false
    }

    private func deleteLines(_ count: Int) {
        guard cursorRow >= scrollTop, cursorRow <= scrollBottom else { return }
        let amount = max(1, min(count, scrollBottom - cursorRow + 1))
        for _ in 0..<amount {
            if cursorRow < scrollBottom {
                for row in cursorRow..<scrollBottom {
                    cells[row] = cells[row + 1]
                }
            }
            cells[scrollBottom] = Array(repeating: TerminalCell(), count: columns)
        }
        cursorColumn = 0
        pendingWrap = false
    }

    private func deleteCharacters(_ count: Int) {
        let amount = max(1, count)
        guard cursorColumn + amount < columns else {
            eraseCharacters(columns - cursorColumn)
            return
        }
        for column in cursorColumn..<columns {
            if column + amount < columns {
                cells[cursorRow][column] = cells[cursorRow][column + amount]
            } else {
                cells[cursorRow][column] = TerminalCell(style: currentStyle)
            }
        }
        pendingWrap = false
    }

    private func insertCharacters(_ count: Int) {
        let amount = max(1, count)
        guard amount < columns else {
            eraseLine(2)
            return
        }
        for column in stride(from: columns - 1, through: cursorColumn, by: -1) {
            if column - amount >= cursorColumn {
                cells[cursorRow][column] = cells[cursorRow][column - amount]
            } else {
                cells[cursorRow][column] = TerminalCell(style: currentStyle)
            }
        }
        pendingWrap = false
    }

    private func eraseCharacters(_ count: Int) {
        let amount = max(1, count)
        for column in cursorColumn..<min(columns, cursorColumn + amount) {
            cells[cursorRow][column] = TerminalCell(style: currentStyle)
        }
        pendingWrap = false
    }

    private func eraseLine(_ mode: Int) {
        switch mode {
        case 0:
            for column in cursorColumn..<columns {
                cells[cursorRow][column] = TerminalCell(style: currentStyle)
            }
        case 1:
            for column in 0...max(0, min(cursorColumn, columns - 1)) {
                cells[cursorRow][column] = TerminalCell(style: currentStyle)
            }
        default:
            cells[cursorRow] = Array(repeating: TerminalCell(style: currentStyle), count: columns)
        }
    }

    private func eraseDisplay(_ mode: Int) {
        switch mode {
        case 0:
            eraseLine(0)
            if cursorRow + 1 < rows {
                for row in (cursorRow + 1)..<rows {
                    cells[row] = Array(repeating: TerminalCell(style: currentStyle), count: columns)
                }
            }
        case 1:
            for row in 0..<cursorRow {
                cells[row] = Array(repeating: TerminalCell(style: currentStyle), count: columns)
            }
            eraseLine(1)
        default:
            clearAll()
        }
    }

    private func clearAll() {
        let blank = Array(repeating: TerminalCell(style: currentStyle), count: columns)
        for row in 0..<rows {
            cells[row] = blank
        }
    }

    private func reset() {
        currentStyle = TerminalStyle()
        applicationCursorKeys = false
        cursorVisible = true
        wrapMode = true
        usingAlternateScreen = false
        scrollTop = 0
        scrollBottom = rows - 1
        lineDrawing = false
        pendingWrap = false
        cursorRow = 0
        cursorColumn = 0
        cells = TerminalEmulator.emptyGrid(rows: rows, columns: columns)
    }
}

private extension String.SubSequence {
    // Parameters might have a private marker or garbage; keep the leading digits.
    func findFirstNumberPrefix() -> String {
        var result = ""
        for character in self {
            if character.isNumber {
                result.append(character)
            } else {
                break
            }
        }
        return result
    }
}

private extension String {
    func findFirstNumberPrefix() -> String {
        var result = ""
        for character in self {
            if character.isNumber {
                result.append(character)
            } else {
                break
            }
        }
        return result
    }
}
