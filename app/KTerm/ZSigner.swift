import Foundation
import Security

// C functions in signer_shim.cpp (zsign with scripts/zsign.patch).
@_silgen_name("kterm_zsign_check")
private func kterm_zsign_check(
    _ p12: UnsafeRawPointer?, _ p12Len: Int, _ password: UnsafePointer<CChar>?,
    _ profile: UnsafeRawPointer?, _ profileLen: Int,
    _ err: UnsafeMutablePointer<CChar>?, _ errLen: Int
) -> Int32

@_silgen_name("kterm_zsign_identity_info")
private func kterm_zsign_identity_info(
    _ p12: UnsafeRawPointer?, _ p12Len: Int, _ password: UnsafePointer<CChar>?,
    _ profile: UnsafeRawPointer?, _ profileLen: Int,
    _ out: UnsafeMutablePointer<CChar>?, _ outLen: Int
) -> Int32

@_silgen_name("kterm_zsign_sign")
private func kterm_zsign_sign(
    _ path: UnsafePointer<CChar>?, _ identifier: UnsafePointer<CChar>?,
    _ p12: UnsafeRawPointer?, _ p12Len: Int, _ password: UnsafePointer<CChar>?,
    _ profile: UnsafeRawPointer?, _ profileLen: Int,
    _ err: UnsafeMutablePointer<CChar>?, _ errLen: Int
) -> Int32

@_silgen_name("kterm_zsign_signature_matches")
private func kterm_zsign_signature_matches(
    _ path: UnsafePointer<CChar>?,
    _ p12: UnsafeRawPointer?, _ p12Len: Int, _ password: UnsafePointer<CChar>?,
    _ err: UnsafeMutablePointer<CChar>?, _ errLen: Int
) -> Int32

struct ZSignError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class ZSigner {
    static let shared = ZSigner()

    private let service = "com.khabat.kterm.signing"
    private let account = "certificate"

    private struct StoredIdentity {
        let p12: Data
        let password: String
    }

    // MARK: - Keychain storage

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func hasIdentity() -> Bool {
        loadIdentity() != nil
    }

    // Returns nil when the stored certificate belongs to this install's provisioning profile and is valid.
    func identityProblem() -> String? {
        guard let identity = loadIdentity() else {
            return "No signing certificate is imported."
        }
        guard let profile = try? embeddedProfileData() else {
            return "KTerm has no embedded provisioning profile."
        }
        var err = [CChar](repeating: 0, count: 2048)
        let rc: Int32 = identity.p12.withUnsafeBytes { p12Raw in
            profile.withUnsafeBytes { profileRaw in
                identity.password.withCString { passwordC in
                    err.withUnsafeMutableBufferPointer { errBuf in
                        kterm_zsign_check(
                            p12Raw.baseAddress, identity.p12.count, passwordC,
                            profileRaw.baseAddress, profile.count,
                            errBuf.baseAddress, errBuf.count
                        )
                    }
                }
            }
        }
        if rc == 0 { return nil }
        let message = String(cString: err)
        return message.isEmpty ? "The certificate does not match this install of KTerm." : message
    }

    // Certificate and profile details shown by `cert`, to diagnose a signature iOS refuses.
    func identityInfo() -> String {
        guard let identity = loadIdentity() else {
            return "no certificate imported"
        }
        guard let profile = try? embeddedProfileData() else {
            return "no embedded provisioning profile"
        }
        var out = [CChar](repeating: 0, count: 1024)
        let rc: Int32 = identity.p12.withUnsafeBytes { p12Raw in
            profile.withUnsafeBytes { profileRaw in
                identity.password.withCString { passwordC in
                    out.withUnsafeMutableBufferPointer { outBuf in
                        kterm_zsign_identity_info(
                            p12Raw.baseAddress, identity.p12.count, passwordC,
                            profileRaw.baseAddress, profile.count,
                            outBuf.baseAddress, outBuf.count
                        )
                    }
                }
            }
        }
        let text = String(cString: out)
        return text.isEmpty ? (rc == 0 ? "unknown" : "could not read the certificate") : text
    }

