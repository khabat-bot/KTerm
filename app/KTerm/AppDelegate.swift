import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        prepareDocumentsDirectory()
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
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
        try? fm.createDirectory(at: docs.appendingPathComponent("Apps", isDirectory: true), withIntermediateDirectories: true)
        if hasFiles { return }
        let readme = docs.appendingPathComponent("README.txt")
        try? starterReadme.write(to: readme, atomically: true, encoding: .utf8)
    }

    private let starterReadme = """
    KTerm

    Put arm64 iOS programs in Documents/bin, compile C files with cc, or put
    signed .ipa apps in Documents/Apps. Then type ls in KTerm to see them.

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
      ./name [args] run a program in the current folder
      <name> [args] run a program from Documents/bin
      run <name>    load <current folder>/<name>.dylib and call kterm_main
      cc <file.c> [-o name]
                    compile a C file to a program in the current folder (does not run it)
      km update     download package indexes
      km search <word>
                    search packages
      km info <name>
                    show package details
      km add <name> download and install a package into Documents/bin (alias: install)
      km del <name> remove an installed package
      km list       list installed packages
      km repo add <url>
      km repo list  manage package repositories
      ./game.ipa    run an .ipa app from the current folder
      game.ipa      run Documents/Apps/game.ipa (game also works)
      cert          show the signing certificate status
      cert import <file.p12> [password]
                    import your Apple ID certificate into KTerm
      cert clear    remove the imported certificate
      :eof          close the program's stdin while a program runs

    Files stay inside Documents. Put quotes around names with spaces.
    While ping runs, type stop or press Ctrl-C to stop it.

    Run a program:
      1. Make a bin folder in KTerm: mkdir bin
      2. Copy an arm64 iOS command line program into Documents/bin/fastfetch.
      3. Type: fastfetch --logo none
      If nothing matches, KTerm prints: not found

    Compile C:
      edit hello.c
      cc hello.c
      ./hello
      A plain int main(int argc, char **argv) works.

    Add your signing certificate:
      Programs and dylibs must be signed with the Apple ID certificate that SideStore
      used to sign KTerm. Unsigned and ad-hoc signed files will not load.
      1. Get the .p12 file and password for that certificate.
      2. Copy the .p12 into this folder.
      3. Type: cert import yourcert.p12 yourpassword
      4. Run the program again. KTerm signs a copy on this phone and loads that copy.
    """
}

@objc(SceneDelegate)
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    static weak var current: SceneDelegate?

    var window: UIWindow?
    private(set) var windowScene: UIWindowScene?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        self.windowScene = windowScene
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = .black
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = TerminalViewController()
        window.makeKeyAndVisible()
        self.window = window
        SceneDelegate.current = self
        IpaLauncher.recordSceneOptions(connectionOptions)
    }

    func sceneWillResignActive(_ scene: UIScene) {
        IpaLauncher.sceneForward(0)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        IpaLauncher.sceneForward(1)
        if !IpaLauncher.shared.isActive {
            IpaLauncher.shared.focusTerminalInput()
        }
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        IpaLauncher.sceneForward(2)
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        IpaLauncher.sceneForward(3)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        IpaLauncher.sceneForward(4)
    }
}
