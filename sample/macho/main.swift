import Foundation
import Darwin

// CI test for MachOProgram: patches an arm64 iOS MH_EXECUTE into an MH_DYLIB.
// Compile with: swiftc app/KTerm/MachOProgram.swift sample/macho/main.swift -o macho-test

func fail(_ message: String) -> Never {
    let text = "macho test failed: " + message + "\n"
    FileHandle.standardError.write(Data(text.utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else {
    fail("usage: macho-test <input executable> <output dylib>")
}

func readU32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
}

func loadCommandSummary(of url: URL) -> (platform: UInt32?, uuids: Int) {
    guard let data = try? Data(contentsOf: url) else { return (nil, 0) }
    let bytes = Array(data)
    guard bytes.count >= 32 else { return (nil, 0) }
    let ncmds = Int(readU32(bytes, 16))
    var offset = 32
    var platform: UInt32?
    var uuids = 0
    for _ in 0..<ncmds {
        guard offset + 8 <= bytes.count else { break }
        let cmd = readU32(bytes, offset)
        let size = Int(readU32(bytes, offset + 4))
        guard size >= 8, offset + size <= bytes.count else { break }
        if cmd == 0x32, size >= 24 {
            platform = readU32(bytes, offset + 8)
        } else if cmd == 0x1b {
            uuids += 1
        } else if cmd == 0x25 {
            platform = 2
        } else if cmd == 0x24 {
            platform = 1
        }
        offset += size
    }
    return (platform, uuids)
}

let input = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])

do {
    let before = try MachOProgram.inspect(url: input)
    guard before.isExecutable else {
        fail("input is not MH_EXECUTE")
    }
    guard let beforeEntry = before.entryOffset, beforeEntry > 0 else {
        fail("input has no LC_MAIN entryoff")
    }
    let patchedEntry = try MachOProgram.patchExecutable(
        inputURL: input,
        outputURL: output,
        installName: input.lastPathComponent
    )
    guard patchedEntry == beforeEntry else {
        fail("entryoff changed")
    }
    let after = try MachOProgram.inspect(url: output)
    guard after.isDylib else {
        fail("patched file is not MH_DYLIB")
    }
    guard after.entryOffset == beforeEntry else {
        fail("patched file lost LC_MAIN entryoff")
    }
    let beforeInfo = loadCommandSummary(of: input)
    let afterInfo = loadCommandSummary(of: output)
    if beforeInfo.platform == 1 && afterInfo.platform != 2 {
        fail("macOS platform was not retargeted to iOS")
    }
    if beforeInfo.platform == 7 && afterInfo.platform != 7 {
        fail("iOS Simulator platform should be kept as is")
    }
    if afterInfo.uuids != 1 {
        fail("patched file has \(afterInfo.uuids) LC_UUID commands, expected 1")
    }
    print("macho patch test passed: entryoff \(patchedEntry), platform \(beforeInfo.platform ?? 0) -> \(afterInfo.platform ?? 0)")
} catch {
    fail(error.localizedDescription)
}
