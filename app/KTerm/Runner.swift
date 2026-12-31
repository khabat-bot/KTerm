import Foundation
import Darwin

// csops is a libsystem kernel call. It is not in the public headers.
// CS_OPS_STATUS = 0
@_silgen_name("csops")
private func csops(_ pid: Int32, _ ops: UInt32, _ useraddr: UnsafeMutableRawPointer?, _ usersize: Int) -> Int32

@_silgen_name("kterm_run_guarded")
private func kterm_run_guarded(
    _ entry: @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32,
    _ argc: Int32,
    _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
    _ outSignal: UnsafeMutablePointer<Int32>?
) -> Int32

private typealias EntryFunction = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

private let entrySymbolName = "kterm_main"

private let codeSignatureGetTaskAllow: UInt32 = 0x00000004
private let codeSignatureDebugged: UInt32 = 0x10000000

private struct RuntimeFlags {
    let getTaskAllow: Bool
    let debugged: Bool
    let raw: UInt32
}

private func readRuntimeFlags() -> RuntimeFlags {
    var flags: UInt32 = 0
    let result = csops(getpid(), 0, &flags, MemoryLayout<UInt32>.size)
    if result != 0 {
        return RuntimeFlags(getTaskAllow: false, debugged: false, raw: 0)
    }
    return RuntimeFlags(
        getTaskAllow: (flags & codeSignatureGetTaskAllow) != 0,
        debugged: (flags & codeSignatureDebugged) != 0,
        raw: flags
    )
}

private func describeFlags(_ flags: RuntimeFlags) -> String {
    let jit = flags.debugged ? "ON" : "OFF"
    let gta = flags.getTaskAllow ? "ON" : "OFF"
    return "JIT/debugger flag (CS_DEBUGGED): \(jit), get-task-allow flag: \(gta). These flags do not change the code signature check."
}

private func signalName(_ sig: Int32) -> String {
    switch sig {
    case SIGSEGV: return "SIGSEGV, bad memory access"
    case SIGBUS: return "SIGBUS, bad memory access"
    case SIGILL: return "SIGILL, illegal instruction"
    case SIGFPE: return "SIGFPE, arithmetic error"
    case SIGABRT: return "SIGABRT, abort"
    case SIGTRAP: return "SIGTRAP, trap"
    default: return "signal \(sig)"
    }
}

private final class Session {
    private let lock = NSLock()
    private var stdinFd: Int32
    private let stdoutFd: Int32
    let drained = DispatchSemaphore(value: 0)

    init(stdinWrite: Int32, stdoutRead: Int32) {
        self.stdinFd = stdinWrite
        self.stdoutFd = stdoutRead
    }

    func writeStdin(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        guard stdinFd >= 0 else { return }
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { raw in
            write(stdinFd, raw.baseAddress, raw.count)
        }
    }

    func closeStdinIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        if stdinFd >= 0 {
            close(stdinFd)
            stdinFd = -1
        }
    }

    func startReader(onText: @escaping (String) -> Void) {
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(stdoutFd, &buffer, buffer.count)
                if count > 0 {
                    let text = String(decoding: buffer[0..<count], as: UTF8.self)
                    DispatchQueue.main.async {
                        onText(text)
                    }
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(stdoutFd)
            drained.signal()
        }
    }
}

final class ConsoleModel {
    var onAppend: ((String) -> Void)?
    var onClear: (() -> Void)?
    var onRunningChange: ((Bool) -> Void)?
    var onPromptChange: (() -> Void)?

    private(set) var isRunning = false {
        didSet { onPromptChange?() }
    }
    private let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private lazy var shell: Shell = {
        let shell = Shell(documentsURL: self.documentsURL)
        shell.onDirectoryChange = { [weak self] in
            self?.onPromptChange?()
        }
        return shell
    }()
    private var session: Session?

    var promptText: String {
        isRunning ? ">" : shell.folderName + " $"
    }

    func start() {
        let flags = readRuntimeFlags()
        var text = "KTerm 0.2.0\n"
        text += describeFlags(flags) + "\n\n"
        text += "Type help for commands. The current folder is Documents.\n"
        text += "Put compiled arm64 dylibs in Documents (Files app > On My iPhone > KTerm).\n\n"
        emit(text)
        onPromptChange?()
    }

