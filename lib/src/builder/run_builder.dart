// Copyright (c) 2025, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.
//
// This file is adapted from https://github.com/dart-lang/native/tree/main/pkgs/native_toolchain_c
// Copyright (c) 2024, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io';
import 'dart:math';

import 'package:change_case/change_case.dart';
import 'package:code_assets/code_assets.dart';
import 'package:logging/logging.dart';
import 'package:pub_semver/pub_semver.dart';

import '../native_toolchain/android_ndk.dart';
import '../native_toolchain/cmake.dart';
import '../native_toolchain/ninja.dart';
import '../native_toolchain/xcode.dart';
import '../tool/tool_instance.dart';
import '../utils/package_config_parser.dart';
import '../utils/run_process.dart';
import 'build_mode.dart';
import 'builder_args.dart';
import 'exception.dart';
import 'generator.dart';
import 'log_level.dart';
import 'user_config.dart';

const List<String> _cmakeHowToFix = [
  'Install CMake and make sure it is on PATH of the build hook.',
  'Android builds can use the CMake inside the Android SDK.',
];

class RunCMakeBuilder {
  final OS targetOS;
  final Architecture targetArchitecture;
  final AndroidCodeConfig? android;
  final IOSCodeConfig? iOS;
  final MacOSCodeConfig? macOS;
  final Logger? logger;
  final Uri sourceDir;
  final Uri outDir;

  /// -D
  final Map<String, String?> defines;

  /// -DCMAKE_BUILD_TYPE
  final BuildMode buildMode;

  /// -G
  final Generator generator;

  /// The generator this build runs with.
  ///
  /// Android defaults to Ninja (the NDK toolchain file is paired with it, as it
  /// is for the Android Gradle plugin); everywhere else [Generator.defaultGenerator] means
  /// "let CMake decide".
  Generator get effectiveGenerator =>
      generator == Generator.defaultGenerator && targetOS == OS.android ? Generator.ninja : generator;

  /// -T
  final String? toolset;

  final List<String>? targets;

  // ios.toolchain.cmake
  // https://github.com/leetal/ios-cmake?tab=readme-ov-file#exposed-variables
  final AppleBuilderArgs appleArgs;

  // android ndk
  final AndroidBuilderArgs androidArgs;

  // user defined configs
  final UserConfig userConfig;

  /// log level of CMake
  final LogLevel logLevel;

  /// save the last generate status of native_toolchain_cmake
  final String lastGenStatusFile;

  /// number of parallel jobs to use
  final int? parallelJobs;
  final bool parallelUseAllProcessors;

  RunCMakeBuilder({
    required this.sourceDir,
    required this.outDir,
    OS? targetOS,
    Architecture? targetArchitecture,
    this.android,
    this.iOS,
    this.macOS,
    this.logger,
    this.defines = const {},
    this.generator = Generator.defaultGenerator,
    this.toolset,
    this.buildMode = BuildMode.release,
    this.targets,
    this.androidArgs = const AndroidBuilderArgs(),
    this.appleArgs = const AppleBuilderArgs(),
    this.logLevel = LogLevel.STATUS,
    this.lastGenStatusFile = 'ntc_last_generate_status.txt',
    this.parallelUseAllProcessors = false,
    int? parallelJobs,
    UserConfig? userConfig,
    CodeConfig? codeConfig,
  }) : targetOS = targetOS ?? codeConfig?.targetOS ?? OS.current,
       targetArchitecture = targetArchitecture ?? codeConfig?.targetArchitecture ?? Architecture.current,
       userConfig = userConfig ?? UserConfig(targetOS: targetOS ?? codeConfig?.targetOS ?? OS.current),
       parallelJobs = parallelJobs ?? (parallelUseAllProcessors ? Platform.numberOfProcessors : null);

  /// [userConfig] with [UserConfig.workspaceRoot] set to [outDir], which is
  /// where discovery finds the application's `android/local.properties` from.
  UserConfig get scopedUserConfig => userConfig.copyWith(workspaceRoot: userConfig.workspaceRoot ?? outDir);

