// Copyright (c) 2025, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.
//
// This file is adapted from https://github.com/dart-lang/native/tree/main/pkgs/native_toolchain_c
// Copyright (c) 2024, the Dart project authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
//
// The SDK / NDK root discovery order is aligned with the Flutter tool's
// `AndroidSdk.locateAndroidSdk()` and `AndroidSdk.getNdkDirectoriesInResolutionOrder()`
// (see https://github.com/flutter/flutter/blob/master/packages/flutter_tools/lib/src/android/android_sdk.dart).

import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:pub_semver/pub_semver.dart';

import '../builder/exception.dart';
import '../builder/user_config.dart';
import '../tool/tool.dart';
import '../tool/tool_instance.dart';
import '../tool/tool_resolver.dart';
import '../utils/run_process.dart';
import 'clang.dart';
import 'flutter_config.dart';

final androidNdk = Tool(name: 'Android NDK', defaultResolver: const AndroidNdkResolver());

/// [clang] with [Tool.defaultResolver] for the [OS.android] NDK.
final androidNdkClang = Tool(name: clang.name, defaultResolver: const AndroidNdkResolver());

/// [llvmAr] with [Tool.defaultResolver] for the [OS.android] NDK.
final androidNdkLlvmAr = Tool(name: llvmAr.name, defaultResolver: const AndroidNdkResolver());

/// [lld] with [Tool.defaultResolver] for the [OS.android] NDK.
final androidNdkLld = Tool(name: lld.name, defaultResolver: const AndroidNdkResolver());

/// Environment variable documented at
/// https://developer.android.com/studio/command-line/variables.html#envar
const kAndroidHome = 'ANDROID_HOME';

/// The deprecated spelling of [kAndroidHome] that is still the only variable
/// set on many images (the Arch Linux `android-sdk` packages, for instance).
/// The Flutter tool reads it right after `ANDROID_HOME`, see
/// `flutter_tools/lib/src/android/android_sdk.dart`, so we must as well.
const kAndroidSdkRoot = 'ANDROID_SDK_ROOT';

/// No official environment variable for the NDK root is documented:
/// https://developer.android.com/tools/variables#envar
/// The following are the ones in circulation. [kAndroidNdkLatestHome] and
/// [kAndroidNdk] are not read by the Flutter tool, but `hooks_runner` forwards
/// them to build hooks and GitHub's runner images set them, so ignoring them
/// loses an NDK that is installed and reachable.
const kAndroidNdkHome = 'ANDROID_NDK_HOME';
const kAndroidNdkLatestHome = 'ANDROID_NDK_LATEST_HOME';
const kAndroidNdkRoot = 'ANDROID_NDK_ROOT';
const kAndroidNdkPath = 'ANDROID_NDK_PATH';
const kAndroidNdk = 'ANDROID_NDK';

/// Every NDK root variable, in the order it is consulted.
const _ndkEnvironmentVariables = <String>[
  kAndroidNdkHome,
  kAndroidNdkLatestHome,
  kAndroidNdkRoot,
  kAndroidNdkPath,
  kAndroidNdk,
];

/// The number of `toolchains/llvm/prebuilt/<host>/bin/` executables
/// [AndroidNdkResolver] expects for an NDK to count as complete: `clang`,
/// `llvm-ar` and `ld.lld`.
const int _ndkToolCount = 3;

/// Host directory name under `<ndk>/toolchains/llvm/prebuilt/` for each
/// supported host OS.
///
/// From https://developer.android.com/ndk/guides/other_build_systems.
const _llvmHostDirectoryName = <String, String>{
  'macos': 'darwin-x86_64',
  'linux': 'linux-x86_64',
  'windows': 'windows-x86_64',
};

class AndroidNdkResolver implements ToolResolver {
  /// Discovers the NDK the way a build hook does: environment, [UserConfig],
  /// persisted tool configuration, platform default and `PATH`.
  const AndroidNdkResolver() : _searchHostState = true, _flutterConfigFile = null;

  /// Sees only what a test creates: no `flutter config`, no
  /// `android/local.properties`, no `$HOME/Android/Sdk`, no `aapt`/`adb`/
  /// `ndk-build` on `PATH`. [flutterConfigFile] stands in for the settings file
  /// of the Flutter tool.
  const AndroidNdkResolver.forTests({Uri? flutterConfigFile})
    : _searchHostState = false,
      _flutterConfigFile = flutterConfigFile;

  final bool _searchHostState;
  final Uri? _flutterConfigFile;

  @override
  Future<List<ToolInstance>> resolve({
    required Logger? logger,
    UserConfig? userConfig,
    Map<String, String>? environment,
  }) async => (await resolveWithDiscovery(
    logger: logger,
    userConfig: userConfig,
    environment: environment,
  )).instances;

