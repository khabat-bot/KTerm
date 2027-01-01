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
    private static let lcLoadDylinker: UInt32 = 0xe
    private static let segmentCommandSize = 72
    private static let sectionSize = 80
    private static let dylibCommandSize = 24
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
        let dylinkerOffset: Int?
        let dylinkerCommandSize: Int?
        let firstDataOffset: Int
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
    @discardableResult
    static func patchExecutable(inputURL: URL, outputURL: URL, installName: String) throws -> UInt64 {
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

        if !parsed.hasIDDylib {
            let name = installName.isEmpty ? "program" : installName
            let commandSize = align8(dylibCommandSize + name.utf8.count + 1)
            let headerEnd = minimalHeaderSize + Int(parsed.sizeofcmds)

            if headerEnd + commandSize <= parsed.firstDataOffset && headerEnd + commandSize <= bytes.count {
                var command = [UInt8](repeating: 0, count: commandSize)
                writeU32(&command, 0, lcIDDylib)
                writeU32(&command, 4, UInt32(commandSize))
                writeU32(&command, 8, UInt32(dylibCommandSize))
                writeU32(&command, 12, 2)
                writeU32(&command, 16, 0x10000)
                writeU32(&command, 20, 0x10000)
                let nameBytes = Array(name.utf8.prefix(commandSize - dylibCommandSize - 1))
                for (index, byte) in nameBytes.enumerated() {
                    command[dylibCommandSize + index] = byte
                }
                bytes.replaceSubrange(headerEnd..<(headerEnd + commandSize), with: command)
                writeU32(&bytes, 16, parsed.ncmds + 1)
                writeU32(&bytes, 20, parsed.sizeofcmds + UInt32(commandSize))
            } else if let dylinkerOffset = parsed.dylinkerOffset,
                      let dylinkerSize = parsed.dylinkerCommandSize,
                      dylinkerSize >= dylibCommandSize + 2 {
                // Reuse LC_LOAD_DYLINKER when the header has no free space.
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
            } else {
                throw MachOProgramError.noSpaceForID
            }
        }

        do {
            try Data(bytes).write(to: outputURL, options: .atomic)
        } catch {
            throw MachOProgramError.unreadable(error.localizedDescription)
        }
        return entryOffset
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
        var dylinkerOffset: Int?
        var dylinkerCommandSize: Int?
        var firstDataOffset = bytes.count

        for _ in 0..<ncmds {
            guard offset + 8 <= commandsEnd else {
                throw MachOProgramError.truncated
            }
            let cmd = readU32(bytes, offset)
            let cmdSize = Int(readU32(bytes, offset + 4))
            guard cmdSize >= 8, offset + cmdSize <= commandsEnd else {
                throw MachOProgramError.truncated
            }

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
            dylinkerOffset: dylinkerOffset,
            dylinkerCommandSize: dylinkerCommandSize,
            firstDataOffset: firstDataOffset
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