  /// The `cmake` executable to run.
  ///
  /// Throws [NativeToolNotFoundException] when no CMake was found, instead of
  /// the `Bad state: No element` an empty resolver result used to produce.
  Future<Uri> cmakePath({Map<String, String>? environment}) async {
    final cmakeTools =
        await cmake.defaultResolver?.resolve(
          logger: logger,
          userConfig: scopedUserConfig,
          environment: environment,
        ) ??
        const <ToolInstance>[];
    return requireTool(
      cmakeTools,
      toolName: cmake.name,
      targetOS: targetOS,
      targetArchitecture: targetArchitecture,
      howToFix: _cmakeHowToFix,
    ).uri;
  }

  /// The `ninja` executable to run.
  ///
  /// Only reached when the Ninja generator is in use: Android and WebAssembly
  /// builds select it by default, other platforms only if a `generator` of
  /// [Generator.ninja] was given. Otherwise CMake picks its own generator and
  /// Ninja is not needed at all.
  ///
  /// Throws [NativeToolNotFoundException] when no Ninja was found.
  Future<Uri> ninjaPath({Map<String, String>? environment}) async {
    final ninjaTools =
        await ninja.defaultResolver?.resolve(
          logger: logger,
          userConfig: scopedUserConfig,
          environment: environment,
        ) ??
        const <ToolInstance>[];
    const installHint = 'Install Ninja and make sure it is on PATH of the build hook.';
    const sdkHint = 'Android builds can use the Ninja inside the Android SDK (`<sdk>/cmake/<version>/bin`).';
    const generatorHint =
        'Android and WebAssembly builds select the Ninja generator; elsewhere CMake uses its own '
        'default, so pass `generator: Generator.ninja` only if you really want it there.';
    return requireTool(
      ninjaTools,
      toolName: ninja.name,
      targetOS: targetOS,
      targetArchitecture: targetArchitecture,
      howToFix: const [installHint, sdkHint, generatorHint],
    ).uri;
  }

  Future<Uri> currentPackageRoot() async => Uri.directory(await getPackagePath("native_toolchain_cmake"));

  Future<Uri> iosToolchainCmake() async => (await currentPackageRoot()).resolve('cmake/ios.toolchain.cmake');

  /// `<ndk>/build/cmake/android.toolchain.cmake`.
  Future<Uri> androidToolchainCmake({Map<String, String>? environment}) async => (await resolveAndroidNdk(
    logger: logger,
    userConfig: scopedUserConfig,
    environment: environment,
    targetOS: targetOS,
    targetArchitecture: targetArchitecture,
  )).toolchainFile;

  /// The CMake toolchain file for the current [targetArchitecture].
  ///
  /// The toolchain files are picked purely by target architecture. Each file
  /// decides whether to use the host compiler (when the host already targets
  /// the requested architecture) or the `*-linux-gnu-gcc` cross compiler
  /// wrapper, so cross-compiling from e.g. arm64 to x64 never falls back to
  /// the host compiler.
  Future<Uri> linuxToolchainCmake() async => switch (targetArchitecture) {
    Architecture.ia32 => (await currentPackageRoot()).resolve('cmake/i686-linux-gnu.toolchain.cmake'),
    Architecture.x64 => (await currentPackageRoot()).resolve('cmake/x86_64-linux-gnu.toolchain.cmake'),
    Architecture.arm64 => (await currentPackageRoot()).resolve('cmake/aarch64-linux-gnu.toolchain.cmake'),
    Architecture.riscv64 => (await currentPackageRoot()).resolve('cmake/riscv64-linux-gnu.toolchain.cmake'),
    _ => throw UnimplementedError('Unsupported architecture: $targetArchitecture for Linux'),
  };

