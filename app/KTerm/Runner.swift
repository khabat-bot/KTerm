import Foundation
import Darwin
import MachO

enum TerminalOutputStyle {
    case normal
    case error
    case promptEcho
}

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

@_silgen_name("kterm_interrupt_program")
private func kterm_interrupt_program()

@_silgen_name("kterm_clear_pending_interrupt")
private func kterm_clear_pending_interrupt()

@_silgen_name("kterm_open_output_pty")
private func kterm_open_output_pty(
    _ masterOut: UnsafeMutablePointer<Int32>?,
    _ slaveOut: UnsafeMutablePointer<Int32>?,
    _ rows: Int32,
    _ columns: Int32
) -> Int32

@_silgen_name("kterm_set_pty_size")
private func kterm_set_pty_size(_ fd: Int32, _ rows: Int32, _ columns: Int32) -> Int32

@_silgen_name("kterm_program_force_tty")
private func kterm_program_force_tty(_ imageHeader: UnsafeRawPointer?) -> Int32

@_silgen_name("kterm_program_clear_forced_tty")
private func kterm_program_clear_forced_tty()

@_silgen_name("kterm_rebind_program_exit")
@discardableResult
private func kterm_rebind_program_exit(_ imageHeader: UnsafeRawPointer?) -> Int32

enum KTermBuildInfo {
    static var version: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: "KTermBuildVersion") as? String,
           !value.isEmpty {
            return value
        }
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(short) (build \(build))"
    }
}

private let entrySymbolName = "kterm_main"
private let programEntrySymbolName = "main"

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

// Split a byte chunk into text and an incomplete trailing UTF-8 sequence.
private func splitIncompleteUTF8(_ bytes: [UInt8]) -> (text: String, rest: [UInt8]) {
    guard !bytes.isEmpty else { return ("", []) }
    var lead = bytes.count - 1
    while lead >= 0 && (bytes[lead] & 0xC0) == 0x80 {
        lead -= 1
    }
    if lead < 0 {
        if bytes.count < 4 {
            return ("", bytes)
        }
        return (String(decoding: bytes, as: UTF8.self), [])
    }
    let first = bytes[lead]
    let needed: Int
    if first < 0x80 {
        needed = 1
    } else if (first & 0xE0) == 0xC0 {
        needed = 2
    } else if (first & 0xF0) == 0xE0 {
        needed = 3
    } else if (first & 0xF8) == 0xF0 {
        needed = 4
    } else {
        needed = 1
    }
    let available = bytes.count - lead
    if needed > available && available < 4 {
        let prefix = Array(bytes[0..<lead])
        let rest = Array(bytes[lead...])
        return (String(decoding: prefix, as: UTF8.self), rest)
    }
    return (String(decoding: bytes, as: UTF8.self), [])
}

private final class Session {
    private let lock = NSLock()
    private var stdinFd: Int32
    private var stdoutFd: Int32
    let drained = DispatchSemaphore(value: 0)

    private let outputLock = NSLock()
    private var pendingOutputChunks: [String] = []
    private var pendingOutputBytes = 0
    private var outputFlushScheduled = false
    private var outputFlushing = false
    private var outputFloodMode = false
    private var outputTrimmed = false
    private var outputEOF = false
    private var lastOutputFlushNanoseconds: UInt64 = 0
    private var outputHandler: ((String, Bool) -> Void)?
    // Keep the main thread out of runaway output. Rapid flushes are coalesced
    // to about 30 frames per second and big backlogs are trimmed to the newest
    // part, so touches (like Ctrl-C) stay responsive at any output rate.
    private let maxPendingOutputBytes = 256 * 1024
    private let floodFlushThreshold = 8 * 1024
    private let floodPendingOutputBytes = 8 * 1024
    private let floodOutputCharacters = 512
    private let floodFinalOutputCharacters = 4096
    private let outputFlushInterval: TimeInterval = 0.033
    private let outputFlushIntervalNanoseconds: UInt64 = 33_000_000
    private let outputRateWindowNanoseconds: UInt64 = 100_000_000
    private let floodEnterBytes = 64 * 1024
    private let floodExitBytes = 16 * 1024
    private let floodReadDelay: TimeInterval = 0.003

    init(stdinWrite: Int32, stdoutRead: Int32) {
        self.stdinFd = stdinWrite
        self.stdoutFd = stdoutRead
    }

    func updateWindowSize(rows: Int, columns: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard stdoutFd >= 0 else { return }
        _ = kterm_set_pty_size(stdoutFd, Int32(max(1, rows)), Int32(max(1, columns)))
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

    func startReader(onText: @escaping (String, Bool) -> Void) {
        outputLock.lock()
        outputHandler = onText
        outputLock.unlock()
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            var pending: [UInt8] = []
            var windowStart = DispatchTime.now().uptimeNanoseconds
            var windowBytes = 0
            var pacingOutput = false
            while true {
                let count = read(stdoutFd, &buffer, buffer.count)
                if count > 0 {
                    windowBytes += count
                    let now = DispatchTime.now().uptimeNanoseconds
                    let elapsed = now - windowStart
                    if elapsed >= outputRateWindowNanoseconds {
                        if pacingOutput {
                            if windowBytes < floodExitBytes {
                                pacingOutput = false
                            }
                        } else if windowBytes >= floodEnterBytes {
                            pacingOutput = true
                        }
                        setOutputFloodMode(pacingOutput)
                        windowStart = now
                        windowBytes = 0
                    }
                    pending.append(contentsOf: buffer[0..<count])
                    let split = splitIncompleteUTF8(pending)
                    pending = split.rest
                    if !split.text.isEmpty {
                        enqueueOutput(split.text)
                    }
                    if pacingOutput {
                        // Let the pipe fill so a runaway program blocks in
                        // write() instead of spinning and competing with the UI.
                        Thread.sleep(forTimeInterval: floodReadDelay)
                    }
                } else if count < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            if !pending.isEmpty {
                let text = String(decoding: pending, as: UTF8.self)
                if !text.isEmpty {
                    enqueueOutput(text)
                }
            }
            flushPendingOutputBeforeDrain()
            lock.lock()
            if stdoutFd >= 0 {
                close(stdoutFd)
                stdoutFd = -1
            }
            lock.unlock()
            drained.signal()
        }
    }

    private func setOutputFloodMode(_ active: Bool) {
        outputLock.lock()
        outputFloodMode = active
        if active {
            trimPendingOutputLocked(limit: floodPendingOutputBytes)
        }
        outputLock.unlock()
    }

    private func trimPendingOutputLocked(limit: Int) {
        while pendingOutputBytes > limit && pendingOutputChunks.count > 1 {
            let removed = pendingOutputChunks.removeFirst()
            pendingOutputBytes -= removed.utf8.count
            outputTrimmed = true
        }
    }

    private func enqueueOutput(_ text: String) {
        guard !text.isEmpty else { return }
        let bytes = text.utf8.count
        var shouldSchedule = false
        var flushDelay: TimeInterval = 0
        outputLock.lock()
        pendingOutputChunks.append(text)
        pendingOutputBytes += bytes
        if pendingOutputBytes > maxPendingOutputBytes {
            outputTrimmed = true
            outputFloodMode = true
        }
        let limit = outputFloodMode ? floodPendingOutputBytes : maxPendingOutputBytes
        trimPendingOutputLocked(limit: limit)
        if !outputFlushScheduled && !outputFlushing {
            outputFlushScheduled = true
            shouldSchedule = true
            let now = DispatchTime.now().uptimeNanoseconds
            if lastOutputFlushNanoseconds > 0 && now > lastOutputFlushNanoseconds {
                let elapsed = now - lastOutputFlushNanoseconds
                if elapsed < outputFlushIntervalNanoseconds {
                    flushDelay = Double(outputFlushIntervalNanoseconds - elapsed) / 1_000_000_000.0
                }
            }
        }
        outputLock.unlock()
        if shouldSchedule {
            if flushDelay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + flushDelay) { [weak self] in
                    self?.flushOutput(immediate: false)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.flushOutput(immediate: false)
                }
            }
        }
    }

    private func flushPendingOutputBeforeDrain() {
        outputLock.lock()
        outputEOF = true
        let hasPending = !pendingOutputChunks.isEmpty
        outputLock.unlock()
        guard hasPending else { return }
        DispatchQueue.main.async { [weak self] in
            self?.flushOutput(immediate: true)
        }
    }

    private func flushOutput(immediate: Bool) {
        outputLock.lock()
        if outputFlushing {
            outputLock.unlock()
            return
        }
        outputFlushing = true
        outputFlushScheduled = false
        let eof = outputEOF
        let flood = outputFloodMode || outputTrimmed || pendingOutputBytes > floodFlushThreshold
        if flood {
            outputFloodMode = true
        }
        outputTrimmed = false
        var text = pendingOutputChunks.joined()
        pendingOutputChunks.removeAll(keepingCapacity: true)
        pendingOutputBytes = 0
        if flood && !text.isEmpty {
            let keep = (immediate || eof) ? floodFinalOutputCharacters : floodOutputCharacters
            text = String(text.suffix(keep))
        }
        let handler = outputHandler
        let didFlush = !text.isEmpty
        outputLock.unlock()

        if didFlush {
            handler?(text, flood)
        }

        outputLock.lock()
        outputFlushing = false
        if didFlush {
            lastOutputFlushNanoseconds = DispatchTime.now().uptimeNanoseconds
        }
        let hasMore = !pendingOutputChunks.isEmpty
        let eofNow = outputEOF
        if hasMore && !outputFlushScheduled {
            outputFlushScheduled = true
            let delay = !immediate && !eofNow ? outputFlushInterval : 0
            outputLock.unlock()
            if delay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.flushOutput(immediate: false)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.flushOutput(immediate: false)
                }
            }
        } else {
            outputLock.unlock()
        }
    }
}