  /// [resolve] plus the record of everything that was searched.
  ///
  /// The discovery report exists for the error message: an empty result on its
  /// own cannot tell a user whether the SDK was never installed, installed in a
  /// location we do not look at, or filtered out by `ndk_version`.
  Future<AndroidNdkResolution> resolveWithDiscovery({
    required Logger? logger,
    UserConfig? userConfig,
    Map<String, String>? environment,
  }) async {
    final env = environment ?? Platform.environment;
    final discovery = AndroidNdkDiscovery()..recordEnvironment(env);

    final sdkRoots = await _collectSdkRootCandidates(
      environment: env,
      userConfig: userConfig,
      logger: logger,
      discovery: discovery,
    );
    if (sdkRoots.isEmpty) {
      // `fine` was invisible in a build log, which is what made issue 51 an
      // unhelpful `Bad state: No element`.
      logger?.warning('No Android SDK root found. Probed: ${discovery.probedSdkRoots.join('; ')}');
    } else {
      logger?.fine('Android SDK root candidates: $sdkRoots');
    }

    final ndkCandidates = await _collectNdkRootCandidates(
      sdkRoots: sdkRoots,
      environment: env,
      userConfig: userConfig,
      logger: logger,
      discovery: discovery,
    );
    if (ndkCandidates.isEmpty) {
      logger?.warning('No Android NDK found. Probed: ${discovery.probedNdkRoots.join('; ')}');
      return (instances: const <ToolInstance>[], discovery: discovery);
    }
    logger?.fine('Android NDK candidates (priority order): $ndkCandidates');

    // Optional user-defined version filter.
    var filtered = ndkCandidates;
    final requestedNdkVersion = userConfig?.ndkVersion;
    if (requestedNdkVersion != null) {
      final target = Version.parse(requestedNdkVersion);
      final kept = <({Uri uri, Version? version})>[];
      for (final c in ndkCandidates) {
        if (c.version == target) {
          kept.add(c);
        } else {
          logger?.warning(
            'Skipping NDK candidate ${c.uri} (version=${c.version}) '
            'because it does not match requested ndk_version=$target.',
          );
        }
      }
      if (kept.isEmpty) {
        logger?.severe('Failed to find NDK version: $requestedNdkVersion');
        final installed = ndkCandidates
            .map((c) => c.version?.toString() ?? _displayPath(c.uri.toFilePath()))
            .join(', ');
        const installHint = 'Install an NDK of that version into the Android SDK.';
        final relaxHint =
            'Or remove `hooks.user_defines.<PACKAGE>.android.ndk_version` to use one of the '
            'installed NDKs: $installed.';
        throw NativeToolNotFoundException(
          toolName: androidNdk.name,
          targetOS: OS.android,
          probed: [
            ...discovery.probeLines,
            'requested ndk_version=$target, but the candidates above do not contain it',
          ],
          howToFix: [installHint, relaxHint],
        );
      }
      filtered = kept;
    }

    final ndkInstances = <ToolInstance>[];
    var toolInstances = const <ToolInstance>[];
    var partialToolInstances = const <ToolInstance>[];
    for (final c in filtered) {
      ndkInstances.add(ToolInstance(tool: androidNdk, uri: c.uri, version: c.version));
      if (toolInstances.isNotEmpty) continue;
      // `getNdkBinaryPath` semantics: tools come from the first NDK that
      // contains them. Prefer an NDK that provides the complete tool set: a
      // partially populated NDK must not shadow a complete installation. This
      // happens in practice, because `clang` and `ld.lld` are symlinks in the
      // official NDK, and an archive that loses them (or an install that only
      // unpacks part of the tree) still contains the `llvm-ar` binary.
      final tools = await _resolveToolsForNdk(c.uri, logger: logger);
      if (tools.length == _ndkToolCount) {
        toolInstances = tools;
      } else if (tools.isNotEmpty && partialToolInstances.isEmpty) {
        partialToolInstances = tools;
        logger?.warning(
          'NDK ${c.uri} only provides ${tools.length} of $_ndkToolCount tools; '
          'continuing with the remaining candidates.',
        );
      }
    }

    return (
      instances: [...ndkInstances, ...(toolInstances.isNotEmpty ? toolInstances : partialToolInstances)],
      discovery: discovery,
    );
  }