  Future<Uri> iosSdk(IOSSdk iosSdk, {required Logger? logger}) async {
    const xcodeHint = 'Install Xcode; the iOS SDKs come with it.';
    if (iosSdk == IOSSdk.iPhoneOS) {
      return requireTool(
        (await iPhoneOSSdk.defaultResolver!.resolve(
          logger: logger,
          userConfig: scopedUserConfig,
        )).where((i) => i.tool == iPhoneOSSdk).toList(),
        toolName: iPhoneOSSdk.name,
        targetOS: OS.iOS,
        targetArchitecture: targetArchitecture,
        howToFix: const [xcodeHint],
      ).uri;
    }
    assert(iosSdk == IOSSdk.iPhoneSimulator);
    return requireTool(
      (await iPhoneSimulatorSdk.defaultResolver!.resolve(
        logger: logger,
        userConfig: scopedUserConfig,
      )).where((i) => i.tool == iPhoneSimulatorSdk).toList(),
      toolName: iPhoneSimulatorSdk.name,
      targetOS: OS.iOS,
      targetArchitecture: targetArchitecture,
      howToFix: const ['Install the iOS simulator platform, which comes with Xcode.'],
    ).uri;
  }

  Future<Uri> macosSdk({required Logger? logger}) async => requireTool(
    (await macosxSdk.defaultResolver!.resolve(
      logger: logger,
      userConfig: scopedUserConfig,
    )).where((i) => i.tool == macosxSdk).toList(),
    toolName: macosxSdk.name,
    targetOS: OS.macOS,
    targetArchitecture: targetArchitecture,
    howToFix: const ['Install Xcode.'],
  ).uri;

  Uri androidSysroot(ToolInstance compiler) => compiler.uri.resolve('../sysroot/');

  /// Run CMake to generate and build the project.
  ///
  /// - [environment] additional environment variables to pass to CMake.
  /// - [skipGenerateIfCached] whether to skip generating the CMake project.
  Future<void> run({Map<String, String>? environment, bool skipGenerateIfCached = false}) async {
    bool skipGenerate = false;
    if (skipGenerateIfCached) {
      final cmakeCacheExists = await File.fromUri(outDir.resolve('CMakeCache.txt')).exists();
      final lastGenExitCode = await getLastGenExitCode();
      if (cmakeCacheExists && lastGenExitCode == 0) {
        logger?.warning(
          'CMake project is already successfully generated '
          'and skipGenerateIfCached is requested, skip generating.',
        );
        skipGenerate = true;
      }
    }
    if (!skipGenerate) {
      final result = await _generate(environment: environment);
      if (result.exitCode != 0) {
        throw Exception('Failed to generate CMake project: ${result.stderr}');
      }
    }

    final result1 = await _build(environment: environment);
    if (result1.exitCode != 0) {
      throw Exception('Failed to build CMake project: ${result1.stderr}');
    }
  }

  /// Builds [targets] in the already generated build directory, without
  /// running the CMake generate step.
  ///
  /// The link hook uses this to build a target of the build hook's tree (see
  /// `cmake/treeshake.cmake`), which requires that the tree was configured
  /// before - the generate step belongs to the build hook.
  ///
  /// - [environment] additional environment variables to pass to CMake.
  Future<void> buildTarget({required List<String> targets, Map<String, String>? environment}) async {
    final cacheFile = File.fromUri(outDir.resolve('CMakeCache.txt'));
    if (!cacheFile.existsSync()) {
      throw Exception(
        'CMake project is not generated in ${outDir.toFilePath()}: '
        'build the package before building a target of its tree.',
      );
    }
    final result = await _build(environment: environment, targetsOverride: targets);
    if (result.exitCode != 0) {
      throw Exception('Failed to build CMake target(s) ${targets.join(', ')}: ${result.stderr}');
    }
  }