private final class StopFlag {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

private enum ConnectResult {
    case success(milliseconds: Double)
    case failed(milliseconds: Double, message: String)
    case cancelled
}

private func monotonicMilliseconds() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
}

private func formatMilliseconds(_ value: Double) -> String {
    String(format: "%.1f", value)
}

private func networkErrorText(_ code: Int32) -> String {
    if let text = strerror(code) {
        return String(cString: text)
    }
    return "error \(code)"
}

private func gaiErrorText(_ code: Int32) -> String {
    if let text = gai_strerror(code) {
        return String(cString: text)
    }
    return "error \(code)"
}

private func resolveHostAddresses(_ host: String) -> (addresses: [String], error: String?) {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = SOCK_STREAM
    var result: UnsafeMutablePointer<addrinfo>?
    let status = getaddrinfo(host, nil, &hints, &result)
    guard status == 0, let head = result else {
        return ([], gaiErrorText(status))
    }
    defer { freeaddrinfo(head) }

    var ipv4: [String] = []
    var ipv6: [String] = []
    var cursor: UnsafeMutablePointer<addrinfo>? = head
    while let info = cursor {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let code = getnameinfo(
            info.pointee.ai_addr,
            info.pointee.ai_addrlen,
            &buffer,
            socklen_t(buffer.count),
            nil,
            0,
            NI_NUMERICHOST
        )
        if code == 0 {
            let address = String(cString: buffer)
            if info.pointee.ai_family == AF_INET {
                if !ipv4.contains(address) { ipv4.append(address) }
            } else if info.pointee.ai_family == AF_INET6 {
                if !ipv6.contains(address) { ipv6.append(address) }
            }
        }
        cursor = info.pointee.ai_next
    }
    if ipv4.isEmpty && ipv6.isEmpty {
        return ([], "no IP address found")
    }
    return (ipv4 + ipv6, nil)
}

private func connectOnce(
    info: UnsafeMutablePointer<addrinfo>,
    timeoutMilliseconds: Int,
    stop: StopFlag
) -> ConnectResult {
    let start = monotonicMilliseconds()
    let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
    guard fd >= 0 else {
        return .failed(milliseconds: 0, message: networkErrorText(errno))
    }
    defer { close(fd) }

    let currentFlags = fcntl(fd, F_GETFL, 0)
    guard currentFlags >= 0 else {
        return .failed(milliseconds: monotonicMilliseconds() - start, message: networkErrorText(errno))
    }
    guard fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK) >= 0 else {
        return .failed(milliseconds: monotonicMilliseconds() - start, message: networkErrorText(errno))
    }

    let result = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
    if result == 0 {
        return .success(milliseconds: monotonicMilliseconds() - start)
    }
    let connectError = errno
    if connectError != EINPROGRESS {
        return .failed(milliseconds: monotonicMilliseconds() - start, message: networkErrorText(connectError))
    }

    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    var remaining = timeoutMilliseconds
    while remaining > 0 {
        if stop.isStopped {
            return .cancelled
        }
        let slice = min(remaining, 100)
        let pollResult = poll(&descriptor, 1, Int32(slice))
        if pollResult > 0 {
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) != 0 {
                return .failed(milliseconds: monotonicMilliseconds() - start, message: networkErrorText(errno))
            }
            if socketError == 0 {
                return .success(milliseconds: monotonicMilliseconds() - start)
            }
            return .failed(milliseconds: monotonicMilliseconds() - start, message: networkErrorText(socketError))
        } else if pollResult == 0 {
            remaining -= slice
        } else {
            if errno == EINTR {
                continue
            }
            return .failed(milliseconds: monotonicMilliseconds() - start, message: networkErrorText(errno))
        }
    }
    return .failed(milliseconds: monotonicMilliseconds() - start, message: "timed out")
}

private func attemptConnect(
    addresses: UnsafeMutablePointer<addrinfo>,
    timeoutMilliseconds: Int,
    stop: StopFlag
) -> ConnectResult {
    var cursor: UnsafeMutablePointer<addrinfo>? = addresses
    var lastMilliseconds = 0.0
    var lastMessage = "connection failed"
    while let info = cursor {
        if stop.isStopped {
            return .cancelled
        }
        let result = connectOnce(info: info, timeoutMilliseconds: timeoutMilliseconds, stop: stop)
        switch result {
        case .success(let milliseconds):
            return .success(milliseconds: milliseconds)
        case .failed(let milliseconds, let message):
            lastMilliseconds = milliseconds
            lastMessage = message
        case .cancelled:
            return .cancelled
        }
        cursor = info.pointee.ai_next
    }
    return .failed(milliseconds: lastMilliseconds, message: lastMessage)
}

private func sleepWhileNotStopped(seconds: Double, stop: StopFlag) {
    let end = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000.0)
    while !stop.isStopped {
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= end {
            break
        }
        let remainingMilliseconds = Double(end - now) / 1_000_000.0
        Thread.sleep(forTimeInterval: min(remainingMilliseconds, 100.0) / 1000.0)
    }
}

enum TerminalArrowDirection {
    case up
    case down
    case left
    case right
}

// Saves the variables a program changes and puts them back afterwards.
private final class EnvironmentGuard {
    private var saved: [String: String] = [:]
    private var wasAbsent = Set<String>()
    private var touched = Set<String>()

    private func remember(_ key: String) {
        guard touched.insert(key).inserted else { return }
        if let value = getenv(key) {
            saved[key] = String(cString: value)
        } else {
            wasAbsent.insert(key)
        }
    }

    func set(_ key: String, _ value: String) {
        remember(key)
        value.withCString { _ = setenv(key, $0, 1) }
    }

    func remove(_ key: String) {
        remember(key)
        unsetenv(key)
    }

    func restore() {
        if Thread.isMainThread {
            restoreNow()
        } else {
            DispatchQueue.main.sync { [self] in
                restoreNow()
            }
        }
    }

    private func restoreNow() {
        for (key, value) in saved {
            value.withCString { _ = setenv(key, $0, 1) }
        }
        for key in wasAbsent {
            unsetenv(key)
        }
        saved.removeAll()
        wasAbsent.removeAll()
        touched.removeAll()
    }
}

final class ConsoleModel {
    var onAppend: ((String, TerminalOutputStyle, Bool) -> Void)?
    var onClear: (() -> Void)?
    var onRunningChange: ((Bool) -> Void)?
    var onPromptChange: (() -> Void)?
    var onInteractiveChange: ((Bool) -> Void)?
    var onScreenUpdate: ((TerminalEmulator) -> Void)?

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
    private let terminalSizeLock = NSLock()
    private var terminalColumns = 0
    private var terminalRows = 0
    private var pingStop: StopFlag?
    private var ccStop: StopFlag?
    private var runStarting = false
    private var lookupGeneration = 0
    private var lookupActive = false
    private var kmBusy = false
    private var ipaBusy = false
    private var interactiveEmulator: TerminalEmulator?
    private var interactiveProgramActive = false
    private var pendingScreenRender = false

    var promptText: String {
        if ccStop != nil { return "cc> " }
        if pingStop != nil { return "ping> " }
        return isRunning ? "> " : "user@kterm:\(shell.folderName)$ "
    }

    var placeholderText: String {
        if ccStop != nil { return "compiling... press Ctrl-C to stop" }
        if pingStop != nil { return "type stop to stop ping" }
        return isRunning ? "input for program" : "type a command"
    }

    var isBusy: Bool {
        isRunning || pingStop != nil || ccStop != nil || kmBusy || ipaBusy
    }

    var isProgramRunning: Bool {
        isRunning && pingStop == nil && session != nil
    }

    var isInteractiveProgramRunning: Bool {
        isRunning && interactiveProgramActive
    }

    func setTerminalSize(columns: Int, rows: Int) {
        let clampedColumns = max(1, columns)
        let clampedRows = max(1, rows)
        terminalSizeLock.lock()
        terminalColumns = clampedColumns
        terminalRows = clampedRows
        let activeSession = session
        terminalSizeLock.unlock()
        activeSession?.updateWindowSize(rows: clampedRows, columns: clampedColumns)
        if let emulator = interactiveEmulator {
            emulator.resize(rows: clampedRows, columns: clampedColumns)
            scheduleInteractiveRender()
        }
    }

    private func currentTerminalSize() -> (columns: Int, rows: Int) {
        terminalSizeLock.lock()
        defer { terminalSizeLock.unlock() }
        return (max(1, terminalColumns), max(1, terminalRows))
    }