    func submit(_ rawLine: String) {
        if isRunning {
            guard let current = session else {
                emitLine("[The program is still starting. Try again in a moment.]")
                return
            }
            if rawLine == ":eof" {
                current.closeStdinIfNeeded()
                emitLine("[stdin closed]")
                return
            }
            emitLine("> " + rawLine)
            current.writeStdin(rawLine + "\n")
            return
        }

        emitLine(promptText + " " + rawLine)
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let tokens: [Shell.Token]
        do {
            tokens = try Shell.tokenize(trimmed)
        } catch let error as ShellError {
            emitLine(error.message)
            return
        } catch {
            emitLine("Could not read the command.")
            return
        }
        guard let firstToken = tokens.first else { return }
        guard case .word(let commandWord) = firstToken else {
            emitLine("Missing command. Type help for the command list.")
            return
        }
        let command = commandWord.lowercased()
        let rest = Array(tokens.dropFirst())

        switch command {
        case "help":
            emitLine(helpText())
        case "clear":
            outputClear()
        case "run":
            runCommand(tokens: rest)
        case "cert":
            handleCert(tokens: rest)
        default:
            emit(shell.runBuiltin(command: command, tokens: rest))
        }
    }

    // MARK: - Commands

    private func helpText() -> String {
        let flags = readRuntimeFlags()
        let certLine = ZSigner.shared.hasIdentity()
            ? "Your signing certificate is imported. KTerm signs dylibs on this phone before it loads them."
            : "No signing certificate is imported. Type cert to see how to add one."
        return """
        Commands:
          help          show this list
          clear         clear the screen
          pwd           show the current folder path
          cd [folder]   go to a folder (use .. for parent; no name goes to Documents)
          ls [-a] [folder]
                        list files (folders end with /; -a shows hidden files)
          cat <file>... print file contents
          echo <text>   print text; echo text > file writes to a file
          mkdir [-p] <folder>...
                        make folders (-p also makes parent folders)
          touch <file>... create empty files
          cp [-r] <source> <destination>
                        copy a file or folder
          mv <source> <destination>
                        move or rename a file or folder
          rm [-r] <path>...
                        remove files; -r removes folders
          run <name>    load <current folder>/<name> (adds .dylib if missing) and run \(entrySymbolName)
          cert          show the signing certificate status
          cert import <file.p12> [password]
                        import your Apple ID certificate into KTerm
          cert clear    remove the imported certificate

        Files stay inside Documents. Put quotes around names with spaces,
        for example: cat "my file.txt"

        While a program runs, each line you send goes to its stdin. Type :eof to close stdin.
        The dylib must be arm64 iOS code and export the symbol \(entrySymbolName).
        stdout and stderr are captured live. The exit code is shown when it ends.

        \(certLine)

        \(describeFlags(flags))
        """
    }