  /// Installs [component] of the already built tree
  /// (`cmake --install <build dir> --component <component>`).
  ///
  /// Used to stage artifacts: `install(TARGETS ...)` resolves the platform's
  /// product path itself, which a POST_BUILD copy cannot do on the Xcode
  /// generator.
  ///
  /// - [environment] additional environment variables to pass to CMake.
  Future<void> installComponent({required String component, Map<String, String>? environment}) async {
    final cacheFile = File.fromUri(outDir.resolve('CMakeCache.txt'));
    if (!cacheFile.existsSync()) {
      throw Exception(
        'CMake project is not generated in ${outDir.toFilePath()}: '
        'build the package before installing a component of its tree.',
      );
    }
    final cmakeTools = await cmake.defaultResolver?.resolve(
      logger: logger,
      userConfig: scopedUserConfig,
      environment: environment,
    );
    final _cmake = requireTool(
      cmakeTools ?? const <ToolInstance>[],
      toolName: cmake.name,
      targetOS: targetOS,
      targetArchitecture: targetArchitecture,
      howToFix: _cmakeHowToFix,
    );
    final result = await runProcess(
      executable: _cmake.uri,
      arguments: [
        '--install',
        outDir.normalizePath().toFilePath(),
        '--config',
        buildMode.name.toCapitalCase(),
        '--component',
        component,
      ],
      logger: logger,
      workingDirectory: outDir,
      captureOutput: true,
      throwOnUnexpectedExitCode: false,
      environment: environment,
    );
    if (result.exitCode != 0) {
      throw Exception('Failed to install the CMake component $component: ${result.stderr}');
    }
  }

