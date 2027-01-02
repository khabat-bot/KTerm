import Foundation
import Darwin
import CryptoKit

// CI test for the km package manager. Uses a synthetic repository and .deb
// files so it runs without network access.
// Compile with: swiftc app/KTerm/MachOProgram.swift app/KTerm/KmDeb.swift \
//   app/KTerm/Km.swift sample/km/main.swift -larchive -o km-test

func fail(_ message: String) -> Never {
    let text = "km test failed: " + message + "\n"
    FileHandle.standardError.write(Data(text.utf8))
    exit(1)
}

func check(_ condition: Bool, _ message: String) {
    if !condition {
        fail(message)
    }
}

func checkContains(_ lines: [String], _ needle: String, _ context: String) {
    if !lines.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) {
        fail("\(context): missing \(needle.debugDescription) in \(lines)")
    }
}

func appendU32LE(_ data: inout Data, _ value: UInt32) {
    var v = value.littleEndian
    withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
}

func appendU64LE(_ data: inout Data, _ value: UInt64) {
    var v = value.littleEndian
    withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
}

func segmentCommand(name: String, vmaddr: UInt64, vmsize: UInt64, fileoff: UInt64, filesize: UInt64, maxprot: UInt32, initprot: UInt32) -> Data {
    var data = Data()
    appendU32LE(&data, 0x19)
    appendU32LE(&data, 72)
    var nameBytes = [UInt8](repeating: 0, count: 16)
    for (i, byte) in Array(name.utf8).prefix(16).enumerated() {
        nameBytes[i] = byte
    }
    data.append(contentsOf: nameBytes)
    appendU64LE(&data, vmaddr)
    appendU64LE(&data, vmsize)
    appendU64LE(&data, fileoff)
    appendU64LE(&data, filesize)
    appendU32LE(&data, maxprot)
    appendU32LE(&data, initprot)
    appendU32LE(&data, 0)
    appendU32LE(&data, 0)
    return data
}

func makeSyntheticExecutable() -> Data {
    var data = Data()
    appendU32LE(&data, 0xfeedfacf)
    appendU32LE(&data, 0x0100000c)
    appendU32LE(&data, 0)
    appendU32LE(&data, 2)
    appendU32LE(&data, 3)
    appendU32LE(&data, 72 + 72 + 24)
    appendU32LE(&data, 0)
    appendU32LE(&data, 0)
    data.append(segmentCommand(name: "__PAGEZERO", vmaddr: 0, vmsize: 0x100000000, fileoff: 0, filesize: 0, maxprot: 0, initprot: 0))
    data.append(segmentCommand(name: "__TEXT", vmaddr: 0x100000000, vmsize: 0x4000, fileoff: 0, filesize: 0x1000, maxprot: 5, initprot: 5))
    appendU32LE(&data, 0x80000028)
    appendU32LE(&data, 24)
    appendU64LE(&data, 0x1000)
    appendU64LE(&data, 0)
    check(data.count == 200, "synthetic Mach-O header size")
    data.append(Data(repeating: 0, count: 4096 - data.count))
    return data
}

func makeTar(path: String, fileData: Data) -> Data {
    var header = [UInt8](repeating: 0, count: 512)
    func put(_ text: String, at offset: Int, max: Int) {
        let bytes = Array(text.utf8)
        for i in 0..<min(bytes.count, max) {
            header[offset + i] = bytes[i]
        }
    }
    put(path, at: 0, max: 100)
    put("0000755", at: 100, max: 8)
    put("0000000", at: 108, max: 8)
    put("0000000", at: 116, max: 8)
    put(String(format: "%011o", fileData.count), at: 124, max: 12)
    put("00000000000", at: 136, max: 12)
    header.replaceSubrange(148..<156, with: [UInt8](repeating: 32, count: 8))
    header[156] = 48
    put("ustar", at: 257, max: 5)
    header[262] = 0
    put("00", at: 263, max: 2)
    var sum = 0
    for byte in header {
        sum += Int(byte)
    }
    put(String(format: "%06o", sum), at: 148, max: 7)
    header[154] = 0
    header[155] = 32

    var tar = Data(header)
    tar.append(fileData)
    let remainder = fileData.count % 512
    if remainder != 0 {
        tar.append(Data(repeating: 0, count: 512 - remainder))
    }
    tar.append(Data(repeating: 0, count: 1024))
    return tar
}

