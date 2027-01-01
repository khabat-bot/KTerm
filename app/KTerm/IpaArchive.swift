import Foundation

enum IpaError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message):
            return message
        }
    }
}

struct IpaExecutableInfo {
    let slice: Data
    let wasFat: Bool
    let encryptionID: UInt32
    let fileType: UInt32
    let cryptid: UInt32
}

enum IpaArchive {
    private static let archiveOK: Int32 = 0
    private static let archiveEOF: Int32 = 1
    private static let regularFileType: UInt16 = 0o100000
    private static let directoryType: UInt16 = 0o040000
    private static let symlinkType: UInt16 = 0o120000
    private static let maxEntrySize: Int64 = 512 * 1024 * 1024

    static func extractAppBundle(ipaURL: URL, stagingDirectory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let standardizedStaging = stagingDirectory.standardizedFileURL

        var archiveErrorText: String?
        ipaURL.path.withCString { cPath in
            guard let archive = ipa_archive_read_new() else {
                archiveErrorText = "could not open the IPA archive"
                return
            }
            defer { _ = ipa_archive_read_free(archive) }
            _ = ipa_archive_read_support_filter_all(archive)
            _ = ipa_archive_read_support_format_zip(archive)
            guard ipa_archive_read_open_filename(archive, cPath, 64 * 1024) == archiveOK else {
                archiveErrorText = "not a valid IPA file: \(ipaArchiveError(archive))"
                return
            }

            while true {
                var entry: OpaquePointer?
                let result = ipa_archive_read_next_header(archive, &entry)
                if result == archiveEOF {
                    break
                }
                if result != archiveOK {
                    archiveErrorText = "could not read IPA archive: \(ipaArchiveError(archive))"
                    return
                }
                guard let entry = entry, let pathC = ipa_archive_entry_pathname(entry) else {
                    continue
                }
                let rawPath = String(cString: pathC)
                var normalized = rawPath
                while normalized.hasPrefix("./") {
                    normalized.removeFirst(2)
                }
                if normalized.hasPrefix("/") {
                    normalized.removeFirst()
                }
                let components = normalized.split(separator: "/").map(String.init)
                if components.isEmpty || components.contains("..") {
                    archiveErrorText = "the IPA contains an unsafe path: \(rawPath)"
                    return
                }
                var destination = standardizedStaging
                for component in components {
                    destination.appendPathComponent(component)
                }
                destination = destination.standardizedFileURL
                guard destination.path == standardizedStaging.path || destination.path.hasPrefix(standardizedStaging.path + "/") else {
                    archiveErrorText = "the IPA contains a path outside the app: \(rawPath)"
                    return
                }

                let type = ipa_archive_entry_filetype(entry)
                let mode = ipa_archive_entry_perm(entry)
                if type == directoryType {
                    do {
                        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                        try? fm.setAttributes([.posixPermissions: NSNumber(value: mode == 0 ? 0o755 : mode)], ofItemAtPath: destination.path)
                    } catch {
                        archiveErrorText = "could not create folder in IPA: \(error.localizedDescription)"
                        return
                    }
                    continue
                }
                if type == symlinkType {
                    if let linkC = ipa_archive_entry_symlink(entry) {
                        let target = String(cString: linkC)
                        let targetComponents = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                        // Only keep relative symlinks that stay inside the app bundle.
                        if !target.hasPrefix("/") && !targetComponents.contains("..") {
                            let parent = destination.deletingLastPathComponent()
                            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
                            try? fm.removeItem(at: destination)
                            try? fm.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
                        }
                    }
                    continue
                }
                guard type == regularFileType else {
                    continue
                }
                let size = ipa_archive_entry_size(entry)
                if size > maxEntrySize {
                    archiveErrorText = "an IPA file is too large: \(rawPath)"
                    return
                }
                let parent = destination.deletingLastPathComponent()
                do {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                } catch {
                    archiveErrorText = "could not create folder in IPA: \(error.localizedDescription)"
                    return
                }
                guard fm.createFile(atPath: destination.path, contents: nil) else {
                    archiveErrorText = "could not write \(rawPath)"
                    return
                }
                do {
                    let handle = try FileHandle(forWritingTo: destination)
                    defer { try? handle.close() }
                    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                    while true {
                        let count: Int = buffer.withUnsafeMutableBytes { raw in
                            ipa_archive_read_data(archive, raw.baseAddress, raw.count)
                        }
                        if count > 0 {
                            try handle.write(contentsOf: Data(buffer[0..<count]))
                        } else if count == 0 {
                            break
                        } else {
                            archiveErrorText = "could not read \(rawPath): \(ipaArchiveError(archive))"
                            return
                        }
                    }
                } catch {
                    archiveErrorText = "could not write \(rawPath): \(error.localizedDescription)"
                    return
                }
                let permissions = mode == 0 ? 0o644 : mode
                try? fm.setAttributes([.posixPermissions: NSNumber(value: permissions)], ofItemAtPath: destination.path)
            }
        }

        if let error = archiveErrorText {
            throw IpaError.message(error)
        }

        let payloadURL = stagingDirectory.appendingPathComponent("Payload", isDirectory: true)
        guard fm.fileExists(atPath: payloadURL.path) else {
            throw IpaError.message("not a valid IPA: no Payload folder")
        }
        let payloadItems = (try? fm.contentsOfDirectory(at: payloadURL, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
        let apps = payloadItems.filter { url in
            var isDir: ObjCBool = false
            return url.pathExtension.lowercased() == "app"
                && fm.fileExists(atPath: url.path, isDirectory: &isDir)
                && isDir.boolValue
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard let appURL = apps.first else {
            throw IpaError.message("not a valid IPA: no Payload/*.app bundle")
        }
        if apps.count > 1 {
            throw IpaError.message("this IPA contains more than one app in Payload")
        }
        return appURL
    }

    static func prepareMainExecutable(executableURL: URL) throws -> IpaExecutableInfo {
        let data: Data
        do {
            data = try Data(contentsOf: executableURL)
        } catch {
            throw IpaError.message("could not read the app executable: \(error.localizedDescription)")
        }
        let info = try inspectExecutable(data)
        if info.encryptionID != 0 || info.cryptid != 0 {
            throw IpaError.message("this is a FairPlay-encrypted App Store IPA (cryptid \(info.encryptionID)). It cannot run inside KTerm; use a decrypted IPA.")
        }
        if info.wasFat {
            do {
                try info.slice.write(to: executableURL, options: .atomic)
            } catch {
                throw IpaError.message("could not prepare the arm64 executable: \(error.localizedDescription)")
            }
        }
        return info
    }

    static func inspectExecutable(_ data: Data) throws -> IpaExecutableInfo {
        guard data.count >= 32 else {
            throw IpaError.message("the app executable is not a valid Mach-O file")
        }
        let magicLE = readU32LE(data, 0)
        if magicLE == 0xfeedfacf {
            let cpuType = readU32LE(data, 4)
            guard cpuType == 0x0100000c else {
                throw IpaError.message("the app executable is not arm64")
            }
            let fileType = readU32LE(data, 12)
            guard fileType == 2 else {
                throw IpaError.message("the app executable is not an MH_EXECUTE program")
            }
            let (hasEncryption, cryptid) = encryptionInfo(in: data, baseOffset: 0)
            return IpaExecutableInfo(
                slice: data,
                wasFat: false,
                encryptionID: hasEncryption ? cryptid : 0,
                fileType: fileType,
                cryptid: cryptid
            )
        }

        let magicBE = readU32BE(data, 0)
        let is64 = magicBE == 0xcafebabf
        guard magicBE == 0xcafebabe || is64 else {
            throw IpaError.message("the app executable is not a valid Mach-O file")
        }
        guard data.count >= 8 else {
            throw IpaError.message("the app executable is truncated")
        }
        let count = Int(readU32BE(data, 4))
        guard count > 0, count < 64 else {
            throw IpaError.message("the app executable has a bad fat header")
        }
        let entrySize = is64 ? 32 : 20
        for index in 0..<count {
            let base = 8 + index * entrySize
            guard base + entrySize <= data.count else {
                throw IpaError.message("the app executable is truncated")
            }
            let cpuType = readU32BE(data, base)
            guard cpuType == 0x0100000c else {
                continue
            }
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
                throw IpaError.message("the app executable has a bad fat slice")
            }
            let start = Int(offset)
            let end = start + Int(size)
            guard end - start >= 32 else {
                throw IpaError.message("the arm64 slice is truncated")
            }
            let slice = data.subdata(in: start..<end)
            guard readU32LE(slice, 0) == 0xfeedfacf, readU32LE(slice, 4) == 0x0100000c else {
                continue
            }
            let fileType = readU32LE(slice, 12)
            guard fileType == 2 else {
                throw IpaError.message("the app executable is not an MH_EXECUTE program")
            }
            let (hasEncryption, cryptid) = encryptionInfo(in: slice, baseOffset: 0)
            return IpaExecutableInfo(
                slice: slice,
                wasFat: true,
                encryptionID: hasEncryption ? cryptid : 0,
                fileType: fileType,
                cryptid: cryptid
            )
        }
        throw IpaError.message("the IPA has no arm64 slice in its executable")
    }

    private static func encryptionInfo(in data: Data, baseOffset: Int) -> (Bool, UInt32) {
        guard data.count >= 32 else { return (false, 0) }
        let ncmds = Int(readU32LE(data, 16))
        let sizeofcmds = Int(readU32LE(data, 20))
        guard ncmds > 0, sizeofcmds > 0, 32 + sizeofcmds <= data.count else {
            return (false, 0)
        }
        var offset = 32
        for _ in 0..<ncmds {
            guard offset + 8 <= data.count else { return (false, 0) }
            let cmd = readU32LE(data, offset)
            let cmdSize = Int(readU32LE(data, offset + 4))
            guard cmdSize >= 8, offset + cmdSize <= data.count else { return (false, 0) }
            if (cmd == 0x21 || cmd == 0x2c), cmdSize >= 20 {
                let cryptid = readU32LE(data, offset + 16)
                return (true, cryptid)
            }
            offset += cmdSize
        }
        return (false, 0)
    }

    static func readInfoPlist(appBundleURL: URL) throws -> [String: Any] {
        let plistURL = appBundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL) else {
            throw IpaError.message("the app has no Info.plist")
        }
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw IpaError.message("the app Info.plist is not valid: \(error.localizedDescription)")
        }
        guard let info = plist as? [String: Any] else {
            throw IpaError.message("the app Info.plist is not a dictionary")
        }
        return info
    }

