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

func buildPlatform(of url: URL) -> UInt32? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    let bytes = Array(data)
    guard bytes.count >= 32 else { return nil }
    let ncmds = Int(readU32(bytes, 16))
    var offset = 32
    for _ in 0..<ncmds {
        guard offset + 8 <= bytes.count else { return nil }
        let cmd = readU32(bytes, offset)
        let size = Int(readU32(bytes, offset + 4))
        guard size >= 8, offset + size <= bytes.count else { return nil }
        if cmd == 0x32, size >= 24 {
            return readU32(bytes, offset + 8)
        }
        if cmd == 0x25 {
            return 2
        }
        if cmd == 0x24 {
            return 1
        }
        offset += size
    }
    return nil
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
    let beforePlatform = buildPlatform(of: input)
    let afterPlatform = buildPlatform(of: output)
    if beforePlatform == 1 && afterPlatform != 2 {
        fail("macOS platform was not retargeted to iOS")
    }
    if beforePlatform == 7 && afterPlatform != 7 {
        fail("iOS Simulator platform should be kept as is")
    }
    print("macho patch test passed: entryoff \(patchedEntry), platform \(beforePlatform ?? 0) -> \(afterPlatform ?? 0)")
} catch {
    fail(error.localizedDescription)
}
