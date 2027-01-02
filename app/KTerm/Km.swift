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
        var latestByID: [String: KmPackage] = [:]
        for pkg in latest {
            latestByID[pkg.package.lowercased()] = pkg
        }
        var satisfied = Set<String>()
        for entry in installed {
            satisfied.insert(entry.package.lowercased())
            if let name = entry.name { satisfied.insert(name.lowercased()) }
            if let command = entry.commandName { satisfied.insert(command.lowercased()) }
            satisfied.insert(shortPackageName(entry.package))
            if let indexed = latestByID[entry.package.lowercased()] {
                for provided in providesNames(indexed.provides) {
                    satisfied.insert(provided)
                }
            }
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

        func matches(_ pkg: KmPackage, _ name: String) -> Bool {
            let lower = name.lowercased()
            if pkg.package.lowercased() == lower { return true }
            if pkg.name?.lowercased() == lower { return true }
            if shortPackageName(pkg.package) == lower { return true }
            return providesNames(pkg.provides).contains(lower)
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
                    if matches(pkg, alternative) || isSatisfied(alternative) {
                        resolved = true
                        break
                    }
                    if let provider = findProvider(alternative) {
                        let providerKey = provider.package.lowercased()
                        // Self dependencies and dependency cycles resolve against the package being planned.
                        if providerKey == key || visiting.contains(providerKey) || plannedIDs.contains(providerKey) {
                            resolved = true
                            break
                        }
                        try addPackage(provider, neededBy: pkg.package)
                        if isSatisfied(alternative) || plannedIDs.contains(providerKey) || visiting.contains(providerKey) {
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
        download: ((URL) throws -> Data)? = nil,
        signLibrary: ((Data, String) throws -> Data)? = nil
    ) {
        let store = KmStore(documentsURL: documentsURL)
        let fetch = download ?? { try KmNetwork.download(url: $0) }
        do {
            try run(arguments: arguments, store: store, fetch: fetch, signLibrary: signLibrary, emit: emit)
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
          km repo add <url>      add an https package repository (Packages or dists/)
          km repo list           list repositories
          km help                show this help
        """
    }

    private static func run(
        arguments: [String],
        store: KmStore,
        fetch: (URL) throws -> Data,
        signLibrary: ((Data, String) throws -> Data)?,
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
            try add(packages: args, store: store, fetch: fetch, signLibrary: signLibrary, emit: emit)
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

    private struct RepositoryIndex {
        let packages: [KmPackage]
        let source: String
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
            guard let base = URL(string: repo) else {
                throw KmError.message("invalid repository URL: \(repo)")
            }
            emit("Updating \(base.absoluteString)...", false)
            let index = try fetchRepositoryIndex(base: base, fetch: fetch)
            guard !index.packages.isEmpty else {
                throw KmError.message("no iphoneos-arm64 packages found in \(base.absoluteString). Check the repository URL.")
            }
            all.append(contentsOf: index.packages)
            emit("  \(index.packages.count) packages from \(base.absoluteString) [\(index.source)]", false)
        }
        try store.savePackages(all)
        emit("Updated package index: \(all.count) package entries from \(repos.count) repository(s).", false)
    }

    private static func fetchRepositoryIndex(
        base: URL,
        fetch: (URL) throws -> Data
    ) throws -> RepositoryIndex {
        var flatError: String?
        if let packagesURL = URL(string: "Packages", relativeTo: base)?.absoluteURL {
            do {
                let data = try fetch(packagesURL)
                if let text = String(data: data, encoding: .utf8) {
                    let packages = try KmIndex.parsePackages(text: text, repoBase: base)
                    if !packages.isEmpty {
                        return RepositoryIndex(packages: packages, source: packagesURL.absoluteString)
                    }
                }
                flatError = "no iphoneos-arm64 packages found in \(packagesURL.absoluteString)"
            } catch {
                flatError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }

        var distsError: String?
        for suite in candidateSuites(base: base, fetch: fetch) {
            let components = releaseComponents(base: base, suite: suite, fetch: fetch)
            var combined: [KmPackage] = []
            for component in components {
                guard let packagesURL = URL(
                    string: "dists/\(suite)/\(component)/binary-iphoneos-arm64/Packages",
                    relativeTo: base
                )?.absoluteURL else { continue }
                guard let data = try? fetchRepositoryPackages(url: packagesURL, fetch: fetch),
                      let text = String(data: data, encoding: .utf8) else { continue }
                let packages = try KmIndex.parsePackages(text: text, repoBase: base)
                combined.append(contentsOf: packages)
            }
            if !combined.isEmpty {
                return RepositoryIndex(packages: combined, source: "dists/\(suite)")
            }
            if distsError == nil {
                distsError = "no iphoneos-arm64 packages found in \(base.absoluteString) under dists/\(suite)"
            }
        }
        let detail = distsError ?? flatError ?? "no package index found"
        throw KmError.message("update failed for \(base.absoluteString): \(detail)")
    }

    private static func fetchRepositoryPackages(
        url: URL,
        fetch: (URL) throws -> Data
    ) throws -> Data {
        if let data = try? fetch(url), let text = String(data: data, encoding: .utf8), text.contains("Package:") {
            return data
        }
        if let compressedURL = URL(string: url.absoluteString + ".zst") {
            if let data = try? fetch(compressedURL) {
                let unpacked = try KmDeb.decompressZstd(data)
                if let text = String(data: unpacked, encoding: .utf8), text.contains("Package:") {
                    return unpacked
                }
            }
        }
        return try fetch(url)
    }

    private static func releaseComponents(
        base: URL,
        suite: String,
        fetch: (URL) throws -> Data
    ) -> [String] {
        guard let releaseURL = URL(string: "dists/\(suite)/Release", relativeTo: base)?.absoluteURL,
              let data = try? fetch(releaseURL),
              let text = String(data: data, encoding: .utf8) else {
            return ["main"]
        }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("components:") {
                let value = trimmed.dropFirst("components:".count)
                let parts = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                if !parts.isEmpty {
                    return parts
                }
            }
        }
        return ["main"]
    }

    private static func candidateSuites(
        base: URL,
        fetch: (URL) throws -> Data
    ) -> [String] {
        var found: [String] = []
        if let distsURL = URL(string: "dists/", relativeTo: base)?.absoluteURL,
           let data = try? fetch(distsURL),
           let html = String(data: data, encoding: .utf8) {
            found = distsSuiteNames(in: html)
        }
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let exact = String(max(0, major * 100))
        var ordered: [String] = []
        func add(_ name: String) {
            if !name.isEmpty && !ordered.contains(name) {
                ordered.append(name)
            }
        }
        if found.contains(exact) {
            add(exact)
        }
        let numeric = found
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isNumber } }
            .sorted { (Int($0) ?? 0) > (Int($1) ?? 0) }
        for name in numeric {
            add(name)
        }
        for name in found where !numeric.contains(name) {
            add(name)
        }
        if ordered.isEmpty {
            add(exact)
            for name in ["3000", "2000", "1900", "1800", "stable"] {
                add(name)
            }
        } else {
            add(exact)
        }
        return ordered
    }

    private static func distsSuiteNames(in html: String) -> [String] {
        var names: [String] = []
        var searchStart = html.startIndex
        while let href = html.range(of: "href=\"", range: searchStart..<html.endIndex) {
            let valueStart = href.upperBound
            guard let quoteEnd = html[valueStart...].firstIndex(of: "\"") else { break }
            let value = String(html[valueStart..<quoteEnd])
            searchStart = html.index(after: quoteEnd)
            var trimmed = value
            while trimmed.hasPrefix("/") { trimmed.removeFirst() }
            guard trimmed.hasSuffix("/") else { continue }
            trimmed.removeLast()
            guard !trimmed.isEmpty, trimmed != "..", trimmed != ".", !trimmed.contains("/") else { continue }
            let valid = trimmed.allSatisfy { ch in
                ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "."
            }
            if valid && !names.contains(trimmed) {
                names.append(trimmed)
            }
        }
        return names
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
        signLibrary: ((Data, String) throws -> Data)?,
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
            try installPackage(pkg, store: store, fetch: fetch, signLibrary: signLibrary, installed: &installed, emit: emit)
        }
    }

    private static func rootfsComponents(_ path: String) -> [String] {
        var text = path
        while text.hasPrefix("./") { text.removeFirst(2) }
        while text.hasPrefix("/") { text.removeFirst() }
        var stack: [String] = []
        for component in text.split(separator: "/").map(String.init) {
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(component)
        }
        if stack.count >= 2 && stack[0] == "var" && stack[1] == "jb" {
            stack.removeFirst(2)
        }
        return stack
    }

    private static func symlinkTargetComponents(linkPath: String, target: String) -> [String] {
        if target.hasPrefix("/") {
            return rootfsComponents(target)
        }
        let linkComponents = rootfsComponents(linkPath)
        var stack = Array(linkComponents.dropLast())
        for component in target.split(separator: "/").map(String.init) {
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(component)
        }
        return stack
    }

    private static func commandDirectoryPath(_ components: [String]) -> Bool {
        guard components.count >= 2 else { return false }
        let parent = components[components.count - 2]
        return parent == "bin" || parent == "sbin"
    }

    private static func libraryFilePath(_ components: [String]) -> Bool {
        guard let base = components.last, base.lowercased().hasSuffix(".dylib") else { return false }
        return components.dropLast().contains("lib")
    }

    private static func isSafeRelativeComponents(_ components: [String]) -> Bool {
        guard !components.isEmpty else { return false }
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") }
    }

    private static func relativeLink(from directory: URL, to target: URL) -> String {
        let from = directory.standardizedFileURL.pathComponents
        let to = target.standardizedFileURL.pathComponents
        var common = 0
        while common < from.count && common < to.count && from[common] == to[common] {
            common += 1
        }
        var parts = Array(repeating: "..", count: max(0, from.count - common))
        if common < to.count {
            parts.append(contentsOf: to[common...])
        }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    private static func installPackage(
        _ pkg: KmPackage,
        store: KmStore,
        fetch: (URL) throws -> Data,
        signLibrary: ((Data, String) throws -> Data)?,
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

        struct ExecutableFile {
            let name: String
            let data: Data
        }
        struct LibraryFile {
            let name: String
            let data: Data
            let installName: String?
        }
        struct DataFile {
            let components: [String]
            let data: Data
            let mode: UInt16
        }
        struct LinkFile {
            let path: String
            let target: String
        }

        var executables: [ExecutableFile] = []
        var executableNames = Set<String>()
        var libraries: [LibraryFile] = []
        var libraryNames = Set<String>()
        var dataFiles: [DataFile] = []
        var links: [LinkFile] = []

        for entry in payload.entries {
            switch entry.kind {
            case .symlink:
                if let target = entry.symlinkTarget {
                    links.append(LinkFile(path: entry.path, target: target))
                }
            case .regular:
                guard let entryData = entry.data else { continue }
                let components = rootfsComponents(entry.path)
                guard isSafeRelativeComponents(components), let base = components.last else { continue }
                if commandDirectoryPath(components), let executableData = KmDeb.machOExecutableSlice(from: entryData) {
                    if executableNames.contains(base) { continue }
                    executableNames.insert(base)
                    executables.append(ExecutableFile(name: base, data: executableData))
                } else if libraryFilePath(components) {
                    if libraryNames.contains(base) { continue }
                    libraryNames.insert(base)
                    libraries.append(LibraryFile(
                        name: base,
                        data: entryData,
                        installName: MachOProgram.installName(of: entryData)
                    ))
                } else {
                    dataFiles.append(DataFile(components: components, data: entryData, mode: entry.mode))
                }
            }
        }

        var newFiles: [String] = []
        var newFileSet = Set<String>()
        func record(_ relative: String) {
            if newFileSet.insert(relative).inserted {
                newFiles.append(relative)
            }
        }

        func destinationURL(for relative: String) -> URL {
            store.fileURL(forRelativePath: relative)
        }

        func writeRegularFile(_ fileData: Data, to url: URL, permissions: Int) throws {
            try store.ensureDirectory(url.deletingLastPathComponent())
            if fm.fileExists(atPath: url.path) || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
                try? fm.removeItem(at: url)
            }
            do {
                try fileData.write(to: url, options: .atomic)
                try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            } catch {
                throw KmError.message("could not install \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        func createLink(at url: URL, to destination: String) throws {
            try store.ensureDirectory(url.deletingLastPathComponent())
            if fm.fileExists(atPath: url.path) || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
                try? fm.removeItem(at: url)
            }
            do {
                try fm.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
            } catch {
                throw KmError.message("could not create link \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        var commandNames: [String] = []
        for executable in executables.sorted(by: { $0.name < $1.name }) {
            guard isSafeFileName(executable.name) else {
                throw KmError.message("bad executable name in \(pkg.package): \(executable.name)")
            }
            let relative = "bin/\(executable.name)"
            var executableData = executable.data
            do {
                executableData = try MachOProgram.patchedLoadCommandsData(
                    executableData,
                    libraryDirectory: store.libDirectory.path
                )
            } catch MachOProgramError.noSpaceForLoadCommands {
                // Keep the original when the header has no room for an added rpath.
            } catch {
                throw KmError.message("\(executable.name) cannot be prepared: \(error.localizedDescription)")
            }
            try writeRegularFile(executableData, to: destinationURL(for: relative), permissions: 0o755)
            record(relative)
            commandNames.append(executable.name)
        }

        var libraryAliases: [(alias: String, target: String)] = []
        for library in libraries.sorted(by: { $0.name < $1.name }) {
            guard isSafeFileName(library.name) else { continue }
            var libraryData = library.data
            do {
                libraryData = try MachOProgram.patchedLoadCommandsData(libraryData, libraryDirectory: store.libDirectory.path)
            } catch {
                throw KmError.message("\(library.name) cannot be used with the library loader: \(error.localizedDescription)")
            }
            if let signLibrary = signLibrary {
                do {
                    libraryData = try signLibrary(libraryData, library.name)
                } catch {
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    throw KmError.message("could not sign \(library.name): \(message)")
                }
            }
            try store.ensureDirectory(store.libDirectory)
            let relative = "lib/\(library.name)"
            try writeRegularFile(libraryData, to: destinationURL(for: relative), permissions: 0o755)
            record(relative)
            if let installName = library.installName {
                let alias = (installName as NSString).lastPathComponent
                if isSafeFileName(alias), alias != library.name, alias.lowercased().hasSuffix(".dylib") {
                    libraryAliases.append((alias, library.name))
                }
            }
        }

        for file in dataFiles {
            guard isSafeRelativeComponents(file.components) else { continue }
            let relative = file.components.joined(separator: "/")
            let permissions = Int(file.mode & 0o777) == 0 ? 0o644 : Int(file.mode & 0o777)
            try writeRegularFile(file.data, to: destinationURL(for: relative), permissions: permissions)
            record(relative)
        }

        for link in links {
            let linkComponents = rootfsComponents(link.path)
            guard isSafeRelativeComponents(linkComponents), let linkName = linkComponents.last else { continue }
            if commandDirectoryPath(linkComponents) {
                let targetComponents = symlinkTargetComponents(linkPath: link.path, target: link.target)
                guard let targetName = targetComponents.last, isSafeFileName(targetName), targetName != linkName else { continue }
                let targetURL = destinationURL(for: "bin/\(targetName)")
                if commandNames.contains(targetName) || fm.fileExists(atPath: targetURL.path) {
                    let relative = "bin/\(linkName)"
                    let linkURL = destinationURL(for: relative)
                    let existingTarget = try? fm.destinationOfSymbolicLink(atPath: linkURL.path)
                    if existingTarget != targetName {
                        try createLink(at: linkURL, to: targetName)
                    }
                    record(relative)
                    if !commandNames.contains(linkName) {
                        commandNames.append(linkName)
                    }
                }
            } else if libraryFilePath(linkComponents) {
                let targetComponents = symlinkTargetComponents(linkPath: link.path, target: link.target)
                guard let targetName = targetComponents.last, isSafeFileName(targetName), targetName != linkName else { continue }
                let relative = "lib/\(linkName)"
                let targetURL = destinationURL(for: "lib/\(targetName)")
                if libraryNames.contains(targetName) || fm.fileExists(atPath: targetURL.path) {
                    let linkURL = destinationURL(for: relative)
                    if fm.fileExists(atPath: linkURL.path) { continue }
                    try createLink(at: linkURL, to: targetName)
                    record(relative)
                }
            } else {
                let targetComponents = symlinkTargetComponents(linkPath: link.path, target: link.target)
                guard isSafeRelativeComponents(targetComponents) else { continue }
                let relative = linkComponents.joined(separator: "/")
                let targetRelative = targetComponents.joined(separator: "/")
                let linkURL = destinationURL(for: relative)
                let targetURL = destinationURL(for: targetRelative)
                if fm.fileExists(atPath: linkURL.path) { continue }
                let destination = relativeLink(from: linkURL.deletingLastPathComponent(), to: targetURL)
                try createLink(at: linkURL, to: destination)
                record(relative)
            }
        }

        for alias in libraryAliases {
            let aliasURL = destinationURL(for: "lib/\(alias.alias)")
            if fm.fileExists(atPath: aliasURL.path) { continue }
            try createLink(at: aliasURL, to: alias.target)
            record("lib/\(alias.alias)")
        }

        let shortName = KmIndex.shortPackageName(pkg.package)
        let lowerCommands = Set(commandNames.map { $0.lowercased() })
        if !shortName.isEmpty && !lowerCommands.contains(shortName) {
            if let prefixed = commandNames.sorted().first(where: { $0.lowercased().hasPrefix(shortName + ".") }) {
                let aliasURL = destinationURL(for: "bin/\(shortName)")
                if !fm.fileExists(atPath: aliasURL.path) {
                    try createLink(at: aliasURL, to: prefixed)
                    record("bin/\(shortName)")
                    commandNames.append(shortName)
                }
            }
        }

        if let oldIndex = installed.firstIndex(where: { $0.package.lowercased() == pkg.package.lowercased() }) {
            let old = installed.remove(at: oldIndex)
            for relative in old.files where !newFileSet.contains(relative) {
                try? fm.removeItem(at: store.fileURL(forRelativePath: relative))
            }
        }
        let preferredNames = expectedNames.map { $0.lowercased() }
        let primaryCommand: String? = preferredNames.compactMap { wanted in
            commandNames.first(where: { $0.lowercased() == wanted })
        }.first ?? (commandNames.count == 1 ? commandNames.first : nil)
        installed.append(KmInstalledPackage(
            package: pkg.package,
            name: pkg.name,
            version: pkg.version,
            architecture: pkg.architecture,
            commandName: primaryCommand,
            files: newFiles
        ))
        try store.saveInstalled(installed)

        let label = pkg.name ?? pkg.package
        if commandNames.count == 1, let commandName = commandNames.first {
            emit("Installed \(label) \(pkg.version) -> bin/\(commandName)", false)
        } else if commandNames.count > 1 {
            emit("Installed \(label) \(pkg.version) -> \(commandNames.count) commands in bin", false)
        } else if !libraries.isEmpty {
            emit("Installed \(label) \(pkg.version) (libraries only)", false)
        } else {
            emit("Installed \(label) \(pkg.version) (files only)", false)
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
            let isLink = (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
            if fm.fileExists(atPath: url.path) || isLink {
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