    static func bundleIdentifier(from info: [String: Any]) -> String? {
        if let identifier = info["CFBundleIdentifier"] as? String, !identifier.isEmpty {
            return identifier
        }
        return nil
    }

    static func executableName(from info: [String: Any]) -> String? {
        if let executable = info["CFBundleExecutable"] as? String, !executable.isEmpty {
            return executable
        }
        return nil
    }

    static func mainStoryboard(from info: [String: Any]) -> String? {
        if let storyboard = info["UIMainStoryboardFile"] as? String, !storyboard.isEmpty {
            return storyboard
        }
        if let storyboard = info["NSMainStoryboardFile"] as? String, !storyboard.isEmpty {
            return storyboard
        }
        return nil
    }

    private static func readU32LE(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        let start = data.startIndex + offset
        return UInt32(data[start])
            | (UInt32(data[start + 1]) << 8)
            | (UInt32(data[start + 2]) << 16)
            | (UInt32(data[start + 3]) << 24)
    }

    private static func readU32BE(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        let start = data.startIndex + offset
        return (UInt32(data[start]) << 24)
            | (UInt32(data[start + 1]) << 16)
            | (UInt32(data[start + 2]) << 8)
            | UInt32(data[start + 3])
    }

    private static func readU64BE(_ data: Data, _ offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= data.count else { return 0 }
        let high = UInt64(readU32BE(data, offset))
        let low = UInt64(readU32BE(data, offset + 4))
        return (high << 32) | low
    }

