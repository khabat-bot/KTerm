import Foundation

struct KmDebPayload {
    struct FilePayload {
        let path: String
        let name: String
        let data: Data
    }

    struct Entry {
        enum Kind {
            case regular
            case symlink
        }

        let path: String
        let kind: Kind
        let data: Data?
        let symlinkTarget: String?
        let mode: UInt16
    }

    let executable: FilePayload?
    let libraries: [FilePayload]
    let entries: [Entry]
}

enum KmDebError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message):
            return message
        }
    }
}

// libarchive (system /usr/lib/libarchive.2.dylib) reads the tar payload of a
// .deb, including .tar, .tar.gz, .tar.xz, and .tar.zst compression.
@_silgen_name("archive_read_new")
private func karchive_read_new() -> OpaquePointer?
@_silgen_name("archive_read_support_filter_all")
private func karchive_read_support_filter_all(_ archive: OpaquePointer) -> Int32
@_silgen_name("archive_read_support_format_tar")
private func karchive_read_support_format_tar(_ archive: OpaquePointer) -> Int32
@_silgen_name("archive_read_open_memory")
private func karchive_read_open_memory(_ archive: OpaquePointer, _ buffer: UnsafeRawPointer?, _ size: Int) -> Int32
@_silgen_name("archive_read_next_header")
private func karchive_read_next_header(_ archive: OpaquePointer, _ entry: UnsafeMutablePointer<OpaquePointer?>?) -> Int32
@_silgen_name("archive_entry_pathname")
private func karchive_entry_pathname(_ entry: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("archive_entry_size")
private func karchive_entry_size(_ entry: OpaquePointer) -> Int64
@_silgen_name("archive_entry_filetype")
private func karchive_entry_filetype(_ entry: OpaquePointer) -> UInt16
@_silgen_name("archive_entry_symlink")
private func karchive_entry_symlink(_ entry: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("archive_entry_perm")
private func karchive_entry_perm(_ entry: OpaquePointer) -> UInt16
@_silgen_name("archive_read_data")
private func karchive_read_data(_ archive: OpaquePointer, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int
@_silgen_name("archive_read_free")
private func karchive_read_free(_ archive: OpaquePointer) -> Int32
@_silgen_name("archive_error_string")
private func karchive_error_string(_ archive: OpaquePointer) -> UnsafePointer<CChar>?

@_silgen_name("kterm_km_zstd_decompress")
private func kterm_km_zstd_decompress(
    _ src: UnsafeRawPointer?,
    _ srcSize: Int,
    _ outData: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    _ outSize: UnsafeMutablePointer<Int>?,
    _ message: UnsafeMutablePointer<CChar>?,
    _ messageLen: Int
) -> Int32

@_silgen_name("kterm_km_free")
private func kterm_km_free(_ ptr: UnsafeMutableRawPointer?)

enum KmDeb {
    private static let maxEntrySize = 128 * 1024 * 1024
    private static let archiveOK: Int32 = 0
    private static let archiveEOF: Int32 = 1
    private static let regularFileType: UInt16 = 0o100000
    private static let symlinkFileType: UInt16 = 0o120000

    private static func shouldSkip(_ path: String) -> Bool {
        var relative = path
        if relative.hasPrefix("var/jb/") {
            relative.removeFirst("var/jb/".count)
        }
        return relative.hasPrefix("usr/share/doc/")
            || relative.hasPrefix("usr/share/man/")
            || relative.hasPrefix("usr/share/locale/")
    }

    static func extract(debData: Data, expectedNames: [String]) throws -> KmDebPayload {
        let tarData = try dataArchive(from: debData)
        let expected = Set(expectedNames.map { $0.lowercased() })
        var executableCandidates: [(score: Int, payload: KmDebPayload.FilePayload)] = []
        var libraries: [KmDebPayload.FilePayload] = []
        var entries: [KmDebPayload.Entry] = []

        try tarData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                throw KmDebError.message("the .deb data archive is empty")
            }
            guard let archive = karchive_read_new() else {
                throw KmDebError.message("could not open the .deb data archive")
            }
            defer { _ = karchive_read_free(archive) }
            _ = karchive_read_support_filter_all(archive)
            _ = karchive_read_support_format_tar(archive)
            guard karchive_read_open_memory(archive, base, tarData.count) == archiveOK else {
                throw KmDebError.message("could not read the .deb data archive: \(archiveError(archive))")
            }

            while true {
                var entry: OpaquePointer?
                let result = karchive_read_next_header(archive, &entry)
                if result == archiveEOF {
                    break
                }
                if result != archiveOK {
                    throw KmDebError.message("could not read the .deb data archive: \(archiveError(archive))")
                }
                guard let entry = entry, let pathC = karchive_entry_pathname(entry) else {
                    continue
                }
                let path = normalizePath(String(cString: pathC))
                let type = karchive_entry_filetype(entry)
                let mode = karchive_entry_perm(entry)
                guard !shouldSkip(path) else {
                    continue
                }

                if type == symlinkFileType {
                    if let targetC = karchive_entry_symlink(entry) {
                        let target = String(cString: targetC)
                        if !target.isEmpty {
                            entries.append(KmDebPayload.Entry(
                                path: path,
                                kind: .symlink,
                                data: nil,
                                symlinkTarget: target,
                                mode: mode
                            ))
                        }
                    }
                    continue
                }

                let size = karchive_entry_size(entry)
                guard type == regularFileType, size > 0, size <= Int64(maxEntrySize) else {
                    continue
                }

                let components = path.split(separator: "/").map(String.init)
                guard let baseName = components.last, !baseName.isEmpty else {
                    continue
                }
                let lowerName = baseName.lowercased()
                let parentComponents = components.dropLast()
                let parentDir = parentComponents.last ?? ""
                let inBinDir = parentDir == "bin" || parentDir == "sbin"
                let inLib = parentComponents.contains("lib")
                let looksLikeLibrary = inLib && lowerName.hasSuffix(".dylib")

                let data = try readEntryData(archive, expectedSize: Int(size))
                entries.append(KmDebPayload.Entry(
                    path: path,
                    kind: .regular,
                    data: data,
                    symlinkTarget: nil,
                    mode: mode
                ))
                if looksLikeLibrary && isMachO(data) {
                    libraries.append(KmDebPayload.FilePayload(path: path, name: baseName, data: data))
                }
                if inBinDir, let executableData = machOExecutableSlice(from: data) {
                    var score = 0
                    if expected.contains(lowerName) {
                        score += 100
                    }
                    score += 30
                    if parentDir == "bin" && parentComponents.contains("usr") {
                        score += 5
                    }
                    executableCandidates.append((
                        score: score,
                        payload: KmDebPayload.FilePayload(path: path, name: baseName, data: executableData)
                    ))
                }
            }
        }

        let executable: KmDebPayload.FilePayload?
        if let best = executableCandidates.max(by: { left, right in
            if left.score != right.score { return left.score < right.score }
            return left.payload.path < right.payload.path
        }) {
            executable = best.payload
        } else {
            executable = nil
        }

        if entries.isEmpty && executable == nil && libraries.isEmpty {
            throw KmDebError.message("no files found in the .deb")
        }
        return KmDebPayload(executable: executable, libraries: libraries, entries: entries)
    }

    static func dataArchive(from debData: Data) throws -> Data {
        let bytes = [UInt8](debData)
        guard bytes.count >= 8, String(decoding: bytes[0..<8], as: UTF8.self) == "!<arch>\n" else {
            throw KmDebError.message("not a Debian package (bad ar header)")
        }
        var offset = 8
        while offset + 60 <= bytes.count {
            let nameBytes = bytes[offset..<(offset + 16)]
            let rawName = String(decoding: nameBytes, as: UTF8.self)
            var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.hasSuffix("/") {
                name.removeLast()
            }
            let sizeText = String(decoding: bytes[(offset + 48)..<(offset + 58)], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let size = Int(sizeText), size >= 0 else {
                throw KmDebError.message("the .deb has a bad ar member header")
            }
            let dataStart = offset + 60
            guard dataStart + size <= bytes.count else {
                throw KmDebError.message("the .deb is truncated")
            }
            if name.hasPrefix("data.tar") {
                let member = Data(bytes[dataStart..<(dataStart + size)])
                if name.hasSuffix(".zst") || isZstd(member) {
                    return try decompressZstd(member)
                }
                return member
            }
            offset = dataStart + size
            if size % 2 == 1 {
                offset += 1
            }
        }
        throw KmDebError.message("the .deb has no data.tar archive")
    }

    private static func readEntryData(_ archive: OpaquePointer, expectedSize: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(expectedSize)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count: Int = buffer.withUnsafeMutableBytes { raw in
                karchive_read_data(archive, raw.baseAddress, raw.count)
            }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                break
            } else {
                throw KmDebError.message("could not read a file from the .deb data archive: \(archiveError(archive))")
            }
        }
        return data
    }

    private static func isZstd(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let start = data.startIndex
        return data[start] == 0x28 && data[start + 1] == 0xb5 && data[start + 2] == 0x2f && data[start + 3] == 0xfd
    }

    static func decompressZstd(_ data: Data) throws -> Data {
        var output: UnsafeMutablePointer<UInt8>?
        var outputSize = 0
        var message = [CChar](repeating: 0, count: 512)
        let result: Int32 = data.withUnsafeBytes { raw in
            message.withUnsafeMutableBufferPointer { buffer in
                kterm_km_zstd_decompress(
                    raw.baseAddress,
                    raw.count,
                    &output,
                    &outputSize,
                    buffer.baseAddress,
                    buffer.count
                )
            }
        }
        if result != 0 {
            let text = String(cString: message)
            throw KmDebError.message("could not decompress zstd data: \(text.isEmpty ? "unknown error" : text)")
        }
        guard let pointer = output else {
            throw KmDebError.message("could not decompress zstd data")
        }
        defer { kterm_km_free(pointer) }
        return Data(bytes: pointer, count: outputSize)
    }

    private static func archiveError(_ archive: OpaquePointer) -> String {
        if let message = karchive_error_string(archive) {
            let text = String(cString: message).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                return text
            }
        }
        return "unknown archive error"
    }

    private static func normalizePath(_ raw: String) -> String {
        var path = raw
        while path.hasPrefix("./") {
            path.removeFirst(2)
        }
        if path.hasPrefix("/") {
            path.removeFirst()
        }
        return path
    }

    private static func isMachO(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let magic = readU32LE(data, 0)
        if magic == 0xfeedfacf {
            return true
        }
        let beMagic = readU32BE(data, 0)
        return beMagic == 0xcafebabe || beMagic == 0xcafebabf
    }

    // Returns an arm64 MH_EXECUTE slice, extracting it from a fat binary when needed.
    static func machOExecutableSlice(from data: Data) -> Data? {
        guard data.count >= 32 else { return nil }
        let magicLE = readU32LE(data, 0)
        if magicLE == 0xfeedfacf {
            let cpuType = readU32LE(data, 4)
            let fileType = readU32LE(data, 12)
            guard cpuType == 0x0100000c, fileType == 2 else { return nil }
            return data
        }

        let magicBE = readU32BE(data, 0)
        let is64: Bool
        if magicBE == 0xcafebabe {
            is64 = false
        } else if magicBE == 0xcafebabf {
            is64 = true
        } else {
            return nil
        }
        guard data.count >= 8 else { return nil }
        let count = Int(readU32BE(data, 4))
        guard count > 0, count < 64 else { return nil }
        let entrySize = is64 ? 32 : 20
        for index in 0..<count {
            let base = 8 + index * entrySize
            guard base + entrySize <= data.count else { return nil }
            let cpuType = readU32BE(data, base)
            guard cpuType == 0x0100000c else { continue }
            let offset: UInt64
            let size: UInt64
            if is64 {
                offset = readU64BE(data, base + 8)
                size = readU64BE(data, base + 16)
            } else {
                offset = UInt64(readU32BE(data, base + 8))
                size = UInt64(readU32BE(data, base + 12))
            }
            guard offset <= UInt64(data.count), size <= UInt64(data.count) - offset else {
                return nil
            }
            let start = Int(offset)
            let end = start + Int(size)
            guard end - start >= 32 else { return nil }
            let slice = data.subdata(in: start..<end)
            guard readU32LE(slice, 0) == 0xfeedfacf,
                  readU32LE(slice, 4) == 0x0100000c,
                  readU32LE(slice, 12) == 2 else {
                return nil
            }
            return slice
        }
        return nil
    }

    private static func readU32LE(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        let start = data.startIndex + offset
        return UInt32(data[start])
            | (UInt32(data[start + 1]) << 8)
            | (UInt32(data[start + 2]) << 16)
            | (UInt32(data[start + 3]) << 24)
    }

    private static func readU32BE(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        let start = data.startIndex + offset
        return (UInt32(data[start]) << 24)
            | (UInt32(data[start + 1]) << 16)
            | (UInt32(data[start + 2]) << 8)
            | UInt32(data[start + 3])
    }

    private static func readU64BE(_ data: Data, _ offset: Int) -> UInt64 {
        guard offset + 8 <= data.count else { return 0 }
        let high = UInt64(readU32BE(data, offset))
        let low = UInt64(readU32BE(data, offset + 4))
        return (high << 32) | low
    }
}
