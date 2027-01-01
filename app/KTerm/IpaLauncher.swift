import Foundation
import UIKit
import Darwin
import MachO

@_silgen_name("kterm_guest_hooks_activate")
private func kterm_guest_hooks_activate(
    _ executablePath: UnsafePointer<CChar>?,
    _ bundlePath: UnsafePointer<CChar>?,
    _ bundleIdentifier: UnsafePointer<CChar>?,
    _ containerPath: UnsafePointer<CChar>?,
    _ errorMessage: UnsafeMutablePointer<CChar>?,
    _ errorMessageLen: Int
) -> Int32

@_silgen_name("kterm_guest_hooks_deactivate")
private func kterm_guest_hooks_deactivate()

@_silgen_name("kterm_guest_capture_delegate")
private func kterm_guest_capture_delegate(
    _ imageHeader: UnsafeRawPointer?,
    _ guestMain: @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32,
    _ executablePath: UnsafePointer<CChar>?,
    _ delegateName: UnsafeMutablePointer<CChar>?,
    _ delegateNameLen: Int,
    _ errorMessage: UnsafeMutablePointer<CChar>?,
    _ errorMessageLen: Int
) -> Int32

@_silgen_name("kterm_guest_ui_start")
private func kterm_guest_ui_start(
    _ delegateName: UnsafePointer<CChar>?,
    _ errorMessage: UnsafeMutablePointer<CChar>?,
    _ errorMessageLen: Int
) -> Int32

@_silgen_name("kterm_guest_ui_stop")
private func kterm_guest_ui_stop()

@_silgen_name("kterm_guest_scene_forward")
private func kterm_guest_scene_forward(_ event: Int32)

@_silgen_name("kterm_guest_store_scene_options")
private func kterm_guest_store_scene_options(_ options: UnsafeRawPointer?)

private typealias GuestEntryFunction = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32

struct PreparedGuestApp {
    let ipaName: String
    let appName: String
    let bundleIdentifier: String
    let bundleURL: URL
    let executableURL: URL
    let dataContainerURL: URL
    let mainStoryboard: String?
    let entryOffset: UInt64
}

final class IpaLauncher: NSObject {
    static let shared = IpaLauncher()

    private(set) var isActive = false
    private var prepared: PreparedGuestApp?
    private var onClose: (() -> Void)?
    private var overlayWindow: UIWindow?
    private var hostWindow: UIWindow?
    private var backgroundObserver: NSObjectProtocol?

    private override init() { super.init() }

    static func prepare(
        ipaURL: URL,
        documentsURL: URL,
        progress: ((String) -> Void)? = nil
    ) throws -> PreparedGuestApp {
        let fm = FileManager.default
        let ipaName = ipaURL.lastPathComponent
        guard ZSigner.shared.hasIdentity() else {
            throw IpaError.message("IPAs must be signed before they can run, but KTerm has no signing certificate. Import it with: cert import <file.p12> <password>")
        }

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? documentsURL.appendingPathComponent(".kterm", isDirectory: true)
        let guestRoot = appSupport.appendingPathComponent("KTermGuestApps", isDirectory: true)
        let staging = guestRoot.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let extractedApp = try IpaArchive.extractAppBundle(ipaURL: ipaURL, stagingDirectory: staging)
        let info = try IpaArchive.readInfoPlist(appBundleURL: extractedApp)
        guard let bundleIdentifier = IpaArchive.bundleIdentifier(from: info) else {
            throw IpaError.message("the app Info.plist has no CFBundleIdentifier")
        }
        guard let executableName = IpaArchive.executableName(from: info) else {
            throw IpaError.message("the app Info.plist has no CFBundleExecutable")
        }
        let executableURL = extractedApp.appendingPathComponent(executableName)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: executableURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw IpaError.message("the app executable is missing: \(executableName)")
        }

        _ = try IpaArchive.prepareMainExecutable(executableURL: executableURL)