  /// Builds the ordered, de-duplicated list of Android SDK root candidates.
  ///
  /// Resolution order (Flutter `AndroidSdk.locateAndroidSdk`, plus the two
  /// persisted sources a build hook still sees when variables are stripped):
  ///   1. [UserConfig.androidHome] (`user_defines`, `env_file`, `ANDROID_HOME`,
  ///      `ANDROID_SDK_ROOT`)
  ///   2. `<project>/android/local.properties` `sdk.dir`, written by `flutter
  ///      build` for this application
  ///   3. `flutter config` `android-sdk`
  ///   4. `ANDROID_SDK_ROOT` (deprecated spelling, still the only one set on
  ///      e.g. the Arch Linux `android-sdk` packages)
  ///   5. Platform-default install location
  ///   6. For each hit above also try `<dir>/sdk` (legacy layout)
  ///   7. `aapt` on PATH -> parent.parent.parent if it passes
  ///      [_validSdkDirectory]
  ///   8. `adb` on PATH -> parent.parent if it passes [_validSdkDirectory]
  Future<List<Uri>> _collectSdkRootCandidates({
    required Map<String, String> environment,
    UserConfig? userConfig,
    Logger? logger,
    AndroidNdkDiscovery? discovery,
    bool includePlatformDefault = true,
  }) async {
    final candidates = <Uri>[];
    final seen = <String>{};

    void addIfValid(String raw, String via) {
      if (raw.isEmpty) return;
      final dir = Directory(raw).absolute.uri.normalizePath();
      if (_tryAdd(dir, candidates, seen, via: via, discovery: discovery)) return;
      // Legacy `<home>/sdk` fallback used when ANDROID_HOME points at the
      // user home rather than the SDK itself.
      if (!_tryAdd(dir.resolve('sdk/'), candidates, seen, via: '$via + sdk/', discovery: discovery)) {
        discovery?.rejectedSdkRoots.add(
          '${_displayPath(dir.toFilePath())} (from $via): not an Android SDK root '
          '(needs platform-tools/ or licenses/)',
        );
      }
    }

    // 1. userConfig.androidHome (already normalised to forward slashes).
    if (userConfig?.androidHome != null) {
      addIfValid(userConfig!.androidHome!, 'user_defines android_home');
    }

    // 2/3. Paths the tooling persisted instead of exporting.
    for (final persisted in _persistedSdkRoots(
      userConfig: userConfig,
      logger: logger,
      discovery: discovery,
    )) {
      addIfValid(persisted.path, persisted.via);
    }

    // 4. ANDROID_HOME, ANDROID_SDK_ROOT env vars. `ANDROID_HOME` is usually
    // already folded into userConfig.androidHome; probing it again keeps this
    // function correct when it is called with a bare environment map.
    for (final key in const [kAndroidHome, kAndroidSdkRoot]) {
      final value = environment[key];
      if (value != null && value.isNotEmpty) {
        addIfValid(value, key);
      }
    }

    // 5. Platform-default install location.
    final home = _searchHostState && includePlatformDefault
        ? environment['HOME'] ?? environment['USERPROFILE']
        : null;
    if (home != null && home.isNotEmpty) {
      final defaultPath = switch (Platform.operatingSystem) {
        'linux' => '$home/Android/Sdk',
        'macos' => '$home/Library/Android/sdk',
        'windows' => '$home/AppData/Local/Android/Sdk',
        _ => null,
      };
      if (defaultPath != null) addIfValid(defaultPath, 'platform default location');
    }

    // 6/7. PATH aapt / adb reverse discovery.
    // SDK layout: $SDK/build-tools/<v>/aapt     -> parent.parent.parent == SDK
    //             $SDK/platform-tools/adb        -> parent.parent     == SDK
    final aaptBins = _searchHostState
        ? await _whichAll('aapt', logger: logger, environment: environment)
        : const <Uri>[];
    if (_searchHostState && aaptBins.isEmpty) {
      discovery?.pathProbes.add('`aapt` on PATH: not found');
    }
    for (final aaptBin in aaptBins) {
      discovery?.pathProbes.add('`aapt` on PATH: ${_displayPath(aaptBin.toFilePath())}');
      addIfValid(aaptBin.resolve('../../..').toFilePath(), 'aapt on PATH');
    }
    final adbBins = _searchHostState
        ? await _whichAll('adb', logger: logger, environment: environment)
        : const <Uri>[];
    if (_searchHostState && adbBins.isEmpty) {
      discovery?.pathProbes.add('`adb` on PATH: not found');
    }
    for (final adbBin in adbBins) {
      discovery?.pathProbes.add('`adb` on PATH: ${_displayPath(adbBin.toFilePath())}');
      addIfValid(adbBin.resolve('../..').toFilePath(), 'adb on PATH');
    }

    return candidates;
  }

