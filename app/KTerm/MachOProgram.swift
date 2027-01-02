import Foundation

enum MachOProgramError: LocalizedError {
    case unreadable(String)
    case notMachO
    case notArm64
    case notExecutable
    case missingMain
    case missingPageZero
    case truncated
    case noSpaceForID
    case noSpaceForLoadCommands

    var errorDescription: String? {
        switch self {
        case .unreadable(let message):
            return message
        case .notMachO:
            return "not a 64-bit Mach-O file"
        case .notArm64:
            return "not an arm64 binary"
        case .notExecutable:
            return "not an executable Mach-O program"
        case .missingMain:
            return "the executable has no LC_MAIN entry point"
        case .missingPageZero:
            return "the executable has no __PAGEZERO segment"
        case .truncated:
            return "the Mach-O load commands are incomplete"
        case .noSpaceForID:
            return "there is no room in the Mach-O header for LC_ID_DYLIB"
        case .noSpaceForLoadCommands:
            return "there is no room in the Mach-O header for the load commands"
        }
    }
}

struct MachOProgramInfo {
    let fileType: UInt32
    let entryOffset: UInt64?

    var isExecutable: Bool { fileType == MachOProgram.fileTypeExecute }
    var isDylib: Bool { fileType == MachOProgram.fileTypeDylib }
}

// Converts an arm64 iOS MH_EXECUTE program into an MH_DYLIB that dlopen can load.
// Like LiveContainer, it changes the file type, shrinks __PAGEZERO to one page,
// adds LC_ID_DYLIB, and leaves LC_MAIN in place so the caller can jump to its entry.
enum MachOProgram {
    static let fileTypeExecute: UInt32 = 0x2
    static let fileTypeDylib: UInt32 = 0x6

    private static let mhMagic64: UInt32 = 0xfeedfacf
    private static let cpuTypeArm64: UInt32 = 0x0100000c
    private static let mhNoReexportedDylibs: UInt32 = 0x00800000
    private static let mhPie: UInt32 = 0x00200000
    private static let pageSize: UInt64 = 0x4000

    private static let lcSegment64: UInt32 = 0x19
    private static let lcMain: UInt32 = 0x80000028
    private static let lcIDDylib: UInt32 = 0xd
    private static let lcLoadDylib: UInt32 = 0xc
    private static let lcLoadWeakDylib: UInt32 = 0x80000018
    private static let lcReexportDylib: UInt32 = 0x8000001f
    private static let lcLazyLoadDylib: UInt32 = 0x20
    private static let lcRpath: UInt32 = 0x8000001c
    private static let lcLoadDylinker: UInt32 = 0xe
    private static let lcVersionMinMacOSX: UInt32 = 0x24
    private static let lcVersionMinIPhoneOS: UInt32 = 0x25
    private static let lcBuildVersion: UInt32 = 0x32
    private static let lcUUID: UInt32 = 0x1b
    private static let platformMacOS: UInt32 = 1
    private static let platformIOS: UInt32 = 2
    private static let iosMinimumVersion: UInt32 = 16 << 16
    private static let segmentCommandSize = 72
    private static let sectionSize = 80
    private static let dylibCommandSize = 24
    private static let uuidCommandSize = 24
    private static let minimalHeaderSize = 32

    private struct Parsed {
        let bytes: [UInt8]
        let fileType: UInt32
        let flags: UInt32
        let ncmds: UInt32
        let sizeofcmds: UInt32
        let entryOffset: UInt64?
        let pageZeroOffset: Int?
        let textVMAddr: UInt64?
        let hasIDDylib: Bool
        let hasUUID: Bool
        let dylinkerOffset: Int?
        let dylinkerCommandSize: Int?
        let firstDataOffset: Int
        let commands: [LoadCommand]
    }

    private struct LoadCommand {
        let cmd: UInt32
        let offset: Int
        let size: Int
    }