  Future<RunProcessResult> _generate({Map<String, String>? environment}) async {
    final defs = switch (targetOS) {
      OS.windows => await _generateWindowsDefines(),
      OS.linux => await _generateLinuxDefines(),
      OS.macOS => await _generateMacosDefines(),
      OS.iOS => await _generateIOSDefines(),
      OS.android => await _generateAndroidDefines(),
      _ => throw UnimplementedError('Unsupported OS: $targetOS'),
    };

    final _defines = <String>[
      '-DCMAKE_BUILD_TYPE=${buildMode.name.toCapitalCase()}',
      if (buildMode == BuildMode.debug) '-DCMAKE_C_FLAGS_DEBUG=-DDEBUG',
      if (buildMode == BuildMode.debug) '-DCMAKE_CXX_FLAGS_DEBUG=-DDEBUG',
      ...defs,
    ];
    defines.forEach((k, v) => _defines.add('-D$k=${v ?? "1"}'));

    // The CMake modules of this package (treeshake.cmake, toolchain files, ...),
    // so a project can `include(${DNTCM_CMAKE_DIR}/treeshake.cmake)` without
    // knowing where the package lives. Consumers may override it in [defines].
    if (!defines.containsKey('DNTCM_CMAKE_DIR')) {
      // Forward slashes: the value is used in `include(${DNTCM_CMAKE_DIR}/...)`.
      final moduleDir = (await dntcmCmakeDir()).toFilePath().replaceAll(r'\', '/');
      _defines.add('-DDNTCM_CMAKE_DIR=$moduleDir');
    }

    if (effectiveGenerator == Generator.ninja) {
      final ninjaBinUri = await ninjaPath(environment: environment);
      final ninjaBinDir = File.fromUri(ninjaBinUri).parent.path;
      _defines.add('-DCMAKE_PROGRAM_PATH=$ninjaBinDir');
    }
    final _generator = effectiveGenerator.toArgs();

    final results = await runProcess(
      executable: await cmakePath(environment: environment),
      arguments: [
        '--log-level=${logLevel.name}',
        '-S',
        sourceDir.normalizePath().toFilePath(),
        '-B',
        outDir.normalizePath().toFilePath(),
        if (toolset != null) '-T',
        if (toolset != null) toolset!,
        ..._generator,
        ..._defines,
      ],
      workingDirectory: outDir,
      logger: logger,
      captureOutput: true,
      throwOnUnexpectedExitCode: false,
      environment: environment,
    );

    // save the last generate status
    final msg =
        "command: ${results.command}\n"
        "exitCode: ${results.exitCode}\n"
    // "stdout: ${results.stdout}\n"
    // "stderr: ${results.stderr}\n"
    ;
    await File.fromUri(outDir.resolve(lastGenStatusFile)).writeAsString(msg);

    return results;
  }

  Future<RunProcessResult> _build({Map<String, String>? environment, List<String>? targetsOverride}) async {
    final cmakeTools = await cmake.defaultResolver?.resolve(
      logger: logger,
      userConfig: scopedUserConfig,
      environment: environment,
    );
    final _cmake = requireTool(
      cmakeTools ?? const <ToolInstance>[],
      toolName: cmake.name,
      targetOS: targetOS,
      targetArchitecture: targetArchitecture,
      howToFix: _cmakeHowToFix,
    );

    final _targets = targetsOverride ?? targets ?? const <String>[];
    final _parallelJobs = <String>[];
    // https://cmake.org/cmake/help/latest/manual/cmake.1.html#cmdoption-cmake-build-j
    // --parallel added in CMake 3.12.0
    if (parallelJobs != null && _cmake.version != null && _cmake.version! > Version.parse('3.12.0')) {
      _parallelJobs.addAll(['--parallel', parallelJobs.toString()]);
    }

    return runProcess(
      executable: _cmake.uri,
      arguments: [
        '--build',
        outDir.normalizePath().toFilePath(),
        '--config',
        buildMode.name.toCapitalCase(),
        if (_targets.isNotEmpty) '--target',
        if (_targets.isNotEmpty) ..._targets,
        ..._parallelJobs,
      ],
      logger: logger,
      workingDirectory: outDir,
      captureOutput: true,
      throwOnUnexpectedExitCode: false,
      environment: environment,
    );
  }

  Future<List<String>> _generateMacosDefines() async {
    if (targetOS != OS.macOS) {
      return [];
    }
    final defs = <String>[];
    final toolchain = await iosToolchainCmake();
    defs.add('-DCMAKE_TOOLCHAIN_FILE=${toolchain.normalizePath().toFilePath()}');
    final platform = macosPlatforms[targetArchitecture];
    assert(platform != null, 'Unsupported macOS architecture: $targetArchitecture');
    defs.add('-DPLATFORM=$platform');
    defs.add('-DDEPLOYMENT_TARGET=${macOS?.targetVersion ?? "10.15"}');
    defs.add('-DENABLE_BITCODE=${appleArgs.enableBitcode ? "ON" : "OFF"}');
    defs.add('-DENABLE_ARC=${appleArgs.enableArc ? "ON" : "OFF"}');
    defs.add('-DENABLE_VISIBILITY=${appleArgs.enableVisibility ? "ON" : "OFF"}');
    defs.add('-DENABLE_STRICT_TRY_COMPILE=${appleArgs.enableStrictTryCompile ? "ON" : "OFF"}');
    return defs;
  }

  Future<List<String>> _generateIOSDefines() async {
    if (targetOS != OS.iOS) {
      return [];
    }
    final defs = <String>[];
    final targetIosSdk = iOS?.targetSdk ?? IOSSdk.iPhoneOS;
    final targetIOSVersion = iOS?.targetVersion ?? '12.0';
    final toolchain = await iosToolchainCmake();
    defs.add('-DCMAKE_TOOLCHAIN_FILE=${toolchain.normalizePath().toFilePath()}');
    final platform = iosPlatforms[targetArchitecture]?[targetIosSdk];
    assert(platform != null, 'Unsupported iOS architecture: $targetArchitecture');
    defs.add('-DPLATFORM=$platform');
    defs.add('-DDEPLOYMENT_TARGET=$targetIOSVersion');
    defs.add('-DENABLE_BITCODE=${appleArgs.enableBitcode ? "ON" : "OFF"}');
    defs.add('-DENABLE_ARC=${appleArgs.enableArc ? "ON" : "OFF"}');
    defs.add('-DENABLE_VISIBILITY=${appleArgs.enableVisibility ? "ON" : "OFF"}');
    defs.add('-DENABLE_STRICT_TRY_COMPILE=${appleArgs.enableStrictTryCompile ? "ON" : "OFF"}');
    return defs;
  }

  Future<List<String>> _generateAndroidDefines() async {
    if (targetOS != OS.android) {
      return [];
    }
    final defs = <String>[];
    final toolchain = await androidToolchainCmake();
    defs.add('-DCMAKE_TOOLCHAIN_FILE=${toolchain.normalizePath().toFilePath()}');

    // The Android Gradle plugin does not honor API level 19 and 20 when
    // invoking clang. Mimic that behavior here.
    // See https://github.com/dart-lang/native/issues/171.
    final minimumApi = targetArchitecture == Architecture.riscv64 ? 35 : 21;
    final _androidAPI = androidArgs.androidAPI ?? max(android?.targetNdkApi ?? 21, minimumApi);
    final _androidABI = androidArgs.androidABI ?? androidAbis[targetArchitecture];
    defs.add('-DANDROID_PLATFORM=android-$_androidAPI');
    defs.add('-DANDROID_ABI=$_androidABI');
    defs.add('-DANDROID_STL=${androidArgs.androidSTL}');
    defs.add('-DANDROID_ARM_NEON=${androidArgs.androidArmNeon}');

    return defs;
  }

  Future<List<String>> _generateWindowsDefines() async {
    if (targetOS != OS.windows) {
      return [];
    }
    final defs = <String>[];
    defs.add('-DCMAKE_SYSTEM_NAME=Windows');

    // Generators besides Visual Studio do not support the -A argument.
    if (generator == Generator.defaultGenerator || generator.name.startsWith("Visual Studio")) {
      if (targetArchitecture == Architecture.arm64) {
        defs.add('-DCMAKE_SYSTEM_PROCESSOR=ARM64');
        defs.addAll(['-A', 'ARM64']);
      }
      if (targetArchitecture == Architecture.x64) {
        defs.add('-DCMAKE_SYSTEM_PROCESSOR=AMD64');
        defs.addAll(['-A', 'x64']);
      }
      if (targetArchitecture == Architecture.ia32) {
        defs.add('-DCMAKE_SYSTEM_PROCESSOR=X86');
        defs.addAll(['-A', 'Win32']);
      }
    }
    return defs;
  }

  Future<List<String>> _generateLinuxDefines() async {
    if (targetOS != OS.linux) {
      return [];
    }
    // Always select the toolchain by target architecture. The toolchain file
    // itself picks the host compiler (when host and target architecture
    // match) or the matching `*-linux-gnu-gcc` cross compiler, so native and
    // cross builds share the same code path and both are explicit about the
    // compiler that gets used.
    final defs = <String>[];
    defs.add('-DCMAKE_SYSTEM_NAME=Linux');
    final toolchain = await linuxToolchainCmake();
    defs.add('-DCMAKE_TOOLCHAIN_FILE=${toolchain.normalizePath().toFilePath()}');
    return defs;
  }

  /// Returns the exit code of the last CMake generate command.
  ///
  /// -1: not exist
  /// 0: success
  /// other: failed
  Future<int> getLastGenExitCode() async {
    final statusFile = File.fromUri(outDir.resolve(lastGenStatusFile));
    if (!await statusFile.exists()) {
      return -1;
    }
    final content = await statusFile.readAsLines();
    final exitCode = int.tryParse(
      content.firstWhere((line) => line.startsWith('exitCode: ')).split('exitCode: ')[1],
    );
    return exitCode ?? -1;
  }

  static final androidAbis = {
    Architecture.arm: 'armeabi-v7a',
    Architecture.arm64: 'arm64-v8a',
    Architecture.ia32: 'x86',
    Architecture.x64: 'x86_64',
  };

  static final macosPlatforms = {Architecture.arm64: 'MAC_ARM64', Architecture.x64: 'MAC'};

  static final iosPlatforms = {
    Architecture.arm64: {IOSSdk.iPhoneOS: 'OS64', IOSSdk.iPhoneSimulator: 'SIMULATORARM64'},
    Architecture.x64: {IOSSdk.iPhoneSimulator: 'SIMULATOR64'},
  };
}
