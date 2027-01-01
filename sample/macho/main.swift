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
    print("macho patch test passed: entryoff \(patchedEntry)")
} catch {
    fail(error.localizedDescription)
}