  /// SDK roots persisted by the tooling instead of exported as variables, in
  /// priority order, each labelled with its source.
  ///
  /// `android/local.properties` outranks `flutter config`: it names the SDK that
  /// the Gradle build of *this* application uses, and therefore the SDK the
  /// Android Gradle plugin installs its NDK into.
  List<({String path, String via})> _persistedSdkRoots({
    UserConfig? userConfig,
    Logger? logger,
    AndroidNdkDiscovery? discovery,
  }) {
    final out = <({String path, String via})>[];
    final local = _localProperties(userConfig: userConfig, logger: logger, discovery: discovery);
    if (local?.sdkDir != null) {
      out.add((path: local!.sdkDir!, via: '${_displayPath(local.file!.path)} sdk.dir'));
    }
    final configSdk = _flutterSetting(FlutterConfigKeys.androidSdk, logger: logger, discovery: discovery);
    if (configSdk != null) {
      out.add((path: configSdk, via: 'flutter config ${FlutterConfigKeys.androidSdk}'));
    }
    return out;
  }

  /// NDK roots persisted by the tooling; same sources as
  /// [_persistedSdkRoots] and the precedence the Flutter tool and the Android
  /// Gradle plugin give them over `ANDROID_NDK_HOME`.
  List<({String path, String via})> _persistedNdkRoots({UserConfig? userConfig, Logger? logger}) {
    final out = <({String path, String via})>[];
    final configNdk = _flutterSetting(FlutterConfigKeys.androidNdk, logger: logger);
    if (configNdk != null) {
      out.add((path: configNdk, via: 'flutter config ${FlutterConfigKeys.androidNdk}'));
    }
    final local = _localProperties(userConfig: userConfig, logger: logger);
    if (local?.ndkDir != null) {
      out.add((path: local!.ndkDir!, via: '${_displayPath(local.file!.path)} ndk.dir'));
    }
    return out;
  }

  /// The project's `android/local.properties`, searched from
  /// [UserConfig.workspaceRoot] - or from the current directory when the whole
  /// machine is fair game.
  AndroidLocalProperties? _localProperties({
    UserConfig? userConfig,
    Logger? logger,
    AndroidNdkDiscovery? discovery,
  }) {
    final start = userConfig?.workspaceRoot;
    if (start == null && !_searchHostState) {
      discovery?.configProbes.add('android/local.properties: not searched');
      return null;
    }
    final local = findAndroidLocalProperties(startDirectory: start, logger: logger);
    if (local == null) {
      discovery?.configProbes.add(
        'android/local.properties: none above '
        '${_displayPath((start ?? Uri.directory(Directory.current.path)).toFilePath())}',
      );
    }
    return local;
  }

  /// A path recorded in the Flutter tool's settings file, which
  /// [AndroidNdkResolver.forTests] replaces with a fixture.
  String? _flutterSetting(String key, {Logger? logger, AndroidNdkDiscovery? discovery}) {
    if (_flutterConfigFile == null && !_searchHostState) {
      discovery?.configProbes.add('flutter config $key: not searched');
      return null;
    }
    final value = flutterSetting(key, settingsFile: _flutterConfigFile, logger: logger);
    if (value == null) {
      discovery?.configProbes.add(
        'flutter config $key: not set '
        '(${_displayPath((_flutterConfigFile ?? flutterSettingsFile())?.toFilePath() ?? '<no home directory>')})',
      );
    }
    return value;
  }

  /// Inserts [dir] into [candidates] if it is a valid SDK root and has not
  /// been added yet. Returns `true` when the directory is either freshly
  /// added or was already present in [seen] (so callers can use its return
  /// value to skip the legacy `<dir>/sdk` fallback without adding a
  /// redundant second entry).
  static bool _tryAdd(
    Uri dir,
    List<Uri> candidates,
    Set<String> seen, {
    required String via,
    AndroidNdkDiscovery? discovery,
  }) {
    if (!_validSdkDirectory(dir)) return false;
    final key = dir.toString();
    if (seen.contains(key)) return true;
    seen.add(key);
    candidates.add(dir);
    discovery?.probedSdkRoots.add('${_displayPath(dir.toFilePath())} (from $via)');
    return true;
  }

  /// Whether [dir] looks like an Android SDK root. Mirrors Flutter
  /// `AndroidSdk.validSdkDirectory` (must contain `platform-tools/` or
  /// `licenses/`).
  static bool _validSdkDirectory(Uri dir) {
    return Directory.fromUri(dir.resolve('platform-tools/')).existsSync() ||
        Directory.fromUri(dir.resolve('licenses/')).existsSync();
  }

