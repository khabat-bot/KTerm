# KTerm

KTerm is an iOS console app that runs arm64 iOS command line programs inside the app. It can run a prebuilt program file, a dylib, a C file compiled on the phone with the built-in `cc`, and a guest iPhone app from an `.ipa` file.

Prebuilt programs are loaded the way LiveContainer loads apps: the app changes the Mach-O executable type to a dylib, shrinks `__PAGEZERO`, signs the copy, loads it with `dlopen`, and jumps to its `LC_MAIN` entry with `argc` and `argv`. The program needs no `kterm_main`. stdout and stderr stream live into the terminal (with ANSI colors), typed lines go to stdin, and Ctrl-C stops it.

## What works now

- Full-screen terminal surface with an inline prompt and input line, colored prompt, high-contrast 17 pt monospace text, red errors, a dark keyboard, and an extra-keys row (Ctrl, Esc, arrows, Tab, Paste) above the keyboard.
- Sticky Ctrl supports Ctrl-C, Ctrl-D, Ctrl-L, Ctrl-A/E/B/F, Ctrl-W/U/K, and Ctrl-P/N from the button row or a hardware keyboard.
- Built-in commands: `help`, `clear`, `ls`, `run <name>`, `cc`, `cert`, `km`. A real executable installed in `Documents/bin` with the same name takes priority over the built-in; when no real one is installed, the built-in still works.
- Guest `.ipa` launcher: `./game.ipa` runs an IPA in the current folder, and a bare `game` or `game.ipa` runs `Documents/Apps/game.ipa`. The guest runs inside KTerm's process with its own bundle resources and Info.plist, its own data container, on-device signing, and a full-screen UIKit lifecycle. The terminal hides while it runs and comes back when it closes.
- Package manager `km`: `km update`, `km search <word>`, `km info <name>`, `km add <name>` (alias `install`), `km del <name>`, `km list`, and `km repo add <url>` / `km repo list`. The initial repository is `https://apt.owngoal.dev/`. Repositories with a flat `Packages` index and Debian `dists/` repositories such as Procursus (`https://apt.procurs.us/`) both work.
- `km add` installs dependencies too, including shared libraries. Packages from Procursus unpack under Documents: commands go to `Documents/bin`, libraries to `Documents/lib` (with rpaths rewritten so they do not use `/var/jb`), and runtime files (terminfo, vim runtime, CA certificates) to `Documents/usr/share` and `Documents/etc`. Real curl, wget, nano, vim, and coreutils binaries install and run in KTerm.
- A bare name runs `Documents/bin/<name>` when that file exists, before any built-in command or KTerm's own curl/wget/edit/nano. `./name` runs a file in the current folder. Arguments after the name go to the program, for example `fastfetch --logo none`. If nothing matches, KTerm prints `not found`.
- Prebuilt arm64 iOS programs (Mach-O `MH_EXECUTE`) are patched to `MH_DYLIB`, loaded with `dlopen`, and entered at their `LC_MAIN` entry with `argc` and `argv`. They do not need `kterm_main`.
- `cc hello.c [-o name]` writes a program named `hello` into the current folder with the built-in tcc compiler and does not run it. `./hello` runs it. Plain `int main(int argc, char **argv)` works.
- `run hello.dylib` still loads a legacy dylib from the current folder, calls `int kterm_main(int argc, char **argv)`, streams stdout and stderr, feeds typed lines to stdin, and prints the exit code.
- Program stdout and stderr go through a pseudo-terminal, so programs see a terminal and emit colors. The terminal displays ANSI SGR colors (16, 256, and RGB).
- Type `:eof` while a program runs to close its stdin.
- On-device signing: import your Apple ID certificate with `cert import <file.p12> <password>`. KTerm signs the program or dylib copy on the phone with [zsign](https://github.com/zhlynn/zsign) and the app's provisioning profile, writes the signed bytes to a new file, and loads that file.
- Shows the JIT/debugger flag (`CS_DEBUGGED`) and the `get-task-allow` flag. These flags do not change the code signature check.
- A crash in the dylib is caught where possible with signal handlers and a non-local jump. KTerm then shows the signal and stays open.

### Limits (read this)

- The program runs in the same process as KTerm. iOS does not let an app start a second process.
- A program that calls `exit()` ends KTerm itself.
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

## Run a program from Documents/bin

1. On the iPhone, open KTerm once. At first launch KTerm creates its Documents folder and writes a starter `README.txt` in it. The **KTerm** folder then appears in the Files app under **On My iPhone**.
2. In KTerm, type `mkdir bin`.
3. Copy an arm64 iOS command line program into **On My iPhone > KTerm > bin** using the Files app. Keep the program's file name; for example, put `fastfetch` in `bin`.
4. In KTerm, type `fastfetch --logo none`, or `fastfetch`. Arguments after the name are passed to it.
5. To run a program from the current folder instead, type `./name`.

The same signing rule below applies to prebuilt programs: import your certificate with `cert import`, and KTerm signs the patched copy before loading it.

To try the fastfetch test target, unpack `https://github.com/owngoal-dev/fastfetch/releases/download/v2.73.1-1/wiki.qaq.fastfetch_2.73.1-1_iphoneos-arm64.deb` on a computer and copy `var/jb/usr/bin/fastfetch` to `Documents/bin/fastfetch`. The `/var/jb` paths in the binary are only for its dpkg status file.

## Run an app from an .ipa

KTerm creates `Documents/Apps` on first launch. Copy a signed arm64 iOS `.ipa` there (Files app > **On My iPhone > KTerm > Apps**), or put one in the current folder.

```text
game.ipa
./game.ipa
```

- `game` and `game.ipa` both run `Documents/Apps/game.ipa`.
- `./game.ipa` runs the file in the current folder.
- IPAs must be signed for the device. Import your Apple ID certificate with `cert import <file.p12> <password>` first; KTerm re-signs the guest app bundle with that certificate and its provisioning profile before launching.
- App Store IPAs with FairPlay encryption cannot run this way. KTerm detects the encryption load command and tells you to use a decrypted IPA.
- A small **Close** button is shown over the guest app; tapping it returns to KTerm. Pressing Home also closes the guest and returns to the terminal when KTerm comes back.
- One guest app runs at a time. The guest uses a persistent data container under KTerm's Application Support folder.
- The loader approach, bundle/Info.plist hooks, data container handling, and UIKit lifecycle technique come from [LiveContainer](https://github.com/LiveContainer/LiveContainer). The hard work on the loader is theirs.

CI builds a small test guest app as the `KTerm-sample-guest-ipa` artifact (unzip it to get `SampleGuest.ipa`). Copy it to `Documents/Apps` and rename it to `game.ipa`, then type `game.ipa` or `./game.ipa` to try it.

## Install packages with km

`km` downloads package indexes and Debian `.deb` files from https repositories, verifies each `.deb` against the index's `SHA256`, unpacks the arm64 executable, checks it with the executable loader, and installs it into `Documents/bin`. The bare command name then runs it.

```text
km update
km search fastfetch
km info fastfetch
km add fastfetch
fastfetch --logo none
km list
km del fastfetch
```

- `km repo add <url>` adds an https repository; the initial repository is `https://apt.owngoal.dev/`, which serves a `Packages` index at `<url>Packages`.
- `km add` resolves dependencies first, including shared-library and data packages; a missing dependency stops the install and names the missing package.
- `km add` records installed files in `Documents/.km` and keeps the package index there. `km del` removes the installed files and record.
- `km repo add https://apt.procurs.us/` adds Procursus; `km update` reads its `dists/` index. `km add curl`, `km add nano`, `km add vim`, or `km add coreutils` install real tools and their libraries. Installed libraries are signed with your certificate when `km add` runs after `cert import`.
- Real interactive programs such as vim and nano take over the terminal screen and accept keys; quit them normally (`:q` in vim, Ctrl-X in nano).
- Packages that need jailbreak bootstrap libraries may depend on packages not in the repository; `km` tells you which one is missing.

## Put a dylib in Documents

1. Build `hello.dylib` (see below), or download `KTerm-sample-dylib` from the Actions run page.
2. On the iPhone, open KTerm once. The **KTerm** folder appears in the Files app under **On My iPhone**.
3. Open the Files app, go to **On My iPhone > KTerm**, and copy `hello.dylib` there.
4. In KTerm, type `run hello.dylib`.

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

## Compile C in KTerm with cc

Create `hello.c` in KTerm with `edit hello.c` (or copy it in from the Files app):

```c
#include <stdio.h>

int main(int argc, char **argv)
{
    puts("hello");
    return 0;
}
```

Compile it, then run it:

```text
cc hello.c
./hello
```

`cc hello.c` creates `hello` in the current folder and does not run it. Use `-o name` to pick another file name. Errors show the file and line and leave no output file.

## Compile a new dylib on a Mac

The legacy dylib must be arm64 code for iOS and export this C function:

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
- tests the built-in shell, `cc` producing arm64 iOS executables with a plain `main`, the executable-to-dylib Mach-O patcher, IPA archive extraction, and the `km` package manager including fastfetch extraction;
- builds a small `SampleGuest.ipa` guest app and uploads it as an artifact;
- builds `sample/hello.c` into `build/hello.dylib`;
- caches the Swift module cache with `actions/cache`;
- uploads three artifacts: `KTerm-unsigned-ipa`, `KTerm-sample-dylib`, and `KTerm-sample-guest-ipa`;
- writes the sample dylib signing mode to the run summary.

Sample dylib signing in CI:

- If repo secrets `IOS_CERT_P12` (base64 of a .p12 with an Apple Development certificate) and `IOS_CERT_PASSWORD` exist, the dylib is signed with that certificate.
- Otherwise the dylib is ad-hoc signed. On iOS 26/27 an ad-hoc dylib is refused by the system, so import your certificate into KTerm and let KTerm sign it on the phone, or sign the dylib yourself with your certificate.

The run summary shows which mode was used.

## Files

- `app/KTerm/` - app source: console UI, runner, Mach-O program patcher, ANSI output renderer, IPA launcher (`IpaArchive.swift`, `IpaLauncher.swift`, `GuestHooks.m`), package manager (`Km.swift`, `KmDeb.swift`, `km_zstd.c`, `zstddeclib.c`), certificate import and signing, zsign shim, and a small C crash guard
- `app/KTerm/litehook.c` - symbol rebinding helper from [litehook](https://github.com/LiveContainer/litehook) (MIT)
- `sample/hello.c`, `sample/build_sample.sh` - sample program and its build script
- `scripts/build.sh` - builds the app and the unsigned IPA
- `scripts/build_zsign.sh` - builds OpenSSL and patched zsign for arm64 iOS
- `scripts/zsign.patch` - zsign changes: no entitlements blob on a library signature, in-memory certificate and profile, no terminal colors
- `.github/workflows/build.yml` - CI build, cache, and artifact upload

## Credits and licenses

KTerm is licensed under the **GNU Affero General Public License v3.0** (AGPL-3.0), because it uses code and techniques from LiveContainer (also AGPL-3.0). See [LICENSE](LICENSE).

- [LiveContainer](https://github.com/LiveContainer/LiveContainer) is the reference for the loader: the hard work on loading guest apps, bundle/CFBundle hooks, data containers, and the UIKit lifecycle is theirs. Parts of `GuestHooks.m` and the loader approach are adapted from LiveContainer (AGPL-3.0).
- [litehook](https://github.com/LiveContainer/litehook) (MIT, Lars Fröder) provides symbol rebinding used by the guest launcher.
- [MacBridge](https://github.com/liaojinxuan666-eng/MacBridge) for the idea of loading compiled arm64 code on sideloaded iOS.
- [zstd](https://github.com/facebook/zstd) (BSD/GPLv2) provides the bundled single-file decompressor for zstd-compressed `.deb` payloads.
- [zsign](https://github.com/zhlynn/zsign) (MIT) signs dylibs and guest apps on the phone.
- [OpenSSL](https://github.com/openssl/openssl) 3.5 (Apache-2.0) provides libcrypto for zsign.
- The on-device signing flow and the zsign patch come from the [dlopentest research](https://github.com/paulstraw/slashplayed/tree/main/research/dlopentest).
