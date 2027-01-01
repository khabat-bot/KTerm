import Foundation
import Darwin

struct ShellError: Error {
    let message: String
}

// Built-in shell commands for KTerm. All files are limited to the app's Documents folder.
final class Shell {
    enum Token: Equatable {
        case word(String)
        case redirect(append: Bool)
    }

    // A pipe is stored as a word with an internal marker. This keeps Shell.Token
    // unchanged for Runner and other callers.
    private static let pipeMarker = "\u{1F}KTERM_PIPE"

    struct BuiltinResult {
        var output: String
        var error: String

        static func ok(_ text: String = "") -> BuiltinResult {
            BuiltinResult(output: text, error: "")
        }

        static func fail(_ message: String) -> BuiltinResult {
            BuiltinResult(output: "", error: message)
        }
    }

    struct LineResult {
        var output: String
        var isError: Bool
    }

    private static let shellCommands: Set<String> = [
        "pwd", "cd", "ls", "cat", "echo", "mkdir", "touch", "cp", "mv", "rm",
        "head", "tail", "wc", "grep", "find", "du", "df", "date", "uname",
        "whoami", "env", "which", "history"
    ]

    private static let appCommands: Set<String> = [
        "help", "clear", "run", "cc", "cert", "ping", "nslookup", "host", "probe", "km"
    ]

    let documentsURL: URL
    private let documentsRealPath: String
    private(set) var currentDirectory: URL
    var onDirectoryChange: (() -> Void)?
    private static var historyLines: [String] = []

    init(documentsURL: URL) {
        let standardized = documentsURL.standardizedFileURL
        self.documentsURL = standardized
        self.currentDirectory = standardized
        self.documentsRealPath = standardized.resolvingSymlinksInPath().standardizedFileURL.path
    }

    var folderName: String {
        currentDirectory.lastPathComponent
    }

    private static func recordHistory(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        historyLines.append(trimmed)
        if historyLines.count > 500 {
            historyLines.removeFirst(historyLines.count - 500)
        }
    }

    func addHistory(_ line: String) {
        Shell.recordHistory(line)
    }

    // MARK: - Parsing

    // Split a line into words, redirect operators, and pipe operators.
    // Quotes keep spaces inside one word.
    static func tokenize(_ text: String) throws -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var hasWord = false
        var i = text.startIndex