  /// Returns every executable named [name] found on `PATH`.
  ///
  /// Uses `where` on Windows and `which -a` on POSIX, then resolves symlinks.
  /// Failures (binary not installed) return an empty list so callers can chain
  /// without try/catch.
  Future<List<Uri>> _whichAll(String name, {Logger? logger, Map<String, String>? environment}) async {
    final executable = Uri.file(Platform.isWindows ? 'where.exe' : 'which');
    final arguments = [if (!Platform.isWindows) '-a', name];
    try {
      // `where` on Windows matches the pattern against the extensions listed in
      // PATHEXT. Environments passed to build hooks (e.g. by hooks_runner) are
      // filtered to an allowlist that does not include PATHEXT, so without a
      // fallback `where cmake` would not match `cmake.exe`.
      final hasUsablePathext =
          environment?.entries.any(
            (entry) => entry.key.toLowerCase() == 'pathext' && entry.value.trim().isNotEmpty,
          ) ??
          false;
      final environmentWithPathext = Platform.isWindows && !hasUsablePathext
          ? {
              if (environment != null) ...environment,
              'PATHEXT': '.COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC;.CPL',
            }
          : environment;
      final result = await runProcess(
        executable: executable,
        arguments: arguments,
        logger: logger,
        environment: environmentWithPathext,
        captureOutput: true,
        throwOnUnexpectedExitCode: false,
      );
      if (result.exitCode != 0) return const [];
      final out = <Uri>[];
      for (final raw in LineSplitter.split(result.stdout)) {
        final path = raw.trim();
        if (path.isEmpty) continue;
        final file = File(path);
        try {
          if (await file.exists()) {
            out.add(File(await file.resolveSymbolicLinks()).uri);
          }
        } on FileSystemException {
          // Stale entry / disappeared between `which` and the existence check.
        }
      }
      return out;
    } on ProcessException {
      return const [];
    }
  }

  /// Builds the ordered, de-duplicated list of NDK root candidates.
  ///
  /// Resolution order (Flutter `getNdkDirectoriesInResolutionOrder`, with the
  /// two variables `hooks_runner` forwards and GitHub runners set):
  ///   1. persisted overrides: `flutter config` `android-ndk`, then
  ///      `android/local.properties` `ndk.dir`
  ///   2. `ANDROID_NDK_HOME`, then `ANDROID_NDK_LATEST_HOME`,
  ///      `ANDROID_NDK_ROOT`, `ANDROID_NDK_PATH`, `ANDROID_NDK`
  ///   3. For each entry in [sdkRoots]: `<root>/ndk/<version>/` enumerated in
  ///      descending `Version.parse` order (entries that don't parse are
  ///      skipped). Linux-only legacy `<root>/ndk-bundle/` is appended
  ///      afterwards.
  ///   4. `ndk-build` on PATH (lowest priority fallback).
  Future<List<({Uri uri, Version? version})>> _collectNdkRootCandidates({
    required List<Uri> sdkRoots,
    required Map<String, String> environment,
    UserConfig? userConfig,
    Logger? logger,
    AndroidNdkDiscovery? discovery,
  }) async {
    final out = <({Uri uri, Version? version})>[];
    final seen = <String>{};

    void addIfNew(Uri uri, {required String via, Version? version}) {
      final key = uri.toString();
      if (seen.contains(key)) return;
      seen.add(key);
      out.add((uri: uri, version: version));
      discovery?.probedNdkRoots.add(
        '${_displayPath(uri.toFilePath())} (from $via)'
        '${version == null ? '' : ', version $version'}',
      );
    }

    // 1. Overrides persisted by `flutter config` / `android/local.properties`,
    // which outrank the environment for the Flutter tool and Gradle alike.
    for (final persisted in _persistedNdkRoots(userConfig: userConfig, logger: logger)) {
      final uri = Directory(persisted.path).absolute.uri.normalizePath();
      if (Directory.fromUri(uri).existsSync()) {
        addIfNew(uri, version: _tryParseVersion(uri), via: persisted.via);
      } else {
        discovery?.rejectedNdkRoots.add(
          '${_displayPath(uri.toFilePath())} (from ${persisted.via}): directory does not exist',
        );
      }
    }

    // 2. NDK env vars (verbatim NDK root paths).
    for (final v in _ndkEnvironmentVariables) {
      final path = environment[v];
      if (path == null || path.isEmpty) continue;
      final uri = Directory(path).absolute.uri.normalizePath();
      if (Directory.fromUri(uri).existsSync()) {
        addIfNew(uri, version: _tryParseVersion(uri), via: v);
      } else {
        discovery?.rejectedNdkRoots.add(
          '${_displayPath(uri.toFilePath())} (from $v): directory does not exist',
        );
        logger?.warning('$v=$path does not exist, ignoring.');
      }
    }

    // 3. <sdkRoot>/ndk/<v>/ discovery + Linux ndk-bundle.
    for (final sdkDir in sdkRoots) {
      final ndkDir = sdkDir.resolve('ndk/');
      final ndkDirectory = Directory.fromUri(ndkDir);
      if (ndkDirectory.existsSync()) {
        final versions = <Version>[];
        final unparsed = <String>[];
        for (final entity in ndkDirectory.listSync()) {
          if (entity is! Directory) continue;
          try {
            versions.add(Version.parse(_basename(entity.uri)));
          } on Exception {
            // Mirror Flutter `getNdkDirectoriesInResolutionOrder`:
            // entries whose dirname is not a parseable Version are skipped.
            unparsed.add(_basename(entity.uri));
          }
        }
        if (versions.isEmpty) {
          discovery?.rejectedNdkRoots.add(
            '${_displayPath(ndkDir.toFilePath())}: no version directories'
            '${unparsed.isEmpty ? '' : ' (contains: ${unparsed.join(', ')})'}',
          );
        }
        versions.sort((a, b) => -a.compareTo(b));
        for (final v in versions) {
          addIfNew(ndkDir.resolve('$v/'), version: v, via: '${_displayPath(sdkDir.toFilePath())}/ndk');
        }
      } else {
        discovery?.rejectedNdkRoots.add('${_displayPath(ndkDir.toFilePath())}: directory does not exist');
      }
      if (Platform.isLinux) {
        // Pre-`ndk/<v>/` layout where the single NDK lived under
        // `<sdk>/ndk-bundle/`.
        final ndkBundle = sdkDir.resolve('ndk-bundle/');
        if (Directory.fromUri(ndkBundle).existsSync()) {
          addIfNew(ndkBundle, version: null, via: 'legacy ndk-bundle');
        }
      }
    }

    // 4. ndk-build on PATH (lowest priority).
    final ndkBuildInstances = _searchHostState
        ? await PathToolResolver(
            toolName: 'ndk-build',
            executableName: Platform.isWindows ? 'ndk-build.cmd' : 'ndk-build',
          ).resolve(logger: logger, environment: environment)
        : const <ToolInstance>[];
    if (_searchHostState && ndkBuildInstances.isEmpty) {
      discovery?.pathProbes.add('`ndk-build` on PATH: not found');
    }
    for (final instance in ndkBuildInstances) {
      // `<ndk>/ndk-build(.cmd)` -> NDK root is parent.
      addIfNew(instance.uri.resolve('..').normalizePath(), version: null, via: 'ndk-build on PATH');
    }

    return out;
  }

