# native_toolchain_cmake

A library to invoke CMake for Dart Native Assets.

## Status: Experimental

This library is experimental and may change without warning, use with caution!

## Example

Refer to [example](https://github.com/rainyl/native_toolchain_cmake/tree/main/example)

## Linux cross-compilation

Linux builds always go through a toolchain file selected by the target
architecture (`cmake/*-linux-gnu.toolchain.cmake`). When the host already
targets the requested architecture the toolchain file leaves
`CMAKE_C_COMPILER`/`CMAKE_CXX_COMPILER` unset, so CMake uses the default host
compiler (and honors `CC`/`CXX`). Otherwise the matching cross compiler must
be available on `PATH`:

| Target | Debian/Ubuntu package | Compiler |
| --- | --- | --- |
| `ia32` (x86) | `gcc-i686-linux-gnu` | `i686-linux-gnu-gcc` |
| `x64` (x86_64) | `gcc-x86-64-linux-gnu` | `x86_64-linux-gnu-gcc` |
| `arm64` | `gcc-aarch64-linux-gnu` | `aarch64-linux-gnu-gcc` |
| `riscv64` | `gcc-riscv64-linux-gnu` | `riscv64-linux-gnu-gcc` |

## Configuration

You can configure some options in your `pubspec.yaml`

```yaml
hooks:
  user_defines:
    <YOUR_PACKAGE_NAME_THAT_USES_NATIVE_TOOLCHAIN_CMAKE>: # e.g., dartcv4
      env_file: null # e.g., ".env"
      cmake_version: null # e.g., "3.22.1", if not specified, use the latest
      ninja_version: null # e.g., "1.10.2", if not specified, use the latest
      prefer_android_cmake: null # true or false, defaults to true for android
      prefer_android_ninja: null # true or false, defaults to true for android
      android:
        android_home: null # e.g., "C:\\Android\\Sdk" # can be set in .env file
        ndk_version: null # e.g., "28.2.13676358"
        cmake_version: null # e.g., "3.22.1", if not specified, fallback to global cmake_version
        # NOTE: Android builds select the Ninja generator by default
        ninja_version: null # e.g., "1.10.2", if not specified, fallback to global ninja_version
      ios:
        cmake_version: null # e.g., "3.22.1"
        # NOTE: you need to use Generator.ninja if you want to use Ninja for platforms except Android
        ninja_version: null # e.g., "1.10.2"
      windows:
        cmake_version: null # e.g., "3.22.1"
        ninja_version: null # e.g., "1.10.2"
      linux:
        cmake_version: null # e.g., "3.22.1"
        ninja_version: null # e.g., "1.10.2"
      macos:
        cmake_version: null # e.g., "3.22.1"
        ninja_version: null # e.g., "1.10.2"
```

## NDK Discovery

When targeting Android, the NDK root directory is resolved in the following
order (aligned with the Flutter tool's
[AndroidSdk.locateAndroidSdk](https://github.com/flutter/flutter/blob/master/packages/flutter_tools/lib/src/android/android_sdk.dart)):

### SDK Root

1. What this package's configuration points at: `user_defines.android.android_home`,
   then `ANDROID_HOME`, then the deprecated `ANDROID_SDK_ROOT` (read from
   `env_file` if you set one, otherwise from the process environment).
2. `sdk.dir` from the nearest `android/local.properties` above the build hook's
   output directory. `flutter build` writes that file, so it names the same SDK
   the Gradle build of your application uses - and it is the only pointer left
   when the hook environment is filtered.
3. `android-sdk` from the Flutter tool's settings file: `%APPDATA%\.flutter_settings`
   on Windows, `~/.flutter_settings` while it exists, otherwise
   `$XDG_CONFIG_HOME/settings` or `~/.config/flutter/settings`.
4. Platform-default install location:
   - Linux:   `$HOME/Android/Sdk`
   - macOS:   `$HOME/Library/Android/sdk`
   - Windows: `%USERPROFILE%\AppData\Local\Android\Sdk`
5. `<dir>/sdk` fallback (for each hit above: if the directory itself is not a
   valid SDK but `<dir>/sdk` is, that subdirectory is used).
6. `aapt` on PATH → `parent.parent.parent` if it looks like an SDK root.
7. `adb` on PATH → `parent.parent` if it looks like an SDK root.

A directory qualifies as an SDK root if it contains a `platform-tools/` or
`licenses/` subdirectory.

### NDK Root

1. Persisted overrides: `android-ndk` from the Flutter settings file, then
   `ndk.dir` from `android/local.properties`. Both outrank the environment, as
   they do for the Flutter tool and for Gradle.
2. `ANDROID_NDK_HOME`, then `ANDROID_NDK_LATEST_HOME` (set by GitHub's runner
   images and forwarded by `hooks_runner`), `ANDROID_NDK_ROOT`,
   `ANDROID_NDK_PATH`, `ANDROID_NDK`.
3. `<sdk>/ndk/<version>/` directories of every SDK root above, sorted by
   `Version.parse` in descending order (latest first; entries that cannot be
   parsed as a [Version] are skipped).
4. Linux-only legacy `<sdk>/ndk-bundle/` (single-NDK layout).
5. `ndk-build` on PATH → parent directory (lowest priority).

If `user_defines.android.ndk_version` is specified, only NDK roots whose
basename parses to the requested version are kept; candidates without a
parseable basename (e.g. `ANDROID_NDK_HOME` pointing at a custom-named
directory, or `ndk-bundle`) are skipped.

## Acknowledgements

- [native_toolchain_c](https://pub.dev/packages/native_toolchain_c)

## License

Apache-2.0 License
