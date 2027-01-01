import Foundation
import Darwin

// CI test for IpaArchive: extracts and validates the sample guest IPA and
// checks FairPlay encryption detection. Compile with:
// swiftc app/KTerm/MachOProgram.swift app/KTerm/IpaArchive.swift sample/ipa/main.swift -larchive -o ipa-test

func fail(_ message: String) -> Never {
    let text = "ipa test failed: " + message + "\n"
    FileHandle.standardError.write(Data(text.utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else {
    fail("usage: ipa-test <sample.ipa>")
}
let ipaURL = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
let staging = fm.temporaryDirectory.appendingPathComponent("kterm-ipa-test-\(UUID().uuidString)", isDirectory: true)
defer { try? fm.removeItem(at: staging) }

do {
    let appURL = try IpaArchive.extractAppBundle(ipaURL: ipaURL, stagingDirectory: staging)
    let info = try IpaArchive.readInfoPlist(appBundleURL: appURL)
    guard let bundleID = IpaArchive.bundleIdentifier(from: info), bundleID == "com.khabat.kterm.sampleguest" else {
        fail("unexpected bundle id")
    }
    guard let executableName = IpaArchive.executableName(from: info) else {
        fail("missing executable name")
    }
    let executableURL = appURL.appendingPathComponent(executableName)
    guard fm.fileExists(atPath: appURL.appendingPathComponent("Greeting.txt").path) else {
        fail("missing bundled resource")
    }
    _ = try IpaArchive.prepareMainExecutable(executableURL: executableURL)
    let patched = staging.appendingPathComponent("patched")
    let entry = try MachOProgram.patchExecutable(inputURL: executableURL, outputURL: patched, installName: executableName)
    guard entry > 0 else { fail("missing LC_MAIN entry") }
    let patchedInfo = try MachOProgram.inspect(url: patched)
    guard patchedInfo.isDylib, patchedInfo.entryOffset == entry else { fail("patch result") }

    // A Mach-O with LC_ENCRYPTION_INFO_64 cryptid 1 is detected as FairPlay encrypted.
    var encrypted = Data()
    func add32(_ value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { encrypted.append(contentsOf: $0) }
    }
    add32(0xfeedfacf); add32(0x0100000c); add32(0); add32(2)
    add32(1); add32(24); add32(0); add32(0)
    add32(0x21); add32(24); add32(0x4000); add32(0x1000); add32(1); add32(0)
    encrypted.append(Data(repeating: 0, count: 4096 - encrypted.count))
    let encInfo = try IpaArchive.inspectExecutable(encrypted)
    guard encInfo.encryptionID == 1 else { fail("FairPlay crypto id not detected") }
    print("ipa archive test passed: entryoff \(entry)")
} catch {
    fail(error.localizedDescription)
}