    private func runCommand(tokens: [Shell.Token]) {
        var names: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                names.append(word)
            case .redirect(_):
                emitLine("run: redirect (>) is not supported here.")
                return
            }
        }
        if names.count != 1 || names[0].isEmpty {
            emitLine("Usage: run <name>   (for example: run hello.dylib)")
            return
        }
        startRun(name: names[0])
    }

    private func handleCert(tokens: [Shell.Token]) {
        let signer = ZSigner.shared
        var words: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                words.append(word)
            case .redirect(_):
                emitLine("cert: redirect (>) is not supported here.")
                return
            }
        }
        let sub = words.first?.lowercased() ?? ""

        switch sub {
        case "":
            var lines = ["Signing certificate:"]
            lines.append("  Imported: \(signer.hasIdentity() ? "yes" : "no")")
            lines.append("  App provisioning profile (embedded.mobileprovision): \(signer.hasEmbeddedProfile ? "present" : "missing")")
            lines.append("")
            lines.append(certHelpText())
            emitLine(lines.joined(separator: "\n"))
        case "clear":
            signer.removeIdentity()
            emitLine("Removed the signing certificate from KTerm.")
        case "import":
            if words.count < 2 {
                emitLine("Usage: cert import <file.p12> [password]")
                emitLine("Put the .p12 file in Documents first (Files app > On My iPhone > KTerm).")
                return
            }
            let fileName = words[1]
            let password = words.count > 2 ? words[2...].joined(separator: " ") : ""
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let url = docs.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: url.path) else {
                emitLine("File not found: \(fileName) in Documents. Type ls to see the files.")
                return
            }
            isRunning = true
            onRunningChange?(true)
            emitLine("[Checking \(fileName)...]")
            let help = certHelpText()
            Thread.detachNewThread { [weak self] in
                do {
                    let data = try Data(contentsOf: url)
                    try signer.importIdentity(p12Data: data, password: password)
                    self?.emitLine("Certificate imported and saved in the KTerm keychain.")
                    self?.emitLine("You can delete \(fileName) from Documents now. Then run a dylib: run hello.dylib")
                } catch {
                    self?.emitLine("Could not import the certificate: \(error.localizedDescription)")
                    self?.emitLine("")
                    self?.emitLine(help)
                }
                DispatchQueue.main.async {
                    self?.isRunning = false
                    self?.onRunningChange?(false)
                }
            }
        default:
            emitLine("Unknown cert command: \(sub). Type cert for help.")
        }
    }

    private func certHelpText() -> String {
        return """
        Why a certificate is needed:
        iOS loads a dylib from Documents only if the dylib is signed with a certificate
        the device trusts for the app's team. Unsigned and ad-hoc signed dylibs are refused
        even with JIT on.

        How to import your certificate:
          1. Get the .p12 file and password for the Apple ID certificate that SideStore used
             to sign KTerm. On a Mac, export it from Keychain Access (My Certificates).
             If you already have the .p12 you gave SideStore, use that one.
             SideStore keeps its own copy inside its app data. KTerm cannot read it.
          2. Copy the .p12 into Documents: Files app > On My iPhone > KTerm.
          3. Type: cert import yourcert.p12 yourpassword
             The password is shown on screen as you type it, so type clear after.
          4. Run the dylib again. KTerm signs a copy on this phone and loads that copy.
        """
    }

    // MARK: - Run

    private func startRun(name: String) {
        let fileName = name.hasSuffix(".dylib") ? name : name + ".dylib"
        let url = shell.currentDirectory.appendingPathComponent(fileName)

        guard FileManager.default.fileExists(atPath: url.path) else {
            emitLine("File not found: \(fileName) in \(shell.folderName).")
            emitLine("Put it in the Files app under On My iPhone > KTerm, or type ls to see the files there.")
            return
        }

        isRunning = true
        session = nil
        onRunningChange?(true)
        let path = url.path

        Thread.detachNewThread { [weak self] in
            self?.runOnBackground(originalPath: path, fileName: fileName)
        }
    }

    private func runOnBackground(originalPath: String, fileName: String) {
        var loadPath = originalPath
        var signingFailure: String?

        let signer = ZSigner.shared
        if signer.hasIdentity() {
            emitLine("[Signing \(fileName) with your certificate...]")
            do {
                let signedURL = try signer.sign(
                    inputURL: URL(fileURLWithPath: originalPath),
                    fileName: fileName,
                    identifier: Bundle.main.bundleIdentifier ?? "com.khabat.kterm"
                )
                loadPath = signedURL.path
                emitLine("[Signed. Loading the signed copy.]")
            } catch {
                signingFailure = error.localizedDescription
                emitLine("[Could not sign \(fileName): \(signingFailure ?? "unknown error")]")
                emitLine("[Trying the original file.]")
            }
        }

        guard let handle = dlopen(loadPath, RTLD_NOW | RTLD_LOCAL) else {
            let message = dlerrorText()
            DispatchQueue.main.async {
                self.appendLine(self.dlopenFailureMessage(fileName: fileName, error: message, signingFailure: signingFailure))
                self.finishRun()
            }
            return
        }

        guard let symbol = dlsym(handle, entrySymbolName) else {
            let message = dlerrorText()
            dlclose(handle)
            DispatchQueue.main.async {
                self.appendLine("dlopen loaded \(fileName), but the entry symbol \(entrySymbolName) was not found.")
                self.appendLine("System error: \(message)")
                self.appendLine("")
                self.appendLine("Export the function with C linkage like this:")
                self.appendLine("  __attribute__((visibility(\"default\"))) int \(entrySymbolName)(int argc, char **argv)")
                self.appendLine("Then rebuild the dylib and copy it to Documents again.")
                self.finishRun()
            }
            return
        }

        let entry = unsafeBitCast(symbol, to: EntryFunction.self)

        guard let stdinPipe = makePipe(), let outPipe = makePipe() else {
            let err = errno
            dlclose(handle)
            DispatchQueue.main.async {
                self.appendLine("Could not create pipes for the program (errno \(err)).")
                self.finishRun()
            }
            return
        }

        fflush(stdout)
        fflush(stderr)

        let savedIn = dup(0)
        let savedOut = dup(1)
        let savedErr = dup(2)

        func restoreFileDescriptors() {
            if savedIn >= 0 { dup2(savedIn, 0); close(savedIn) }
            if savedOut >= 0 { dup2(savedOut, 1); close(savedOut) }
            if savedErr >= 0 { dup2(savedErr, 2); close(savedErr) }
        }

        guard savedIn >= 0, savedOut >= 0, savedErr >= 0 else {
            restoreFileDescriptors()
            close(stdinPipe.read)
            close(stdinPipe.write)
            close(outPipe.read)
            close(outPipe.write)
            dlclose(handle)
            DispatchQueue.main.async {
                self.appendLine("Could not save the console file descriptors.")
                self.finishRun()
            }
            return
        }

        dup2(stdinPipe.read, 0)
        close(stdinPipe.read)
        dup2(outPipe.write, 1)
        dup2(outPipe.write, 2)
        close(outPipe.write)
        setvbuf(stdout, nil, _IONBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)

        let current = Session(stdinWrite: stdinPipe.write, stdoutRead: outPipe.read)

        DispatchQueue.main.sync {
            self.session = current
            self.appendLine("dlopen loaded \(fileName).")
            self.appendLine("Calling entry symbol: \(entrySymbolName)")
        }

        current.startReader { [weak self] text in
            self?.appendOutput(text)
        }

        let args = ["kterm", fileName]
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)

        var crashSignal: Int32 = 0
        let returnCode = kterm_run_guarded(entry, Int32(args.count), &cArgs, &crashSignal)

        for pointer in cArgs {
            if let pointer = pointer {
                free(pointer)
            }
        }

        if crashSignal == 0 {
            fflush(stdout)
            fflush(stderr)
        }

        restoreFileDescriptors()
        current.closeStdinIfNeeded()
        _ = current.drained.wait(timeout: .now() + 2.0)
        dlclose(handle)

        DispatchQueue.main.async {
            self.appendLine("")
            if crashSignal != 0 {
                self.appendLine("[Program crashed: \(signalName(crashSignal)). KTerm caught it and is still running.]")
            } else {
                self.appendLine("[Program exited with code \(returnCode)]")
            }
            self.finishRun()
        }
    }

    private func finishRun() {
        session?.closeStdinIfNeeded()
        session = nil
        isRunning = false
        onRunningChange?(false)
    }

    private func dlerrorText() -> String {
        if let raw = dlerror() {
            return String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "unknown error"
    }

    private func looksLikeSignatureError(_ error: String) -> Bool {
        let lower = error.lowercased()
        return lower.contains("signature") || lower.contains("cdhash") || lower.contains("code sign")
    }

    private func dlopenFailureMessage(fileName: String, error: String, signingFailure: String?) -> String {
        let flags = readRuntimeFlags()
        var lines: [String] = []
        lines.append("Could not load \(fileName).")
        lines.append("System error: \(error)")
        lines.append("")

        if let signingFailure = signingFailure {
            lines.append("KTerm tried to sign the dylib on this phone, but signing failed:")
            lines.append(signingFailure)
            lines.append("")
            lines.append("Check that the imported certificate is the Apple ID certificate that SideStore used to sign KTerm, and that the password is correct.")
            lines.append("Import it again: cert import <file.p12> <password>")
            lines.append("Or remove it with: cert clear")
        } else if looksLikeSignatureError(error) {
            if ZSigner.shared.hasIdentity() {
                lines.append("iOS refused the code signature on the dylib.")
                lines.append("KTerm signed the copy with your imported certificate, but iOS still refused it.")
                lines.append("Signing may not have completed, or the certificate does not match this install of KTerm.")
                lines.append("Import the certificate again: cert clear, then cert import <file.p12> <password>.")
            } else {
                lines.append("What this means: iOS refused the code signature on the dylib.")
                lines.append("An unsigned or ad-hoc signed dylib will not load, even with JIT or a debugger on.")
                lines.append("The file must be signed with the Apple ID certificate that SideStore used to sign KTerm.")
                lines.append("")
                lines.append("KTerm does not have your signing certificate yet.")
                lines.append("Do this:")
                lines.append("  1. Get the .p12 file and password for that certificate. On a Mac, export it from")
                lines.append("     Keychain Access (My Certificates). Or use the .p12 you gave SideStore.")
                lines.append("     SideStore keeps its own copy in its app data. KTerm cannot read it.")
                lines.append("  2. Copy the .p12 into Documents: Files app > On My iPhone > KTerm.")
                lines.append("  3. Type: cert import <file.p12> <password>")
                lines.append("  4. Run the dylib again. KTerm signs a copy on this phone and loads it.")
            }
        } else {
            lines.append("Check that the file is an arm64 iOS dylib built for this phone.")
            lines.append("A dylib built for a Mac, the simulator, or another CPU cannot load.")
            lines.append("If the file name is wrong, type ls to see the files in Documents.")
        }

        lines.append("")
        lines.append(describeFlags(flags))
        return lines.joined(separator: "\n")
    }

    // MARK: - Output

    private func emit(_ text: String) {
        if Thread.isMainThread {
            onAppend?(text)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.onAppend?(text)
            }
        }
    }

    private func emitLine(_ text: String) {
        emit(text + "\n")
    }

    // Background threads can call this; it hops to the main thread.
    private func appendOutput(_ text: String) {
        emit(text)
    }

    private func appendLine(_ text: String) {
        emit(text + "\n")
    }

    private func outputClear() {
        if Thread.isMainThread {
            onClear?()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.onClear?()
            }
        }
    }
}

private func makePipe() -> (read: Int32, write: Int32)? {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    return (read: fds[0], write: fds[1])
}
