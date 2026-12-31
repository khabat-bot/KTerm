import Foundation
import Combine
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
    return "JIT/debugger flag (CS_DEBUGGED): \(jit), get-task-allow flag: \(gta)"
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

final class ConsoleModel: ObservableObject {
    @Published var output: String = ""
    @Published var input: String = ""
    @Published var isRunning: Bool = false
    @Published var statusText: String = ""

    private var session: Session?

    init() {
        let flags = refreshStatus()
        var text = "KTerm 0.1.0\n"
        text += describeFlags(flags) + "\n\n"
        text += "Type help for commands.\n"
        text += "Put compiled arm64 dylibs in Documents (Files app > On My iPhone > KTerm).\n"
        output = text
    }

    func submit(_ rawLine: String) {
        _ = refreshStatus()

        if isRunning {
            guard let current = session else {
                appendLine("[Program is still starting. Try again in a moment.]")
                return
            }
            if rawLine == ":eof" {
                current.closeStdinIfNeeded()
                appendLine("[stdin closed]")
                return
            }
            appendLine("> " + rawLine)
            current.writeStdin(rawLine + "\n")
            return
        }

        appendLine("$ " + rawLine)
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let command = parts[0].lowercased()
        let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""

        switch command {
        case "help":
            appendLine(helpText())
        case "clear":
            output = ""
        case "ls":
            appendLine(listDocuments())
        case "run":
            if argument.isEmpty {
                appendLine("Usage: run <name>   (for example: run hello.dylib)")
            } else {
                startRun(name: argument)
            }
        default:
            appendLine("Unknown command: \(command). Type help for the command list.")
        }
    }

    // MARK: - Commands

    @discardableResult
    private func refreshStatus() -> RuntimeFlags {
        let flags = readRuntimeFlags()
        let jit = flags.debugged ? "on" : "off"
        let gta = flags.getTaskAllow ? "on" : "off"
        statusText = "JIT/debugger: \(jit) · get-task-allow: \(gta)"
        return flags
    }

    private func helpText() -> String {
        let flags = refreshStatus()
        return """
        Commands:
          help          show this list
          clear         clear the screen
          ls            list files in Documents
          run <name>    load Documents/<name> (adds .dylib if missing) and run \(entrySymbolName)

        While a program runs, each line you send goes to its stdin. Type :eof to close stdin.
        The dylib must be arm64 iOS code and export the symbol \(entrySymbolName).
        stdout and stderr are captured live. The exit code is shown when it ends.

        \(describeFlags(flags))
        """
    }

    private func listDocuments() -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: docs,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        if urls.isEmpty {
            return "Documents is empty.\nPut a compiled arm64 dylib here through the Files app: On My iPhone > KTerm."
        }

        var lines = ["Documents:"]
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let mark = name.hasSuffix(".dylib") ? "  [dylib]" : ""
            lines.append("  \(name)  (\(size) bytes)\(mark)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Run

    private func startRun(name: String) {
        let fileName = name.hasSuffix(".dylib") ? name : name + ".dylib"
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(fileName)

        guard FileManager.default.fileExists(atPath: url.path) else {
            appendLine("File not found: \(fileName) in Documents.")
            appendLine("Put it in the Files app under On My iPhone > KTerm, or type ls to see the files there.")
            return
        }

        isRunning = true
        session = nil
        let path = url.path

        Thread.detachNewThread { [weak self] in
            self?.runOnBackground(path: path, fileName: fileName)
        }
    }

    private func runOnBackground(path: String, fileName: String) {
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let message = dlerrorText()
            DispatchQueue.main.async {
                self.appendLine(self.dlopenFailureMessage(fileName: fileName, error: message))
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
        _ = refreshStatus()
    }

    private func dlerrorText() -> String {
        if let raw = dlerror() {
            return String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "unknown error"
    }

    private func dlopenFailureMessage(fileName: String, error: String) -> String {
        let flags = readRuntimeFlags()
        let lower = error.lowercased()
        let looksLikeSignature = lower.contains("signature") || lower.contains("code signature")

        var lines: [String] = []
        lines.append("Could not load \(fileName).")
        lines.append("System error: \(error)")
        lines.append("")

        if looksLikeSignature {
            lines.append("What this means: iOS refused the dylib because it is unsigned, ad-hoc signed, or signed with a different identity than KTerm.")
            lines.append("KTerm loads the dylib as native arm64 code in its own process. iOS allows that in two ways:")
            lines.append("")
            lines.append("Way 1: Sign the dylib with the same Apple ID certificate that signed KTerm on this phone.")
            lines.append("  On a Mac: codesign --force --sign \"Apple Development: your@email\" \(fileName)")
            lines.append("  Then copy it to Documents again and run it. This works without JIT.")
            lines.append("")
            lines.append("Way 2: Launch KTerm with JIT enabled.")
            lines.append("  Use StikDebug with the universal script, or launch KTerm from LiveContainer with JIT on.")
            lines.append("  Then run the dylib again. The same unsigned or ad-hoc dylib can load.")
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

    private func appendLine(_ text: String) {
        appendOutput(text + "\n")
    }

    private func appendOutput(_ text: String) {
        output += text
        if output.count > 300_000 {
            output = String(output.suffix(200_000))
        }
    }
}

private func makePipe() -> (read: Int32, write: Int32)? {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    return (read: fds[0], write: fds[1])
}