    private static func ipaArchiveError(_ archive: OpaquePointer) -> String {
        if let message = ipa_archive_error_string(archive) {
            let text = String(cString: message).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                return text
            }
        }
        return "unknown archive error"
    }
}

@_silgen_name("archive_read_new")
private func ipa_archive_read_new() -> OpaquePointer?
@_silgen_name("archive_read_support_filter_all")
private func ipa_archive_read_support_filter_all(_ archive: OpaquePointer) -> Int32
@_silgen_name("archive_read_support_format_zip")
private func ipa_archive_read_support_format_zip(_ archive: OpaquePointer) -> Int32
@_silgen_name("archive_read_open_filename")
private func ipa_archive_read_open_filename(_ archive: OpaquePointer, _ path: UnsafePointer<CChar>?, _ blockSize: Int) -> Int32
@_silgen_name("archive_read_next_header")
private func ipa_archive_read_next_header(_ archive: OpaquePointer, _ entry: UnsafeMutablePointer<OpaquePointer?>?) -> Int32
@_silgen_name("archive_entry_pathname")
private func ipa_archive_entry_pathname(_ entry: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("archive_entry_size")
private func ipa_archive_entry_size(_ entry: OpaquePointer) -> Int64
@_silgen_name("archive_entry_filetype")
private func ipa_archive_entry_filetype(_ entry: OpaquePointer) -> UInt16
@_silgen_name("archive_entry_perm")
private func ipa_archive_entry_perm(_ entry: OpaquePointer) -> UInt16
@_silgen_name("archive_entry_symlink")
private func ipa_archive_entry_symlink(_ entry: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("archive_read_data")
private func ipa_archive_read_data(_ archive: OpaquePointer, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int
@_silgen_name("archive_read_free")
private func ipa_archive_read_free(_ archive: OpaquePointer) -> Int32
@_silgen_name("archive_error_string")
private func ipa_archive_error_string(_ archive: OpaquePointer) -> UnsafePointer<CChar>?
