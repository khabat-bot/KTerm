import Foundation
import CryptoKit

struct KmPackage: Codable, Equatable {
    var package: String
    var name: String?
    var version: String
    var architecture: String
    var section: String?
    var depends: String?
    var preDepends: String?
    var provides: String?
    var filename: String
    var url: String
    var sha256: String?
    var size: Int?
    var description: String?
    var repo: String?
}

struct KmInstalledPackage: Codable, Equatable {
    var package: String
    var name: String?
    var version: String
    var architecture: String
    var commandName: String?
    var files: [String]
}

enum KmError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message):
            return message
        }
    }
}

struct KmStore {
    static let defaultRepositories = ["https://apt.owngoal.dev/"]

    let documentsURL: URL
    private var fm: FileManager { FileManager.default }

    var stateDirectory: URL {
        documentsURL.appendingPathComponent(".km", isDirectory: true)
    }
    var repositoriesURL: URL {
        stateDirectory.appendingPathComponent("repos.json")
    }
    var packagesURL: URL {
        stateDirectory.appendingPathComponent("packages.json")
    }
    var installedURL: URL {
        stateDirectory.appendingPathComponent("installed.json")
    }
    var temporaryDirectory: URL {
        stateDirectory.appendingPathComponent("tmp", isDirectory: true)
    }
    var binDirectory: URL {
        documentsURL.appendingPathComponent("bin", isDirectory: true)
    }
    var libDirectory: URL {
        documentsURL.appendingPathComponent("lib", isDirectory: true)
    }

    func fileURL(forRelativePath relative: String) -> URL {
        var url = documentsURL
        for component in relative.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        return url
    }

    func ensureStateDirectory() throws {
        do {
            try fm.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        } catch {
            throw KmError.message("could not create .km folder: \(error.localizedDescription)")
        }
    }

    func ensureDirectory(_ url: URL) throws {
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw KmError.message("could not create folder \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    func loadRepositories() throws -> [String] {
        guard fm.fileExists(atPath: repositoriesURL.path) else {
            return KmStore.defaultRepositories
        }
        do {
            let data = try Data(contentsOf: repositoriesURL)
            let repos = try JSONDecoder().decode([String].self, from: data)
            return repos
        } catch {
            throw KmError.message("could not read repository list: \(error.localizedDescription)")
        }
    }

    func saveRepositories(_ repos: [String]) throws {
        try ensureStateDirectory()
        do {
            try JSONEncoder().encode(repos).write(to: repositoriesURL, options: .atomic)
        } catch {
            throw KmError.message("could not save repository list: \(error.localizedDescription)")
        }
    }

    func loadPackages() throws -> [KmPackage] {
        guard fm.fileExists(atPath: packagesURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: packagesURL)
            return try JSONDecoder().decode([KmPackage].self, from: data)
        } catch {
            throw KmError.message("could not read package index: \(error.localizedDescription). Run km update again.")
        }
    }

    func savePackages(_ packages: [KmPackage]) throws {
        try ensureStateDirectory()
        do {
            try JSONEncoder().encode(packages).write(to: packagesURL, options: .atomic)
        } catch {
            throw KmError.message("could not save package index: \(error.localizedDescription)")
        }
    }

    func loadInstalled() throws -> [KmInstalledPackage] {
        guard fm.fileExists(atPath: installedURL.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: installedURL)
            return try JSONDecoder().decode([KmInstalledPackage].self, from: data)
        } catch {
            throw KmError.message("could not read installed packages: \(error.localizedDescription)")
        }
    }

    func saveInstalled(_ packages: [KmInstalledPackage]) throws {
        try ensureStateDirectory()
        do {
            try JSONEncoder().encode(packages).write(to: installedURL, options: .atomic)
        } catch {
            throw KmError.message("could not save installed packages: \(error.localizedDescription)")
        }
    }
}

enum KmNetwork {
    private final class DownloadBox {
        var data: Data?
        var error: String?
    }

