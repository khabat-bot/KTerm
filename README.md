# KTerm

KTerm is an iOS console app that runs small programs compiled on a real computer as native arm64 code, inside the app. No compiler runs on the phone.

The app loads a dylib from its Documents folder with `dlopen`, finds the entry symbol, runs it on a background thread, and shows stdout and stderr live. Input lines go to the program's stdin. The exit code is shown when the program ends.

Prior art: [MacBridge](https://github.com/liaojinxuan666-eng/MacBridge) was a starting point for the idea of loading compiled arm64 code on sideloaded iOS.

## What works now (v0.1.0, first version)

- Dark console screen with big monospaced text, scrolling output, and an input line at the bottom.
- Built-in commands: `help`, `clear`, `ls`, `run <name>`.
- `run hello.dylib` loads `Documents/hello.dylib` with `dlopen`, calls `int kterm_main(int argc, char **argv)`, streams stdout and stderr, feeds typed lines to stdin, and prints the exit code.
- Type `:eof` while a program runs to close its stdin.
- Shows the JIT/debugger flag (`CS_DEBUGGED`) and the `get-task-allow` flag from the process.
- On a load failure, shows a plain-English message with the system error and the two ways to make the dylib load.
- A crash in the dylib is caught where possible with signal handlers and a non-local jump. KTerm then shows the signal and stays open.

### Limits (read this)

- The program runs in the same process as KTerm. iOS does not let an app start a second process.
- Crash catching is best effort. A crash that holds a lock, damages memory, or is not one of the handled signals can still close KTerm.
- A hanging program cannot be stopped safely. If a program hangs, force-quit KTerm from the iPhone app switcher.
- A loaded program can read and change anything the app can access.
- Unloading with `dlclose` is done after the entry function returns. A dylib that leaves background threads running is not safe to reload.
- This PR was built on a macOS GitHub Actions runner. It was not yet run on an iPhone. Results on the phone are untested.

## Install the unsigned IPA (free Apple ID)

1. Open the latest green run on the [Actions page](https://github.com/khabat-bot/KTerm/actions) and download the `KTerm-unsigned-ipa` artifact. Unzip it to get `KTerm.ipa`.
2. Install the IPA with SideStore (or LiveContainer). SideStore re-signs it with your free Apple ID. Free Apple ID apps must be renewed every 7 days.
3. Optional, for JIT: run the app through StikDebug with the universal script, or launch it from LiveContainer with JIT enabled.

No paid developer account is needed.

## Put a dylib in Documents

1. Build `hello.dylib` (see below), or download `KTerm-sample-dylib` from the Actions run page.
2. On the iPhone, open the Files app, go to **On My iPhone > KTerm**, and copy `hello.dylib` there.
   (File sharing is enabled. If the KTerm folder is not shown yet, open KTerm once.)
3. In KTerm, type `ls` to see the file, then `run hello.dylib`.
4. Type a line in the input bar and tap send. The program prints it and exits with code 0. To test exit code 1, type `:eof` before sending a line.

## Signing rule (important)

A test on iPhone 16 Pro, iOS 27.0.1:

- A dylib signed with the app's own identity loads in about 0.01 s.
- An unsigned or ad-hoc signed dylib is refused with `code signature invalid`.
- Running the app with JIT (debugger attached through StikDebug, or LiveContainer launch with JIT) sets `CS_DEBUGGED`, which relaxes library validation.

So a dylib loads in one of two ways:

1. **Same certificate:** sign the dylib with the same Apple ID certificate that signs KTerm on the phone, for example:

   ```bash
   codesign --force --sign "Apple Development: your@email" hello.dylib
   ```

2. **JIT launch:** launch KTerm with JIT through StikDebug (universal script) or LiveContainer with JIT on, then run the unsigned or ad-hoc dylib.

KTerm detects the flags, tries the load, and explains both ways if the load fails.

**LiveContainer loose dylib re-signing:** not tested and not claimed here. Use one of the two ways above.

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

Sign it with the same cert as KTerm if you will not use JIT (see the signing rule above).

## GitHub Actions

The workflow in `.github/workflows/build.yml` runs on `macos-latest`. It:

- builds `KTerm.app` for arm64 iOS with the iPhoneOS SDK, signs the app bundle ad-hoc (no Apple ID), and packages it as `build/KTerm.ipa`;
- builds `sample/hello.c` into `build/hello.dylib`;
- caches the Swift module cache with `actions/cache`;
- uploads two artifacts: `KTerm-unsigned-ipa` and `KTerm-sample-dylib`;
- writes the sample dylib signing mode to the run summary.

Sample dylib signing in CI:

- If repo secrets `IOS_CERT_P12` (base64 of a .p12 with an Apple Development certificate) and `IOS_CERT_PASSWORD` exist, the dylib is signed with that certificate.
- Otherwise the dylib is ad-hoc signed (`codesign --sign -`). Launch KTerm with JIT to load it, or sign it yourself with the same cert as KTerm.

The run summary shows which mode was used.

## Files

- `app/KTerm/` - app source (Swift + a small C crash guard) and `Info.plist`
- `sample/hello.c`, `sample/build_sample.sh` - sample program and its build script
- `scripts/build.sh` - builds the app and the unsigned IPA
- `.github/workflows/build.yml` - CI build, cache, and artifact upload
