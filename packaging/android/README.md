# Android handoff

This repository is the desktop `voipdialer` tree. It has no Android project:
no `MainActivity`, `DialerService`, `AndroidManifest.xml`, `res/`, JNI glue,
Gradle files, APK, or `assets/dialer.toml` in any commit, branch or tag. The
newest version here is `0.2.5` (prepared), and the newest tag is `v0.2.4`.
The `0.2.20` Android sources are not recoverable from an APK; only the original
build tree can supply them.

The APK `voipdialer-0.2.20.apk` was audited to answer what can be answered.

## APK facts

| Property | Value |
| --- | --- |
| Package | `com.magikdialer.voipdialer` |
| versionName / versionCode | `0.2.20` / `20` |
| compileSdk | 35 |
| minSdk / targetSdk | 29 / 29 |
| ABI | `arm64-v8a` only |
| Native library | `lib/arm64-v8a/libvoipdialer.so`, 2.7 MB |
| JNI entry point | `Java_com_magikdialer_voipdialer_MainActivity_runNative` |
| Android Zig modules | `android_main`, `android_audio` (AAudio) |
| Java sources named in dex | `MainActivity.java`, `DialerService.java` |
| Zig version (binary string) | `0.14.1` |
| NDK | r27c (`27.2.12479018`) |
| NDK clang | 18.0.3 |
| Dex version | 039 |
| Signature | `CN=Android Debug` (v1 + v2 + v3), `debuggable=true` |
| Cleartext traffic | `usesCleartextTraffic=true` |
| Bundled asset | `assets/dialer.toml` with a live PBX, extension and password |

The JDK used for the Java/dex build is not recorded in the APK. The usual
requirement for compileSdk 35 is JDK 17 or newer, but that is not evidence of
what built `0.2.20`.

## What is missing to build it

The APK proves these exist somewhere but are not in this repository:

- `MainActivity.java` and `DialerService.java`, plus the manifest and any
  resources. The APK has a 40-byte `resources.arsc` and no `res/` files, so the
  label, permissions and theme are all declared in the manifest.
- `android_main.zig` (JNI entry, Java callbacks, fatal-signal tracing) and
  `android_audio.zig` (AAudio capture/render).
- The `build.zig` target that produces `libvoipdialer.so` for
  `aarch64-linux-android`, and the APK build/sign script.
- The keystore. The shipped APK uses the standard Android debug certificate,
  which is local to the machine that generated it. No release key exists here,
  so a rebuild starts a new signature and must be uninstalled/reinstalled.

## Answers to the four questions

1. **Toolchain:** Zig `0.14.1`, NDK r27c (`27.2.12479018`, clang 18.0.3),
   compileSdk 35, min/target SDK 29, dex 039. JDK cannot be determined from the
   binary.
2. **Signing:** the APK is debug-signed, not release-signed. There is no
   keystore in this repository to hand over. Treat future builds as
   uninstall/reinstall, or create a release keystore for `0.2.21` and keep it
   outside the repository.
3. **Not in the script:** only `arm64-v8a` is packaged, the APK is debuggable,
   cleartext is allowed for the PBX's HTTP phone book, and the live
   `assets/dialer.toml` was embedded at build time. The rest of the manual steps
   cannot be known without the build script.
4. **HTTP limit:** this tree already fixes the contacts case. `src/http.zig`
   defaults to 4 MiB, but `src/cli.zig` sets `contacts_response_max = 32 MiB`
   for both contact fetch paths, so a 5.2 MB directory is accepted. No
   `http.zig` change is needed; the caller must use that limit. The `0.2.20`
   binary is newer than this tree in Android-specific ways (AAudio, phone UI,
   volume controls, log tab), but those sources are not here.

## Bundled configuration gate

`check-bundled-config.sh` rejects an APK whose `assets/dialer.toml` carries a
real server, account, AI key, caller ID or contact URL instead of the blank
example's placeholders. It prints key names only, never values.

```bash
bash packaging/android/check-bundled-config.sh voipdialer-0.2.20.apk
```

`test-check-bundled-config.sh` checks the gate itself: it builds a blank and a
filled-in APK in a temp directory (only `python3` is needed, an APK is a zip),
asserts the blank one passes and the filled-in one fails naming its keys, and
asserts no configured value reaches the output. CI runs it, so the gate keeps
working even though no APK is built there.

```bash
bash packaging/android/test-check-bundled-config.sh
```

The released `0.2.20` APK fails this gate. The live password is the immediate
problem, and rotating it is the only mitigation until a rebuild; the APK itself
cannot be edited and re-signed here because neither the source nor a signing key
is available.
