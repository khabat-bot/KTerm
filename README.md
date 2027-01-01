# KTerm

KTerm is an iOS console app that runs small programs compiled on a real computer as native arm64 code, inside the app. No compiler runs on the phone.

The app loads a dylib from its Documents folder with `dlopen`, finds the entry symbol, runs it on a background thread, and shows stdout and stderr live. Input lines go to the program's stdin. The exit code is shown when the program ends.

## What works now (v0.2.0)

- Full-screen terminal surface with an inline prompt and input line, colored prompt, high-contrast 17 pt monospace text, red errors, a dark keyboard, and an extra-keys row (Ctrl, Esc, arrows, Tab, Paste) above the keyboard.
- Sticky Ctrl supports Ctrl-C, Ctrl-D, Ctrl-L, Ctrl-A/E/B/F, Ctrl-W/U/K, and Ctrl-P/N from the button row or a hardware keyboard.
- Built-in commands: `help`, `clear`, `ls`, `run <name>`, `cert`.
- `run hello.dylib` prepares `Documents/hello.dylib`, loads it with `dlopen`, calls `int kterm_main(int argc, char **argv)`, streams stdout and stderr, feeds typed lines to stdin, and prints the exit code.
- Type `:eof` while a program runs to close its stdin.
- On-device signing: import your Apple ID certificate with `cert import <file.p12> <password>`. KTerm signs the dylib on the phone with [zsign](https://github.com/zhlynn/zsign) and the app's provisioning profile, writes the signed bytes to a new file, and loads that file.
- Shows the JIT/debugger flag (`CS_DEBUGGED`) and the `get-task-allow` flag. These flags do not change the code signature check.
- A crash in the dylib is caught where possible with signal handlers and a non-local jump. KTerm then shows the signal and stays open.

### Limits (read this)

- The program runs in the same process as KTerm. iOS does not let an app start a second process.
- Crash catching is best effort. A crash that holds a lock, damages memory, or is not one of the handled signals can still close KTerm.
- A hanging program cannot be stopped safely. If a program hangs, force-quit KTerm from the iPhone app switcher.
- A loaded program can read and change anything the app can access.
- Unloading with `dlclose` is done after the entry function returns. A dylib that leaves background threads running is not safe to reload.
- KTerm keeps a signed copy of each dylib in its Caches folder.
- The signing steps come from the [dlopentest research](https://github.com/paulstraw/slashplayed/blob/main/research/dlopentest/README.md) on iPhone 16 Pro, iOS 27.0.1. They have not yet been tested on this phone. The build itself is tested in GitHub Actions.

## Install the unsigned IPA (free Apple ID)

1. Open the latest green run on the [Actions page](https://github.com/khabat-bot/KTerm/actions) and download the `KTerm-unsigned-ipa` artifact. Unzip it to get `KTerm.ipa`.
2. Install the IPA with SideStore (or LiveContainer). SideStore re-signs it with your free Apple ID. Free Apple ID apps must be renewed every 7 days.

No paid developer account is needed. JIT is not needed to run dylibs.

## Put a dylib in Documents

1. Build `hello.dylib` (see below), or download `KTerm-sample-dylib` from the Actions run page.
2. On the iPhone, open KTerm once. At first launch KTerm creates its Documents folder and writes a starter `README.txt` in it. The **KTerm** folder then appears in the Files app under **On My iPhone**.
3. Open the Files app, go to **On My iPhone > KTerm**, and copy `hello.dylib` there.
4. In KTerm, type `ls` to see the file.

## Download a file with curl

Type `curl <url>` to download a file from the internet into the current folder. The file name is the last part of the URL. `wget` works the same way.

```
curl https://example.com/hello.c
curl https://example.com/hello.c -o myhello.c
curl -O https://example.com/hello.c
curl --help
```

- Only `https` URLs are supported. Redirects are followed.
- `-o <name>` picks the file name. `-O` uses the last part of the URL.
- KTerm shows one line when the download starts and one line with the byte count when it ends.
- If the server answers with an error (400 or above), KTerm prints the status and saves no file.
- Files are saved in the current folder only. A name with `..` or `/` is rejected.

## Signing rule (important)

A test on iPhone 16 Pro, iOS 27.0.1:

- A dylib signed with the app's own identity loads in about 0.01 s.
- An ad-hoc signed dylib is refused with `code signature invalid` (errno 1), even when JIT or a debugger is on.
- An unsigned dylib is refused with `missing code signature`.
- The refusal is about the code signature on the file, not about executable memory. JIT and debugger flags do not help.
- Signing the dylib on the device with zsign works: zsign signs a copy with the certificate and the app's `embedded.mobileprovision`, and the app loads the signed copy.

So on iOS 26/27, a dylib in Documents must be signed with a certificate the device trusts for KTerm's team, unless KTerm signs it on the phone.

### Give KTerm your certificate

KTerm needs the `.p12` file and its password for the Apple ID certificate that SideStore used to sign KTerm.

1. Get the `.p12` file and password for that certificate.
   - Use the `.p12` file you gave SideStore, if you still have it.
   - Or on a Mac, open Keychain Access > My Certificates, find your Apple Development certificate, export it as a `.p12`, and set a password.
   - SideStore keeps its own copy inside its app data. KTerm cannot read it.
2. Copy the `.p12` into Documents: Files app > **On My iPhone > KTerm**. (The KTerm folder appears in Files after you open KTerm once.)
3. In KTerm, type:

   ```
   cert import yourcert.p12 yourpassword
   ```

   The password is shown on screen as you type it. Type `clear` after.
4. You can delete the `.p12` from Documents after the import. The certificate is stored in KTerm's keychain on this phone only.
5. Type `run hello.dylib`.

`cert` shows the certificate status. `cert clear` removes the certificate.

If you do not import a certificate, KTerm still tries to load the dylib as it is. A dylib that is already signed correctly with your certificate loads. Otherwise KTerm shows a plain message that says a certificate is missing and what to do.

**LiveContainer loose dylib re-signing:** not tested and not claimed here.

## Compile a new program on a Mac

The dylib must be arm64 code for iOS and export this C function:

```c
__attribute__((visibility("default")))
int kterm_main(int argc, char **argv);
```

Build the sample on a Mac with Xcode command line tools:

```bash
sample/build_sample.sh
# output: build/hello.dylib
```

Or copy `sample/hello.c` into a new file, keep the `kterm_main` signature, and build it the same way:

```bash
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos clang -arch arm64 -target arm64-apple-ios16.0 \
  -isysroot "$SDK" -dynamiclib -O2 -fPIC -fvisibility=hidden \
  -o hello.dylib hello.c
```

## GitHub Actions

The workflow in `.github/workflows/build.yml` runs on `macos-latest`. It:

- builds OpenSSL and patched zsign for arm64 iOS, and caches them with `actions/cache`;
- builds `KTerm.app` for arm64 iOS with the iPhoneOS SDK, signs the app bundle ad-hoc (no Apple ID), and packages it as `build/KTerm.ipa`;
- builds `sample/hello.c` into `build/hello.dylib`;
- caches the Swift module cache with `actions/cache`;
- uploads two artifacts: `KTerm-unsigned-ipa` and `KTerm-sample-dylib`;
- writes the sample dylib signing mode to the run summary.

Sample dylib signing in CI:

- If repo secrets `IOS_CERT_P12` (base64 of a .p12 with an Apple Development certificate) and `IOS_CERT_PASSWORD` exist, the dylib is signed with that certificate.
- Otherwise the dylib is ad-hoc signed. On iOS 26/27 an ad-hoc dylib is refused by the system, so import your certificate into KTerm and let KTerm sign it on the phone, or sign the dylib yourself with your certificate.

The run summary shows which mode was used.

## Files

- `app/KTerm/` - app source: console UI, runner, certificate import and signing, zsign shim, and a small C crash guard
- `sample/hello.c`, `sample/build_sample.sh` - sample program and its build script
- `scripts/build.sh` - builds the app and the unsigned IPA
- `scripts/build_zsign.sh` - builds OpenSSL and patched zsign for arm64 iOS
- `scripts/zsign.patch` - zsign changes: no entitlements blob on a library signature, in-memory certificate and profile, no terminal colors
- `.github/workflows/build.yml` - CI build, cache, and artifact upload

## Credits and licenses

- [MacBridge](https://github.com/liaojinxuan666-eng/MacBridge) for the idea of loading compiled arm64 code on sideloaded iOS.
- [zsign](https://github.com/zhlynn/zsign) (MIT) signs dylibs on the phone.
- [OpenSSL](https://github.com/openssl/openssl) 3.5 (Apache-2.0) provides libcrypto for zsign.
- The on-device signing flow and the zsign patch come from the [dlopentest research](https://github.com/paulstraw/slashplayed/tree/main/research/dlopentest).