func arHeader(name: String, size: Int) -> Data {
    var header = [UInt8](repeating: 32, count: 60)
    func put(_ text: String, at offset: Int, max: Int) {
        let bytes = Array(text.utf8)
        for i in 0..<min(bytes.count, max) {
            header[offset + i] = bytes[i]
        }
    }
    put(name, at: 0, max: 16)
    put("0", at: 16, max: 12)
    put("0", at: 28, max: 6)
    put("0", at: 34, max: 6)
    put("100644", at: 40, max: 8)
    put(String(size), at: 48, max: 10)
    header[58] = 96
    header[59] = 10
    return Data(header)
}

func makeDeb(commandName: String, executable: Data) -> Data {
    var ar = Data("!<arch>\n".utf8)
    let debianBinary = Data("2.0\n".utf8)
    ar.append(arHeader(name: "debian-binary", size: debianBinary.count))
    ar.append(debianBinary)
    let tar = makeTar(path: "./var/jb/usr/bin/\(commandName)", fileData: executable)
    ar.append(arHeader(name: "data.tar", size: tar.count))
    ar.append(tar)
    if tar.count % 2 == 1 {
        ar.append(Data([0x0a]))
    }
    return ar
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

let fm = FileManager.default
let docs = fm.temporaryDirectory.appendingPathComponent("km-test-\(UUID().uuidString)", isDirectory: true)
try! fm.createDirectory(at: docs, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: docs) }

let executable = makeSyntheticExecutable()
let fastfetchDeb = makeDeb(commandName: "fastfetch", executable: executable)
let depDeb = makeDeb(commandName: "depbin", executable: executable)
let needsDepDeb = makeDeb(commandName: "needsdep", executable: executable)
let fastfetchSHA = sha256Hex(fastfetchDeb)
let depSHA = sha256Hex(depDeb)
let needsDepSHA = sha256Hex(needsDepDeb)

// Index parser: selects the newest iphoneos-arm64 entry, ignores arm64e, and resolves the Name alias.
let indexText = """
Package: wiki.qaq.fastfetch
Architecture: iphoneos-arm64
Version: 2.73.1-1
Name: fastfetch
Depends: firmware (>= 15.0)
Filename: debs/fastfetch-old.deb
Size: 100
SHA256: \(String(repeating: "1", count: 64))
Description: Old fastfetch

Package: wiki.qaq.fastfetch
Architecture: iphoneos-arm64e
Version: 9.9.9
Name: fastfetch
Depends: firmware (>= 15.0)
Filename: debs/fastfetch-e.deb
SHA256: \(String(repeating: "2", count: 64))
Description: arm64e build

Package: wiki.qaq.fastfetch
Architecture: iphoneos-arm64
Version: 2.74.0
Name: fastfetch
Depends: firmware (>= 15.0)
Filename: debs/fastfetch.deb
Size: 200
SHA256: \(fastfetchSHA)
Description: System information, printed prettily

Package: dep.pkg
Architecture: iphoneos-arm64
Version: 1.0
Name: depbin
Filename: debs/dep.deb
SHA256: \(depSHA)
Description: Test dependency

Package: needs.dep
Architecture: iphoneos-arm64
Version: 1.0
Name: needsdep
Depends: firmware (>= 15.0), depbin
Filename: debs/needsdep.deb
SHA256: \(needsDepSHA)
Description: Package with a dependency

Package: missing.dep
Architecture: iphoneos-arm64
Version: 1.0
Name: missingdep
Depends: firmware (>= 15.0), nonexistentlib (>= 1.0)
Filename: debs/missingdep.deb
SHA256: \(depSHA)
Description: Package with a missing dependency

Package: badsha.pkg
Architecture: iphoneos-arm64
Version: 1.0
Name: badsha
Filename: debs/badsha.deb
SHA256: \(String(repeating: "0", count: 64))
Description: Bad digest package

Package: self.dep
Architecture: iphoneos-arm64
Version: 1.0
Name: selfdep
Depends: self.dep, firmware (>= 15.0)
Filename: debs/dep.deb
SHA256: \(depSHA)
Description: Package that depends on itself

Package: cyc.a
Architecture: iphoneos-arm64
Version: 1.0
Name: cyca
Depends: cyc.b
Filename: debs/dep.deb
SHA256: \(depSHA)
Description: Dependency cycle A

Package: cyc.b
Architecture: iphoneos-arm64
Version: 1.0
Name: cycb
Depends: cyc.a
Filename: debs/dep.deb
SHA256: \(depSHA)
Description: Dependency cycle B
"""

