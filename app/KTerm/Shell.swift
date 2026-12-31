import Foundation

struct ShellError: Error {
    let message: String
}

// Built-in shell commands for KTerm. All files are limited to the app's Documents folder.
final class Shell {
    enum Token: Equatable {
        case word(String)
        case redirect(append: Bool)
    }

    let documentsURL: URL
    private let documentsRealPath: String
    private(set) var currentDirectory: URL
    var onDirectoryChange: (() -> Void)?

    init(documentsURL: URL) {
        let standardized = documentsURL.standardizedFileURL
        self.documentsURL = standardized
        self.currentDirectory = standardized
        self.documentsRealPath = standardized.resolvingSymlinksInPath().standardizedFileURL.path
    }

    var folderName: String {
        currentDirectory.lastPathComponent
    }

    // MARK: - Parsing

    // Split a line into words and redirect operators. Quotes keep spaces inside one word.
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
        return tokens
    }

    private func wordsOnly(_ tokens: [Token]) -> [String]? {
        var words: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                words.append(word)
            case .redirect(_):
                return nil
            }
        }
        return words
    }

    private struct RedirectSplit {
        var words: [String] = []
        var redirect: (append: Bool, target: String)?
        var error: String?
    }

    private func splitRedirect(_ tokens: [Token]) -> RedirectSplit {
        var result = RedirectSplit()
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

    // MARK: - Commands

    func runBuiltin(command: String, tokens: [Token]) -> String {
        switch command {
        case "pwd":
            return cmdPwd(tokens)
        case "cd":
            return cmdCd(tokens)
        case "ls":
            return cmdLs(tokens)
        case "cat":
            return cmdCat(tokens)
        case "echo":
            return cmdEcho(tokens)
        case "mkdir":
            return cmdMkdir(tokens)
        case "touch":
            return cmdTouch(tokens)
        case "cp":
            return cmdCp(tokens)
        case "mv":
            return cmdMv(tokens)
        case "rm":
            return cmdRm(tokens)
        default:
            return "Unknown command: \(command). Type help for the command list.\n"
        }
    }

    private func cmdPwd(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "pwd: redirect (>) is not supported here.\n"
        }
        if !words.isEmpty {
            return "pwd: too many arguments\nUsage: pwd\n"
        }
        return currentDirectory.path + "\n"
    }

    private func cmdCd(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "cd: redirect (>) is not supported here.\n"
        }
        if words.count > 1 {
            return "cd: too many arguments\nUsage: cd [folder]\n"
        }
        guard let raw = words.first else {
            currentDirectory = documentsURL
            onDirectoryChange?()
            return ""
        }
        guard let url = resolve(raw) else {
            return "cd: path is outside Documents: \(raw)\n"
        }
        guard exists(url) else {
            return "cd: folder not found: \(raw)\n"
        }
        guard isDirectory(url) else {
            return "cd: not a folder: \(raw)\n"
        }
        currentDirectory = url
        onDirectoryChange?()
        return ""
    }

    private func cmdLs(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "ls: redirect (>) is not supported here.\n"
        }
        var showHidden = false
        var paths: [String] = []
        for word in words {
            if word.hasPrefix("-") && word.count > 1 {
                let flags = word.dropFirst()
                for flag in flags {
                    if flag == "a" {
                        showHidden = true
                    } else if flag == "l" {
                        continue
                    } else {
                        return "ls: unknown option: \(word)\nUsage: ls [-a] [folder]\n"
                    }
                }
            } else {
                paths.append(word)
            }
        }
        if paths.count > 1 {
            return "ls: too many arguments\nUsage: ls [-a] [folder]\n"
        }

        let target: URL
        if let raw = paths.first {
            guard let url = resolve(raw) else {
                return "ls: path is outside Documents: \(raw)\n"
            }
            guard exists(url) else {
                return "ls: no such file or folder: \(raw)\n"
            }
            guard isDirectory(url) else {
                return "ls: not a folder: \(raw)\n"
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
            return "(empty)\n"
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
        return lines.joined(separator: "\n") + "\n"
    }

    private func cmdCat(_ tokens: [Token]) -> String {
        let split = splitRedirect(tokens)
        if let error = split.error {
            return "cat: \(error)\n"
        }
        if split.words.isEmpty {
            return "Usage: cat <file>...\n"
        }
        var output = ""
        for raw in split.words {
            guard let url = resolve(raw) else {
                return "cat: path is outside Documents: \(raw)\n"
            }
            guard exists(url) else {
                return "cat: file not found: \(raw)\n"
            }
            guard !isDirectory(url) else {
                return "cat: is a folder: \(raw)\n"
            }
            do {
                let data = try Data(contentsOf: url)
                if let text = String(data: data, encoding: .utf8) {
                    output += text
                } else {
                    output += String(decoding: data, as: UTF8.self)
                }
            } catch {
                return "cat: could not read \(raw): \(error.localizedDescription)\n"
            }
        }

        if let redirect = split.redirect {
            guard let url = resolve(redirect.target) else {
                return "cat: path is outside Documents: \(redirect.target)\n"
            }
            if let error = writeText(output, to: url, append: redirect.append) {
                return "cat: \(error)\n"
            }
            return ""
        }
        return output
    }

    private func cmdEcho(_ tokens: [Token]) -> String {
        let split = splitRedirect(tokens)
        if let error = split.error {
            return "echo: \(error)\n"
        }
        let text = split.words.joined(separator: " ")
        if let redirect = split.redirect {
            guard let url = resolve(redirect.target) else {
                return "echo: path is outside Documents: \(redirect.target)\n"
            }
            if let error = writeText(text + "\n", to: url, append: redirect.append) {
                return "echo: \(error)\n"
            }
            return ""
        }
        return text + "\n"
    }

    private func cmdMkdir(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "mkdir: redirect (>) is not supported here.\n"
        }
        var makeParents = false
        var paths: [String] = []
        for word in words {
            if word == "-p" {
                makeParents = true
            } else if word.hasPrefix("-") && word.count > 1 {
                return "mkdir: unknown option: \(word)\nUsage: mkdir [-p] <folder>...\n"
            } else {
                paths.append(word)
            }
        }
        if paths.isEmpty {
            return "Usage: mkdir [-p] <folder>...\n"
        }

        let fm = FileManager.default
        for raw in paths {
            guard let url = resolve(raw) else {
                return "mkdir: path is outside Documents: \(raw)\n"
            }
            if exists(url) {
                if isDirectory(url) {
                    if makeParents {
                        continue
                    }
                    return "mkdir: folder already exists: \(raw)\n"
                }
                return "mkdir: file already exists: \(raw)\n"
            }
            if !makeParents {
                let parent = url.deletingLastPathComponent()
                guard exists(parent), isDirectory(parent) else {
                    return "mkdir: parent folder not found: \(raw)\n"
                }
            }
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: makeParents)
            } catch {
                return "mkdir: cannot create \(raw): \(error.localizedDescription)\n"
            }
        }
        return ""
    }

    private func cmdTouch(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "touch: redirect (>) is not supported here.\n"
        }
        if words.isEmpty {
            return "Usage: touch <file>...\n"
        }
        let fm = FileManager.default
        for raw in words {
            guard let url = resolve(raw) else {
                return "touch: path is outside Documents: \(raw)\n"
            }
            if exists(url) {
                if isDirectory(url) {
                    return "touch: is a folder: \(raw)\n"
                }
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                continue
            }
            let parent = url.deletingLastPathComponent()
            guard exists(parent), isDirectory(parent) else {
                return "touch: parent folder not found: \(raw)\n"
            }
            if !fm.createFile(atPath: url.path, contents: Data()) {
                return "touch: cannot create file: \(raw)\n"
            }
        }
        return ""
    }

    private func cmdCp(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "cp: redirect (>) is not supported here.\n"
        }
        var recursive = false
        var args: [String] = []
        for word in words {
            if word.hasPrefix("-") && word.count > 1 {
                let flags = word.dropFirst()
                for flag in flags {
                    if flag == "r" || flag == "R" {
                        recursive = true
                    } else {
                        return "cp: unknown option: \(word)\nUsage: cp [-r] <source> <destination>\n"
                    }
                }
            } else {
                args.append(word)
            }
        }
        if args.count != 2 {
            return "Usage: cp [-r] <source> <destination>\n"
        }
        guard let source = resolve(args[0]) else {
            return "cp: path is outside Documents: \(args[0])\n"
        }
        guard let rawDestination = resolve(args[1]) else {
            return "cp: path is outside Documents: \(args[1])\n"
        }
        guard exists(source) else {
            return "cp: source not found: \(args[0])\n"
        }
        if source.path == documentsURL.path {
            return "cp: cannot copy Documents itself\n"
        }
        let sourceIsDirectory = isDirectory(source)
        if sourceIsDirectory && !recursive {
            return "cp: is a folder, use cp -r: \(args[0])\n"
        }

        var destination = rawDestination
        if exists(destination) && isDirectory(destination) {
            destination.appendPathComponent(source.lastPathComponent)
            destination = destination.standardizedFileURL
        }
        guard destination.path == documentsURL.path || destination.path.hasPrefix(documentsURL.path + "/") else {
            return "cp: destination is outside Documents: \(args[1])\n"
        }
        if destination.path == source.path {
            return "cp: source and destination are the same\n"
        }
        if sourceIsDirectory && destination.path.hasPrefix(source.path + "/") {
            return "cp: cannot copy a folder into itself\n"
        }

        let fm = FileManager.default
        if exists(destination) {
            if isDirectory(destination) {
                return "cp: destination already exists: \(args[1])\n"
            }
            do {
                try fm.removeItem(at: destination)
            } catch {
                return "cp: cannot replace \(args[1]): \(error.localizedDescription)\n"
            }
        }
        do {
            try fm.copyItem(at: source, to: destination)
        } catch {
            return "cp: cannot copy: \(error.localizedDescription)\n"
        }
        return ""
    }

    private func cmdMv(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "mv: redirect (>) is not supported here.\n"
        }
        if words.count != 2 {
            return "Usage: mv <source> <destination>\n"
        }
        guard let source = resolve(words[0]) else {
            return "mv: path is outside Documents: \(words[0])\n"
        }
        guard let rawDestination = resolve(words[1]) else {
            return "mv: path is outside Documents: \(words[1])\n"
        }
        guard exists(source) else {
            return "mv: source not found: \(words[0])\n"
        }
        if source.path == documentsURL.path {
            return "mv: cannot move Documents itself\n"
        }

        var destination = rawDestination
        if exists(destination) && isDirectory(destination) {
            destination.appendPathComponent(source.lastPathComponent)
            destination = destination.standardizedFileURL
        }
        guard destination.path == documentsURL.path || destination.path.hasPrefix(documentsURL.path + "/") else {
            return "mv: destination is outside Documents: \(words[1])\n"
        }
        if destination.path == source.path {
            return "mv: source and destination are the same\n"
        }
        if isDirectory(source) && destination.path.hasPrefix(source.path + "/") {
            return "mv: cannot move a folder into itself\n"
        }

        let fm = FileManager.default
        if exists(destination) {
            if isDirectory(destination) {
                return "mv: destination already exists: \(words[1])\n"
            }
            do {
                try fm.removeItem(at: destination)
            } catch {
                return "mv: cannot replace \(words[1]): \(error.localizedDescription)\n"
            }
        }
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            return "mv: cannot move: \(error.localizedDescription)\n"
        }
        return ""
    }

    private func cmdRm(_ tokens: [Token]) -> String {
        guard let words = wordsOnly(tokens) else {
            return "rm: redirect (>) is not supported here.\n"
        }
        var recursive = false
        var force = false
        var paths: [String] = []
        for word in words {
            if word.hasPrefix("-") && word.count > 1 {
                let flags = word.dropFirst()
                for flag in flags {
                    switch flag {
                    case "r", "R":
                        recursive = true
                    case "f":
                        force = true
                    default:
                        return "rm: unknown option: \(word)\nUsage: rm [-r] <path>...\n"
                    }
                }
            } else {
                paths.append(word)
            }
        }
        if paths.isEmpty {
            return "Usage: rm [-r] <path>...\n"
        }

        let fm = FileManager.default
        for raw in paths {
            guard let url = resolve(raw) else {
                return "rm: path is outside Documents: \(raw)\n"
            }
            if url.path == documentsURL.path {
                return "rm: cannot remove Documents itself\n"
            }
            guard exists(url) else {
                if force {
                    continue
                }
                return "rm: file or folder not found: \(raw)\n"
            }
            if isDirectory(url) && !recursive {
                return "rm: is a folder, use rm -r: \(raw)\n"
            }
            do {
                try fm.removeItem(at: url)
            } catch {
                return "rm: cannot remove \(raw): \(error.localizedDescription)\n"
            }
        }
        return ""
    }
}