    func start() {
        let flags = readRuntimeFlags()
        var text = "KTerm \(KTermBuildInfo.version)\n"
        text += describeFlags(flags) + "\n\n"
        text += "Type help for commands. The current folder is Documents.\n"
        text += "Put arm64 programs in Documents/bin, or compile C with cc (Files app > On My iPhone > KTerm).\n\n"
        emit(text)
        onPromptChange?()
    }

    // Runs output through a screen buffer once a program emits escape
    // sequences. When it enters the alternate screen (vim, nano), the view
    // switches to the screen buffer and starts forwarding raw keys.
    private func handleProgramOutput(_ text: String, flood: Bool = false) {
        if let emulator = interactiveEmulator {
            emulator.feed(text)
            if let response = emulator.takeResponses() {
                session?.writeStdin(response)
            }
            if interactiveProgramActive {
                scheduleInteractiveRender()
                return
            }
            if emulator.usingAlternateScreen {
                interactiveProgramActive = true
                onInteractiveChange?(true)
                scheduleInteractiveRender()
                return
            }
            appendOutput(text, flood: flood)
            return
        }
        if text.contains("\u{1b}") {
            let size = currentTerminalSize()
            let emulator = TerminalEmulator(rows: size.rows, columns: size.columns)
            interactiveEmulator = emulator
            emulator.feed(text)
            if let response = emulator.takeResponses() {
                session?.writeStdin(response)
            }
            if emulator.usingAlternateScreen {
                interactiveProgramActive = true
                onInteractiveChange?(true)
                scheduleInteractiveRender()
                return
            }
            appendOutput(text, flood: flood)
            return
        }
        appendOutput(text, flood: flood)
    }

