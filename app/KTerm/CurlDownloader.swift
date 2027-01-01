import Foundation

// HTTPS download support for the `curl` and `wget` commands.
// Files are saved only inside the current folder in Documents.
final class CurlDownloader {
    static let shared = CurlDownloader()
    private var busy = false

    private init() {}

    func usage(command: String) -> String {
        return """
        Usage: \(command) <url> [-o <name>]
               \(command) -O <url>
        Download an https file into the current folder.
          -o <name>   save the file with this name
          -O          use the last part of the URL as the name (default)
          --help      show this help
        Redirects are followed. HTTP errors (400 and above) are not saved.
        """
    }

    // Run one download. Call this on the main thread.
    func run(command: String, arguments: [String], directory: URL, emit: @escaping (String) -> Void) {
        var urlText: String?
        var outputName: String?
        var index = 0

        while index < arguments.count {
            let word = arguments[index]
            if word == "--help" || word == "-h" {
                emit(usage(command: command))
                return
            } else if word == "-O" {
                index += 1
            } else if word == "-o" {
                guard index + 1 < arguments.count else {
                    emit("\(command): -o needs a file name")
                    emit(usage(command: command))
                    return
                }
                outputName = arguments[index + 1]
                index += 2
            } else if word.hasPrefix("-") && word.count > 1 {
                emit("\(command): unknown option: \(word)")
                emit(usage(command: command))
                return
            } else if urlText == nil {
                urlText = word
                index += 1
            } else {
                emit("\(command): too many arguments")
                emit(usage(command: command))
                return
            }
        }

        guard let rawURL = urlText, !rawURL.isEmpty else {
            emit("\(command): missing URL")
            emit(usage(command: command))
            return
        }
        guard let components = URLComponents(string: rawURL),
              let scheme = components.scheme?.lowercased(), scheme == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else {
            emit("\(command): only https URLs are supported")
            return
        }

        if busy {
            emit("\(command): a download is already running.")
            return
        }

        let rawName: String
        if let outputName = outputName {
            rawName = outputName
        } else {
            if url.path.isEmpty || url.path.hasSuffix("/") {
                emit("\(command): no file name in URL; use -o <name>")
                return
            }
            let last = url.lastPathComponent
            rawName = last.removingPercentEncoding ?? last
        }
        let name = rawName
        if name.isEmpty || name == "." || name == ".." || name.contains("..") || name.contains("/") || name.contains("\\") {
            emit("\(command): bad file name: \(name) (use -o <name> without .. or /)")
            return
        }

        let base = directory.standardizedFileURL
        let destination = base.appendingPathComponent(name).standardizedFileURL
        guard destination.deletingLastPathComponent().standardizedFileURL.path == base.path else {
            emit("\(command): file name must stay in the current folder: \(name)")
            return
        }

        busy = true
        emit("\(command): downloading \(url.absoluteString) -> \(name)")

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60

        let task = URLSession.shared.downloadTask(with: request) { [weak self] tempURL, response, error in
            if let error = error {
                DispatchQueue.main.async {
                    self?.busy = false
                    emit("\(command): download failed: \(error.localizedDescription)")
                }
                return
            }
            guard let http = response as? HTTPURLResponse else {
                DispatchQueue.main.async {
                    self?.busy = false
                    emit("\(command): download failed: no HTTP response")
                }
                return
            }
            let status = http.statusCode
            if status >= 400 {
                let reason = HTTPURLResponse.localizedString(forStatusCode: status)
                DispatchQueue.main.async {
                    self?.busy = false
                    emit("\(command): HTTP \(status) \(reason)")
                }
                return
            }
            guard let tempURL = tempURL else {
                DispatchQueue.main.async {
                    self?.busy = false
                    emit("\(command): download failed: no file data")
                }
                return
            }

            var saveError: String?
            var byteCount = 0
            let fm = FileManager.default
            do {
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: tempURL, to: destination)
                byteCount = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            } catch {
                saveError = error.localizedDescription
            }

            DispatchQueue.main.async {
                self?.busy = false
                if let saveError = saveError {
                    emit("\(command): could not save \(name): \(saveError)")
                } else {
                    emit("\(command): saved \(name) (\(byteCount) bytes)")
                }
            }
        }
        task.resume()
    }
}