  /// Resolves `clang`, `llvm-ar`, `ld.lld` binaries bundled with [ndkRoot].
  ///
  /// Probes the single host directory documented by the NDK for the current
  /// operating system first (see [_llvmHostDirectoryName]). If that directory
  /// does not exist falls back to listing every entry under `prebuilt/` so
  /// future host triples (e.g. `darwin-arm64`) keep working. The previous
  /// implementation had a copy-paste bug where the `ld.lld` existence check
  /// used the `llvm-ar` path; this is fixed here.
  Future<List<ToolInstance>> _resolveToolsForNdk(Uri ndkRoot, {Logger? logger}) async {
    final prebuiltBase = ndkRoot.resolve('toolchains/llvm/prebuilt/');

    final probes = <Uri>[];
    final hostName = _llvmHostDirectoryName[Platform.operatingSystem];
    if (hostName != null) {
      final known = prebuiltBase.resolve('$hostName/');
      if (Directory.fromUri(known).existsSync()) {
        probes.add(known);
      }
    }
    if (probes.isEmpty) {
      final prebuiltDir = Directory.fromUri(prebuiltBase);
      if (prebuiltDir.existsSync()) {
        for (final entity in prebuiltDir.listSync()) {
          if (entity is Directory) probes.add(entity.uri.normalizePath());
        }
      }
    }

    final result = <ToolInstance>[];
    for (final hostDir in probes) {
      final bin = hostDir.resolve('bin/');
      await _addVersionedTool(result, bin, 'clang', androidNdkClang, logger: logger);
      await _addVersionedTool(result, bin, 'llvm-ar', androidNdkLlvmAr, logger: logger);
      await _addVersionedTool(result, bin, 'ld.lld', androidNdkLld, logger: logger);
    }
    return result;
  }

  /// Adds the version-resolved [tool] under [binDir] to [result] if the
  /// executable exists. No-op otherwise.
  static Future<void> _addVersionedTool(
    List<ToolInstance> result,
    Uri binDir,
    String exeName,
    Tool tool, {
    Logger? logger,
  }) async {
    final uri = binDir.resolve(OS.current.executableFileName(exeName));
    if (!await File.fromUri(uri).exists()) return;
    result.add(
      await CliVersionResolver.lookupVersion(
        ToolInstance(tool: tool, uri: uri),
        logger: logger,
      ),
    );
  }