    private func loadIdentity() -> StoredIdentity? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let blob = item as? Data, blob.count > 4 else {
            return nil
        }
        let bytes = [UInt8](blob)
        let length = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
        guard length > 0, 4 + length <= bytes.count else { return nil }
        let p12 = Data(bytes[4..<(4 + length)])
        let password = String(decoding: bytes[(4 + length)...], as: UTF8.self)
        return StoredIdentity(p12: p12, password: password)
    }

    private func saveIdentity(p12: Data, password: String) throws {
        var blob = Data()
        let length = UInt32(p12.count)
        blob.append(contentsOf: [
            UInt8((length >> 24) & 0xff),
            UInt8((length >> 16) & 0xff),
            UInt8((length >> 8) & 0xff),
            UInt8(length & 0xff),
        ])
        blob.append(p12)
        blob.append(contentsOf: Array(password.utf8))

        SecItemDelete(baseQuery as CFDictionary)
        var add = baseQuery
        add[kSecValueData as String] = blob
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "KTerm signing certificate"
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw ZSignError(message: "Could not save the certificate in the keychain (error \(status)).")
        }
    }

    func removeIdentity() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    // MARK: - Provisioning profile

    func embeddedProfileData() throws -> Data {
        let path = Bundle.main.bundlePath + "/embedded.mobileprovision"
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else {
            throw ZSignError(message: "KTerm has no embedded provisioning profile. Install KTerm with SideStore or LiveContainer, which add the profile.")
        }
        return data
    }

    var hasEmbeddedProfile: Bool {
        (try? embeddedProfileData()) != nil
    }

    // MARK: - Import

    // Checks the .p12 and password, checks that the certificate matches the app's
    // provisioning profile, then stores both in this app's keychain.
    func importIdentity(p12Data: Data, password: String) throws {
        guard !p12Data.isEmpty else {
            throw ZSignError(message: "The .p12 file is empty.")
        }

        // SecPKCS12Import checks that the password opens the .p12 and that it holds an identity.
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(p12Data as CFData, options, &items)
        if status != errSecSuccess && status != errSecDuplicateItem {
            throw ZSignError(message: "The password does not open this .p12 file, or the file is not a valid .p12 (error \(status)).")
        }
        if status == errSecSuccess {
            let list = (items as? [[String: Any]]) ?? []
            if list.isEmpty || list[0][kSecImportItemIdentity as String] == nil {
                throw ZSignError(message: "This .p12 file does not hold a certificate and a private key.")
            }
        }

        let profile = try embeddedProfileData()

        var err = [CChar](repeating: 0, count: 2048)
        let rc: Int32 = p12Data.withUnsafeBytes { p12Raw in
            profile.withUnsafeBytes { profileRaw in
                password.withCString { passwordC in
                    err.withUnsafeMutableBufferPointer { errBuf in
                        kterm_zsign_check(
                            p12Raw.baseAddress, p12Data.count, passwordC,
                            profileRaw.baseAddress, profile.count,
                            errBuf.baseAddress, errBuf.count
                        )
                    }
                }
            }
        }
        if rc != 0 {
            let message = String(cString: err)
            let detail = message.isEmpty ? "The certificate did not match KTerm's provisioning profile." : message
            throw ZSignError(message: "This certificate cannot sign for KTerm: \(detail)\nUse the same Apple ID certificate that SideStore used to sign KTerm.")
        }

        try saveIdentity(p12: p12Data, password: password)
    }

    // MARK: - Sign

    // True when url already has a valid code signature made by the certificate
    // in the keychain. An edited or replaced file fails the code page hashes,
    // and a signature made with another certificate fails the certificate check.
    func signatureMatchesIdentity(at url: URL) -> Bool {
        guard let identity = loadIdentity() else { return false }
        var err = [CChar](repeating: 0, count: 512)
        let rc: Int32 = url.path.withCString { pathC in
            identity.p12.withUnsafeBytes { p12Raw in
                identity.password.withCString { passwordC in
                    err.withUnsafeMutableBufferPointer { errBuf in
                        kterm_zsign_signature_matches(
                            pathC,
                            p12Raw.baseAddress, identity.p12.count, passwordC,
                            errBuf.baseAddress, errBuf.count
                        )
                    }
                }
            }
        }
        return rc == 0
    }

    // Signs a copy of inputURL and writes the signed bytes to a fresh file with write()
    // and rename. Loading the file that zsign wrote through its shared writable mmap
    // can kill the app, so the loaded file is always the freshly written copy.
    func sign(inputURL: URL, fileName: String, identifier: String) throws -> URL {
        guard let identity = loadIdentity() else {
            throw ZSignError(message: "No signing certificate is imported in KTerm.")
        }
        let profile = try embeddedProfileData()
        let fm = FileManager.default
        let caches = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let signedDir = caches.appendingPathComponent("Signed", isDirectory: true)
        try fm.createDirectory(at: signedDir, withIntermediateDirectories: true)

        let work = signedDir.appendingPathComponent("work-\(UUID().uuidString).dylib")
        let output = signedDir.appendingPathComponent(fileName)
        let temp = signedDir.appendingPathComponent("new-\(UUID().uuidString).dylib")
        try fm.copyItem(at: inputURL, to: work)
        defer { try? fm.removeItem(at: work) }

        try runZSign(on: work, identifier: identifier, identity: identity, profile: profile)
        let signedData = try Data(contentsOf: work)
        try writeFreshFile(at: temp, data: signedData)

        let renameResult = temp.path.withCString { fromC in
            output.path.withCString { toC in
                rename(fromC, toC)
            }
        }
        if renameResult != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            throw ZSignError(message: "Could not move the signed file into place (errno \(code)).")
        }
        return output
    }

    // Signs inputURL and replaces targetURL with the signed bytes, keeping the
    // target file's permissions. The new file is written fresh and renamed over
    // the target so a failed signing never damages the installed file.
    func signInPlace(inputURL: URL, targetURL: URL, identifier: String) throws -> URL {
        guard let identity = loadIdentity() else {
            throw ZSignError(message: "No signing certificate is imported in KTerm.")
        }
        let profile = try embeddedProfileData()
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("KTermSign-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }
        let work = workDir.appendingPathComponent("work.dylib")
        do {
            try fm.copyItem(at: inputURL, to: work)
        } catch {
            throw ZSignError(message: "Could not copy the file to sign: \(error.localizedDescription)")
        }
        try runZSign(on: work, identifier: identifier, identity: identity, profile: profile)
        let signedData = try Data(contentsOf: work)

        let existingPermissions: Int
        if let attributes = try? fm.attributesOfItem(atPath: targetURL.path),
           let number = attributes[.posixPermissions] as? NSNumber {
            existingPermissions = number.intValue
        } else {
            existingPermissions = 0o755
        }
        let permissions = mode_t(existingPermissions & 0o7777)
        let temp = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".kterm-sign-\(UUID().uuidString)")
        try writeFreshFile(at: temp, data: signedData, permissions: permissions)

        let renameResult = temp.path.withCString { fromC in
            targetURL.path.withCString { toC in
                rename(fromC, toC)
            }
        }
        if renameResult != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            throw ZSignError(message: "Could not move the signed file into place (errno \(code)).")
        }
        return targetURL
    }

    private func runZSign(on path: URL, identifier: String, identity: StoredIdentity, profile: Data) throws {
        var err = [CChar](repeating: 0, count: 2048)
        let rc: Int32 = path.path.withCString { pathC in
            identifier.withCString { idC in
                identity.p12.withUnsafeBytes { p12Raw in
                    profile.withUnsafeBytes { profileRaw in
                        identity.password.withCString { passwordC in
                            err.withUnsafeMutableBufferPointer { errBuf in
                                kterm_zsign_sign(
                                    pathC, idC,
                                    p12Raw.baseAddress, identity.p12.count, passwordC,
                                    profileRaw.baseAddress, profile.count,
                                    errBuf.baseAddress, errBuf.count
                                )
                            }
                        }
                    }
                }
            }
        }
        if rc != 0 {
            let message = String(cString: err)
            throw ZSignError(message: message.isEmpty ? "zsign could not sign the file." : message)
        }
    }

    // Signs bytes of an installed library or other dylib and returns the signed bytes.
    func signData(_ data: Data, fileName: String, identifier: String) throws -> Data {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("KTermSign-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }
        let input = workDir.appendingPathComponent(fileName.isEmpty ? "library.dylib" : fileName)
        do {
            try data.write(to: input, options: .atomic)
        } catch {
            throw ZSignError(message: "Could not write the file to sign (errno \(errno)).")
        }
        let signedName = "lib-\(UUID().uuidString)-\(input.lastPathComponent)"
        let signedURL = try sign(inputURL: input, fileName: signedName, identifier: identifier)
        defer { try? fm.removeItem(at: signedURL) }
        do {
            return try Data(contentsOf: signedURL)
        } catch {
            throw ZSignError(message: "Could not read the signed file: \(error.localizedDescription)")
        }
    }

    private func writeFreshFile(at url: URL, data: Data, permissions: mode_t = 0o644) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, permissions)
        guard fd >= 0 else {
            throw ZSignError(message: "Could not create the signed file (errno \(errno)).")
        }
        if fchmod(fd, permissions) != 0 {
            let code = errno
            close(fd)
            try? FileManager.default.removeItem(at: url)
            throw ZSignError(message: "Could not set the signed file permissions (errno \(code)).")
        }
        var offset = 0
        let ok: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            while offset < data.count {
                let written = write(fd, base + offset, data.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        var synced = true
        if ok {
            while fsync(fd) != 0 {
                if errno == EINTR { continue }
                synced = false
                break
            }
        }
        let writeError = errno
        close(fd)
        if !ok || !synced {
            try? FileManager.default.removeItem(at: url)
            throw ZSignError(message: "Could not write the signed file (errno \(writeError)).")
        }
    }
}