    static func download(url: URL, maxBytes: Int = 128 * 1024 * 1024, timeout: TimeInterval = 60) throws -> Data {
        let box = DownloadBox()
        let semaphore = DispatchSemaphore(value: 0)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeout
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error = error {
                box.error = "download failed: \(error.localizedDescription)"
                return
            }
            guard let http = response as? HTTPURLResponse else {
                box.error = "download failed: no HTTP response"
                return
            }
            if !(200..<300).contains(http.statusCode) {
                let reason = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                box.error = "HTTP \(http.statusCode) \(reason)"
                return
            }
            guard let data = data else {
                box.error = "download failed: no data"
                return
            }
            if data.count > maxBytes {
                box.error = "download is too large (\(data.count) bytes)"
                return
            }
            box.data = data
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 10) == .timedOut {
            task.cancel()
            throw KmError.message("download timed out for \(url.absoluteString)")
        }
        if let error = box.error {
            throw KmError.message(error)
        }
        guard let data = box.data else {
            throw KmError.message("download failed: no data")
        }
        return data
    }
}

enum KmIndex {
    static func parsePackages(text: String, repoBase: URL) throws -> [KmPackage] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var stanzas: [[String: String]] = []
        var fields: [String: String] = [:]
        var lastField: String?
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if !fields.isEmpty {
                    stanzas.append(fields)
                    fields = [:]
                }
                lastField = nil
                continue
            }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let key = lastField {
                    let continuation = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    let existing = fields[key] ?? ""
                    let separator = key == "description" ? "\n" : " "
                    fields[key] = existing.isEmpty ? continuation : existing + separator + continuation
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            fields[key] = value
            lastField = key
        }
        if !fields.isEmpty {
            stanzas.append(fields)
        }

        var result: [KmPackage] = []
        for stanza in stanzas {
            guard let package = stanza["package"], !package.isEmpty,
                  let version = stanza["version"], !version.isEmpty,
                  let architecture = stanza["architecture"], !architecture.isEmpty,
                  let filename = stanza["filename"], !filename.isEmpty else {
                continue
            }
            let lowerArch = architecture.lowercased()
            guard lowerArch == "iphoneos-arm64" || lowerArch == "all" else {
                continue
            }
            guard let downloadURL = resolveURL(filename, relativeTo: repoBase) else {
                continue
            }
            let size = stanza["size"].flatMap { Int($0) }
            result.append(KmPackage(
                package: package,
                name: stanza["name"].flatMap { $0.isEmpty ? nil : $0 },
                version: version,
                architecture: architecture,
                section: stanza["section"].flatMap { $0.isEmpty ? nil : $0 },
                depends: stanza["depends"].flatMap { $0.isEmpty ? nil : $0 },
                preDepends: stanza["pre-depends"].flatMap { $0.isEmpty ? nil : $0 },
                provides: stanza["provides"].flatMap { $0.isEmpty ? nil : $0 },
                filename: filename,
                url: downloadURL.absoluteString,
                sha256: stanza["sha256"].flatMap { $0.isEmpty ? nil : $0.lowercased() },
                size: size,
                description: stanza["description"].flatMap { $0.isEmpty ? nil : $0 },
                repo: repoBase.absoluteString
            ))
        }
        return result
    }

    static func resolveURL(_ raw: String, relativeTo base: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil {
            return url
        }
        guard let url = URL(string: trimmed, relativeTo: base)?.absoluteURL else { return nil }
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    static func normalizeRepositoryURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw KmError.message("repository URL must be an https URL, for example https://apt.owngoal.dev/")
        }
        var fixed = components
        if fixed.path.isEmpty {
            fixed.path = "/"
        } else if !fixed.path.hasSuffix("/") {
            fixed.path += "/"
        }
        guard let url = fixed.url else {
            throw KmError.message("invalid repository URL: \(raw)")
        }
        return url.absoluteString
    }

    static func archRank(_ architecture: String) -> Int {
        architecture.lowercased() == "iphoneos-arm64" ? 2 : 1
    }

    static func latestPackages(from packages: [KmPackage]) -> [KmPackage] {
        var best: [String: KmPackage] = [:]
        for pkg in packages {
            let key = pkg.package.lowercased()
            if let current = best[key] {
                let cmp = compareVersions(pkg.version, current.version)
                if cmp > 0 || (cmp == 0 && archRank(pkg.architecture) > archRank(current.architecture)) {
                    best[key] = pkg
                }
            } else {
                best[key] = pkg
            }
        }
        return Array(best.values)
    }

    static func shortPackageName(_ package: String) -> String {
        if let dot = package.lastIndex(of: ".") {
            return String(package[package.index(after: dot)...]).lowercased()
        }
        return package.lowercased()
    }

    static func findPackage(_ query: String, in packages: [KmPackage]) -> KmPackage? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let latest = latestPackages(from: packages)
        if let exact = latest.first(where: { $0.package.lowercased() == needle }) {
            return exact
        }
        let byName = latest.filter { pkg in
            (pkg.name?.lowercased() == needle) || shortPackageName(pkg.package) == needle
        }
        if !byName.isEmpty {
            return byName.sorted { left, right in
                let cmp = compareVersions(left.version, right.version)
                if cmp != 0 { return cmp > 0 }
                return left.package < right.package
            }.first
        }
        let providers = latest.filter { pkg in
            providesNames(pkg.provides).contains(needle)
        }
        if !providers.isEmpty {
            return providers.sorted { left, right in
                let cmp = compareVersions(left.version, right.version)
                if cmp != 0 { return cmp > 0 }
                return left.package < right.package
            }.first
        }
        return nil
    }

    static func providesNames(_ raw: String?) -> Set<String> {
        guard let raw = raw, !raw.isEmpty else { return [] }
        var names = Set<String>()
        for part in raw.split(separator: ",") {
            var name = String(part).trimmingCharacters(in: .whitespacesAndNewlines)
            if let paren = name.firstIndex(of: "(") {
                name = String(name[..<paren]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let colon = name.firstIndex(of: ":") {
                name = String(name[..<colon])
            }
            let lower = name.lowercased()
            if !lower.isEmpty {
                names.insert(lower)
            }
        }
        return names
    }

    static func dependencyGroups(_ package: KmPackage) -> [[String]] {
        var groups: [[String]] = []
        for raw in [package.depends, package.preDepends] {
            guard let raw = raw, !raw.isEmpty else { continue }
            for part in raw.split(separator: ",") {
                var alternatives: [String] = []
                for alt in part.split(separator: "|") {
                    var name = String(alt).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let paren = name.firstIndex(of: "(") {
                        name = String(name[..<paren]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let colon = name.firstIndex(of: ":") {
                        name = String(name[..<colon])
                    }
                    name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        alternatives.append(name)
                    }
                }
                if !alternatives.isEmpty {
                    groups.append(alternatives)
                }
            }
        }
        return groups
    }

    static func resolveInstallPlan(
        queries: [String],
        packages: [KmPackage],
        installed: [KmInstalledPackage]
    ) throws -> [KmPackage] {
        let latest = latestPackages(from: packages)
        var satisfied = Set<String>()
        for entry in installed {
            satisfied.insert(entry.package.lowercased())
            if let name = entry.name { satisfied.insert(name.lowercased()) }
            if let command = entry.commandName { satisfied.insert(command.lowercased()) }
            satisfied.insert(shortPackageName(entry.package))
        }

        var plan: [KmPackage] = []
        var plannedIDs = Set<String>()
        var visiting = Set<String>()

        func isSatisfied(_ name: String) -> Bool {
            let lower = name.lowercased()
            if lower == "firmware" {
                return true
            }
            if satisfied.contains(lower) {
                return true
            }
            for planned in plan {
                if planned.package.lowercased() == lower { return true }
                if planned.name?.lowercased() == lower { return true }
                if shortPackageName(planned.package) == lower { return true }
                if providesNames(planned.provides).contains(lower) { return true }
            }
            return false
        }

        func findProvider(_ name: String) -> KmPackage? {
            if let found = findPackage(name, in: latest) {
                return found
            }
            let lower = name.lowercased()
            return latest.filter { providesNames($0.provides).contains(lower) }
                .sorted { left, right in
                    let cmp = compareVersions(left.version, right.version)
                    if cmp != 0 { return cmp > 0 }
                    return left.package < right.package
                }
                .first
        }

        func addPackage(_ pkg: KmPackage, neededBy: String?) throws {
            let key = pkg.package.lowercased()
            if plannedIDs.contains(key) || visiting.contains(key) {
                return
            }
            visiting.insert(key)
            defer { visiting.remove(key) }

            for group in dependencyGroups(pkg) {
                var resolved = false
                for alternative in group {
                    if isSatisfied(alternative) {
                        resolved = true
                        break
                    }
                    if let provider = findProvider(alternative) {
                        try addPackage(provider, neededBy: pkg.package)
                        if isSatisfied(alternative) || plannedIDs.contains(provider.package.lowercased()) {
                            resolved = true
                            break
                        }
                    }
                }
                if !resolved {
                    let label = pkg.name ?? pkg.package
                    let missing = group.joined(separator: " | ")
                    throw KmError.message("missing dependency: \(missing) (needed by \(label)). It is not in any repository and is not installed.")
                }
            }

            if !plannedIDs.contains(key) {
                plannedIDs.insert(key)
                plan.append(pkg)
            }
        }

        for query in queries {
            guard let pkg = findPackage(query, in: latest) else {
                throw KmError.message("package not found: \(query). Run km update, or km search <word>.")
            }
            try addPackage(pkg, neededBy: nil)
        }
        return plan
    }

    static func verifySHA256(data: Data, expected: String, label: String) throws {
        let expectedLower = expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard expectedLower.count == 64, expectedLower.allSatisfy({ $0.isHexDigit }) else {
            throw KmError.message("package index has an invalid SHA256 for \(label)")
        }
        let digest = SHA256.hash(data: data)
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        if actual != expectedLower {
            throw KmError.message("SHA256 mismatch for \(label): expected \(expectedLower), got \(actual)")
        }
    }

    static func compareVersions(_ left: String, _ right: String) -> Int {
        let a = splitVersion(left)
        let b = splitVersion(right)
        if a.epoch != b.epoch {
            return a.epoch < b.epoch ? -1 : 1
        }
        let upstream = compareVersionPart(a.upstream, b.upstream)
        if upstream != 0 {
            return upstream
        }
        return compareVersionPart(a.revision, b.revision)
    }

    private static func splitVersion(_ version: String) -> (epoch: Int, upstream: String, revision: String) {
        var text = version
        var epoch = 0
        if let colon = text.firstIndex(of: ":") {
            epoch = Int(text[..<colon]) ?? 0
            text = String(text[text.index(after: colon)...])
        }
        var upstream = text
        var revision = ""
        if let dash = text.lastIndex(of: "-") {
            upstream = String(text[..<dash])
            revision = String(text[text.index(after: dash)...])
        }
        return (epoch, upstream, revision)
    }

    private static func compareVersionPart(_ left: String, _ right: String) -> Int {
        let a = Array(left.unicodeScalars)
        let b = Array(right.unicodeScalars)
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            while (i < a.count && !isDigit(a[i])) || (j < b.count && !isDigit(b[j])) {
                let x: UnicodeScalar? = i < a.count && !isDigit(a[i]) ? a[i] : nil
                let y: UnicodeScalar? = j < b.count && !isDigit(b[j]) ? b[j] : nil
                let rx = nonDigitRank(x)
                let ry = nonDigitRank(y)
                if rx != ry {
                    return rx < ry ? -1 : 1
                }
                if x != nil { i += 1 }
                if y != nil { j += 1 }
                if x == nil && y == nil {
                    break
                }
            }
            while i < a.count && a[i].value == 48 {
                i += 1
            }
            while j < b.count && b[j].value == 48 {
                j += 1
            }
            let startA = i
            while i < a.count && isDigit(a[i]) {
                i += 1
            }
            let startB = j
            while j < b.count && isDigit(b[j]) {
                j += 1
            }
            let lengthA = i - startA
            let lengthB = j - startB
            if lengthA != lengthB {
                return lengthA < lengthB ? -1 : 1
            }
            for offset in 0..<lengthA {
                if a[startA + offset] != b[startB + offset] {
                    return a[startA + offset] < b[startB + offset] ? -1 : 1
                }
            }
            if startA == i && startB == j && i >= a.count && j >= b.count {
                break
            }
        }
        return 0
    }

    private static func isDigit(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 48 && scalar.value <= 57
    }

    private static func nonDigitRank(_ scalar: UnicodeScalar?) -> Int {
        guard let scalar = scalar else { return 0 }
        if scalar.value == 126 { return -1 }
        if (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122) {
            return Int(scalar.value)
        }
        return Int(scalar.value) + 256
    }
}

enum Km {
    static func execute(
        arguments: [String],
        documentsURL: URL,
        emit: @escaping (String, Bool) -> Void,
        download: ((URL) throws -> Data)? = nil
    ) {
        let store = KmStore(documentsURL: documentsURL)
        let fetch = download ?? { try KmNetwork.download(url: $0) }
        do {
            try run(arguments: arguments, store: store, fetch: fetch, emit: emit)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            emit("km: \(message)", true)
        }
    }

    static func usage() -> String {
        return """
        Usage: km <command> [arguments]
          km update              download package indexes
          km search <word>       search packages in the index
          km info <name>         show package details
          km add <name>          download and install a package (alias: km install)
          km del <name>          remove an installed package
          km list                list installed packages
          km repo add <url>      add an https package repository
          km repo list           list repositories
          km help                show this help
        """
    }

    private static func run(
        arguments: [String],
        store: KmStore,
        fetch: (URL) throws -> Data,
        emit: (String, Bool) -> Void
    ) throws {
        guard let command = arguments.first?.lowercased() else {
            emit(usage(), false)
            return
        }
        let args = Array(arguments.dropFirst())
        switch command {
        case "help", "-h", "--help":
            emit(usage(), false)
        case "update":
            guard args.isEmpty else { throw KmError.message("Usage: km update") }
            try update(store: store, fetch: fetch, emit: emit)
        case "search":
            guard !args.isEmpty else { throw KmError.message("Usage: km search <word>") }
            let query = args.joined(separator: " ")
            let packages = try store.loadPackages()
            guard !packages.isEmpty else {
                throw KmError.message("no package index. Run km update first.")
            }
            let needle = query.lowercased()
            let matches = KmIndex.latestPackages(from: packages).filter { pkg in
                pkg.package.lowercased().contains(needle)
                    || (pkg.name?.lowercased().contains(needle) ?? false)
                    || (pkg.description?.lowercased().contains(needle) ?? false)
            }.sorted { left, right in
                let leftName = (left.name ?? left.package).lowercased()
                let rightName = (right.name ?? right.package).lowercased()
                if leftName != rightName { return leftName < rightName }
                return left.package < right.package
            }
            if matches.isEmpty {
                emit("No packages match \"\(query)\".", false)
                return
            }
            for pkg in matches {
                let label = pkg.name.map { " [\($0)]" } ?? ""
                let desc = pkg.description.map { " - \(firstLine($0))" } ?? ""
                emit("\(pkg.package) \(pkg.version)\(label)\(desc)", false)
            }
        case "info":
            guard args.count == 1 else { throw KmError.message("Usage: km info <name>") }
            let packages = try store.loadPackages()
            guard !packages.isEmpty else {
                throw KmError.message("no package index. Run km update first.")
            }
            guard let pkg = KmIndex.findPackage(args[0], in: packages) else {
                throw KmError.message("package not found: \(args[0]). Run km update, or km search <word>.")
            }
            infoLines(pkg).forEach { emit($0, false) }
        case "add", "install":
            guard !args.isEmpty else { throw KmError.message("Usage: km add <name>") }
            try add(packages: args, store: store, fetch: fetch, emit: emit)
        case "del":
            guard args.count == 1 else { throw KmError.message("Usage: km del <name>") }
            try delete(name: args[0], store: store, emit: emit)
        case "list":
            guard args.isEmpty else { throw KmError.message("Usage: km list") }
            let installed = try store.loadInstalled()
            if installed.isEmpty {
                emit("No packages installed.", false)
                return
            }
            for entry in installed.sorted(by: { $0.package.lowercased() < $1.package.lowercased() }) {
                let label = entry.name ?? entry.commandName
                if let label = label, label.lowercased() != entry.package.lowercased() {
                    emit("\(entry.package) \(entry.version) [\(label)]", false)
                } else {
                    emit("\(entry.package) \(entry.version)", false)
                }
            }
        case "repo":
            try repositoryCommand(args: args, store: store, emit: emit)
        default:
            throw KmError.message("unknown command: \(command). Type km help for usage.")
        }
    }

    private static func update(
        store: KmStore,
        fetch: (URL) throws -> Data,
        emit: (String, Bool) -> Void
    ) throws {
        let repos = try store.loadRepositories()
        guard !repos.isEmpty else {
            throw KmError.message("no repositories. Add one with: km repo add <url>")
        }
        var all: [KmPackage] = []
        for repo in repos {
            guard let base = URL(string: repo),
                  let packagesURL = URL(string: "Packages", relativeTo: base)?.absoluteURL else {
                throw KmError.message("invalid repository URL: \(repo)")
            }
            emit("Updating \(base.absoluteString)...", false)
            let data: Data
            do {
                data = try fetch(packagesURL)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                throw KmError.message("update failed for \(packagesURL.absoluteString): \(message)")
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw KmError.message("\(packagesURL.absoluteString) is not UTF-8 Packages text")
            }
            let packages = try KmIndex.parsePackages(text: text, repoBase: base)
            guard !packages.isEmpty else {
                throw KmError.message("no iphoneos-arm64 packages found in \(packagesURL.absoluteString). Check the repository URL.")
            }
            all.append(contentsOf: packages)
            emit("  \(packages.count) packages from \(base.absoluteString)", false)
        }
        try store.savePackages(all)
        emit("Updated package index: \(all.count) package entries from \(repos.count) repository(s).", false)
    }

    private static func infoLines(_ pkg: KmPackage) -> [String] {
        var lines: [String] = []
        lines.append("Package: \(pkg.package)")
        if let name = pkg.name, !name.isEmpty {
            lines.append("Name: \(name)")
        }
        lines.append("Version: \(pkg.version)")
        lines.append("Architecture: \(pkg.architecture)")
        if let section = pkg.section, !section.isEmpty {
            lines.append("Section: \(section)")
        }
        if let depends = pkg.depends, !depends.isEmpty {
            lines.append("Depends: \(depends)")
        }
        if let provides = pkg.provides, !provides.isEmpty {
            lines.append("Provides: \(provides)")
        }
        if let size = pkg.size {
            lines.append("Size: \(size) bytes")
        }
        lines.append("Download: \(pkg.url)")
        if let sha = pkg.sha256, !sha.isEmpty {
            lines.append("SHA256: \(sha)")
        } else {
            lines.append("SHA256: missing")
        }
        if let desc = pkg.description, !desc.isEmpty {
            let descLines = desc.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if let first = descLines.first {
                lines.append("Description: \(first)")
            }
            for extra in descLines.dropFirst() {
                lines.append("  \(extra)")
            }
        }
        return lines
    }

    private static func add(
        packages queries: [String],
        store: KmStore,
        fetch: (URL) throws -> Data,
        emit: (String, Bool) -> Void
    ) throws {
        let packages = try store.loadPackages()
        guard !packages.isEmpty else {
            throw KmError.message("no package index. Run km update first.")
        }
        var installed = try store.loadInstalled()
        let plan = try KmIndex.resolveInstallPlan(queries: queries, packages: packages, installed: installed)
        guard !plan.isEmpty else {
            emit("Nothing to install.", false)
            return
        }
        let rootIDs = Set(queries.compactMap { KmIndex.findPackage($0, in: packages)?.package.lowercased() })
        for pkg in plan {
            let isDependency = !rootIDs.contains(pkg.package.lowercased())
            emit("\(isDependency ? "Installing dependency" : "Installing") \(pkg.name ?? pkg.package) \(pkg.version)...", false)
            try installPackage(pkg, store: store, fetch: fetch, installed: &installed, emit: emit)
        }
    }

    private static func installPackage(
        _ pkg: KmPackage,
        store: KmStore,
        fetch: (URL) throws -> Data,
        installed: inout [KmInstalledPackage],
        emit: (String, Bool) -> Void
    ) throws {
        guard let url = URL(string: pkg.url) else {
            throw KmError.message("bad download URL for \(pkg.package): \(pkg.url)")
        }
        emit("  Downloading \(pkg.package) \(pkg.version)...", false)
        let data: Data
        do {
            data = try fetch(url)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw KmError.message("could not download \(pkg.package): \(message)")
        }
        guard let expected = pkg.sha256, !expected.isEmpty else {
            throw KmError.message("package index has no SHA256 for \(pkg.package); refusing to install.")
        }
        try KmIndex.verifySHA256(data: data, expected: expected, label: pkg.package)

        let expectedNames = [pkg.name, KmIndex.shortPackageName(pkg.package), pkg.package].compactMap { $0 }
        let payload: KmDebPayload
        do {
            payload = try KmDeb.extract(debData: data, expectedNames: expectedNames)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw KmError.message("could not unpack \(pkg.package): \(message)")
        }

        let fm = FileManager.default
        try store.ensureStateDirectory()
        try store.ensureDirectory(store.temporaryDirectory)
        try store.ensureDirectory(store.binDirectory)

        var newFiles: [String] = []
        var commandName: String?

        if let executable = payload.executable {
            guard isSafeFileName(executable.name) else {
                throw KmError.message("bad executable name in \(pkg.package): \(executable.name)")
            }
            let name = executable.name
            let tempURL = store.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
            let patchedURL = store.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-patched")
            defer {
                try? fm.removeItem(at: tempURL)
                try? fm.removeItem(at: patchedURL)
            }
            try executable.data.write(to: tempURL, options: .atomic)
            do {
                _ = try MachOProgram.patchExecutable(inputURL: tempURL, outputURL: patchedURL, installName: name)
            } catch {
                throw KmError.message("\(name) cannot be used with the executable loader: \(error.localizedDescription)")
            }
            let destination = store.binDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            do {
                try fm.moveItem(at: tempURL, to: destination)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
            } catch {
                throw KmError.message("could not install \(name) into bin: \(error.localizedDescription)")
            }
            newFiles.append("bin/\(name)")
            commandName = name
        }

        if !payload.libraries.isEmpty {
            try store.ensureDirectory(store.libDirectory)
            for library in payload.libraries {
                guard isSafeFileName(library.name) else {
                    continue
                }
                let destination = store.libDirectory.appendingPathComponent(library.name)
                do {
                    try library.data.write(to: destination, options: .atomic)
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
                } catch {
                    throw KmError.message("could not install library \(library.name): \(error.localizedDescription)")
                }
                newFiles.append("lib/\(library.name)")
            }
        }

        guard !newFiles.isEmpty else {
            throw KmError.message("\(pkg.package) did not contain an arm64 executable or library")
        }

        if let oldIndex = installed.firstIndex(where: { $0.package.lowercased() == pkg.package.lowercased() }) {
            let old = installed.remove(at: oldIndex)
            for relative in old.files where !newFiles.contains(relative) {
                try? fm.removeItem(at: store.fileURL(forRelativePath: relative))
            }
        }
        installed.append(KmInstalledPackage(
            package: pkg.package,
            name: pkg.name,
            version: pkg.version,
            architecture: pkg.architecture,
            commandName: commandName,
            files: newFiles
        ))
        try store.saveInstalled(installed)

        let label = pkg.name ?? pkg.package
        if let commandName = commandName {
            emit("Installed \(label) \(pkg.version) -> bin/\(commandName)", false)
        } else {
            emit("Installed \(label) \(pkg.version) (libraries only)", false)
        }
    }

    private static func delete(name: String, store: KmStore, emit: (String, Bool) -> Void) throws {
        var installed = try store.loadInstalled()
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let index = installed.firstIndex(where: { entry in
            entry.package.lowercased() == needle
                || entry.name?.lowercased() == needle
                || entry.commandName?.lowercased() == needle
                || KmIndex.shortPackageName(entry.package) == needle
        }) else {
            throw KmError.message("package not installed: \(name)")
        }
        let removed = installed.remove(at: index)
        let fm = FileManager.default
        for relative in removed.files {
            let url = store.fileURL(forRelativePath: relative)
            if fm.fileExists(atPath: url.path) {
                do {
                    try fm.removeItem(at: url)
                } catch {
                    throw KmError.message("could not remove \(relative): \(error.localizedDescription)")
                }
            }
        }
        try store.saveInstalled(installed)
        emit("Removed \(removed.name ?? removed.commandName ?? removed.package) \(removed.version).", false)
    }

    private static func repositoryCommand(
        args: [String],
        store: KmStore,
        emit: (String, Bool) -> Void
    ) throws {
        guard let sub = args.first?.lowercased() else {
            throw KmError.message("Usage: km repo add <url> | km repo list")
        }
        switch sub {
        case "add":
            guard args.count == 2 else {
                throw KmError.message("Usage: km repo add <url>")
            }
            let normalized = try KmIndex.normalizeRepositoryURL(args[1])
            var repos = try store.loadRepositories()
            if repos.contains(where: { $0.lowercased() == normalized.lowercased() }) {
                emit("Repository already added: \(normalized)", false)
                return
            }
            repos.append(normalized)
            try store.saveRepositories(repos)
            emit("Added repository: \(normalized)", false)
            emit("Run km update to download its package index.", false)
        case "list":
            guard args.count == 1 else {
                throw KmError.message("Usage: km repo list")
            }
            let repos = try store.loadRepositories()
            if repos.isEmpty {
                emit("No repositories.", false)
            } else {
                for repo in repos {
                    emit(repo, false)
                }
            }
        default:
            throw KmError.message("unknown repo command: \(sub). Usage: km repo add <url> | km repo list")
        }
    }

    private static func firstLine(_ text: String) -> String {
        if let newline = text.firstIndex(of: "\n") {
            return String(text[..<newline])
        }
        return text
    }

    private static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
    }
}