let repoBase = URL(string: "https://repo.example/root/")!
let parsed = try! KmIndex.parsePackages(text: indexText, repoBase: repoBase)
let fastfetch = KmIndex.findPackage("fastfetch", in: parsed)
check(fastfetch != nil, "find package by Name alias")
check(fastfetch?.package == "wiki.qaq.fastfetch", "fastfetch package id")
check(fastfetch?.version == "2.74.0", "newest arm64 version selected")
check(fastfetch?.url == "https://repo.example/root/debs/fastfetch.deb", "relative Filename resolved")
check(KmIndex.compareVersions("2.74.0", "2.73.1-1") > 0, "version compare newer")
check(KmIndex.compareVersions("2.73.1-1", "2.73.1") > 0, "version compare revision")
check(KmIndex.compareVersions("1:1.0", "2.0") > 0, "version compare epoch")
check(KmIndex.dependencyGroups(fastfetch!).count == 1, "firmware dependency parsed")

// Dependencies: missing dependencies are named, present ones are pulled first.
let missingPlanFailed: Bool
do {
    _ = try KmIndex.resolveInstallPlan(queries: ["missingdep"], packages: parsed, installed: [])
    missingPlanFailed = false
} catch {
    missingPlanFailed = error.localizedDescription.contains("nonexistentlib")
}
check(missingPlanFailed, "missing dependency is named")

let depPlan = try! KmIndex.resolveInstallPlan(queries: ["needsdep"], packages: parsed, installed: [])
check(depPlan.map { $0.package } == ["dep.pkg", "needs.dep"], "dependency installed before dependent")

let selfPlan = try! KmIndex.resolveInstallPlan(queries: ["selfdep"], packages: parsed, installed: [])
check(selfPlan.map { $0.package } == ["self.dep"], "self dependency resolves")

let cyclePlan = try! KmIndex.resolveInstallPlan(queries: ["cyca"], packages: parsed, installed: [])
check(Set(cyclePlan.map { $0.package }) == Set(["cyc.a", "cyc.b"]), "dependency cycle resolves")

// Deb extraction from an ar + tar .deb.
let payload = try! KmDeb.extract(debData: fastfetchDeb, expectedNames: ["fastfetch"])
check(payload.executable?.name == "fastfetch", "extract executable name")
check(payload.executable?.data == executable, "extract executable bytes")

let rewritten = try! MachOProgram.patchedLoadCommandsData(executable, libraryDirectory: "/var/mobile/Documents/lib")
check(rewritten.count == executable.count, "load command rewrite keeps file offsets")
check(rewritten.range(of: Data("/var/mobile/Documents/lib".utf8)) != nil, "library rpath added")

// Full command flow with a fake in-memory repository.
let store = KmStore(documentsURL: docs)
try! store.saveRepositories(["https://repo.example/root/"])
let indexURL = "https://repo.example/root/Packages"
let downloads: [String: Data] = [
    indexURL: Data(indexText.utf8),
    "https://repo.example/root/debs/fastfetch.deb": fastfetchDeb,
    "https://repo.example/root/debs/dep.deb": depDeb,
    "https://repo.example/root/debs/needsdep.deb": needsDepDeb,
    "https://repo.example/root/debs/badsha.deb": depDeb,
]
let fetch: (URL) throws -> Data = { url in
    if let data = downloads[url.absoluteString] {
        return data
    }
    throw KmError.message("unexpected URL \(url.absoluteString)")
}

func runKm(_ arguments: [String]) -> (lines: [String], error: Bool) {
    var lines: [String] = []
    var sawError = false
    Km.execute(arguments: arguments, documentsURL: docs, emit: { line, isError in
        lines.append(line)
        if isError { sawError = true }
    }, download: fetch)
    return (lines, sawError)
}

let updateResult = runKm(["update"])
check(!updateResult.error, "km update succeeds")
checkContains(updateResult.lines, "Updated package index", "km update")

let searchResult = runKm(["search", "fastfetch"])
check(!searchResult.error, "km search succeeds")
checkContains(searchResult.lines, "wiki.qaq.fastfetch 2.74.0", "km search")

let infoResult = runKm(["info", "fastfetch"])
check(!infoResult.error, "km info succeeds")
checkContains(infoResult.lines, "Version: 2.74.0", "km info")
checkContains(infoResult.lines, "SHA256: \(fastfetchSHA)", "km info sha")

let addResult = runKm(["add", "fastfetch"])
check(!addResult.error, "km add succeeds")
check(fm.fileExists(atPath: docs.appendingPathComponent("bin/fastfetch").path), "km add installs bin/fastfetch")

let listResult = runKm(["list"])
checkContains(listResult.lines, "wiki.qaq.fastfetch 2.74.0 [fastfetch]", "km list")

let depAddResult = runKm(["add", "needsdep"])
check(!depAddResult.error, "km add pulls dependency")
check(fm.fileExists(atPath: docs.appendingPathComponent("bin/depbin").path), "dependency binary installed")
check(fm.fileExists(atPath: docs.appendingPathComponent("bin/needsdep").path), "dependent binary installed")

