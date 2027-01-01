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
        window.overrideUserInterfaceStyle = .dark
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
      pwd           show the current folder path
      cd [folder]   go to a folder (use .. for parent; no name goes to Documents)
      ls [-a] [folder]
                    list files (folders end with /; -a shows hidden files)
      cat <file>... print file contents
      echo <text>   print text; echo text > file writes to a file
      mkdir [-p] <folder>...
                    make folders (-p also makes parent folders)
      touch <file>... create empty files
      cp [-r] <source> <destination>
                    copy a file or folder
      mv <source> <destination>
                    move or rename a file or folder
      rm [-r] <path>...
                    remove files; -r removes folders
      ping <host> [port]
                    TCP connection check (not ICMP); 4 tries on port 443 or [port]
      nslookup <host>
                    look up the IP address of a host name
      host <host>   same as nslookup
      run <name>    load <current folder>/<name> (adds .dylib if missing) and run it
      cert          show the signing certificate status
      cert import <file.p12> [password]
                    import your Apple ID certificate into KTerm
      cert clear    remove the imported certificate
      :eof          close the program's stdin while a program runs

    Files stay inside Documents. Put quotes around names with spaces.
    While ping runs, type stop or press Ctrl-C to stop it.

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
