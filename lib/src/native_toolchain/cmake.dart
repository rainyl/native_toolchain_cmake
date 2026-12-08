// Copyright (c) 2025, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:pub_semver/pub_semver.dart';

import '../builder/user_config.dart';
import '../tool/tool.dart';
import '../tool/tool_instance.dart';
import '../tool/tool_resolver.dart';
import 'android_ndk.dart';

/// CMake.
final cmake = Tool(name: 'CMake', defaultResolver: _CmakeResolver());

@visibleForTesting
CliVersionResolver? unitTestCmakeAndroidResolver;
@visibleForTesting
CliVersionResolver? unitTestCmakeSystemResolver;

class _CmakeResolver implements ToolResolver {
  final executableName = OS.current.executableFileName('cmake');

  /// CMake ships inside the Android SDK (`<sdk>/cmake/<version>/bin`), so its
  /// location is decided by Android SDK discovery, exactly like Ninja's.
  Future<CliVersionResolver> _getAndroidResolver({
    UserConfig? userConfig,
    Logger? logger,
    Map<String, String>? environment,
  }) async {
    final testResolver = unitTestCmakeAndroidResolver;
    if (testResolver != null) return testResolver;
    final sdkRoots = await androidSdkRootPaths(
      userConfig: userConfig,
      logger: logger,
      environment: environment,
    );
    logger?.fine('Android SDK roots for CMake: ${sdkRoots.isEmpty ? 'none found' : sdkRoots.join(', ')}');
    return CliVersionResolver(
      wrappedResolver: ToolResolvers([
        InstallLocationResolver(
          toolName: 'CMake',
          paths: [
            for (final root in sdkRoots) '$root/cmake/*/bin/$executableName',
            // Discovery insists that an SDK root looks like an SDK (`platform-tools/`
            // or `licenses/`), but packaged installs can ship the SDK's CMake
            // without either, so keep probing the default location.
            if (Platform.isLinux) r'$HOME/Android/Sdk/cmake/*/bin/' + executableName,
            if (Platform.isMacOS) r'$HOME/Library/Android/sdk/cmake/*/bin/' + executableName,
            if (Platform.isWindows) r'$HOME/AppData/Local/Android/Sdk/cmake/*/bin/' + executableName,
          ],
        ),
      ]),
    );
  }

  CliVersionResolver _getSystemResolver() {
    return unitTestCmakeSystemResolver ??
        CliVersionResolver(
          wrappedResolver: PathToolResolver(toolName: 'CMake', executableName: 'cmake'),
        );
  }

  @override
  Future<List<ToolInstance>> resolve({
    required Logger? logger,
    UserConfig? userConfig,
    Map<String, String>? environment,
  }) async {
    // here, we always try to find android cmake first and filter out unsatisfied versions
    final androidResolver = await _getAndroidResolver(
      userConfig: userConfig,
      logger: logger,
      environment: environment,
    );
    final androidCmakeInstances = await androidResolver.resolve(logger: logger, environment: environment);
    logger?.info('Found Android CMake: ${androidCmakeInstances.map((e) => e.toString()).join(', ')}');

    final systemResolver = _getSystemResolver();
    final systemCmakeInstances = await systemResolver.resolve(logger: logger, environment: environment);
    logger?.info('Found System CMake: ${systemCmakeInstances.map((e) => e.toString()).join(', ')}');

    final combinedCmakeInstances = <ToolInstance>[];
    if (userConfig?.preferAndroidCmake ?? false) {
      // sort latest version first, version null is considered as oldest
      androidCmakeInstances.sort(
        (a, b) => switch ((a.version, b.version)) {
          (null, null) => 0,
          (null, _) => 1,
          (_, null) => -1,
          (_, _) => -a.version!.compareTo(b.version!),
        },
      );
      combinedCmakeInstances.addAll(androidCmakeInstances);
    }
    combinedCmakeInstances.addAll(systemCmakeInstances);
    for (final instance in combinedCmakeInstances) {
      if (instance.version == null) {
        logger?.warning('Can not determine version of: $instance');
      }
    }

    final specificCmakeVersion = userConfig?.cmakeVersion;
    if (specificCmakeVersion != null) {
      final cmakeVer = Version.parse(specificCmakeVersion);
      logger?.info('Filtering CMake version: $cmakeVer');
      // cmake version of android are likely to be the format of `3.22.1-g37088a8-dirty`
      // so here we just check the major, minor and patch version
      combinedCmakeInstances.removeWhere(
        (instance) =>
            instance.version == null ||
            instance.version?.major != cmakeVer.major ||
            instance.version?.minor != cmakeVer.minor ||
            instance.version?.patch != cmakeVer.patch,
      );
    }

    logger?.info('Found CMake: ${combinedCmakeInstances.map((e) => e.toString()).join(', ')}');
    if (combinedCmakeInstances.isEmpty) {
      logger?.severe('Failed to find cmake with version=${specificCmakeVersion ?? 'latest'}');
      throw Exception('Failed to find cmake version: ${specificCmakeVersion ?? 'latest'}');
    }

    return combinedCmakeInstances;
  }
}