let missingResult = runKm(["add", "missingdep"])
check(missingResult.error, "missing dependency is an error")
checkContains(missingResult.lines, "missing dependency: nonexistentlib", "missing dependency message")

let badSHA = runKm(["add", "badsha"])
check(badSHA.error, "bad SHA is an error")
checkContains(badSHA.lines, "SHA256 mismatch", "sha mismatch message")

let delResult = runKm(["del", "fastfetch"])
check(!delResult.error, "km del succeeds")
check(!fm.fileExists(atPath: docs.appendingPathComponent("bin/fastfetch").path), "km del removes bin/fastfetch")
let listAfter = runKm(["list"])
check(!listAfter.lines.contains(where: { $0.contains("fastfetch") }), "km list after del")

let repoAdd = runKm(["repo", "add", "https://example.com/repo"])
check(!repoAdd.error, "km repo add succeeds")
let repoList = runKm(["repo", "list"])
checkContains(repoList.lines, "https://example.com/repo/", "km repo list")

// Debian dists/ repository indexes (Procursus layout) work as well as a flat Packages file.
let distsDocs = fm.temporaryDirectory.appendingPathComponent("km-dists-test-\(UUID().uuidString)", isDirectory: true)
try! fm.createDirectory(at: distsDocs, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: distsDocs) }
let distsStore = KmStore(documentsURL: distsDocs)
try! distsStore.saveRepositories(["https://dists.example/"])
let distsHTML = "<a href=\"../\">../</a><a href=\"3000/\">3000/</a>"
let distsIndex = """
Package: dists.tool
Architecture: iphoneos-arm64
Version: 1.0
Name: diststool
Filename: pool/main/dists.tool_1.0_iphoneos-arm64.deb
SHA256: \(depSHA)
Description: Tool from a dists repository
"""
let distsFetch: (URL) throws -> Data = { url in
    switch url.absoluteString {
    case "https://dists.example/Packages":
        throw KmError.message("HTTP 404 Not Found")
    case "https://dists.example/dists/":
        return Data(distsHTML.utf8)
    case "https://dists.example/dists/3000/Release":
        return Data("Components: main\n".utf8)
    case "https://dists.example/dists/3000/main/binary-iphoneos-arm64/Packages":
        return Data(distsIndex.utf8)
    default:
        throw KmError.message("unexpected URL \(url.absoluteString)")
    }
}
var distsLines: [String] = []
var distsError = false
Km.execute(arguments: ["update"], documentsURL: distsDocs, emit: { line, isError in
    distsLines.append(line)
    if isError { distsError = true }
}, download: distsFetch)
check(!distsError, "dists update succeeds: \(distsLines)")
checkContains(distsLines, "dists/3000", "dists update source")
let distsPackages = try! distsStore.loadPackages()
check(KmIndex.findPackage("diststool", in: distsPackages)?.package == "dists.tool", "dists package indexed")

// Optional: test an actual fastfetch .deb passed by CI.
if CommandLine.arguments.count > 1 {
    let debURL = URL(fileURLWithPath: CommandLine.arguments[1])
    let debData = try! Data(contentsOf: debURL)
    let realPayload = try! KmDeb.extract(debData: debData, expectedNames: ["fastfetch"])
    guard let exe = realPayload.executable else {
        fail("real fastfetch deb has no executable")
    }
    check(exe.name == "fastfetch", "real fastfetch binary name")
    let tempDir = fm.temporaryDirectory.appendingPathComponent("km-real-\(UUID().uuidString)", isDirectory: true)
    try! fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }
    let tempBinary = tempDir.appendingPathComponent("fastfetch")
    let patchedBinary = tempDir.appendingPathComponent("fastfetch-patched")
    try! exe.data.write(to: tempBinary)
    let entry = try! MachOProgram.patchExecutable(
        inputURL: tempBinary,
        outputURL: patchedBinary,
        installName: "fastfetch",
        libraryDirectory: "/var/mobile/Documents/lib"
    )
    let patchedData = try! Data(contentsOf: patchedBinary)
    check(patchedData.range(of: Data("/var/mobile/Documents/lib".utf8)) != nil, "real fastfetch gets the library rpath")
    let patchedInfo = try! MachOProgram.inspect(url: patchedBinary)
    check(patchedInfo.isDylib && patchedInfo.entryOffset == entry && entry > 0, "real fastfetch patches into a dylib with LC_MAIN")
    print("real fastfetch deb test passed: entryoff \(entry)")
}

print("km tests passed")