        while i < text.endIndex {
            let c = text[i]
            if c == " " || c == "\t" {
                if hasWord {
                    tokens.append(.word(current))
                    current = ""
                    hasWord = false
                }
                i = text.index(after: i)
            } else if c == ">" {
                if hasWord {
                    tokens.append(.word(current))
                    current = ""
                    hasWord = false
                }
                let next = text.index(after: i)
                if next < text.endIndex && text[next] == ">" {
                    tokens.append(.redirect(append: true))
                    i = text.index(after: next)
                } else {
                    tokens.append(.redirect(append: false))
                    i = next
                }
            } else if c == "|" {
                if hasWord {
                    tokens.append(.word(current))
                    current = ""
                    hasWord = false
                }
                tokens.append(.word(Shell.pipeMarker))
                i = text.index(after: i)
            } else if c == "'" {
                hasWord = true
                i = text.index(after: i)
                var closed = false
                while i < text.endIndex {
                    let ch = text[i]
                    if ch == "'" {
                        closed = true
                        i = text.index(after: i)
                        break
                    }
                    current.append(ch)
                    i = text.index(after: i)
                }
                if !closed {
                    throw ShellError(message: "Missing closing quote (') in command.")
                }
            } else if c == "\"" {
                hasWord = true
                i = text.index(after: i)
                var closed = false
                while i < text.endIndex {
                    let ch = text[i]
                    if ch == "\"" {
                        closed = true
                        i = text.index(after: i)
                        break
                    }
                    if ch == "\\" {
                        let next = text.index(after: i)
                        if next < text.endIndex {
                            let escaped = text[next]
                            if escaped == "\"" || escaped == "\\" {
                                current.append(escaped)
                                i = text.index(after: next)
                                continue
                            }
                        }
                    }
                    current.append(ch)
                    i = text.index(after: i)
                }
                if !closed {
                    throw ShellError(message: "Missing closing quote (\") in command.")
                }
            } else if c == "\\" {
                let next = text.index(after: i)
                hasWord = true
                if next < text.endIndex {
                    current.append(text[next])
                    i = text.index(after: next)
                } else {
                    current.append(c)
                    i = next
                }
            } else {
                current.append(c)
                hasWord = true
                i = text.index(after: i)
            }
        }
        if hasWord {
            tokens.append(.word(current))
        }
        let commands = pipelineCommands(tokens)
        if commands.count > 1, let first = commands.first, appCommands.contains(first) {
            throw ShellError(message: "Pipes work only between KTerm built-ins. help, clear, run, cc, cert, ping, nslookup, host, and probe cannot be in a pipe.\n")
        }
        Shell.recordHistory(text)
        return tokens
    }

    private static func isPipeToken(_ token: Token) -> Bool {
        if case .word(let word) = token {
            return word == pipeMarker
        }
        return false
    }

    // Return the command word of each pipe stage. Used to reject app commands
    // (run, cc, cert, ping...) inside a pipe.
    static func pipelineCommands(_ tokens: [Token]) -> [String] {
        var commands: [String] = []
        var expectCommand = true
        for token in tokens {
            switch token {
            case .word(let word):
                if word == pipeMarker {
                    expectCommand = true
                } else if expectCommand {
                    commands.append(word.lowercased())
                    expectCommand = false
                }
            case .redirect(_):
                break
            }
        }
        return commands
    }

    // MARK: - Paths

    // Turn a typed path into a URL inside Documents. ".." stops at Documents.
    // A leading "/" means the Documents root, unless it is the real Documents path.
    private func resolve(_ raw: String) -> URL? {
        if raw.isEmpty { return nil }
        let docsPath = documentsURL.path
        var components: [String] = []

        if raw == "/" || raw == "~" {
            components = []
        } else if raw.hasPrefix("~/") {
            let rest = String(raw.dropFirst(2))
            components = rest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        } else if raw.hasPrefix("/") {
            let standardPath = URL(fileURLWithPath: raw).standardizedFileURL.path
            if standardPath == docsPath {
                components = []
            } else if standardPath.hasPrefix(docsPath + "/") {
                let relative = String(standardPath.dropFirst(docsPath.count + 1))
                components = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            } else if raw.hasPrefix(docsPath) {
                return nil
            } else {
                let relative = raw.drop(while: { $0 == "/" })
                components = String(relative).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            }
        } else {
            let currentPath = currentDirectory.path
            if currentPath.hasPrefix(docsPath + "/") {
                let relative = String(currentPath.dropFirst(docsPath.count + 1))
                components = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            }
            components.append(contentsOf: raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init))
        }

        var stack: [String] = []
        for component in components {
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(component)
        }

        var url = documentsURL
        for component in stack {
            url.appendPathComponent(component)
        }
        url = url.standardizedFileURL

        // Reject paths that leave Documents through a symlink.
        let checkURL = existingAncestorURL(for: url)
        let realCheck = checkURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard realCheck == documentsRealPath || realCheck.hasPrefix(documentsRealPath + "/") else {
            return nil
        }
        return url
    }

    private func existingAncestorURL(for url: URL) -> URL {
        let fm = FileManager.default
        let docsPath = documentsURL.path
        var current = url
        while current.path != docsPath && current.path.hasPrefix(docsPath + "/") {
            if fm.fileExists(atPath: current.path) {
                return current
            }
            current.deleteLastPathComponent()
        }
        return documentsURL
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - Program lookup

    // True when the word is a KTerm built-in shell command.
    func isBuiltinCommand(_ word: String) -> Bool {
        Shell.shellCommands.contains(word.lowercased())
    }

    // Names that can start a command line, for Tab completion.
    func commandCompletionNames() -> [String] {
        var names = Shell.shellCommands.union(Shell.appCommands)
        names.formUnion(["edit", "nano", "curl", "wget"])
        return names.sorted()
    }

    // A bare name runs from Documents/bin. "./name" runs from the current folder.
    // Returns nil when nothing matches or the path is outside Documents.
    func executableURL(forCommand word: String) -> URL? {
        guard !word.isEmpty else { return nil }
        let candidate: URL?
        if word.hasPrefix("./") {
            let raw = String(word.dropFirst(2))
            guard !raw.isEmpty else { return nil }
            candidate = resolve(raw)
        } else if !word.contains("/") {
            let bin = documentsURL.appendingPathComponent("bin", isDirectory: true)
            candidate = bin.appendingPathComponent(word).standardizedFileURL
        } else {
            candidate = nil
        }
        guard let url = candidate else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return url
    }

    // A bare name resolves to Documents/Apps/<name>.ipa (name.ipa works too).
    // "./name.ipa" resolves in the current folder. Documents/bin is not searched.
    func ipaURL(forCommand word: String) -> URL? {
        guard !word.isEmpty else { return nil }
        let candidate: URL?
        if word.hasPrefix("./") {
            let raw = String(word.dropFirst(2))
            guard !raw.isEmpty, raw.lowercased().hasSuffix(".ipa") else { return nil }
            candidate = resolve(raw)
        } else if !word.contains("/") {
            let fileName = word.lowercased().hasSuffix(".ipa") ? word : word + ".ipa"
            let apps = documentsURL.appendingPathComponent("Apps", isDirectory: true)
            candidate = apps.appendingPathComponent(fileName).standardizedFileURL
        } else {
            candidate = nil
        }
        guard let url = candidate else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return url
    }

    private func writeText(_ text: String, to url: URL, append: Bool) -> String? {
        let fm = FileManager.default
        if isDirectory(url) {
            return "is a folder: \(url.lastPathComponent)"
        }
        let parent = url.deletingLastPathComponent()
        guard exists(parent), isDirectory(parent) else {
            return "folder not found: \(parent.lastPathComponent)"
        }
        let data = Data(text.utf8)
        do {
            if append, exists(url) {
                var combined = try Data(contentsOf: url)
                combined.append(data)
                try combined.write(to: url, options: .atomic)
            } else {
                try data.write(to: url, options: .atomic)
            }
            return nil
        } catch {
            return "could not write \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    private func displayPath(_ url: URL) -> String {
        let base = currentDirectory.path
        let path = url.standardizedFileURL.path
        if path == base { return "." }
        if path.hasPrefix(base + "/") {
            return String(path.dropFirst(base.count + 1))
        }
        let docs = documentsURL.path
        if path == docs { return "/" }
        if path.hasPrefix(docs + "/") {
            return String(path.dropFirst(docs.count + 1))
        }
        return path
    }

    private func readInput(file: String?, stdin: String, command: String) -> (text: String?, error: String?) {
        guard let raw = file else {
            return (stdin, nil)
        }
        guard let url = resolve(raw) else {
            return (nil, "\(command): path is outside Documents: \(raw)\n")
        }
        guard exists(url) else {
            return (nil, "\(command): file not found: \(raw)\n")
        }
        guard !isDirectory(url) else {
            return (nil, "\(command): is a folder: \(raw)\n")
        }
        do {
            let data = try Data(contentsOf: url)
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            return (text, nil)
        } catch {
            return (nil, "\(command): could not read \(raw): \(error.localizedDescription)\n")
        }
    }

    // MARK: - Line and text helpers

    private func splitLinesKeepingNewlines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        var lines: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if ch == "\n" {
                lines.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines
    }

    private func humanSize(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes)B"
        }
        let units = ["K", "M", "G", "T"]
        var value = Double(bytes)
        var index = -1
        while value >= 1024 && index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if value >= 10 {
            return String(format: "%.0f", value) + units[index]
        }
        return String(format: "%.1f", value) + units[index]
    }

    private func wildcardMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern)
        let t = Array(text)
        var dp = Array(repeating: Array(repeating: false, count: t.count + 1), count: p.count + 1)
        dp[0][0] = true
        if !p.isEmpty {
            for i in 1...p.count {
                if p[i - 1] == "*" {
                    dp[i][0] = dp[i - 1][0]
                }
            }
        }
        if !p.isEmpty && !t.isEmpty {
            for i in 1...p.count {
                for j in 1...t.count {
                    if p[i - 1] == "*" {
                        dp[i][j] = dp[i - 1][j] || dp[i][j - 1]
                    } else if p[i - 1] == "?" || p[i - 1] == t[j - 1] {
                        dp[i][j] = dp[i - 1][j - 1]
                    }
                }
            }
        }
        return dp[p.count][t.count]
    }

    // MARK: - Pipeline and redirect runner

    // Run one tokenized command line. Handles `|`, `>` and `>>` between built-ins.
    // The result says whether the text is an error so the screen can show it in red.
    func runLineResult(tokens: [Token]) -> LineResult {
        var stages: [[Token]] = [[]]
        for token in tokens {
            if Shell.isPipeToken(token) {
                stages.append([])
            } else {
                stages[stages.count - 1].append(token)
            }
        }
        if stages.count > 1 && stages.contains(where: { $0.isEmpty }) {
            return LineResult(output: "pipe: missing command before or after |\n", isError: true)
        }

        var input = ""
        var finalOutput = ""
        for (index, stageTokens) in stages.enumerated() {
            let isLast = index == stages.count - 1
            let split = parseStage(stageTokens)
            if let error = split.error {
                return LineResult(output: error + "\n", isError: true)
            }
            guard let commandWord = split.words.first else {
                return LineResult(output: "Missing command. Type help for the command list.\n", isError: true)
            }
            let command = commandWord.lowercased()
            let args = Array(split.words.dropFirst())

            if split.redirect != nil && !isLast {
                return LineResult(output: "pipe: put > or >> at the end of the line (last command only).\n", isError: true)
            }
            if Shell.appCommands.contains(command) {
                return LineResult(output: "\(command): pipes work only between KTerm built-ins.\n", isError: true)
            }
            if !Shell.shellCommands.contains(command) {
                return LineResult(output: "Unknown command: \(command). Type help for the command list.\n", isError: true)
            }

            let result = execute(command: command, args: args, stdin: input)
            if !result.error.isEmpty {
                return LineResult(output: result.error, isError: true)
            }

            if isLast {
                if let redirect = split.redirect {
                    guard let url = resolve(redirect.target) else {
                        return LineResult(output: "\(command): path is outside Documents: \(redirect.target)\n", isError: true)
                    }
                    if let error = writeText(result.output, to: url, append: redirect.append) {
                        return LineResult(output: "\(command): \(error)\n", isError: true)
                    }
                    return LineResult(output: "", isError: false)
                }
                finalOutput = result.output
            } else {
                input = result.output
            }
        }
        return LineResult(output: finalOutput, isError: false)
    }

    func runLine(tokens: [Token]) -> String {
        return runLineResult(tokens: tokens).output
    }

    // Kept for callers that already have a command word and its tokens.
    func runBuiltin(command: String, tokens: [Token]) -> String {
        return runBuiltinResult(command: command, tokens: tokens).output
    }

    func runBuiltinResult(command: String, tokens: [Token]) -> LineResult {
        return runLineResult(tokens: [.word(command)] + tokens)
    }

    private struct StageSplit {
        var words: [String] = []
        var redirect: (append: Bool, target: String)?
        var error: String?
    }

    private func parseStage(_ tokens: [Token]) -> StageSplit {
        var result = StageSplit()
        var i = 0
        while i < tokens.count {
            switch tokens[i] {
            case .word(let word):
                result.words.append(word)
                i += 1
            case .redirect(let append):
                if result.redirect != nil {
                    result.error = "only one redirect (>) is supported"
                    return result
                }
                guard i + 1 < tokens.count else {
                    result.error = "missing file name after >"
                    return result
                }
                if case .word(let target) = tokens[i + 1] {
                    result.redirect = (append, target)
                } else {
                    result.error = "missing file name after >"
                    return result
                }
                i += 2
            }
        }
        return result
    }

    // MARK: - Commands

    private func execute(command: String, args: [String], stdin: String) -> BuiltinResult {
        switch command {
        case "pwd":
            return cmdPwd(args)
        case "cd":
            return cmdCd(args)
        case "ls":
            return cmdLs(args)
        case "cat":
            return cmdCat(args, stdin: stdin)
        case "echo":
            return cmdEcho(args)
        case "mkdir":
            return cmdMkdir(args)
        case "touch":
            return cmdTouch(args)
        case "cp":
            return cmdCp(args)
        case "mv":
            return cmdMv(args)
        case "rm":
            return cmdRm(args)
        case "head":
            return cmdHead(args, stdin: stdin)
        case "tail":
            return cmdTail(args, stdin: stdin)
        case "wc":
            return cmdWc(args, stdin: stdin)
        case "grep":
            return cmdGrep(args, stdin: stdin)
        case "find":
            return cmdFind(args)
        case "du":
            return cmdDu(args)
        case "df":
            return cmdDf(args)
        case "date":
            return cmdDate(args)
        case "uname":
            return cmdUname(args)
        case "whoami":
            return cmdWhoami(args)
        case "env":
            return cmdEnv(args)
        case "which":
            return cmdWhich(args)
        case "history":
            return cmdHistory(args)
        default:
            return .fail("Unknown command: \(command). Type help for the command list.\n")
        }
    }

    private func cmdPwd(_ args: [String]) -> BuiltinResult {
        if !args.isEmpty {
            return .fail("pwd: too many arguments\nUsage: pwd\n")
        }
        return .ok(currentDirectory.path + "\n")
    }

    private func cmdCd(_ args: [String]) -> BuiltinResult {
        if args.count > 1 {
            return .fail("cd: too many arguments\nUsage: cd [folder]\n")
        }
        guard let raw = args.first else {
            currentDirectory = documentsURL
            onDirectoryChange?()
            return .ok()
        }
        guard let url = resolve(raw) else {
            return .fail("cd: path is outside Documents: \(raw)\n")
        }
        guard exists(url) else {
            return .fail("cd: folder not found: \(raw)\n")
        }
        guard isDirectory(url) else {
            return .fail("cd: not a folder: \(raw)\n")
        }
        currentDirectory = url
        onDirectoryChange?()
        return .ok()
    }

    private func cmdLs(_ args: [String]) -> BuiltinResult {
        var showHidden = false
        var paths: [String] = []
        for word in args {
            if word.hasPrefix("-") && word.count > 1 {
                let flags = word.dropFirst()
                for flag in flags {
                    if flag == "a" {
                        showHidden = true
                    } else if flag == "l" {
                        continue
                    } else {
                        return .fail("ls: unknown option: \(word)\nUsage: ls [-a] [folder]\n")
                    }
                }
            } else {
                paths.append(word)
            }
        }
        if paths.count > 1 {
            return .fail("ls: too many arguments\nUsage: ls [-a] [folder]\n")
        }

        let target: URL
        if let raw = paths.first {
            guard let url = resolve(raw) else {
                return .fail("ls: path is outside Documents: \(raw)\n")
            }
            guard exists(url) else {
                return .fail("ls: no such file or folder: \(raw)\n")
            }
            guard isDirectory(url) else {
                return .fail("ls: not a folder: \(raw)\n")
            }
            target = url
        } else {
            target = currentDirectory
        }

        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: target,
            includingPropertiesForKeys: [.fileSizeKey],
            options: []
        )) ?? []
        let shown = urls.filter { showHidden || !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        if shown.isEmpty {
            return .ok("(empty)\n")
        }

        var lines: [String] = []
        for url in shown {
            let name = url.lastPathComponent
            if isDirectory(url) {
                lines.append("  \(name)/  (folder)")
            } else {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                var marks: [String] = []
                if name.hasSuffix(".dylib") {
                    marks.append("dylib")
                } else if name.lowercased().hasSuffix(".p12") {
                    marks.append("certificate")
                }
                let mark = marks.isEmpty ? "" : "  [\(marks.joined(separator: ", "))]"
                lines.append("  \(name)  (\(size) bytes)\(mark)")
            }
        }
        return .ok(lines.joined(separator: "\n") + "\n")
    }

    private func cmdCat(_ args: [String], stdin: String) -> BuiltinResult {
        if args.isEmpty {
            return .ok(stdin)
        }
        var output = ""
        for raw in args {
            let input = readInput(file: raw, stdin: stdin, command: "cat")
            if let error = input.error {
                return .fail(error)
            }
            output += input.text ?? ""
        }
        return .ok(output)
    }

    private func cmdEcho(_ args: [String]) -> BuiltinResult {
        return .ok(args.joined(separator: " ") + "\n")
    }

    private func cmdMkdir(_ args: [String]) -> BuiltinResult {
        var makeParents = false
        var paths: [String] = []
        for word in args {
            if word == "-p" {
                makeParents = true
            } else if word.hasPrefix("-") && word.count > 1 {
                return .fail("mkdir: unknown option: \(word)\nUsage: mkdir [-p] <folder>...\n")
            } else {
                paths.append(word)
            }
        }
        if paths.isEmpty {
            return .fail("Usage: mkdir [-p] <folder>...\n")
        }

        let fm = FileManager.default
        for raw in paths {
            guard let url = resolve(raw) else {
                return .fail("mkdir: path is outside Documents: \(raw)\n")
            }
            if exists(url) {
                if isDirectory(url) {
                    if makeParents {
                        continue
                    }
                    return .fail("mkdir: folder already exists: \(raw)\n")
                }
                return .fail("mkdir: file already exists: \(raw)\n")
            }
            if !makeParents {
                let parent = url.deletingLastPathComponent()
                guard exists(parent), isDirectory(parent) else {
                    return .fail("mkdir: parent folder not found: \(raw)\n")
                }
            }
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: makeParents)
            } catch {
                return .fail("mkdir: cannot create \(raw): \(error.localizedDescription)\n")
            }
        }
        return .ok()
    }

    private func cmdTouch(_ args: [String]) -> BuiltinResult {
        if args.isEmpty {
            return .fail("Usage: touch <file>...\n")
        }
        let fm = FileManager.default
        for raw in args {
            guard let url = resolve(raw) else {
                return .fail("touch: path is outside Documents: \(raw)\n")
            }
            if exists(url) {
                if isDirectory(url) {
                    return .fail("touch: is a folder: \(raw)\n")
                }
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                continue
            }
            let parent = url.deletingLastPathComponent()
            guard exists(parent), isDirectory(parent) else {
                return .fail("touch: parent folder not found: \(raw)\n")
            }
            if !fm.createFile(atPath: url.path, contents: Data()) {
                return .fail("touch: cannot create file: \(raw)\n")
            }
        }
        return .ok()
    }

    private func cmdCp(_ args: [String]) -> BuiltinResult {
        var recursive = false
        var paths: [String] = []
        for word in args {
            if word.hasPrefix("-") && word.count > 1 {
                let flags = word.dropFirst()
                for flag in flags {
                    if flag == "r" || flag == "R" {
                        recursive = true
                    } else {
                        return .fail("cp: unknown option: \(word)\nUsage: cp [-r] <source> <destination>\n")
                    }
                }
            } else {
                paths.append(word)
            }
        }
        if paths.count != 2 {
            return .fail("Usage: cp [-r] <source> <destination>\n")
        }
        guard let source = resolve(paths[0]) else {
            return .fail("cp: path is outside Documents: \(paths[0])\n")
        }
        guard let rawDestination = resolve(paths[1]) else {
            return .fail("cp: path is outside Documents: \(paths[1])\n")
        }
        guard exists(source) else {
            return .fail("cp: source not found: \(paths[0])\n")
        }
        if source.path == documentsURL.path {
            return .fail("cp: cannot copy Documents itself\n")
        }
        let sourceIsDirectory = isDirectory(source)
        if sourceIsDirectory && !recursive {
            return .fail("cp: is a folder, use cp -r: \(paths[0])\n")
        }

        var destination = rawDestination
        if exists(destination) && isDirectory(destination) {
            destination.appendPathComponent(source.lastPathComponent)
            destination = destination.standardizedFileURL
        }
        guard destination.path == documentsURL.path || destination.path.hasPrefix(documentsURL.path + "/") else {
            return .fail("cp: destination is outside Documents: \(paths[1])\n")
        }
        if destination.path == source.path {
            return .fail("cp: source and destination are the same\n")
        }
        if sourceIsDirectory && destination.path.hasPrefix(source.path + "/") {
            return .fail("cp: cannot copy a folder into itself\n")
        }

        let fm = FileManager.default
        if exists(destination) {
            if isDirectory(destination) {
                return .fail("cp: destination already exists: \(paths[1])\n")
            }
            do {
                try fm.removeItem(at: destination)
            } catch {
                return .fail("cp: cannot replace \(paths[1]): \(error.localizedDescription)\n")
            }
        }
        do {
            try fm.copyItem(at: source, to: destination)
        } catch {
            return .fail("cp: cannot copy: \(error.localizedDescription)\n")
        }
        return .ok()
    }

    private func cmdMv(_ args: [String]) -> BuiltinResult {
        if args.count != 2 {
            return .fail("Usage: mv <source> <destination>\n")
        }
        guard let source = resolve(args[0]) else {
            return .fail("mv: path is outside Documents: \(args[0])\n")
        }
        guard let rawDestination = resolve(args[1]) else {
            return .fail("mv: path is outside Documents: \(args[1])\n")
        }
        guard exists(source) else {
            return .fail("mv: source not found: \(args[0])\n")
        }
        if source.path == documentsURL.path {
            return .fail("mv: cannot move Documents itself\n")
        }

        var destination = rawDestination
        if exists(destination) && isDirectory(destination) {
            destination.appendPathComponent(source.lastPathComponent)
            destination = destination.standardizedFileURL
        }
        guard destination.path == documentsURL.path || destination.path.hasPrefix(documentsURL.path + "/") else {
            return .fail("mv: destination is outside Documents: \(args[1])\n")
        }
        if destination.path == source.path {
            return .fail("mv: source and destination are the same\n")
        }
        if isDirectory(source) && destination.path.hasPrefix(source.path + "/") {
            return .fail("mv: cannot move a folder into itself\n")
        }

        let fm = FileManager.default
        if exists(destination) {
            if isDirectory(destination) {
                return .fail("mv: destination already exists: \(args[1])\n")
            }
            do {
                try fm.removeItem(at: destination)
            } catch {
                return .fail("mv: cannot replace \(args[1]): \(error.localizedDescription)\n")
            }
        }
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            return .fail("mv: cannot move: \(error.localizedDescription)\n")
        }
        return .ok()
    }

    private func cmdRm(_ args: [String]) -> BuiltinResult {
        var recursive = false
        var force = false
        var paths: [String] = []
        for word in args {
            if word.hasPrefix("-") && word.count > 1 {
                let flags = word.dropFirst()
                for flag in flags {
                    switch flag {
                    case "r", "R":
                        recursive = true
                    case "f":
                        force = true
                    default:
                        return .fail("rm: unknown option: \(word)\nUsage: rm [-r] <path>...\n")
                    }
                }
            } else {
                paths.append(word)
            }
        }
        if paths.isEmpty {
            return .fail("Usage: rm [-r] <path>...\n")
        }

        let fm = FileManager.default
        for raw in paths {
            guard let url = resolve(raw) else {
                return .fail("rm: path is outside Documents: \(raw)\n")
            }
            if url.path == documentsURL.path {
                return .fail("rm: cannot remove Documents itself\n")
            }
            guard exists(url) else {
                if force {
                    continue
                }
                return .fail("rm: file or folder not found: \(raw)\n")
            }
            if isDirectory(url) && !recursive {
                return .fail("rm: is a folder, use rm -r: \(raw)\n")
            }
            do {
                try fm.removeItem(at: url)
            } catch {
                return .fail("rm: cannot remove \(raw): \(error.localizedDescription)\n")
            }
        }
        return .ok()
    }

    // MARK: - New read and inspect commands

    private func parseCount(_ args: [String], command: String) -> (count: Int, file: String?, error: String?) {
        var count = 10
        var file: String?
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "-n" {
                guard i + 1 < args.count, let value = Int(args[i + 1]), value >= 0 else {
                    return (0, nil, "\(command): -n needs a number (0 or more)\nUsage: \(command) [-n N] [file]\n")
                }
                count = value
                i += 2
            } else if arg.hasPrefix("-n"), arg.count > 2 {
                let number = String(arg.dropFirst(2))
                guard let value = Int(number), value >= 0 else {
                    return (0, nil, "\(command): -n needs a number (0 or more)\nUsage: \(command) [-n N] [file]\n")
                }
                count = value
                i += 1
            } else if arg.hasPrefix("-") && arg.count > 1 {
                return (0, nil, "\(command): unknown option: \(arg)\nUsage: \(command) [-n N] [file]\n")
            } else {
                if file != nil {
                    return (0, nil, "\(command): too many arguments\nUsage: \(command) [-n N] [file]\n")
                }
                file = arg
                i += 1
            }
        }
        return (count, file, nil)
    }

    private func cmdHead(_ args: [String], stdin: String) -> BuiltinResult {
        let parsed = parseCount(args, command: "head")
        if let error = parsed.error { return .fail(error) }
        let input = readInput(file: parsed.file, stdin: stdin, command: "head")
        if let error = input.error { return .fail(error) }
        let lines = splitLinesKeepingNewlines(input.text ?? "")
        return .ok(lines.prefix(parsed.count).joined())
    }

    private func cmdTail(_ args: [String], stdin: String) -> BuiltinResult {
        let parsed = parseCount(args, command: "tail")
        if let error = parsed.error { return .fail(error) }
        let input = readInput(file: parsed.file, stdin: stdin, command: "tail")
        if let error = input.error { return .fail(error) }
        let lines = splitLinesKeepingNewlines(input.text ?? "")
        if parsed.count == 0 { return .ok() }
        return .ok(lines.suffix(parsed.count).joined())
    }

    private func cmdWc(_ args: [String], stdin: String) -> BuiltinResult {
        var wantLines = false
        var wantWords = false
        var wantBytes = false
        var file: String?
        for arg in args {
            if arg.hasPrefix("-") && arg.count > 1 {
                for flag in arg.dropFirst() {
                    switch flag {
                    case "l": wantLines = true
                    case "w": wantWords = true
                    case "c": wantBytes = true
                    default:
                        return .fail("wc: unknown option: \(arg)\nUsage: wc [-l] [-w] [-c] [file]\n")
                    }
                }
            } else {
                if file != nil {
                    return .fail("wc: too many arguments\nUsage: wc [-l] [-w] [-c] [file]\n")
                }
                file = arg
            }
        }
        if !wantLines && !wantWords && !wantBytes {
            wantLines = true
            wantWords = true
            wantBytes = true
        }
        let input = readInput(file: file, stdin: stdin, command: "wc")
        if let error = input.error { return .fail(error) }
        let text = input.text ?? ""
        let lineCount = text.unicodeScalars.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
        let wordCount = text.split(whereSeparator: { $0.isWhitespace }).count
        let byteCount = text.utf8.count
        var parts: [String] = []
        if wantLines { parts.append("\(lineCount)") }
        if wantWords { parts.append("\(wordCount)") }
        if wantBytes { parts.append("\(byteCount)") }
        return .ok(parts.joined(separator: " ") + "\n")
    }

    private func cmdGrep(_ args: [String], stdin: String) -> BuiltinResult {
        var ignoreCase = false
        var lineNumbers = false
        var invert = false
        var index = 0
        while index < args.count && args[index].hasPrefix("-") && args[index].count > 1 {
            for flag in args[index].dropFirst() {
                switch flag {
                case "i": ignoreCase = true
                case "n": lineNumbers = true
                case "v": invert = true
                default:
                    return .fail("grep: unknown option: \(args[index])\nUsage: grep [-i] [-n] [-v] <text> [file]\n")
                }
            }
            index += 1
        }
        guard index < args.count else {
            return .fail("Usage: grep [-i] [-n] [-v] <text> [file]\n")
        }
        let pattern = args[index]
        index += 1
        var file: String?
        if index < args.count {
            file = args[index]
            index += 1
        }
        if index < args.count {
            return .fail("grep: too many arguments\nUsage: grep [-i] [-n] [-v] <text> [file]\n")
        }
        let input = readInput(file: file, stdin: stdin, command: "grep")
        if let error = input.error { return .fail(error) }
        let needle = ignoreCase ? pattern.lowercased() : pattern
        let lines = splitLinesKeepingNewlines(input.text ?? "")
        var output = ""
        for (lineIndex, line) in lines.enumerated() {
            let content = line.hasSuffix("\n") ? String(line.dropLast()) : line
            let haystack = ignoreCase ? content.lowercased() : content
            let found = haystack.contains(needle)
            if found != invert {
                if lineNumbers {
                    output += "\(lineIndex + 1):"
                }
                output += line
                if !line.hasSuffix("\n") {
                    output += "\n"
                }
            }
        }
        return .ok(output)
    }

    private func cmdFind(_ args: [String]) -> BuiltinResult {
        guard args.count == 3, args[1] == "-name" else {
            return .fail("Usage: find <folder> -name <pattern>\nExample: find . -name \"*.c\"\n")
        }
        let folderRaw = args[0]
        let pattern = args[2]
        guard let folder = resolve(folderRaw) else {
            return .fail("find: path is outside Documents: \(folderRaw)\n")
        }
        guard exists(folder) else {
            return .fail("find: folder not found: \(folderRaw)\n")
        }
        guard isDirectory(folder) else {
            return .fail("find: not a folder: \(folderRaw)\n")
        }

        var matches: [String] = []
        if wildcardMatch(pattern: pattern, text: folder.lastPathComponent) {
            matches.append(displayPath(folder))
        }
        let fm = FileManager.default
        if let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [], errorHandler: nil) {
            for case let item as URL in enumerator {
                if wildcardMatch(pattern: pattern, text: item.lastPathComponent) {
                    matches.append(displayPath(item))
                }
            }
        }
        let sorted = matches.sorted()
        if sorted.isEmpty {
            return .ok()
        }
        return .ok(sorted.joined(separator: "\n") + "\n")
    }

    private func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [], errorHandler: nil) {
            for case let item as URL in enumerator {
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values?.isRegularFile == true {
                    total += Int64(values?.fileSize ?? 0)
                }
            }
        }
        return total
    }

    private func cmdDu(_ args: [String]) -> BuiltinResult {
        var human = false
        var folderRaw: String?
        for arg in args {
            if arg == "-h" {
                human = true
            } else if arg.hasPrefix("-") && arg.count > 1 {
                return .fail("du: unknown option: \(arg)\nUsage: du [-h] [folder]\n")
            } else {
                if folderRaw != nil {
                    return .fail("du: too many arguments\nUsage: du [-h] [folder]\n")
                }
                folderRaw = arg
            }
        }
        let raw = folderRaw ?? "."
        guard let folder = resolve(raw) else {
            return .fail("du: path is outside Documents: \(raw)\n")
        }
        guard exists(folder) else {
            return .fail("du: folder not found: \(raw)\n")
        }
        guard isDirectory(folder) else {
            return .fail("du: not a folder: \(raw)\n")
        }
        let total = directorySize(folder)
        let sizeText = human ? humanSize(total) : "\(total)"
        return .ok("\(sizeText)\t\(displayPath(folder))\n")
    }

    private func cmdDf(_ args: [String]) -> BuiltinResult {
        if !args.isEmpty {
            return .fail("df: too many arguments\nUsage: df\n")
        }
        do {
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: documentsURL.path)
            let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            let total = (attrs[.systemSize] as? NSNumber)?.int64Value ?? 0
            let used = max(0, total - free)
            let percent = total > 0 ? Int((Double(used) / Double(total) * 100.0).rounded()) : 0
            var text = "Filesystem  Size  Used  Free  Use%  Mounted on\n"
            text += "Documents  \(humanSize(total))  \(humanSize(used))  \(humanSize(free))  \(percent)%  /Documents\n"
            return .ok(text)
        } catch {
            return .fail("df: cannot read free space: \(error.localizedDescription)\n")
        }
    }

    private func cmdDate(_ args: [String]) -> BuiltinResult {
        if !args.isEmpty {
            return .fail("date: too many arguments\nUsage: date\n")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM dd HH:mm:ss zzz yyyy"
        return .ok(formatter.string(from: Date()) + "\n")
    }

    private func unameField<T>(_ field: T) -> String {
        var value = field
        return withUnsafePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { cString in
                String(cString: cString)
            }
        }
    }

    private func cmdUname(_ args: [String]) -> BuiltinResult {
        var info = utsname()
        guard uname(&info) == 0 else {
            return .ok("Darwin\n")
        }
        if args.isEmpty {
            return .ok(unameField(info.sysname) + "\n")
        }
        if args == ["-a"] {
            let parts = [
                unameField(info.sysname),
                unameField(info.nodename),
                unameField(info.release),
                unameField(info.version),
                unameField(info.machine)
            ]
            return .ok(parts.joined(separator: " ") + "\n")
        }
        return .fail("uname: only -a is supported\nUsage: uname [-a]\n")
    }

    private func cmdWhoami(_ args: [String]) -> BuiltinResult {
        if !args.isEmpty {
            return .fail("whoami: too many arguments\nUsage: whoami\n")
        }
        if let entry = getpwuid(getuid()), let name = entry.pointee.pw_name {
            return .ok(String(cString: name) + "\n")
        }
        return .ok((ProcessInfo.processInfo.environment["USER"] ?? "mobile") + "\n")
    }

    private func cmdEnv(_ args: [String]) -> BuiltinResult {
        if !args.isEmpty {
            return .fail("env: too many arguments\nUsage: env\n")
        }
        let environment = ProcessInfo.processInfo.environment
        let lines = environment.keys.sorted().map { "\($0)=\(environment[$0] ?? "")" }
        return .ok(lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n"))
    }

    private func cmdWhich(_ args: [String]) -> BuiltinResult {
        if args.isEmpty {
            return .fail("Usage: which <command>...\n")
        }
        var output = ""
        for raw in args {
            let name = raw.lowercased()
            if Shell.shellCommands.contains(name) {
                output += "\(raw): KTerm built-in command.\n"
            } else if Shell.appCommands.contains(name) {
                output += "\(raw): KTerm command.\n"
            } else if let url = executableURL(forCommand: raw) {
                output += "\(raw): \(url.path)\n"
            } else {
                output += "\(raw): not found\n"
            }
        }
        return .ok(output)
    }

    private func cmdHistory(_ args: [String]) -> BuiltinResult {
        if !args.isEmpty {
            return .fail("history: too many arguments\nUsage: history\n")
        }
        if Shell.historyLines.isEmpty {
            return .ok("(no history)\n")
        }
        var output = ""
        for (index, line) in Shell.historyLines.enumerated() {
            output += String(format: "%5d", index + 1) + "  " + line + "\n"
        }
        return .ok(output)
    }
}
