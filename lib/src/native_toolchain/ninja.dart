// Copyright (c) 2025, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:native_toolchain_cmake/src/tool/tool_instance.dart';
import 'package:pub_semver/pub_semver.dart';

import '../builder/user_config.dart';
import '../tool/tool.dart';
import '../tool/tool_resolver.dart';
import 'android_ndk.dart';

final ninja = Tool(name: 'Ninja', defaultResolver: _NinjaResolver());

@visibleForTesting
CliVersionResolver? unitTestNinjaAndroidResolver;
@visibleForTesting
CliVersionResolver? unitTestNinjaSystemResolver;

class _NinjaResolver implements ToolResolver {
  final executableName = OS.current.executableFileName('ninja');

  /// Ninja ships inside the Android SDK (`<sdk>/cmake/<version>/bin`), so its
  /// location is decided by Android SDK discovery: `user_defines`,
  /// `android/local.properties`, `flutter config`, `ANDROID_HOME` /
  /// `ANDROID_SDK_ROOT`, and the platform default.
  Future<CliVersionResolver> _getAndroidResolver({
    UserConfig? userConfig,
    Logger? logger,
    Map<String, String>? environment,
  }) async {
    final testResolver = unitTestNinjaAndroidResolver;
    if (testResolver != null) return testResolver;
    final sdkRoots = await androidSdkRootPaths(
      userConfig: userConfig,
      logger: logger,
      environment: environment,
    );
    logger?.fine('Android SDK roots for Ninja: ${sdkRoots.isEmpty ? 'none found' : sdkRoots.join(', ')}');
    return CliVersionResolver(
      wrappedResolver: ToolResolvers([
        InstallLocationResolver(
          toolName: 'Ninja',
          paths: [
            for (final root in sdkRoots) '$root/cmake/*/bin/$executableName',
            // Discovery insists that an SDK root looks like an SDK (`platform-tools/`
            // or `licenses/`), but packaged installs can ship the SDK's CMake
            // and Ninja without either, so keep probing the default location.
            if (Platform.isLinux) r'$HOME/Android/Sdk/cmake/*/bin/' + executableName,
            if (Platform.isMacOS) r'$HOME/Library/Android/sdk/cmake/*/bin/' + executableName,
            if (Platform.isWindows) r'$HOME/AppData/Local/Android/Sdk/cmake/*/bin/' + executableName,
          ],
        ),
      ]),
    );
  }

  CliVersionResolver _getSystemResolver() {
    return unitTestNinjaSystemResolver ??
        CliVersionResolver(
          wrappedResolver: PathToolResolver(toolName: 'Ninja', executableName: 'ninja'),
        );
  }

  @override
  Future<List<ToolInstance>> resolve({
    required Logger? logger,
    UserConfig? userConfig,
    Map<String, String>? environment,
  }) async {
    final androidResolver = await _getAndroidResolver(
      userConfig: userConfig,
      logger: logger,
      environment: environment,
    );
    final androidNinjaInstances = await androidResolver.resolve(logger: logger, environment: environment);
    logger?.info('Found Android Ninja: ${androidNinjaInstances.map((e) => e.toString()).join(', ')}');

    final systemResolver = _getSystemResolver();
    final systemNinjaInstances = await systemResolver.resolve(logger: logger, environment: environment);
    logger?.info('Found System Ninja: ${systemNinjaInstances.map((e) => e.toString()).join(', ')}');

    final combinedNinjaInstances = <ToolInstance>[];
    if (userConfig?.preferAndroidNinja ?? false) {
      androidNinjaInstances.sort(
        (a, b) => switch ((a.version, b.version)) {
          (null, null) => 0,
          (null, _) => 1,
          (_, null) => -1,
          (_, _) => -a.version!.compareTo(b.version!),
        },
      );
      combinedNinjaInstances.addAll(androidNinjaInstances);
    }
    combinedNinjaInstances.addAll(systemNinjaInstances);
    for (final instance in combinedNinjaInstances) {
      if (instance.version == null) {
        logger?.warning('Can not determine version of: $instance');
      }
    }

    final specificNinjaVersion = userConfig?.ninjaVersion;
    if (specificNinjaVersion != null) {
      final ninjaVer = Version.parse(specificNinjaVersion);
      logger?.info('Filtering Ninja version: $ninjaVer');
      combinedNinjaInstances.removeWhere(
        (instance) =>
            instance.version == null ||
            instance.version!.major != ninjaVer.major ||
            instance.version!.minor != ninjaVer.minor ||
            instance.version!.patch != ninjaVer.patch,
      );
    }

    logger?.info('Found Ninja: ${combinedNinjaInstances.map((e) => e.toString()).join(', ')}');
    if (combinedNinjaInstances.isEmpty) {
      logger?.severe('Failed to find ninja with version=${specificNinjaVersion ?? 'latest'}');
      throw Exception('Failed to find ninja version: ${specificNinjaVersion ?? 'latest'}');
    }

    return combinedNinjaInstances;
  }
}