  /// Parses the last non-empty path segment of [uri] as a [Version].
  static Version? _tryParseVersion(Uri uri) {
    try {
      return Version.parse(_basename(uri));
    } on Exception {
      return null;
    }
  }

  /// Returns the last non-empty path segment of [uri].
  static String _basename(Uri uri) {
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    return segments.isEmpty ? '' : segments.last;
  }
}

/// The outcome of [AndroidNdkResolver.resolveWithDiscovery]: the usual instance
/// list plus what discovery looked at.
typedef AndroidNdkResolution = ({List<ToolInstance> instances, AndroidNdkDiscovery discovery});

/// Test seam for [androidSdkRootPaths]: when set, it replaces host discovery.
///
/// The CMake and Ninja install-location tests assert the exact glob patterns
/// they search, which an Android SDK installed on the machine running the test
/// would otherwise extend.
@visibleForTesting
Future<List<String>> Function()? unitTestAndroidSdkRoots;

/// Every existing Android SDK root, in the priority order [AndroidNdkResolver]
/// uses, as forward-slash paths without a trailing slash.
///
/// The Android SDK ships a `cmake` and a `ninja`, and finding them means finding
/// the SDK first; this is that lookup in one place, so that the tool resolvers
/// cannot drift away from NDK discovery.
///
/// [includePlatformDefault] is off for the CMake and Ninja resolvers, which
/// already glob the default location without requiring it to look like a
/// complete SDK. The `PATH` reverse lookup (a `which` per probe) is never done
/// here; the NDK resolver does it for itself.
Future<List<String>> androidSdkRootPaths({
  Map<String, String>? environment,
  UserConfig? userConfig,
  Logger? logger,
  AndroidNdkResolver resolver = const AndroidNdkResolver(),
  bool includePlatformDefault = true,
}) async {
  final stub = unitTestAndroidSdkRoots;
  if (stub != null) {
    return stub();
  }
  final roots = await resolver._collectSdkRootCandidates(
    environment: environment ?? Platform.environment,
    userConfig: userConfig,
    logger: logger,
    includePlatformDefault: includePlatformDefault,
  );
  return [for (final root in roots) root.toFilePath().replaceAll(r'\', '/').replaceAll(RegExp(r'/+$'), '')];
}

/// What NDK/SDK discovery inspected, so that an empty result can say whether
/// nothing was installed, something was installed where we do not look, or
/// `ndk_version` filtered it out; see [resolveAndroidNdk].
///
/// Variables are reported as `<set>` / `<unset>` only: a build log gets pasted
/// into issue trackers, and the paths worth showing are the resolved ones.
class AndroidNdkDiscovery {
  /// The NDK/SDK variables that were consulted, in priority order.
  final List<String> environmentStatus = <String>[];

  /// Reverse discovery from `PATH` (`aapt`, `adb`), which is how a non-standard
  /// SDK install is usually found.
  final List<String> pathProbes = <String>[];

  /// Directories accepted as an Android SDK root.
  final List<String> probedSdkRoots = <String>[];

  /// Directories that looked like an SDK location but are not one.
  final List<String> rejectedSdkRoots = <String>[];

  /// Persisted configuration that was consulted but yielded nothing (`flutter
  /// config`, `android/local.properties`). Without these, "the project pinned
  /// an SDK we never read" is indistinguishable from "no SDK exists".
  final List<String> configProbes = <String>[];

  /// Directories accepted as an NDK root, in priority order.
  final List<String> probedNdkRoots = <String>[];

  /// NDK locations that were checked and are missing.
  final List<String> rejectedNdkRoots = <String>[];

  /// Records which of the recognised variables the environment provides.
  void recordEnvironment(Map<String, String> environment) {
    for (final key in const [kAndroidHome, kAndroidSdkRoot, ..._ndkEnvironmentVariables]) {
      final value = environment[key];
      environmentStatus.add('$key=${value == null || value.isEmpty ? '<unset>' : '<set>'}');
    }
  }

  /// Every entry, in the order discovery consulted them.
  List<String> get probeLines => [
    ...environmentStatus,
    ...configProbes,
    ...pathProbes,
    ...probedSdkRoots,
    ...rejectedSdkRoots,
    ...probedNdkRoots,
    ...rejectedNdkRoots,
  ];
}

/// The NDK selected by [resolveAndroidNdk].
class ResolvedAndroidNdk {
  ResolvedAndroidNdk({required this.instance, required this.discovery});

  /// The `<ndk>` directory instance.
  final ToolInstance instance;

  /// What discovery inspected on the way to [instance].
  final AndroidNdkDiscovery discovery;

  /// `build/cmake/android.toolchain.cmake` inside the NDK.
  Uri get toolchainFile => instance.uri.resolve('build/cmake/android.toolchain.cmake');
}

/// Resolves the Android NDK, or throws [NativeToolNotFoundException].
///
/// Unlike [androidNdk]'s resolver, which returns an empty list when it finds
/// nothing, this never lets the caller reach a `Bad state: No element` (the
/// failure mode of
/// [issue 51](https://github.com/rainyl/native_toolchain_cmake/issues/51)):
/// the exception carries the probed locations and the steps to fix it.
Future<ResolvedAndroidNdk> resolveAndroidNdk({
  required Logger? logger,
  UserConfig? userConfig,
  Map<String, String>? environment,
  Architecture? targetArchitecture,
  OS targetOS = OS.android,
}) async {
  final resolver = androidNdk.defaultResolver;
  final List<ToolInstance> instances;
  final AndroidNdkDiscovery discovery;
  if (resolver is AndroidNdkResolver) {
    final resolution = await resolver.resolveWithDiscovery(
      logger: logger,
      userConfig: userConfig,
      environment: environment,
    );
    instances = resolution.instances;
    discovery = resolution.discovery;
  } else {
    // A test or a caller replaced the resolver; it cannot produce a report.
    instances =
        await resolver?.resolve(logger: logger, userConfig: userConfig, environment: environment) ??
        const <ToolInstance>[];
    discovery = AndroidNdkDiscovery()
      ..rejectedNdkRoots.add('the Android NDK resolver in use returned no instance');
  }

  final ndk = requireTool(
    instances.where((instance) => instance.tool == androidNdk).toList(),
    toolName: androidNdk.name,
    targetOS: targetOS,
    targetArchitecture: targetArchitecture,
    probed: discovery.probeLines,
    // An SDK without an NDK is the case of issue 51: the advice is not
    // "install the NDK somewhere", it is "install it into the SDK you have, in
    // the image, before Gradle runs".
    howToFix: discovery.probedSdkRoots.isEmpty ? _androidNdkHowToFix : _ndkIntoSdkHowToFix,
  );
  return ResolvedAndroidNdk(instance: ndk, discovery: discovery);
}

/// Remediation for "not even an Android SDK was found". Kept here, next to the
/// discovery it describes, rather than in the generic exception.
const _installIntoSdkFromScratchHint = 'Install the Android SDK, with an NDK in it.';
const _sdkLocationHint =
    'If the SDK is installed somewhere discovery does not look, point at it: `ANDROID_HOME` / '
    '`ANDROID_SDK_ROOT` for the SDK, `ANDROID_NDK_HOME` / `ANDROID_NDK_LATEST_HOME` for a '
    'standalone NDK. `android/local.properties` (`sdk.dir`) and '
    '`flutter config --android-sdk` are read as well.';
const _userDefinesNdkHint =
    "Or pin it from the depending package's `pubspec.yaml`, which needs no environment at all:\n"
    '    hooks:\n'
    '      user_defines:\n'
    '        <PACKAGE_NAME>:\n'
    '          android:\n'
    '            android_home: /path/to/android-sdk\n'
    '            ndk_version: 28.2.13676358';
const _filteredEnvironmentHint =
    'Build hooks run with a filtered environment: `hooks_runner` forwards PATH, HOME, APPDATA, '
    'ANDROID_HOME and ANDROID_NDK_*, little else, so a variable set only in a shell profile may '
    'not reach the hook.';
const List<String> _androidNdkHowToFix = [
  _installIntoSdkFromScratchHint,
  _sdkLocationHint,
  _userDefinesNdkHint,
  _filteredEnvironmentHint,
];

/// Remediation for "Android SDK found, NDK missing".
const _installIntoSdkHint = 'Install an NDK into the Android SDK listed above.';
const _ciImageHint =
    'In CI, install it in the image: the Android Gradle plugin downloads the NDK lazily, with no '
    'ordering guarantee against the Dart build hook, so relying on it fails intermittently '
    'or always.';
const _standaloneNdkHint =
    'Or point at a standalone NDK with `ANDROID_NDK_HOME` / `ANDROID_NDK_LATEST_HOME`, or pin '
    'a version with `hooks.user_defines.<PACKAGE>.android.ndk_version`.';
const List<String> _ndkIntoSdkHowToFix = [_installIntoSdkHint, _ciImageHint, _standaloneNdkHint];

/// Forward slashes in user-facing messages, on every platform.
String _displayPath(String path) => path.replaceAll(r'\', '/');