    static func inspect(url: URL) throws -> MachOProgramInfo {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw MachOProgramError.unreadable(error.localizedDescription)
        }
        let parsed = try parse(Array(data))
        return MachOProgramInfo(fileType: parsed.fileType, entryOffset: parsed.entryOffset)
    }

    // Writes a patched copy to outputURL and returns the LC_MAIN entry offset.
    // libraryDirectory, when set, becomes the LC_RPATH for the program so
    // libraries installed in Documents/lib are found after the temporary copy
    // is loaded from Caches or /tmp. /var/jb rpaths and library paths are
    // rewritten so Procursus packages do not depend on jailbreak paths.
    @discardableResult
    static func patchExecutable(
        inputURL: URL,
        outputURL: URL,
        installName: String,
        libraryDirectory: String? = nil
    ) throws -> UInt64 {
        let data: Data
        do {
            data = try Data(contentsOf: inputURL)
        } catch {
            throw MachOProgramError.unreadable(error.localizedDescription)
        }
        let parsed = try parse(Array(data))
        guard parsed.fileType == fileTypeExecute else {
            throw MachOProgramError.notExecutable
        }
        guard let entryOffset = parsed.entryOffset else {
            throw MachOProgramError.missingMain
        }
        guard let pageZeroOffset = parsed.pageZeroOffset else {
            throw MachOProgramError.missingPageZero
        }

        var bytes = parsed.bytes
        retargetMacOSPlatform(&bytes, parsed: parsed)

        // Turn the executable into a dylib dyld will accept through dlopen.
        writeU32(&bytes, 12, fileTypeDylib)
        let newFlags = (parsed.flags | mhNoReexportedDylibs) & ~mhPie
        writeU32(&bytes, 24, newFlags)

        // Shrink __PAGEZERO to the last page before __TEXT, as LiveContainer does.
        if let textVMAddr = parsed.textVMAddr, textVMAddr >= pageSize {
            writeU64(&bytes, pageZeroOffset + 24, textVMAddr - pageSize)
            writeU64(&bytes, pageZeroOffset + 32, pageSize)
        } else {
            writeU64(&bytes, pageZeroOffset + 24, 0)
            writeU64(&bytes, pageZeroOffset + 32, 0)
        }

        let addIDName: String? = parsed.hasIDDylib ? nil : (installName.isEmpty ? "program" : installName)
        do {
            bytes = try applyingLoadCommandChanges(
                to: bytes,
                parsed: parsed,
                addIDName: addIDName,
                libraryDirectory: libraryDirectory
            )
        } catch MachOProgramError.noSpaceForLoadCommands {
            // Older binaries with no padding in the header: reuse LC_LOAD_DYLINKER
            // for LC_ID_DYLIB when no new rpath is needed.
            guard libraryDirectory == nil, !parsed.hasIDDylib,
                  let dylinkerOffset = parsed.dylinkerOffset,
                  let dylinkerSize = parsed.dylinkerCommandSize,
                  dylinkerSize >= dylibCommandSize + 2 else {
                throw MachOProgramError.noSpaceForLoadCommands
            }
            let name = installName.isEmpty ? "program" : installName
            var command = [UInt8](repeating: 0, count: dylinkerSize)
            writeU32(&command, 0, lcIDDylib)
            writeU32(&command, 4, UInt32(dylinkerSize))
            writeU32(&command, 8, UInt32(dylibCommandSize))
            writeU32(&command, 12, 2)
            writeU32(&command, 16, 0x10000)
            writeU32(&command, 20, 0x10000)
            let available = dylinkerSize - dylibCommandSize - 1
            let nameBytes = Array(name.utf8.prefix(available))
            for (index, byte) in nameBytes.enumerated() {
                command[dylibCommandSize + index] = byte
            }
            bytes.replaceSubrange(dylinkerOffset..<(dylinkerOffset + dylinkerSize), with: command)
        }

        do {
            try Data(bytes).write(to: outputURL, options: .atomic)
        } catch {
            throw MachOProgramError.unreadable(error.localizedDescription)
        }
        return entryOffset
    }

    // Returns the LC_ID_DYLIB install name of a dylib, or nil when it has none.
    static func installName(of data: Data) -> String? {
        guard let parsed = try? parse(Array(data)) else { return nil }
        for item in parsed.commands where item.cmd == lcIDDylib {
            guard item.offset + item.size <= parsed.bytes.count else { return nil }
            let raw = Array(parsed.bytes[item.offset..<(item.offset + item.size)])
            let name = commandPath(raw)
            return name.isEmpty ? nil : name
        }
        return nil
    }

    // Rewrites rpaths and /var/jb load paths in an executable or dylib so it
    // finds libraries in Documents/lib and has no jailbreak path left.
    static func patchedLoadCommandsData(_ data: Data, libraryDirectory: String) throws -> Data {
        let parsed = try parse(Array(data))
        var input = parsed.bytes
        retargetMacOSPlatform(&input, parsed: parsed)
        let bytes = try applyingLoadCommandChanges(
            to: input,
            parsed: parsed,
            addIDName: nil,
            libraryDirectory: libraryDirectory
        )
        return Data(bytes)
    }

    // tcc on iOS writes arm64 executables marked as macOS. Retarget those, but
    // leave iOS Simulator and other platforms untouched so their errors stay clear.
    private static func retargetMacOSPlatform(_ bytes: inout [UInt8], parsed: Parsed) {
        for item in parsed.commands {
            guard item.offset + item.size <= bytes.count else { continue }
            if item.cmd == lcBuildVersion, item.size >= 24,
               readU32(bytes, item.offset + 8) == platformMacOS {
                writeU32(&bytes, item.offset + 8, platformIOS)
                writeU32(&bytes, item.offset + 12, iosMinimumVersion)
                writeU32(&bytes, item.offset + 16, iosMinimumVersion)
            } else if item.cmd == lcVersionMinMacOSX, item.size >= 16 {
                writeU32(&bytes, item.offset, lcVersionMinIPhoneOS)
                writeU32(&bytes, item.offset + 8, iosMinimumVersion)
                writeU32(&bytes, item.offset + 12, iosMinimumVersion)
            }
        }
    }

    // Keeps the load command area within the fixed space before the first
    // section: all file offsets in the Mach-O stay unchanged.
    private static func applyingLoadCommandChanges(
        to input: [UInt8],
        parsed: Parsed,
        addIDName: String?,
        libraryDirectory: String?
    ) throws -> [UInt8] {
        var bytes = input
        var rebuilt: [UInt8] = []
        var commandCount: UInt32 = 0
        var rpaths: [String] = []
        let normalizeSegments = needsSegmentNormalization(bytes, parsed: parsed)
        var requiredFileLength = bytes.count

        for item in parsed.commands {
            guard item.offset >= minimalHeaderSize, item.offset + item.size <= bytes.count else {
                throw MachOProgramError.truncated
            }
            var raw = Array(bytes[item.offset..<(item.offset + item.size)])
            switch item.cmd {
            case lcLoadDylib, lcLoadWeakDylib, lcReexportDylib, lcLazyLoadDylib:
                let name = commandPath(raw)
                if name.hasPrefix("/var/jb/") {
                    let rewritten = "@rpath/" + (name as NSString).lastPathComponent
                    raw = rewritingCommandPath(raw, to: rewritten)
                }
                rebuilt.append(contentsOf: raw)
                commandCount += 1
            case lcIDDylib:
                let name = commandPath(raw)
                if name.hasPrefix("/var/jb/") {
                    let rewritten = "@rpath/" + (name as NSString).lastPathComponent
                    raw = rewritingCommandPath(raw, to: rewritten)
                }
                rebuilt.append(contentsOf: raw)
                commandCount += 1
            case lcRpath:
                let path = commandPath(raw)
                rpaths.append(path)
                if path.hasPrefix("/var/jb") {
                    // Drop jailbreak rpaths; the Documents/lib rpath replaces them.
                    continue
                }
                rebuilt.append(contentsOf: raw)
                commandCount += 1
            case lcSegment64:
                if normalizeSegments, raw.count >= segmentCommandSize {
                    let segEnd = segmentEnd(raw, normalize: true, requiredFileLength: &requiredFileLength)
                    raw = segEnd
                }
                rebuilt.append(contentsOf: raw)
                commandCount += 1
            default:
                rebuilt.append(contentsOf: raw)
                commandCount += 1
            }
        }

        if let addIDName = addIDName {
            let name = addIDName.isEmpty ? "program" : addIDName
            rebuilt.append(contentsOf: makeDylibCommand(lcIDDylib, name: name))
            commandCount += 1
        }

        if let libraryDirectory = libraryDirectory, !libraryDirectory.isEmpty {
            if !rpaths.contains(libraryDirectory) {
                rebuilt.append(contentsOf: makeRPathCommand(libraryDirectory))
                commandCount += 1
            }
        }

        if !parsed.hasUUID {
            rebuilt.append(contentsOf: makeUUIDCommand())
            commandCount += 1
        }

        let newSize = rebuilt.count
        let maxEnd = min(parsed.firstDataOffset, bytes.count)
        let newEnd = minimalHeaderSize + newSize
        guard newEnd <= maxEnd else {
            throw MachOProgramError.noSpaceForLoadCommands
        }
        let oldEnd = min(maxEnd, minimalHeaderSize + Int(parsed.sizeofcmds))
        let clearEnd = max(oldEnd, newEnd)
        for index in minimalHeaderSize..<clearEnd {
            bytes[index] = 0
        }
        for (index, byte) in rebuilt.enumerated() {
            bytes[minimalHeaderSize + index] = byte
        }
        writeU32(&bytes, 16, commandCount)
        writeU32(&bytes, 20, UInt32(newSize))
        if bytes.count < requiredFileLength {
            bytes.append(contentsOf: [UInt8](repeating: 0, count: requiredFileLength - bytes.count))
        }
        return bytes
    }

    private static func alignUp(_ value: UInt64, _ alignment: UInt64) -> UInt64 {
        guard value > 0 else { return 0 }
        return (value + alignment - 1) & ~(alignment - 1)
    }

    // tcc emits segments whose sizes are not page aligned and sections with
    // size zero. Apple's layout pads segment sizes to the page size and omits
    // empty sections, while keeping the segment order so fixup indices stay valid.
    private static func needsSegmentNormalization(_ bytes: [UInt8], parsed: Parsed) -> Bool {
        for item in parsed.commands where item.cmd == lcSegment64 {
            guard item.size >= segmentCommandSize, item.offset + item.size <= bytes.count else { continue }
            let name = string(bytes, item.offset + 8, length: 16)
            if name == "__PAGEZERO" { continue }
            let vmsize = readU64(bytes, item.offset + 32)
            let filesize = readU64(bytes, item.offset + 48)
            let nsects = Int(readU32(bytes, item.offset + 64))
            if vmsize != alignUp(vmsize, pageSize) { return true }
            if name != "__LINKEDIT", filesize > 0, filesize != alignUp(filesize, pageSize) { return true }
            if name != "__LINKEDIT" {
                let maxSections = max(0, (item.size - segmentCommandSize) / sectionSize)
                for index in 0..<min(nsects, maxSections) {
                    let sectionOffset = item.offset + segmentCommandSize + index * sectionSize
                    if readU64(bytes, sectionOffset + 40) == 0 { return true }
                }
            }
        }
        return false
    }

    private static func segmentEnd(_ raw: [UInt8], normalize: Bool, requiredFileLength: inout Int) -> [UInt8] {
        guard normalize, raw.count >= segmentCommandSize else { return raw }
        let name = string(raw, 8, length: 16)
        var vmsize = readU64(raw, 32)
        let fileoff = readU64(raw, 40)
        var filesize = readU64(raw, 48)
        let nsects = Int(readU32(raw, 64))
        let sectionsStart = segmentCommandSize
        let keepEmptySections = name == "__LINKEDIT"
        var sections: [UInt8] = []
        var keptCount = 0
        let availableSections = max(0, (raw.count - sectionsStart) / sectionSize)
        for index in 0..<min(nsects, availableSections) {
            let start = sectionsStart + index * sectionSize
            let section = Array(raw[start..<(start + sectionSize)])
            if !keepEmptySections, readU64(section, 40) == 0 {
                continue
            }
            sections.append(contentsOf: section)
            keptCount += 1
        }
        if name != "__PAGEZERO" {
            vmsize = alignUp(vmsize, pageSize)
            if name != "__LINKEDIT", filesize > 0 {
                filesize = alignUp(filesize, pageSize)
            }
            if vmsize < filesize {
                vmsize = alignUp(filesize, pageSize)
            }
        }
        var result = Array(raw.prefix(segmentCommandSize))
        writeU32(&result, 4, UInt32(segmentCommandSize + keptCount * sectionSize))
        writeU64(&result, 32, vmsize)
        writeU64(&result, 48, filesize)
        writeU32(&result, 64, UInt32(keptCount))
        result.append(contentsOf: sections)
        let end = fileoff + filesize
        if end > UInt64(requiredFileLength) {
            requiredFileLength = Int(min(end, UInt64(Int.max)))
        }
        return result
    }

    private static func makeDylibCommand(_ cmd: UInt32, name: String) -> [UInt8] {
        let commandSize = align8(dylibCommandSize + name.utf8.count + 1)
        var command = [UInt8](repeating: 0, count: commandSize)
        writeU32(&command, 0, cmd)
        writeU32(&command, 4, UInt32(commandSize))
        writeU32(&command, 8, UInt32(dylibCommandSize))
        writeU32(&command, 12, 2)
        writeU32(&command, 16, 0x10000)
        writeU32(&command, 20, 0x10000)
        let nameBytes = Array(name.utf8.prefix(commandSize - dylibCommandSize - 1))
        for (index, byte) in nameBytes.enumerated() {
            command[dylibCommandSize + index] = byte
        }
        return command
    }

    private static func makeRPathCommand(_ path: String) -> [UInt8] {
        let pathOffset = 12
        let commandSize = align8(pathOffset + path.utf8.count + 1)
        var command = [UInt8](repeating: 0, count: commandSize)
        writeU32(&command, 0, lcRpath)
        writeU32(&command, 4, UInt32(commandSize))
        writeU32(&command, 8, UInt32(pathOffset))
        let pathBytes = Array(path.utf8.prefix(commandSize - pathOffset - 1))
        for (index, byte) in pathBytes.enumerated() {
            command[pathOffset + index] = byte
        }
        return command
    }

    private static func makeUUIDCommand() -> [UInt8] {
        var command = [UInt8](repeating: 0, count: uuidCommandSize)
        writeU32(&command, 0, lcUUID)
        writeU32(&command, 4, UInt32(uuidCommandSize))
        let uuid = UUID().uuid
        withUnsafeBytes(of: uuid) { raw in
            for (index, byte) in raw.enumerated() where index < 16 {
                command[8 + index] = byte
            }
        }
        return command
    }

    private static func commandPath(_ raw: [UInt8]) -> String {
        guard raw.count >= 12 else { return "" }
        let offset = Int(readU32(raw, 8))
        guard offset >= 12, offset < raw.count else { return "" }
        let slice = raw[offset..<raw.count]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: slice[..<end], as: UTF8.self)
    }

    private static func rewritingCommandPath(_ raw: [UInt8], to path: String) -> [UInt8] {
        guard raw.count >= 12 else { return raw }
        let offset = Int(readU32(raw, 8))
        guard offset >= 12, offset < raw.count else { return raw }
        let capacity = raw.count - offset - 1
        let pathBytes = Array(path.utf8)
        guard pathBytes.count <= capacity else { return raw }
        var rewritten = raw
        for index in offset..<raw.count {
            rewritten[index] = 0
        }
        for (index, byte) in pathBytes.enumerated() {
            rewritten[offset + index] = byte
        }
        return rewritten
    }

    private static func parse(_ bytes: [UInt8]) throws -> Parsed {
        guard bytes.count >= minimalHeaderSize else {
            throw MachOProgramError.truncated
        }
        guard readU32(bytes, 0) == mhMagic64 else {
            throw MachOProgramError.notMachO
        }
        guard readU32(bytes, 4) == cpuTypeArm64 else {
            throw MachOProgramError.notArm64
        }
        let fileType = readU32(bytes, 12)
        let ncmds = readU32(bytes, 16)
        let sizeofcmds = readU32(bytes, 20)
        let flags = readU32(bytes, 24)
        let commandsEnd = minimalHeaderSize + Int(sizeofcmds)
        guard commandsEnd <= bytes.count else {
            throw MachOProgramError.truncated
        }

        var offset = minimalHeaderSize
        var entryOffset: UInt64?
        var pageZeroOffset: Int?
        var textVMAddr: UInt64?
        var hasIDDylib = false
        var hasUUID = false
        var dylinkerOffset: Int?
        var dylinkerCommandSize: Int?
        var firstDataOffset = bytes.count
        var commands: [LoadCommand] = []

        for _ in 0..<ncmds {
            guard offset + 8 <= commandsEnd else {
                throw MachOProgramError.truncated
            }
            let cmd = readU32(bytes, offset)
            let cmdSize = Int(readU32(bytes, offset + 4))
            guard cmdSize >= 8, offset + cmdSize <= commandsEnd else {
                throw MachOProgramError.truncated
            }
            commands.append(LoadCommand(cmd: cmd, offset: offset, size: cmdSize))

            switch cmd {
            case lcSegment64:
                guard cmdSize >= segmentCommandSize else {
                    throw MachOProgramError.truncated
                }
                let name = string(bytes, offset + 8, length: 16)
                let vmaddr = readU64(bytes, offset + 24)
                let vmsize = readU64(bytes, offset + 32)
                let fileoff = readU64(bytes, offset + 40)
                let filesize = readU64(bytes, offset + 48)
                let nsects = Int(readU32(bytes, offset + 64))
                if name == "__PAGEZERO" || (vmaddr == 0 && fileoff == 0 && filesize == 0 && name != "__TEXT") {
                    if pageZeroOffset == nil {
                        pageZeroOffset = offset
                    }
                }
                if name == "__TEXT" {
                    textVMAddr = vmaddr
                }
                if fileoff > 0 && fileoff < UInt64(firstDataOffset) {
                    firstDataOffset = Int(fileoff)
                }
                let sectionsStart = offset + segmentCommandSize
                guard cmdSize >= segmentCommandSize + nsects * sectionSize else {
                    throw MachOProgramError.truncated
                }
                for section in 0..<nsects {
                    let sectionOffset = sectionsStart + section * sectionSize
                    let offsetInFile = readU32(bytes, sectionOffset + 48)
                    if offsetInFile > 0 && Int(offsetInFile) < firstDataOffset {
                        firstDataOffset = Int(offsetInFile)
                    }
                }
            case lcMain:
                guard cmdSize >= 24 else {
                    throw MachOProgramError.truncated
                }
                entryOffset = readU64(bytes, offset + 8)
            case lcIDDylib:
                hasIDDylib = true
            case lcUUID:
                hasUUID = true
            case lcLoadDylinker:
                dylinkerOffset = offset
                dylinkerCommandSize = cmdSize
            default:
                break
            }
            offset += cmdSize
        }

        return Parsed(
            bytes: bytes,
            fileType: fileType,
            flags: flags,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            entryOffset: entryOffset,
            pageZeroOffset: pageZeroOffset,
            textVMAddr: textVMAddr,
            hasIDDylib: hasIDDylib,
            hasUUID: hasUUID,
            dylinkerOffset: dylinkerOffset,
            dylinkerCommandSize: dylinkerCommandSize,
            firstDataOffset: firstDataOffset,
            commands: commands
        )
    }

    private static func string(_ bytes: [UInt8], _ offset: Int, length: Int) -> String {
        let slice = bytes[offset..<min(offset + length, bytes.count)]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: slice[..<end], as: UTF8.self)
    }

    private static func readU32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readU64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        let low = UInt64(readU32(bytes, offset))
        let high = UInt64(readU32(bytes, offset + 4))
        return low | (high << 32)
    }

    private static func writeU32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        bytes[offset] = UInt8(value & 0xff)
        bytes[offset + 1] = UInt8((value >> 8) & 0xff)
        bytes[offset + 2] = UInt8((value >> 16) & 0xff)
        bytes[offset + 3] = UInt8((value >> 24) & 0xff)
    }

    private static func writeU64(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt64) {
        writeU32(&bytes, offset, UInt32(value & 0xffffffff))
        writeU32(&bytes, offset + 4, UInt32((value >> 32) & 0xffffffff))
    }

    private static func align8(_ value: Int) -> Int {
        (value + 7) & ~7
    }
}