        let patchedURL = staging.appendingPathComponent(".kterm-patched-executable")
        let entryOffset = try MachOProgram.patchExecutable(
            inputURL: executableURL,
            outputURL: patchedURL,
            installName: executableName
        )
        do {
            let patchedData = try Data(contentsOf: patchedURL)
            try patchedData.write(to: executableURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
        } catch {
            throw IpaError.message("could not write the patched executable: \(error.localizedDescription)")
        }
        try? fm.removeItem(at: patchedURL)

        progress?("Signing \(info["CFBundleName"] as? String ?? ipaName)...")
        try signAppBundle(at: extractedApp)

        let safeID = safePathComponent(bundleIdentifier)
        let containerRoot = guestRoot.appendingPathComponent(safeID, isDirectory: true)
        let bundleDir = containerRoot.appendingPathComponent("bundle", isDirectory: true)
        let dataDir = containerRoot.appendingPathComponent("data", isDirectory: true)
        do {
            try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        } catch {
            throw IpaError.message("could not create the app container: \(error.localizedDescription)")
        }
        for sub in ["Library/Caches", "Library/Preferences", "Library/Cookies", "Documents", "tmp", "SystemData"] {
            try? fm.createDirectory(at: dataDir.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: bundleDir.path) {
            try? fm.removeItem(at: bundleDir)
        }
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let finalAppURL = bundleDir.appendingPathComponent(extractedApp.lastPathComponent, isDirectory: true)
        do {
            try fm.moveItem(at: extractedApp, to: finalAppURL)
        } catch {
            throw IpaError.message("could not install the app bundle: \(error.localizedDescription)")
        }
        let finalExecutableURL = finalAppURL.appendingPathComponent(executableName)
        return PreparedGuestApp(
            ipaName: ipaName,
            appName: (info["CFBundleName"] as? String) ?? (info["CFBundleDisplayName"] as? String) ?? extractedApp.deletingPathExtension().lastPathComponent,
            bundleIdentifier: bundleIdentifier,
            bundleURL: finalAppURL,
            executableURL: finalExecutableURL,
            dataContainerURL: dataDir,
            mainStoryboard: IpaArchive.mainStoryboard(from: info),
            entryOffset: entryOffset
        )
    }

    func launch(prepared: PreparedGuestApp, onClose: @escaping () -> Void) throws {
        if isActive {
            throw IpaError.message("another guest app is already running")
        }
        self.prepared = prepared
        self.onClose = onClose
        self.hostWindow = SceneDelegate.current?.window

        var errorBuffer = [CChar](repeating: 0, count: 1024)
        let activateResult: Int32 = prepared.executableURL.path.withCString { execC in
            prepared.bundleURL.path.withCString { bundleC in
                prepared.bundleIdentifier.withCString { idC in
                    prepared.dataContainerURL.path.withCString { homeC in
                        errorBuffer.withUnsafeMutableBufferPointer { buffer in
                            kterm_guest_hooks_activate(execC, bundleC, idC, homeC, buffer.baseAddress, buffer.count)
                        }
                    }
                }
            }
        }
        if activateResult != 0 {
            let message = String(cString: errorBuffer)
            self.prepared = nil
            self.onClose = nil
            throw IpaError.message(message.isEmpty ? "could not prepare the guest bundle hooks" : message)
        }

        let loadPath = prepared.executableURL.path
        let imageCountBefore = _dyld_image_count()
        guard let handle = dlopen(loadPath, RTLD_NOW | RTLD_GLOBAL) else {
            let message = dlerrorMessage()
            kterm_guest_hooks_deactivate()
            self.prepared = nil
            self.onClose = nil
            throw IpaError.message("could not load the guest executable: \(message)")
        }

        guard let header = loadedImageHeader(handle: handle, loadPath: loadPath, firstNewIndex: imageCountBefore) else {
            kterm_guest_hooks_deactivate()
            self.prepared = nil
            self.onClose = nil
            throw IpaError.message("could not find the loaded guest app image")
        }
        let entryPointer = header.advanced(by: Int(prepared.entryOffset))
        let guestMain = unsafeBitCast(entryPointer, to: GuestEntryFunction.self)

        var delegateBuffer = [CChar](repeating: 0, count: 512)
        let captureResult: Int32 = prepared.executableURL.path.withCString { execC in
            errorBuffer.withUnsafeMutableBufferPointer { err in
                delegateBuffer.withUnsafeMutableBufferPointer { del in
                    kterm_guest_capture_delegate(header, guestMain, execC, del.baseAddress, del.count, err.baseAddress, err.count)
                }
            }
        }
        if captureResult != 0 {
            let message = String(cString: errorBuffer)
            kterm_guest_hooks_deactivate()
            self.prepared = nil
            self.onClose = nil
            throw IpaError.message(message.isEmpty ? "could not find the guest app delegate" : message)
        }

        let delegateName = String(cString: delegateBuffer)
        let uiResult: Int32 = delegateName.withCString { delegateC in
            errorBuffer.withUnsafeMutableBufferPointer { err in
                kterm_guest_ui_start(delegateC, err.baseAddress, err.count)
            }
        }
        if uiResult != 0 {
            let message = String(cString: errorBuffer)
            kterm_guest_ui_stop()
            kterm_guest_hooks_deactivate()
            self.prepared = nil
            self.onClose = nil
            throw IpaError.message(message.isEmpty ? "the guest app could not start" : message)
        }

        isActive = true
        showCloseOverlay()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.closeGuest()
        }
    }