    private func scheduleInteractiveRender() {
        guard !pendingScreenRender else { return }
        pendingScreenRender = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pendingScreenRender = false
            if let emulator = self.interactiveEmulator {
                self.onScreenUpdate?(emulator)
            }
        }
    }

    private func endInteractiveMode() {
        let wasInteractive = interactiveProgramActive
        interactiveProgramActive = false
        interactiveEmulator = nil
        if wasInteractive {
            onInteractiveChange?(false)
        }
    }

    func submit(_ rawLine: String) {
        if rawLine.contains("\u{3}") {
            interrupt()
            return
        }
        if ccStop != nil {
            emitLine("[cc is compiling. Wait, or press Ctrl-C to stop.]")
            return
        }
        if kmBusy {
            emitLine("[km is running. Wait for it to finish.]")
            return
        }
        if ipaBusy {
            emitLine("[An app is still preparing. Wait for it to finish.]")
            return
        }
        if pingStop != nil {
            handlePingInput(rawLine)
            return
        }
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
            emitLine(promptText + rawLine, style: .promptEcho)
            current.writeStdin(rawLine + "\n")
            return
        }

        emitLine(promptText + rawLine, style: .promptEcho)
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let tokens: [Shell.Token]
        do {
            tokens = try Shell.tokenize(trimmed)
        } catch let error as ShellError {
            emitErrorLine(error.message)
            return
        } catch {
            emitErrorLine("Could not read the command.")
            return
        }
        guard let firstToken = tokens.first else { return }
        guard case .word(let commandWord) = firstToken else {
            emitErrorLine("Missing command. Type help for the command list.")
            return
        }
        let command = commandWord.lowercased()
        let rest = Array(tokens.dropFirst())

        // A real executable in Documents/bin takes priority over a built-in or
        // KTerm's own stand-in command with the same name.
        if !commandWord.contains("/"), let programURL = shell.executableURL(forCommand: commandWord) {
            var arguments: [String] = []
            var hasPipe = false
            var hasRedirect = false
            for token in rest {
                switch token {
                case .word(let word):
                    if word.hasPrefix("\u{1F}KTERM_PIPE") {
                        hasPipe = true
                    } else {
                        arguments.append(word)
                    }
                case .redirect(_):
                    hasRedirect = true
                }
            }
            if hasPipe {
                emitErrorLine("\(commandWord): pipes work only between KTerm built-ins.")
                return
            }
            if hasRedirect {
                emitErrorLine("\(commandWord): redirect (>) is not supported here.")
                return
            }
            startProgram(url: programURL, argv: [commandWord] + arguments)
            return
        }

        switch command {
        case "help":
            emitLine(helpText())
        case "clear":
            outputClear()
        case "run":
            runCommand(tokens: rest)
        case "probe":
            probeCommand(tokens: rest)
        case "km":
            kmCommand(tokens: rest)
        case "edit", "nano":
            editCommand(tokens: rest)
        case "curl", "wget":
            curlCommand(name: command, tokens: rest)
        case "cc":
            ccCommand(tokens: rest)
        case "cert":
            handleCert(tokens: rest)
        case "ping":
            pingCommand(tokens: rest)
        case "nslookup", "host":
            lookupCommand(name: command, tokens: rest)
        default:
            if shell.isBuiltinCommand(command) {
                let result = shell.runBuiltinResult(command: command, tokens: rest)
                emit(result.output, style: result.isError ? .error : .normal)
            } else if let ipaURL = shell.ipaURL(forCommand: commandWord) {
                for token in rest {
                    if case .redirect(_) = token {
                        emitErrorLine("\(commandWord): redirect (>) is not supported here.")
                        return
                    }
                }
                startIpa(url: ipaURL)
            } else if let programURL = shell.executableURL(forCommand: commandWord) {
                var arguments: [String] = []
                for token in rest {
                    switch token {
                    case .word(let word):
                        arguments.append(word)
                    case .redirect(_):
                        emitErrorLine("\(commandWord): redirect (>) is not supported here.")
                        return
                    }
                }
                startProgram(url: programURL, argv: [commandWord] + arguments)
            } else {
                emitErrorLine("not found")
            }
        }
    }

    // MARK: - Terminal control

    func sendEscape() {
        guard isProgramRunning, let current = session else { return }
        current.writeStdin("\u{1b}")
    }

    func sendControlByte(_ byte: UInt8) {
        guard isProgramRunning, let current = session else { return }
        current.writeStdin(String(decoding: [byte], as: UTF8.self))
    }

    func sendText(_ text: String) {
        guard isProgramRunning, let current = session else { return }
        current.writeStdin(text)
    }

    func sendReturn() {
        guard isProgramRunning, let current = session else { return }
        current.writeStdin("\r")
    }

    func sendBackspace() {
        guard isProgramRunning, let current = session else { return }
        current.writeStdin("\u{7f}")
    }

    func sendTabKey() {
        guard isProgramRunning, let current = session else { return }
        current.writeStdin("\t")
    }

    func sendArrowKey(_ direction: TerminalArrowDirection) {
        guard isProgramRunning, let current = session else { return }
        let letter: String
        switch direction {
        case .up: letter = "A"
        case .down: letter = "B"
        case .right: letter = "C"
        case .left: letter = "D"
        }
        let prefix = interactiveEmulator?.applicationCursorKeys == true ? "\u{1b}O" : "\u{1b}["
        current.writeStdin(prefix + letter)
    }

    func showSystemLine(_ text: String) {
        emitLine(text)
    }

    func interrupt() {
        if let stop = ccStop {
            if !stop.isStopped {
                stop.stop()
                emitLine("^C")
                emitLine("[Stopping cc...]")
            }
            return
        }
        if pingStop != nil {
            emitLine("^C")
            stopPing()
            return
        }
        if isRunning {
            if session != nil || runStarting {
                emitLine("^C")
                kterm_interrupt_program()
                return
            }
            emitLine("^C")
            emitLine("[This step cannot stop now. Wait for it to finish.]")
            return
        }
        if lookupActive {
            lookupGeneration += 1
            lookupActive = false
            emitLine("^C")
            emitLine("[Stopped lookup.]")
            return
        }
        emitLine("^C")
    }

    func commandCompletions(for prefix: String) -> [String] {
        let typed = prefix.lowercased()
        var names = Set(shell.commandCompletionNames())
        let bin = shell.documentsURL.appendingPathComponent("bin", isDirectory: true)
        let fm = FileManager.default
        if let urls = try? fm.contentsOfDirectory(
            at: bin,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) {
            for url in urls {
                let name = url.lastPathComponent
                if name.hasPrefix(".") && !typed.hasPrefix(".") {
                    continue
                }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    continue
                }
                names.insert(name)
            }
        }
        return names.filter { $0.lowercased().hasPrefix(typed) }.sorted()
    }

    func completionCandidates(for prefix: String) -> [String] {
        let fm = FileManager.default
        let docs = shell.documentsURL
        var directory = shell.currentDirectory
        var namePrefix = prefix
        var directoryPrefix = ""
        if prefix == "~" {
            directory = docs
            namePrefix = ""
            directoryPrefix = "~/"
        } else if let slash = prefix.lastIndex(of: "/") {
            let dirPart = String(prefix[..<slash])
            namePrefix = String(prefix[prefix.index(after: slash)...])
            directoryPrefix = dirPart + "/"
            if dirPart.isEmpty || dirPart == "~" {
                directory = docs
            } else if dirPart.hasPrefix("~/") {
                let rest = String(dirPart.dropFirst(2))
                directory = docs.appendingPathComponent(rest).standardizedFileURL
            } else if dirPart.hasPrefix("/") {
                let docsPath = docs.path
                let standard = URL(fileURLWithPath: dirPart).standardizedFileURL.path
                if standard == docsPath {
                    directory = docs
                } else if standard.hasPrefix(docsPath + "/") {
                    directory = URL(fileURLWithPath: standard)
                } else if dirPart.hasPrefix(docsPath) {
                    return []
                } else {
                    let relative = String(dirPart.drop(while: { $0 == "/" }))
                    directory = docs.appendingPathComponent(relative).standardizedFileURL
                }
            } else {
                directory = completionDirectory(relativeTo: shell.currentDirectory, appending: dirPart, documents: docs)
            }
            let docsPath = docs.path
            guard directory.path == docsPath || directory.path.hasPrefix(docsPath + "/") else { return [] }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else { return [] }
        }
        let urls = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )) ?? []
        var results: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            if !namePrefix.hasPrefix(".") && name.hasPrefix(".") {
                continue
            }
            if name.lowercased().hasPrefix(namePrefix.lowercased()) {
                var isDir: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &isDir)
                let suffix = isDir.boolValue ? "/" : ""
                results.append(directoryPrefix + name + suffix)
            }
        }
        return results.sorted()
    }

    private func completionDirectory(relativeTo base: URL, appending relative: String, documents: URL) -> URL {
        let docsPath = documents.path
        var stack: [String] = []
        if base.path.hasPrefix(docsPath + "/") {
            stack = base.path.dropFirst(docsPath.count + 1)
                .split(separator: "/")
                .map(String.init)
        }
        for component in relative.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            stack.append(String(component))
        }
        var url = documents
        for component in stack {
            url.appendPathComponent(component)
        }
        return url.standardizedFileURL
    }

    // MARK: - Commands

    private func helpText() -> String {
        let flags = readRuntimeFlags()
        let signer = ZSigner.shared
        let certLine: String
        if !signer.hasIdentity() {
            certLine = "No signing certificate is imported. Type cert to see how to add one."
        } else if let problem = signer.identityProblem() {
            certLine = "Your imported signing certificate does not work for this install: \(problem) Type cert for details, or cert clear and cert import <file.p12> <password> with the certificate SideStore used to sign this install."
        } else {
            certLine = "Your signing certificate is imported. KTerm signs programs and dylibs on this phone before it loads them."
        }
        return """
        Commands:
          help          show this list
          clear         clear the screen
          pwd           show the current folder path
          cd [folder]   go to a folder (use .. for parent; no name goes to Documents)
          ls [-a] [folder]
                        list files (folders end with /; -a shows hidden files)
          cat [file]... print file contents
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
          head [-n N] [file]
                        print the first N lines (default 10)
          tail [-n N] [file]
                        print the last N lines (default 10)
          wc [-l] [-w] [-c] [file]
                        count lines, words, and bytes (no options: all three)
          grep [-i] [-n] [-v] <text> [file]
                        search fixed text; -i ignores case, -n shows line numbers,
                        -v shows lines that do not match
          find <folder> -name <pattern>
                        find files by name; * and ? work in the pattern
          du [-h] [folder]
                        show the size of a folder (default: current folder)
          df            show free space in Documents
          date          show the current date and time
          uname [-a]    show system information
          whoami        show the current user name
          env           show environment variables
          which <command>...
                        say if a command is a built-in
          history       show the command history
          edit <file>   open the built-in text editor (nano <file> also works)
                        Save: Save key or Ctrl-S. Quit: Ctrl-X or Esc.
                        A real nano or vim from km runs instead when installed.
          curl <url> [-o <name>]
          wget <url> [-o <name>]
                        download an https file into the current folder;
                        -O or no -o uses the last part of the URL; --help shows usage
          ping <host> [port]
                        TCP connection check (not ICMP); 4 tries on port 443 or [port]
          nslookup <host>
                        look up the IP address of a host name
          host <host>   same as nslookup
          ./name [args] run a program file in the current folder
          <name> [args] run a program from Documents/bin when a file with that name exists;
                        it takes priority over the built-in command with the same name
          ./game.ipa    run an .ipa app from the current folder
          game.ipa      run Documents/Apps/game.ipa (game also works)
          km <command>  package manager: update, search, info, add, del, list, repo
                        km add installs a package and its dependencies into
                        Documents/bin and Documents/lib so the bare name runs
          run <name>    load <current folder>/<name>.dylib and call \(entrySymbolName)
          probe         copy the bundled clang-built probe dylib here and run it with the same signer
          cc <file.c> [-o name]
                        compile a C file to a program in the current folder with the built-in
                        tcc compiler (default name: source name without .c), without running it.
                        Run it with ./name. Plain int main(int argc, char **argv) works.
          cert          show the signing certificate status
          cert import <file.p12> [password]
                        import your Apple ID certificate into KTerm
          cert clear    remove the imported certificate

        Files stay inside Documents. Put quotes around names with spaces,
        for example: cat "my file.txt"

        Pipes and redirects work between KTerm built-ins only:
          ls | grep txt
          cat file.txt | head -n 5
          echo hello > out.txt
          echo more >> out.txt
        They do not work inside a compiled program's output. cc, run, cert, ping,
        km, nslookup, host, help, clear, edit, curl, and wget cannot be used in a pipe.

        While ping runs, type stop or press Ctrl-C to stop it.
        ping uses a TCP connection check, not ICMP, because a normal iOS app
        cannot send ICMP packets.

        For cc, the C file must be inside Documents and define:
          int main(int argc, char **argv)
        The app has bundled tcc headers in tcc/include, including stdio.h,
        string.h, stdlib.h, math.h, and sys/stat.h.

        While a program runs, each line you send goes to its stdin. Type :eof to close stdin.
        Prebuilt arm64 iOS programs are loaded as a dylib and entered at LC_MAIN.
        Legacy dylibs for run must export \(entrySymbolName).
        stdout and stderr are captured live. The exit code is shown when it ends.

        \(certLine)

        \(describeFlags(flags))
        """
    }

    private func startIpa(url: URL) {
        if IpaLauncher.shared.isActive {
            emitErrorLine("An app is already running.")
            return
        }
        ipaBusy = true
        onPromptChange?()
        let docs = shell.documentsURL
        let name = url.lastPathComponent
        emitLine("[Preparing \(name)...]")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let prepared = try IpaLauncher.prepare(ipaURL: url, documentsURL: docs) { line in
                    self?.emit(line + "\n")
                }
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.ipaBusy = false
                    self.onPromptChange?()
                    do {
                        try IpaLauncher.shared.launch(prepared: prepared) { [weak self] in
                            self?.emitLine("[App closed]")
                        }
                    } catch {
                        self.emitErrorLine("\(name): \(error.localizedDescription)")
                    }
                }
            } catch {
                let message = "\(name): \(error.localizedDescription)"
                DispatchQueue.main.async {
                    self?.ipaBusy = false
                    self?.onPromptChange?()
                    self?.emitErrorLine(message)
                }
            }
        }
    }

    private func kmCommand(tokens: [Shell.Token]) {
        var words: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                words.append(word)
            case .redirect(_):
                emitLine("km: redirect (>) is not supported here.")
                return
            }
        }
        kmBusy = true
        onPromptChange?()
        let docs = shell.documentsURL
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            Km.execute(
                arguments: words,
                documentsURL: docs,
                emit: { [weak self] line, isError in
                    self?.emit(line + "\n", style: isError ? .error : .normal)
                },
                signLibrary: { data, fileName in
                    let signer = ZSigner.shared
                    guard signer.hasIdentity() else { return data }
                    return try signer.signData(
                        data,
                        fileName: fileName,
                        identifier: Bundle.main.bundleIdentifier ?? "com.khabat.kterm"
                    )
                }
            )
            DispatchQueue.main.async {
                self?.kmBusy = false
                self?.onPromptChange?()
            }
        }
    }

    private func runCommand(tokens: [Shell.Token]) {
        var names: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                names.append(word)
            case .redirect(_):
                emitErrorLine("run: redirect (>) is not supported here.")
                return
            }
        }
        if names.count != 1 || names[0].isEmpty {
            emitErrorLine("Usage: run <name>   (for example: run hello.dylib)")
            return
        }
        startRun(name: names[0])
    }

    private func probeCommand(tokens: [Shell.Token]) {
        for token in tokens {
            if case .redirect(_) = token {
                emitLine("probe: redirect (>) is not supported here.")
                return
            }
        }
        if !tokens.isEmpty {
            emitLine("Usage: probe")
            return
        }
        let source = Bundle.main.bundlePath + "/kterm-probe.dylib"
        let fm = FileManager.default
        guard fm.fileExists(atPath: source) else {
            emitLine("probe: the bundled probe dylib is missing from this app build.")
            return
        }
        let destination = shell.currentDirectory.appendingPathComponent("kterm-probe.dylib")
        try? fm.removeItem(at: destination)
        do {
            try fm.copyItem(atPath: source, toPath: destination.path)
        } catch {
            emitLine("probe: could not copy the probe dylib: \(error.localizedDescription)")
            return
        }
        emitLine("[Testing the bundled clang-built probe dylib through the signer...]")
        startRun(name: "kterm-probe.dylib")
    }

    private func editCommand(tokens: [Shell.Token]) {
        var names: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                names.append(word)
            case .redirect(_):
                emitLine("edit: redirect (>) is not supported here.")
                return
            }
        }
        if names.count != 1 || names[0].isEmpty {
            emitLine("Usage: edit <file>   (or nano <file>)")
            return
        }
        let raw = names[0]
        guard let url = resolveCCPath(raw) else {
            emitLine("edit: path is outside Documents: \(raw)")
            return
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            emitLine("edit: not a file: \(raw)")
            return
        }
        let parent = url.deletingLastPathComponent()
        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parent.path, isDirectory: &parentIsDir), parentIsDir.boolValue else {
            emitLine("edit: folder not found: \(parent.lastPathComponent)")
            return
        }
        var initial = ""
        if fm.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                initial = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            } catch {
                emitLine("edit: could not read \(raw): \(error.localizedDescription)")
                return
            }
        }
        EditorViewController.present(fileURL: url, initialText: initial) { [weak self] message in
            if let message = message, !message.isEmpty {
                self?.emitLine(message)
            }
        }
    }

    private func curlCommand(name: String, tokens: [Shell.Token]) {
        if tokens.contains(where: { token in
            if case .word(let word) = token {
                return word.hasPrefix("\u{1F}KTERM_PIPE")
            }
            return false
        }) {
            emitLine("\(name): pipes work only between KTerm built-ins.")
            return
        }
        var args: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                args.append(word)
            case .redirect(_):
                emitLine("\(name): redirect (>) is not supported here.")
                return
            }
        }
        CurlDownloader.shared.run(command: name, arguments: args, directory: shell.currentDirectory) { [weak self] line in
            self?.emitLine(line)
        }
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
            let imported = signer.hasIdentity()
            lines.append("  Imported: \(imported ? "yes" : "no")")
            lines.append("  App provisioning profile (embedded.mobileprovision): \(signer.hasEmbeddedProfile ? "present" : "missing")")
            if imported {
                if let problem = signer.identityProblem() {
                    lines.append("  Works for this install: no")
                    lines.append("  Problem: \(problem)")
                    lines.append("  Fix: cert clear, then cert import <file.p12> <password> with the certificate SideStore used to sign this install.")
                } else {
                    lines.append("  Works for this install: yes")
                }
                lines.append("  Details: \(signer.identityInfo())")
                lines.append("  Bundle id: \(Bundle.main.bundleIdentifier ?? "none")")
            }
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

    // MARK: - Network

    private func handlePingInput(_ rawLine: String) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if rawLine.contains("\u{3}") || trimmed.lowercased() == "stop" {
            stopPing()
        } else {
            emitLine("Ping is running. Type stop or press Ctrl-C to stop ping.")
        }
    }

    private func stopPing() {
        guard let stop = pingStop, !stop.isStopped else { return }
        stop.stop()
        emitLine("[Stopping ping...]")
    }

    private func pingCommand(tokens: [Shell.Token]) {
        var words: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                words.append(word)
            case .redirect(_):
                emitErrorLine("ping: redirect (>) is not supported here.")
                return
            }
        }
        if words.isEmpty || words.count > 2 {
            emitErrorLine("Usage: ping <host> [port]   (port defaults to 443)")
            emitLine("This sends TCP connections, not ICMP.")
            return
        }
        let host = words[0]
        var port = 443
        if words.count == 2 {
            guard let parsed = Int(words[1]), parsed >= 1, parsed <= 65535 else {
                emitErrorLine("ping: bad port: \(words[1]). Use a number from 1 to 65535.")
                return
            }
            port = parsed
        }
        startPing(host: host, port: port)
    }

    private func startPing(host: String, port: Int) {
        if pingStop != nil {
            emitLine("Ping is already running. Type stop or press Ctrl-C to stop it.")
            return
        }
        let stop = StopFlag()
        pingStop = stop
        isRunning = true
        onRunningChange?(true)
        emitLine("TCP ping to \(host) on port \(port) (not ICMP: this app can only open a TCP connection).")
        emitLine("4 tries, 1 second apart. Type stop or press Ctrl-C to stop.")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runPing(host: host, port: port, stop: stop)
        }
    }

    private func runPing(host: String, port: Int, stop: StopFlag) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let addresses = result else {
            emitErrorLine("ping: cannot resolve \(host): \(gaiErrorText(status))")
            finishPing(stop: stop)
            return
        }
        defer { freeaddrinfo(addresses) }

        let tryCount = 4
        let timeoutMilliseconds = 3000
        var sent = 0
        var connected = 0
        var times: [Double] = []

        for attempt in 1...tryCount {
            if stop.isStopped { break }
            let outcome = attemptConnect(addresses: addresses, timeoutMilliseconds: timeoutMilliseconds, stop: stop)
            switch outcome {
            case .cancelled:
                break
            case .success(let milliseconds):
                sent += 1
                connected += 1
                times.append(milliseconds)
                emitLine("try \(attempt): \(host) port \(port) TCP connected in \(formatMilliseconds(milliseconds)) ms")
            case .failed(let milliseconds, let message):
                sent += 1
                emitLine("try \(attempt): \(host) port \(port) TCP failed (\(message)) in \(formatMilliseconds(milliseconds)) ms")
            }
            if stop.isStopped { break }
            if attempt < tryCount {
                sleepWhileNotStopped(seconds: 1.0, stop: stop)
            }
        }

        let lost = sent - connected
        let lossPercent = sent > 0 ? Int((Double(lost) / Double(sent) * 100.0).rounded()) : 0
        emitLine("")
        emitLine("--- \(host) TCP check on port \(port) (not ICMP) ---")
        if sent == 0 {
            emitLine("No tries finished.")
        } else {
            emitLine("\(sent) tries, \(connected) connected, \(lost) failed, \(lossPercent)% loss")
            if !times.isEmpty, let minTime = times.min(), let maxTime = times.max() {
                let average = times.reduce(0.0, +) / Double(times.count)
                emitLine("time: min \(formatMilliseconds(minTime)) ms, avg \(formatMilliseconds(average)) ms, max \(formatMilliseconds(maxTime)) ms")
            }
        }
        if stop.isStopped {
            emitLine("Stopped by user.")
        }
        finishPing(stop: stop)
    }

    private func finishPing(stop: StopFlag) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard self.pingStop === stop else { return }
            self.pingStop = nil
            self.isRunning = false
            self.onRunningChange?(false)
        }
    }

    private func lookupCommand(name: String, tokens: [Shell.Token]) {
        var words: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                words.append(word)
            case .redirect(_):
                emitErrorLine("\(name): redirect (>) is not supported here.")
                return
            }
        }
        guard words.count == 1, !words[0].isEmpty else {
            emitErrorLine("Usage: \(name) <host>")
            return
        }
        let host = words[0]
        lookupGeneration += 1
        let generation = lookupGeneration
        lookupActive = true
        emitLine("[Looking up \(host)...]")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let lookup = resolveHostAddresses(host)
            var output = ""
            let style: TerminalOutputStyle
            if let error = lookup.error {
                output = "\(name): cannot resolve \(host): \(error)\n"
                style = .error
            } else {
                output = "Name: \(host)\n"
                for address in lookup.addresses {
                    output += "Address: \(address)\n"
                }
                style = .normal
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, generation == self.lookupGeneration else { return }
                self.lookupActive = false
                self.emit(output, style: style)
            }
        }
    }

    // MARK: - Compile

    // Resolve a typed path inside Documents (same rules as Shell), without changing Shell.
    private func resolveCCPath(_ raw: String) -> URL? {
        if raw.isEmpty { return nil }
        let docs = shell.documentsURL
        let docsPath = docs.path
        var components: [String] = []
        if raw == "/" || raw == "~" {
            components = []
        } else if raw.hasPrefix("~/") {
            components = String(raw.dropFirst(2)).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        } else if raw.hasPrefix("/") {
            let standardPath = URL(fileURLWithPath: raw).standardizedFileURL.path
            if standardPath == docsPath {
                components = []
            } else if standardPath.hasPrefix(docsPath + "/") {
                components = String(standardPath.dropFirst(docsPath.count + 1)).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            } else if raw.hasPrefix(docsPath) {
                return nil
            } else {
                components = String(raw.drop(while: { $0 == "/" })).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            }
        } else {
            let currentPath = shell.currentDirectory.path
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
        var url = docs
        for component in stack {
            url.appendPathComponent(component)
        }
        url = url.standardizedFileURL
        let docsRealPath = docs.resolvingSymlinksInPath().standardizedFileURL.path
        var checkURL = url
        while checkURL.path != docsPath && checkURL.path.hasPrefix(docsPath + "/") && !FileManager.default.fileExists(atPath: checkURL.path) {
            checkURL.deleteLastPathComponent()
        }
        let realCheck = checkURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard realCheck == docsRealPath || realCheck.hasPrefix(docsRealPath + "/") else { return nil }
        return url
    }

    private func ccCommand(tokens: [Shell.Token]) {
        var words: [String] = []
        for token in tokens {
            switch token {
            case .word(let word):
                words.append(word)
            case .redirect(_):
                emitLine("cc: redirect (>) is not supported here.")
                return
            }
        }

        var sourceName: String?
        var outputName: String?
        var index = 0
        while index < words.count {
            let word = words[index]
            if word == "-o" {
                guard index + 1 < words.count else {
                    emitLine("Usage: cc <file.c> [-o name]")
                    return
                }
                if outputName != nil {
                    emitLine("cc: more than one -o option.")
                    return
                }
                outputName = words[index + 1]
                index += 2
            } else if word.hasPrefix("-") && word.count > 1 {
                emitLine("cc: unknown option: \(word)")
                emitLine("Usage: cc <file.c> [-o name]")
                return
            } else if sourceName == nil {
                sourceName = word
                index += 1
            } else {
                emitLine("cc: only one source file is supported.")
                emitLine("Usage: cc <file.c> [-o name]")
                return
            }
        }

        guard let source = sourceName, !source.isEmpty else {
            emitLine("Usage: cc <file.c> [-o name]")
            return
        }
        guard ccStop == nil else {
            emitLine("cc is already compiling.")
            return
        }
        guard let sourceURL = resolveCCPath(source) else {
            emitLine("cc: path is outside Documents: \(source)")
            return
        }
        let fm = FileManager.default
        var isSourceDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isSourceDir), !isSourceDir.boolValue else {
            emitLine("cc: file not found: \(source)")
            return
        }

        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let chosenName = outputName ?? baseName
        if chosenName.isEmpty || chosenName == "." || chosenName == ".." || chosenName.contains("/") {
            emitLine("cc: output name must be a file name in the current folder, without /: \(chosenName)")
            return
        }
        guard let outputURL = resolveCCPath(chosenName) else {
            emitLine("cc: path is outside Documents: \(chosenName)")
            return
        }
        if outputURL.path == sourceURL.path {
            emitLine("cc: output file must be different from the source file.")
            return
        }
        var isOutputDir: ObjCBool = false
        if fm.fileExists(atPath: outputURL.path, isDirectory: &isOutputDir), isOutputDir.boolValue {
            emitLine("cc: output path is a folder: \(chosenName)")
            return
        }

        let sourcePath = sourceURL.path
        let outputPath = outputURL.path
        let stop = StopFlag()
        ccStop = stop
        onPromptChange?()
        emitLine("cc: compiling \(source) -> \(chosenName)...")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = TccCompiler.compile(sourcePath: sourcePath, outputPath: outputPath)
            DispatchQueue.main.async {
                guard let self = self, self.ccStop === stop else { return }
                self.finishCompile(result: result, outputPath: outputPath, chosenName: chosenName, stopped: stop.isStopped)
            }
        }
    }

    private func finishCompile(result: TccCompiler.Result, outputPath: String, chosenName: String, stopped: Bool) {
        ccStop = nil
        onPromptChange?()
        if stopped {
            if FileManager.default.fileExists(atPath: outputPath) {
                try? FileManager.default.removeItem(atPath: outputPath)
            }
            emitLine("[cc stopped]")
            return
        }
        if !result.message.isEmpty {
            emit(result.message)
            if !result.message.hasSuffix("\n") {
                emit("\n")
            }
        }
        if !result.ok {
            emitLine("cc: compile failed. No program was produced.")
            return
        }
        emitLine("cc: built \(chosenName)")
    }


    // MARK: - Program run

    private func startProgram(url: URL, argv: [String]) {
        let fileName = url.lastPathComponent
        kterm_program_clear_forced_tty()
        runStarting = true
        isRunning = true
        session = nil
        interactiveProgramActive = false
        interactiveEmulator = nil
        onRunningChange?(true)
        let path = url.path
        let docs = shell.documentsURL
        let binPath = docs.appendingPathComponent("bin", isDirectory: true).standardizedFileURL.path
        let standardized = url.standardizedFileURL.path
        let installedTool = standardized == binPath || standardized.hasPrefix(binPath + "/")
        let workingDirectory = shell.currentDirectory.path

        Thread.detachNewThread { [weak self] in
            self?.runProgramOnBackground(
                originalPath: path,
                fileName: fileName,
                argv: argv,
                documentsPath: docs.path,
                workingDirectory: workingDirectory,
                useBidirectionalPty: installedTool,
                isInstalledTool: installedTool
            )
        }
    }

    private func configureProgramEnvironment(
        _ env: EnvironmentGuard,
        documents: URL,
        workingDirectory: String
    ) {
        let fm = FileManager.default
        let binPath = documents.appendingPathComponent("bin", isDirectory: true).path
        env.set("PATH", binPath + ":/usr/bin:/bin:/usr/sbin:/sbin")
        env.set("HOME", documents.path)
        env.set("PWD", workingDirectory)
        env.set("TERM", "xterm-256color")
        env.set("LANG", "en_US.UTF-8")
        env.remove("NO_COLOR")
        // GNU tools default to physical paths and walk parent directories,
        // which iOS does not permit above the app container. POSIX mode uses
        // the logical PWD above for every program instead of special-casing names.
        env.set("POSIXLY_CORRECT", "1")

        let terminfo = documents.appendingPathComponent("usr/share/terminfo", isDirectory: true).path
        if fm.fileExists(atPath: terminfo) {
            env.set("TERMINFO", terminfo)
            env.set("TERMINFO_DIRS", terminfo + ":/usr/share/terminfo")
        }

        let vimRoot = documents.appendingPathComponent("usr/share/vim", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: vimRoot, includingPropertiesForKeys: nil) {
            for url in items.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                if url.lastPathComponent.lowercased().hasPrefix("vim"),
                   fm.fileExists(atPath: url.appendingPathComponent("filetype.vim").path) {
                    env.set("VIM", vimRoot.path)
                    env.set("VIMRUNTIME", url.path)
                    break
                }
            }
        }

        let certFile = documents.appendingPathComponent("etc/ssl/cert.pem").path
        let certsDir = documents.appendingPathComponent("etc/ssl/certs", isDirectory: true).path
        if fm.fileExists(atPath: certFile) {
            env.set("SSL_CERT_FILE", certFile)
            env.set("CURL_CA_BUNDLE", certFile)
        } else {
            let bundle = documents.appendingPathComponent("etc/ssl/certs/cacert.pem").path
            if fm.fileExists(atPath: bundle) {
                env.set("SSL_CERT_FILE", bundle)
                env.set("CURL_CA_BUNDLE", bundle)
            }
        }
        if fm.fileExists(atPath: certsDir) {
            env.set("SSL_CERT_DIR", certsDir)
        }

        let searchPaths = installedSearchPaths(in: documents)
        if !searchPaths.include.isEmpty {
            let paths = searchPaths.include.joined(separator: ":")
            env.set("CPATH", paths)
            env.set("C_INCLUDE_PATH", paths)
            env.set("CPLUS_INCLUDE_PATH", paths)
        }
        if !searchPaths.library.isEmpty {
            env.set("LIBRARY_PATH", searchPaths.library.joined(separator: ":"))
        }
    }

    // Finds headers and libraries installed by km under Documents so any
    // installed compiler or build tool can find them without name checks.
    private func installedSearchPaths(in documents: URL) -> (include: [String], library: [String]) {
        let fm = FileManager.default
        var include: [String] = []
        var library: [String] = []

        func addDirectory(_ url: URL, to paths: inout [String]) {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
            let path = url.standardizedFileURL.path
            if !paths.contains(path) {
                paths.append(path)
            }
        }

        func childDirectories(of url: URL) -> [URL] {
            guard let items = try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: []
            ) else { return [] }
            return items
                .filter { item in
                    var isDirectory: ObjCBool = false
                    return fm.fileExists(atPath: item.path, isDirectory: &isDirectory) && isDirectory.boolValue
                }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        let usr = documents.appendingPathComponent("usr", isDirectory: true)
        let usrLib = usr.appendingPathComponent("lib", isDirectory: true)
        for directory in childDirectories(of: usrLib) {
            addDirectory(directory.appendingPathComponent("include", isDirectory: true), to: &include)
            addDirectory(directory, to: &library)
        }
        addDirectory(usr.appendingPathComponent("include", isDirectory: true), to: &include)
        addDirectory(usr.appendingPathComponent("local", isDirectory: true).appendingPathComponent("include", isDirectory: true), to: &include)
        addDirectory(documents.appendingPathComponent("include", isDirectory: true), to: &include)
        addDirectory(usrLib, to: &library)
        addDirectory(documents.appendingPathComponent("lib", isDirectory: true), to: &library)
        addDirectory(usr.appendingPathComponent("local", isDirectory: true).appendingPathComponent("lib", isDirectory: true), to: &library)

        let sdks = usr.appendingPathComponent("share/SDKs", isDirectory: true)
        for sdk in childDirectories(of: sdks) {
            addDirectory(sdk.appendingPathComponent("usr/include", isDirectory: true), to: &include)
            addDirectory(sdk.appendingPathComponent("usr/lib", isDirectory: true), to: &library)
        }
        return (include, library)
    }

    private func loadedImageBase(
        handle: UnsafeMutableRawPointer,
        loadPath: String,
        fileName: String,
        firstNewIndex: UInt32
    ) -> UnsafeRawPointer? {
        let count = _dyld_image_count()
        let target = URL(fileURLWithPath: loadPath).standardizedFileURL.path
        let targetResolved = URL(fileURLWithPath: loadPath).resolvingSymlinksInPath().standardizedFileURL.path

        func match(_ index: UInt32) -> UnsafeRawPointer? {
            guard let header = _dyld_get_image_header(index) else { return nil }
            guard let nameC = _dyld_get_image_name(index) else { return nil }
            let name = String(cString: nameC)
            let normalized = URL(fileURLWithPath: name).standardizedFileURL.path
            let resolved = URL(fileURLWithPath: name).resolvingSymlinksInPath().standardizedFileURL.path
            if name == loadPath || normalized == target || resolved == targetResolved || normalized == target {
                return UnsafeRawPointer(header)
            }
            if !name.contains("/") && name == fileName {
                return UnsafeRawPointer(header)
            }
            return nil
        }

        if firstNewIndex < count {
            for index in firstNewIndex..<count {
                if let base = match(index) { return base }
            }
        }
        for index in 0..<min(firstNewIndex, count) {
            if let base = match(index) { return base }
        }
        if let symbol = dlsym(handle, "__mh_execute_header") {
            return UnsafeRawPointer(symbol)
        }
        if let symbol = dlsym(handle, "__mh_dylib_header") {
            return UnsafeRawPointer(symbol)
        }
        if count == firstNewIndex + 1, let header = _dyld_get_image_header(firstNewIndex) {
            return UnsafeRawPointer(header)
        }
        return nil
    }

    private func resolvedInstalledProgramURL(_ url: URL) -> URL {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            return url.resolvingSymlinksInPath().standardizedFileURL
        }
        return url.standardizedFileURL
    }

    private func runProgramOnBackground(
        originalPath: String,
        fileName: String,
        argv: [String],
        documentsPath: String,
        workingDirectory: String,
        useBidirectionalPty: Bool,
        isInstalledTool: Bool
    ) {
        let fm = FileManager.default
        let docs = URL(fileURLWithPath: documentsPath)
        let envGuard = EnvironmentGuard()
        // setenv/unsetenv are not safe to run concurrently with getenv on the
        // main thread, where UIKit and Foundation read the environment.
        DispatchQueue.main.sync {
            configureProgramEnvironment(
                envGuard,
                documents: docs,
                workingDirectory: workingDirectory
            )
        }
        defer { envGuard.restore() }
        let originalURL = URL(fileURLWithPath: originalPath)
        let programURL = isInstalledTool ? resolvedInstalledProgramURL(originalURL) : originalURL
        var loadPath = programURL.path
        var patchedURL: URL?
        var entryOffset: UInt64?
        var loadedAsExecutable = false
        var signingFailure: String?

        defer {
            if let patchedURL = patchedURL {
                try? fm.removeItem(at: patchedURL)
            }
        }

        let info: MachOProgramInfo
        do {
            info = try MachOProgram.inspect(url: programURL)
        } catch {
            DispatchQueue.main.async {
                self.emitErrorLine("Could not load \(fileName): \(error.localizedDescription)")
                self.finishRun()
            }
            return
        }

        var inputURL = programURL
        if info.isExecutable {
            do {
                let patchDir = fm.temporaryDirectory.appendingPathComponent("KTermPrograms", isDirectory: true)
                try fm.createDirectory(at: patchDir, withIntermediateDirectories: true)
                let patched = patchDir.appendingPathComponent("\(UUID().uuidString)-\(fileName)")
                let libraryDirectory = docs.appendingPathComponent("lib", isDirectory: true).path
                entryOffset = try MachOProgram.patchExecutable(
                    inputURL: programURL,
                    outputURL: patched,
                    installName: fileName,
                    libraryDirectory: fm.fileExists(atPath: libraryDirectory) ? libraryDirectory : nil
                )
                patchedURL = patched
                inputURL = patched
                loadedAsExecutable = true
            } catch {
                DispatchQueue.main.async {
                    self.emitErrorLine("Could not prepare \(fileName): \(error.localizedDescription)")
                    self.finishRun()
                }
                return
            }
        } else if !info.isDylib {
            DispatchQueue.main.async {
                self.emitErrorLine("Could not load \(fileName): it is not an arm64 iOS program or dylib.")
                self.finishRun()
            }
            return
        } else if isInstalledTool, let installedEntry = info.entryOffset {
            entryOffset = installedEntry
            loadedAsExecutable = true
        }

        let signer = ZSigner.shared
        let identifier = Bundle.main.bundleIdentifier ?? "com.khabat.kterm"
        if isInstalledTool {
            if signer.hasIdentity() {
                if !info.isExecutable, signer.signatureMatchesIdentity(at: programURL) {
                    loadPath = programURL.path
                    emitLine("[Already signed. Loading it.]")
                } else {
                    emitLine("[Signing \(fileName) with your certificate...]")
                    do {
                        let signedURL = try signer.signInPlace(
                            inputURL: inputURL,
                            targetURL: programURL,
                            identifier: identifier
                        )
                        loadPath = signedURL.path
                        emitLine("[Signed. Loading it.]")
                    } catch {
                        signingFailure = error.localizedDescription
                        emitLine("[Could not sign \(fileName): \(signingFailure ?? "unknown error")]")
                        emitLine("[Trying the prepared file.]")
                        loadPath = inputURL.path
                    }
                }
            } else {
                loadPath = inputURL.path
            }
        } else if signer.hasIdentity() {
            emitLine("[Signing \(fileName) with your certificate...]")
            do {
                let signedURL = try signer.sign(
                    inputURL: inputURL,
                    fileName: fileName,
                    identifier: identifier
                )
                loadPath = signedURL.path
                emitLine("[Signed. Loading the signed copy.]")
            } catch {
                signingFailure = error.localizedDescription
                emitLine("[Could not sign \(fileName): \(signingFailure ?? "unknown error")]")
                emitLine("[Trying the prepared file.]")
                loadPath = inputURL.path
            }
        } else {
            loadPath = inputURL.path
        }

        let imageCountBefore = _dyld_image_count()
        guard let handle = dlopen(loadPath, RTLD_NOW | RTLD_LOCAL) else {
            let message = dlerrorText()
            DispatchQueue.main.async {
                self.appendLine(self.dlopenFailureMessage(fileName: fileName, error: message, signingFailure: signingFailure))
                self.finishRun()
            }
            return
        }

        let loadedCount = _dyld_image_count()
        var newImageHeaders: [UnsafeRawPointer] = []
        if imageCountBefore < loadedCount {
            for index in imageCountBefore..<loadedCount {
                if let header = _dyld_get_image_header(index) {
                    let pointer = UnsafeRawPointer(header)
                    newImageHeaders.append(pointer)
                    kterm_rebind_program_exit(pointer)
                }
            }
        }
        let entry: EntryFunction
        if loadedAsExecutable {
            guard let offset = entryOffset,
                  let base = loadedImageBase(handle: handle, loadPath: loadPath, fileName: fileName, firstNewIndex: imageCountBefore) else {
                dlclose(handle)
                DispatchQueue.main.async {
                    self.appendLine("dlopen loaded \(fileName), but KTerm could not find its loaded image to call LC_MAIN.")
                    self.finishRun()
                }
                return
            }
            entry = unsafeBitCast(base.advanced(by: Int(offset)), to: EntryFunction.self)
        } else {
            guard let symbol = dlsym(handle, programEntrySymbolName) else {
                let message = dlerrorText()
                dlclose(handle)
                DispatchQueue.main.async {
                    self.appendLine("dlopen loaded \(fileName), but it does not export \(programEntrySymbolName).")
                    self.appendLine("System error: \(message)")
                    self.appendLine("Compile a C program with: int main(int argc, char **argv)")
                    self.finishRun()
                }
                return
            }
            entry = unsafeBitCast(symbol, to: EntryFunction.self)
        }

        let terminalSize = self.currentTerminalSize()
        var outputRead: Int32 = -1
        var outputWrite: Int32 = -1
        var stdinRead: Int32 = -1
        var stdinWrite: Int32 = -1
        var usingBidirectionalPty = false
        var usingPty = false
        var inputMaster: Int32 = -1

        if useBidirectionalPty,
           kterm_open_output_pty(&outputRead, &outputWrite, Int32(terminalSize.rows), Int32(terminalSize.columns)) == 0 {
            inputMaster = dup(outputRead)
            if inputMaster >= 0 {
                usingBidirectionalPty = true
                usingPty = true
            } else {
                close(outputRead)
                close(outputWrite)
                outputRead = -1
                outputWrite = -1
            }
        }

        if !usingBidirectionalPty {
            guard let stdinPipe = makePipe() else {
                let err = errno
                dlclose(handle)
                DispatchQueue.main.async {
                    self.appendLine("Could not create a stdin pipe for the program (errno \(err)).")
                    self.finishRun()
                }
                return
            }
            stdinRead = stdinPipe.read
            stdinWrite = stdinPipe.write
            if !useBidirectionalPty,
               kterm_open_output_pty(&outputRead, &outputWrite, Int32(terminalSize.rows), Int32(terminalSize.columns)) == 0 {
                usingPty = true
            } else if let fallback = makePipe() {
                outputRead = fallback.read
                outputWrite = fallback.write
            } else {
                let err = errno
                close(stdinPipe.read)
                close(stdinPipe.write)
                dlclose(handle)
                DispatchQueue.main.async {
                    self.appendLine("Could not create an output terminal for the program (errno \(err)).")
                    self.finishRun()
                }
                return
            }
        }

        fflush(stdout)
        fflush(stderr)

        let savedIn = dup(0)
        let savedOut = dup(1)
        let savedErr = dup(2)

        func restoreFileDescriptors(closeSaved: Bool) {
            if savedIn >= 0 {
                dup2(savedIn, 0)
                if closeSaved { close(savedIn) }
            }
            if savedOut >= 0 {
                dup2(savedOut, 1)
                if closeSaved { close(savedOut) }
            }
            if savedErr >= 0 {
                dup2(savedErr, 2)
                if closeSaved { close(savedErr) }
            }
        }

        guard savedIn >= 0, savedOut >= 0, savedErr >= 0 else {
            restoreFileDescriptors(closeSaved: true)
            if stdinRead >= 0 { close(stdinRead) }
            if stdinWrite >= 0 { close(stdinWrite) }
            if inputMaster >= 0 { close(inputMaster) }
            close(outputRead)
            close(outputWrite)
            dlclose(handle)
            DispatchQueue.main.async {
                self.appendLine("Could not save the console file descriptors.")
                self.finishRun()
            }
            return
        }

        if usingBidirectionalPty {
            dup2(outputWrite, 0)
            dup2(outputWrite, 1)
            dup2(outputWrite, 2)
            close(outputWrite)
            // stdin and stdout are the same terminal; input goes to the master side.
        } else {
            dup2(stdinRead, 0)
            close(stdinRead)
            dup2(outputWrite, 1)
            dup2(outputWrite, 2)
            close(outputWrite)
        }
        setvbuf(stdout, nil, _IONBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)

        let current = Session(
            stdinWrite: usingBidirectionalPty ? inputMaster : stdinWrite,
            stdoutRead: outputRead
        )

        if !usingPty {
            for header in newImageHeaders {
                _ = kterm_program_force_tty(header)
            }
        }

        DispatchQueue.main.sync {
            self.session = current
            let latestSize = self.currentTerminalSize()
            current.updateWindowSize(rows: latestSize.rows, columns: latestSize.columns)
            if loadedAsExecutable {
                self.appendLine("Loaded \(fileName). Calling its LC_MAIN entry point.")
            } else {
                self.appendLine("dlopen loaded \(fileName). Calling main.")
            }
        }

        current.startReader { [weak self] text, flood in
            self?.handleProgramOutput(text, flood: flood)
        }

        let args = argv.isEmpty ? [fileName] : argv
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)

        let previousDirectory = FileManager.default.currentDirectoryPath
        let changedDirectory = fm.changeCurrentDirectoryPath(workingDirectory)
        var crashSignal: Int32 = 0
        let returnCode = kterm_run_guarded(entry, Int32(args.count), &cArgs, &crashSignal)
        kterm_program_clear_forced_tty()
        if changedDirectory {
            fm.changeCurrentDirectoryPath(previousDirectory)
        }

        for pointer in cArgs {
            if let pointer = pointer {
                free(pointer)
            }
        }

        if crashSignal == 0 {
            fflush(stdout)
            fflush(stderr)
        }

        restoreFileDescriptors(closeSaved: false)
        current.closeStdinIfNeeded()
        _ = current.drained.wait(timeout: .now() + 2.0)
        if crashSignal == 0 {
            dlclose(handle)
        }
        restoreFileDescriptors(closeSaved: true)

        let exitStatus: Int32 = crashSignal == SIGINT ? 128 + SIGINT : returnCode
        DispatchQueue.main.async {
            self.endInteractiveMode()
            self.appendLine("")
            if crashSignal == SIGINT {
                self.appendLine("[Program stopped by Ctrl-C (exit status \(exitStatus))]")
            } else if crashSignal != 0 {
                self.appendLine("[Program crashed: \(signalName(crashSignal)). KTerm caught it and is still running.]")
            } else {
                self.appendLine("[Program exited with code \(returnCode)]")
            }
            self.finishRun()
        }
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

        runStarting = true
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

        let legacyImageCountBefore = _dyld_image_count()
        guard let handle = dlopen(loadPath, RTLD_NOW | RTLD_LOCAL) else {
            let message = dlerrorText()
            DispatchQueue.main.async {
                self.appendLine(self.dlopenFailureMessage(fileName: fileName, error: message, signingFailure: signingFailure))
                self.finishRun()
            }
            return
        }
        let legacyImageCountAfter = _dyld_image_count()
        if legacyImageCountBefore < legacyImageCountAfter {
            for index in legacyImageCountBefore..<legacyImageCountAfter {
                if let header = _dyld_get_image_header(index) {
                    kterm_rebind_program_exit(UnsafeRawPointer(header))
                }
            }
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

        func restoreFileDescriptors(closeSaved: Bool) {
            if savedIn >= 0 {
                dup2(savedIn, 0)
                if closeSaved { close(savedIn) }
            }
            if savedOut >= 0 {
                dup2(savedOut, 1)
                if closeSaved { close(savedOut) }
            }
            if savedErr >= 0 {
                dup2(savedErr, 2)
                if closeSaved { close(savedErr) }
            }
        }

        guard savedIn >= 0, savedOut >= 0, savedErr >= 0 else {
            restoreFileDescriptors(closeSaved: true)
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

        current.startReader { [weak self] text, flood in
            self?.appendOutput(text, flood: flood)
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

        restoreFileDescriptors(closeSaved: false)
        current.closeStdinIfNeeded()
        _ = current.drained.wait(timeout: .now() + 2.0)
        if crashSignal == 0 {
            dlclose(handle)
        }
        restoreFileDescriptors(closeSaved: true)

        let exitStatus: Int32 = crashSignal == SIGINT ? 128 + SIGINT : returnCode
        DispatchQueue.main.async {
            self.appendLine("")
            if crashSignal == SIGINT {
                self.appendLine("[Program stopped by Ctrl-C (exit status \(exitStatus))]")
            } else if crashSignal != 0 {
                self.appendLine("[Program crashed: \(signalName(crashSignal)). KTerm caught it and is still running.]")
            } else {
                self.appendLine("[Program exited with code \(returnCode)]")
            }
            self.finishRun()
        }
    }

    private func finishRun() {
        endInteractiveMode()
        kterm_clear_pending_interrupt()
        runStarting = false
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
            lines.append("KTerm tried to sign the file on this phone, but signing failed:")
            lines.append(signingFailure)
            lines.append("")
            lines.append("Check that the imported certificate is the Apple ID certificate that SideStore used to sign KTerm, and that the password is correct.")
            lines.append("Import it again: cert import <file.p12> <password>")
            lines.append("Or remove it with: cert clear")
        } else if looksLikeSignatureError(error) {
            if ZSigner.shared.hasIdentity() {
                lines.append("iOS refused the code signature on the file.")
                lines.append("KTerm signed the copy with your imported certificate, but iOS still refused it.")
                lines.append("Signing may not have completed, or the certificate does not match this install of KTerm.")
                lines.append("Import the certificate again: cert clear, then cert import <file.p12> <password>.")
                lines.append("Signing identity: \(ZSigner.shared.identityInfo())")
                lines.append("Bundle id: \(Bundle.main.bundleIdentifier ?? "none")")
            } else {
                lines.append("What this means: iOS refused the code signature on the file.")
                lines.append("An unsigned or ad-hoc signed file will not load, even with JIT or a debugger on.")
                lines.append("The file must be signed with the Apple ID certificate that SideStore used to sign KTerm.")
                lines.append("")
                lines.append("KTerm does not have your signing certificate yet.")
                lines.append("Do this:")
                lines.append("  1. Get the .p12 file and password for that certificate. On a Mac, export it from")
                lines.append("     Keychain Access (My Certificates). Or use the .p12 you gave SideStore.")
                lines.append("     SideStore keeps its own copy in its app data. KTerm cannot read it.")
                lines.append("  2. Copy the .p12 into Documents: Files app > On My iPhone > KTerm.")
                lines.append("  3. Type: cert import <file.p12> <password>")
                lines.append("  4. Run it again. KTerm signs a copy on this phone and loads it.")
            }
        } else {
            lines.append("Check that the file is an arm64 iOS program or dylib built for this phone.")
            lines.append("A file built for another CPU or the simulator cannot load.")
            lines.append("If the file name is wrong, type ls to see the files in Documents.")
        }

        lines.append("")
        lines.append(describeFlags(flags))
        return lines.joined(separator: "\n")
    }

    // MARK: - Output

    private func emit(_ text: String, style: TerminalOutputStyle = .normal, flood: Bool = false) {
        if Thread.isMainThread {
            onAppend?(text, style, flood)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.onAppend?(text, style, flood)
            }
        }
    }

    private func emitLine(_ text: String, style: TerminalOutputStyle = .normal) {
        emit(text + "\n", style: style)
    }

    private func emitErrorLine(_ text: String) {
        emit(text + "\n", style: .error)
    }

    // Background threads can call this; it hops to the main thread.
    private func appendOutput(_ text: String, flood: Bool = false) {
        emit(text, flood: flood)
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
