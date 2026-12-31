import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        prepareDocumentsDirectory()

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.backgroundColor = .black
        window.rootViewController = TerminalViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    // iOS shows the app folder in the Files app only after Documents has a file.
    // Create Documents if it is missing, and add a starter README.txt if it is empty.
    private func prepareDocumentsDirectory() {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        if !fm.fileExists(atPath: docs.path) {
            try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        }
        let existing = (try? fm.contentsOfDirectory(atPath: docs.path)) ?? []
        let hasFiles = existing.contains { !$0.hasPrefix(".") }
        if hasFiles { return }
        let readme = docs.appendingPathComponent("README.txt")
        try? starterReadme.write(to: readme, atomically: true, encoding: .utf8)
    }

    private let starterReadme = """
    KTerm

    Put compiled arm64 iOS dylibs in this folder (Documents). Then type ls in KTerm to see them.

    Commands in KTerm:
      help          show the command list
      clear         clear the screen
      ls            list files in Documents
      run <name>    load Documents/<name> (adds .dylib if missing) and run it
      cert          show the signing certificate status
      cert import <file.p12> [password]
                    import your Apple ID certificate into KTerm
      cert clear    remove the imported certificate
      :eof          close the program's stdin while a program runs

    Run a dylib:
      1. Copy a dylib here, for example hello.dylib.
      2. Type: run hello.dylib
      The dylib must be arm64 iOS code and export the symbol kterm_main.

    Add your signing certificate:
      The dylib must be signed with the Apple ID certificate that SideStore used
      to sign KTerm. Unsigned and ad-hoc signed dylibs will not load.
      1. Get the .p12 file and password for that certificate.
      2. Copy the .p12 into this folder.
      3. Type: cert import yourcert.p12 yourpassword
      4. Type: run hello.dylib
      KTerm signs a copy on this phone and loads that copy.
    """
}