    @objc private func closeButtonTapped() {
        // Tear down the overlay only after this touch finishes dispatching, so
        // the button and its window stay alive until UIKit releases the touch.
        DispatchQueue.main.async { [weak self] in
            self?.closeGuest()
        }
    }

    func closeGuest() {
        guard isActive else { return }
        isActive = false
        if let observer = backgroundObserver {
            NotificationCenter.default.removeObserver(observer)
            backgroundObserver = nil
        }
        // Bring the terminal window back before stopping guest code, so the
        // scene always has a visible key window.
        if let window = hostWindow ?? SceneDelegate.current?.window {
            window.isHidden = false
            if UIApplication.shared.applicationState == .active {
                window.makeKeyAndVisible()
            }
        }
        kterm_guest_ui_stop()
        overlayWindow?.isHidden = true
        kterm_guest_hooks_deactivate()
        prepared = nil
        let callback = onClose
        onClose = nil
        callback?()
        focusTerminal()
    }

    private func showCloseOverlay() {
        let scene = SceneDelegate.current?.windowScene
        let window: UIWindow
        if let existing = overlayWindow {
            window = existing
        } else {
            if let scene = scene {
                window = UIWindow(windowScene: scene)
            } else {
                window = UIWindow(frame: UIScreen.main.bounds)
            }
            window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
            window.backgroundColor = .clear
            window.isOpaque = false
            window.rootViewController = overlayController()
            overlayWindow = window
        }
        if let scene = scene {
            let bounds = scene.coordinateSpace.bounds
            var topInset: CGFloat = 0
            if #available(iOS 13.0, *) {
                topInset = scene.statusBarManager?.statusBarFrame.height ?? 0
            }
            let width: CGFloat = 76
            let height: CGFloat = 36
            window.frame = CGRect(x: bounds.width - width - 10, y: topInset + 6, width: width, height: height)
        } else {
            let bounds = UIScreen.main.bounds
            window.frame = CGRect(x: bounds.width - 86, y: 64, width: 76, height: 36)
        }
        window.isHidden = false
    }

    private func overlayController() -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("Close", for: .normal)
        button.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .semibold)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor(white: 0.08, alpha: 0.82)
        button.layer.cornerRadius = 12
        button.layer.borderWidth = 1
        button.layer.borderColor = UIColor.white.withAlphaComponent(0.28).cgColor
        button.addTarget(self, action: #selector(closeButtonTapped), for: .touchUpInside)
        controller.view.addSubview(button)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
            button.topAnchor.constraint(equalTo: controller.view.topAnchor),
            button.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor),
        ])
        return controller
    }

    func focusTerminalInput() {
        focusTerminal()
    }

    private func focusTerminal() {
        guard let window = hostWindow ?? SceneDelegate.current?.window else { return }
        window.isHidden = false
        guard UIApplication.shared.applicationState == .active else { return }
        window.makeKeyAndVisible()
        if let rootView = window.rootViewController?.view, let textView = findTextView(in: rootView) {
            textView.becomeFirstResponder()
        }
    }

    private func findTextView(in view: UIView) -> UITextView? {
        if let textView = view as? UITextView {
            return textView
        }
        for subview in view.subviews {
            if let found = findTextView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func loadedImageHeader(handle: UnsafeMutableRawPointer, loadPath: String, firstNewIndex: UInt32) -> UnsafeRawPointer? {
        let count = _dyld_image_count()
        let target = URL(fileURLWithPath: loadPath).standardizedFileURL.path
        let resolvedTarget = URL(fileURLWithPath: loadPath).resolvingSymlinksInPath().standardizedFileURL.path
        func match(_ index: UInt32) -> UnsafeRawPointer? {
            guard let header = _dyld_get_image_header(index), let nameC = _dyld_get_image_name(index) else {
                return nil
            }
            let name = String(cString: nameC)
            let normalized = URL(fileURLWithPath: name).standardizedFileURL.path
            let resolved = URL(fileURLWithPath: name).resolvingSymlinksInPath().standardizedFileURL.path
            if name == loadPath || normalized == target || resolved == resolvedTarget || normalized == target {
                return UnsafeRawPointer(header)
            }
            return nil
        }
        if firstNewIndex < count {
            for index in firstNewIndex..<count {
                if let header = match(index) { return header }
            }
        }
        for index in 0..<min(firstNewIndex, count) {
            if let header = match(index) { return header }
        }
        if let symbol = dlsym(handle, "__mh_execute_header") {
            return UnsafeRawPointer(symbol)
        }
        if let symbol = dlsym(handle, "__mh_dylib_header") {
            return UnsafeRawPointer(symbol)
        }
        if count > firstNewIndex, let header = _dyld_get_image_header(firstNewIndex) {
            return UnsafeRawPointer(header)
        }
        return nil
    }

    private func dlerrorMessage() -> String {
        if let raw = dlerror() {
            return String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "unknown dlopen error"
    }

    private static func signAppBundle(at appURL: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: appURL, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [], errorHandler: nil) else {
            throw IpaError.message("could not read the app bundle to sign it")
        }
        var files: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true || values?.isRegularFile != true {
                continue
            }
            if isMachOFile(url) {
                files.append(url)
            }
        }
        files.sort { $0.path < $1.path }
        guard !files.isEmpty else {
            throw IpaError.message("the app bundle has no executable to sign")
        }
        let identifier = Bundle.main.bundleIdentifier ?? "com.khabat.kterm"
        for file in files {
            do {
                let signedURL = try ZSigner.shared.sign(
                    inputURL: file,
                    fileName: "guest-\(UUID().uuidString).dylib",
                    identifier: identifier
                )
                let signedData = try Data(contentsOf: signedURL)
                try? fm.removeItem(at: signedURL)
                let tempURL = file.deletingLastPathComponent().appendingPathComponent(".kterm-sign-\(UUID().uuidString)")
                try signedData.write(to: tempURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempURL.path)
                if fm.fileExists(atPath: file.path) {
                    try fm.removeItem(at: file)
                }
                try fm.moveItem(at: tempURL, to: file)
            } catch {
                let relative = file.path.replacingOccurrences(of: appURL.path + "/", with: "")
                throw IpaError.message("could not sign \(relative): \(error.localizedDescription)")
            }
        }
    }

    private static func isMachOFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        let bytes = [UInt8](data)
        let magicLE = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
        if magicLE == 0xfeedfacf || magicLE == 0xfeedface {
            return true
        }
        let magicBE = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        return magicBE == 0xcafebabe || magicBE == 0xcafebabf
    }

    private static func safePathComponent(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar.value == 46 || scalar.value == 45 || scalar.value == 95 {
                result.unicodeScalars.append(scalar)
            } else {
                result.append("_")
            }
        }
        if result.isEmpty {
            result = "guest"
        }
        return result
    }

    // MARK: - Scene bridge used by SceneDelegate

    static func recordSceneOptions(_ options: UIScene.ConnectionOptions) {
        kterm_guest_store_scene_options(UnsafeRawPointer(Unmanaged.passUnretained(options).toOpaque()))
    }

    static func sceneForward(_ event: Int32) {
        kterm_guest_scene_forward(event)
    }
}
