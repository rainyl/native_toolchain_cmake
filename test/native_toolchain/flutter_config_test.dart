// Copyright (c) 2026, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.

// The Flutter tool and Gradle remember the Android SDK in two places that are
// not environment variables, so a build hook on a machine configured that way
// can only find the SDK by reading them - see issue 51.

import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:glob/glob.dart';
import 'package:glob/list_local_fs.dart';
import 'package:native_toolchain_cmake/src/builder/exception.dart';
import 'package:native_toolchain_cmake/src/builder/user_config.dart';
import 'package:native_toolchain_cmake/src/native_toolchain/android_ndk.dart';
import 'package:native_toolchain_cmake/src/native_toolchain/flutter_config.dart';
import 'package:test/test.dart';

import '../helpers.dart';

String slashes(String path) => path.replaceAll(r'\', '/');

Future<File> writeFile(Uri uri, String contents) async {
  final file = File.fromUri(uri);
  await file.parent.create(recursive: true);
  return file.writeAsString(contents);
}

/// A fake application directory whose `.dart_tool` the build hook would run in.
Future<Uri> fakeWorkspaceRoot(Uri tempUri) async {
  await writeFile(
    tempUri.resolve('app/android/local.properties'),
    'sdk.dir=${slashes(tempUri.resolve('from_local_properties/').toFilePath())}\n',
  );
  return tempUri.resolve('app/.dart_tool/native_toolchain_cmake/pkg/');
}

/// Reads the settings file `flutter config` writes.
const ndkVersion = '28.2.13676358';

/// Reads the settings file `flutter config` writes.
Future<Uri> flutterSettingsWith(Map<String, Object?> values, {String name = 'settings'}) async {
  final dir = await tempDirForTest();
  final entries = values.entries.map((e) => '"${e.key}":"${e.value}"').join(',');
  final json = '{"flutterVersion":"3.35.0"${entries.isEmpty ? '' : ',$entries'}}';
  return (await writeFile(dir.resolve(name), json)).uri;
}

/// A resolver that only sees what the test created.
///
/// [flutterConfigFile] defaults to a path that does not exist, so the host
/// machine's Flutter settings can never satisfy a test; every test also passes
/// its own `workspaceRoot`, so `android/local.properties` is searched inside the
/// temporary directory only.
AndroidNdkResolver isolatedResolver({Uri? flutterConfigFile}) => AndroidNdkResolver.forTests(
  flutterConfigFile: flutterConfigFile ?? Uri.file('no_such_flutter_settings_8b3f21'),
);

void useResolver(AndroidNdkResolver resolver) {
  final original = androidNdk.defaultResolver;
  androidNdk.defaultResolver = resolver;
  addTearDown(() => androidNdk.defaultResolver = original);
}

UserConfig androidConfig({Uri? workspaceRoot, String? androidHome}) => UserConfig(
  targetOS: OS.android,
  androidHome: androidHome,
  workspaceRoot: workspaceRoot,
  envVarAndroidHomeAsDefault: false,
);

void main() {
  group('flutterSettingsFile', () {
    test('on Windows is %APPDATA%/.flutter_settings', () {
      final uri = flutterSettingsFile(
        environment: {'APPDATA': r'C:\Users\me\AppData\Roaming', 'HOME': '/home/me'},
        operatingSystem: 'windows',
      );
      expect(slashes(uri!.toFilePath()), endsWith('/.flutter_settings'));
      expect(slashes(uri.toFilePath()), contains('AppData/Roaming'));
    });

    test('on Linux prefers a legacy file that exists', () async {
      final tempUri = await tempDirForTest();
      final legacy = await writeFile(tempUri.resolve('home/.flutter_settings'), '{}');
      final uri = flutterSettingsFile(
        environment: {'HOME': tempUri.resolve('home/').toFilePath()},
        operatingSystem: 'linux',
      );
      expect(uri, legacy.uri);
    });

    test('on Linux falls back to XDG_CONFIG_HOME/settings', () {
      final tempUri = Uri.directory(Directory.systemTemp.path);
      final uri = flutterSettingsFile(
        environment: {
          'HOME': tempUri.resolve('absent/').toFilePath(),
          'XDG_CONFIG_HOME': tempUri.resolve('xdg/').toFilePath(),
        },
        operatingSystem: 'linux',
      );
      expect(slashes(uri!.toFilePath()), endsWith('/xdg/settings'));
    });

    test('on macOS falls back to ~/.config/flutter/settings', () {
      final tempUri = Uri.directory(Directory.systemTemp.path);
      final uri = flutterSettingsFile(
        environment: {'HOME': tempUri.resolve('absent/').toFilePath()},
        operatingSystem: 'macos',
      );
      expect(slashes(uri!.toFilePath()), endsWith('/.config/flutter/settings'));
    });

    test('is null without a home directory', () {
      expect(flutterSettingsFile(environment: const {}, operatingSystem: 'linux'), isNull);
    });
  });

  group('flutterSetting', () {
    test('reads android-sdk and android-ndk', () async {
      final settings = await flutterSettingsWith({
        FlutterConfigKeys.androidSdk: '/opt/android-sdk',
        FlutterConfigKeys.androidNdk: '/opt/ndk',
      });
      expect(flutterSetting(FlutterConfigKeys.androidSdk, settingsFile: settings), '/opt/android-sdk');
      expect(flutterSetting(FlutterConfigKeys.androidNdk, settingsFile: settings), '/opt/ndk');
    });

    test('a missing, corrupt, or non-object settings file is ignored', () async {
      expect(
        flutterSetting(FlutterConfigKeys.androidSdk, settingsFile: Uri.file('does_not_exist_9e1c2b')),
        isNull,
      );
      final dir = await tempDirForTest();
      final corrupt = await writeFile(dir.resolve('corrupt'), '{not json');
      expect(flutterSetting(FlutterConfigKeys.androidSdk, settingsFile: corrupt.uri), isNull);
      final list = await writeFile(dir.resolve('list'), '[1,2]');
      expect(flutterSetting(FlutterConfigKeys.androidSdk, settingsFile: list.uri), isNull);
      final nonString = await writeFile(dir.resolve('number'), '{"android-sdk":42}');
      expect(flutterSetting(FlutterConfigKeys.androidSdk, settingsFile: nonString.uri), isNull);
    });
  });

  group('parseLocalProperties', () {
    test('handles comments, separators and escapes', () {
      // Raw literal: byte-for-byte what `gradle_utils.escapePath` and
      // IntelliJ write.
      final properties = parseLocalProperties(r'''
# written by the Flutter tool
! exclamation comments too
sdk.dir=C:\\Android\\Sdk
ndk.dir:/opt/ndk
flutter.sdk=C\:\\src\\flutter
empty=
''');
      expect(properties['sdk.dir'], r'C:\Android\Sdk');
      expect(properties['ndk.dir'], '/opt/ndk');
      expect(properties['flutter.sdk'], r'C:\src\flutter');
      expect(properties['empty'], '');
    });
  });

  group('findAndroidLocalProperties', () {
    test('walks up from the hook output directory', () async {
      final tempUri = await tempDirForTest();
      await writeFile(
        tempUri.resolve('app/android/local.properties'),
        r'sdk.dir=C:\\Android\\Sdk'
        '\nndk.dir=/opt/ndk\n',
      );
      final properties = findAndroidLocalProperties(
        startDirectory: tempUri.resolve('app/.dart_tool/native_toolchain_cmake/pkg/'),
      );
      expect(properties, isNotNull);
      expect(properties!.sdkDir, r'C:\Android\Sdk', reason: 'must undo escapePath');
      expect(properties.ndkDir, '/opt/ndk');
    });

    test('is null when no project above declares an SDK', () async {
      final tempUri = await tempDirForTest();
      await Directory.fromUri(tempUri.resolve('stray/')).create();
      expect(findAndroidLocalProperties(startDirectory: tempUri.resolve('stray/deep/')), isNull);
    });
  });

  group('NDK discovery through persisted configuration', () {
    test('an SDK that only `flutter config` knows about is found', () async {
      final tempUri = await tempDirForTest();
      final sdk = await createFakeSdk(tempUri.resolve('configured/sdk/'));
      await createFakeNdk(sdk.uri, ndkVersion);
      final settings = await flutterSettingsWith({FlutterConfigKeys.androidSdk: slashes(sdk.path)});

      useResolver(isolatedResolver(flutterConfigFile: settings));
      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: androidConfig(workspaceRoot: tempUri.resolve('nowhere/')),
        environment: const {},
      );

      expect(slashes(resolved.instance.uri.toFilePath()), contains('/configured/sdk/ndk/28.2.13676358/'));
    });

    test('local.properties finds the SDK when the environment was stripped', () async {
      final tempUri = await tempDirForTest();
      await createFakeNdk((await createFakeSdk(tempUri.resolve('from_local_properties/'))).uri, ndkVersion);
      final root = await fakeWorkspaceRoot(tempUri);

      useResolver(isolatedResolver());
      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: androidConfig(workspaceRoot: root),
        environment: const {},
      );

      expect(
        slashes(resolved.instance.uri.toFilePath()),
        contains('/from_local_properties/ndk/'),
        reason: 'the Arch image of issue 51 has no ANDROID_HOME in the hook environment',
      );
    });

    test('user_defines android_home wins over local.properties', () async {
      final tempUri = await tempDirForTest();
      await createFakeNdk((await createFakeSdk(tempUri.resolve('from_local_properties/'))).uri, ndkVersion);
      final explicit = await createFakeSdk(tempUri.resolve('from_user_defines/'));
      await createFakeNdk(explicit.uri, ndkVersion);
      final root = await fakeWorkspaceRoot(tempUri);

      useResolver(isolatedResolver());
      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: androidConfig(workspaceRoot: root, androidHome: explicit.path),
        environment: const {},
      );
      expect(slashes(resolved.instance.uri.toFilePath()), contains('/from_user_defines/ndk/'));
    });

    test('flutter config android-ndk wins over ANDROID_NDK_HOME', () async {
      final tempUri = await tempDirForTest();
      final pinned = await Directory.fromUri(
        tempUri.resolve('flutter_pinned/28.2.13676358/'),
      ).create(recursive: true);
      await Directory.fromUri(pinned.uri.resolve('toolchains/llvm/prebuilt/')).create(recursive: true);
      final envNdk = await Directory.fromUri(
        tempUri.resolve('env_ndk/27.2.12479018/'),
      ).create(recursive: true);
      await Directory.fromUri(envNdk.uri.resolve('toolchains/llvm/prebuilt/')).create(recursive: true);
      final settings = await flutterSettingsWith({FlutterConfigKeys.androidNdk: slashes(pinned.path)});

      useResolver(isolatedResolver(flutterConfigFile: settings));
      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: androidConfig(workspaceRoot: tempUri.resolve('nowhere/')),
        environment: {kAndroidNdkHome: envNdk.absolute.path},
      );

      expect(
        slashes(resolved.instance.uri.toFilePath()),
        contains('/flutter_pinned/'),
        reason: 'Flutter checks the config before the variable',
      );
    });

    test('the report says which project file pointed at a NDK-less SDK', () async {
      final tempUri = await tempDirForTest();
      final sdk = await Directory.fromUri(tempUri.resolve('sdk_without_ndk/')).create(recursive: true);
      await Directory.fromUri(sdk.uri.resolve('licenses/')).create();
      await writeFile(tempUri.resolve('app/android/local.properties'), 'sdk.dir=${slashes(sdk.path)}\n');

      useResolver(isolatedResolver());
      await expectLater(
        resolveAndroidNdk(
          logger: logger,
          userConfig: androidConfig(workspaceRoot: tempUri.resolve('app/.dart_tool/x/')),
          environment: const {},
        ),
        throwsA(
          isA<NativeToolNotFoundException>().having(
            (e) => slashes(e.toString()),
            'description',
            allOf(
              contains('local.properties'),
              contains('/sdk_without_ndk/ndk'),
              contains('Install an NDK into'),
            ),
          ),
        ),
      );
    });

    test('host state that is not searched is reported as such', () async {
      final resolution = await const AndroidNdkResolver.forTests().resolveWithDiscovery(
        logger: logger,
        userConfig: UserConfig(targetOS: OS.android, envVarAndroidHomeAsDefault: false),
        environment: const {},
      );
      expect(resolution.discovery.configProbes, contains('android/local.properties: not searched'));
      expect(resolution.discovery.configProbes, contains('flutter config android-sdk: not searched'));
    });
  });

  group('androidSdkRootPaths', () {
    test('returns roots ready for a cmake/*/bin glob', () async {
      final tempUri = await tempDirForTest();
      final sdk = await createFakeSdk(tempUri.resolve('configured/sdk/'));
      await createFakeNdk(sdk.uri, ndkVersion);
      final settings = await flutterSettingsWith({FlutterConfigKeys.androidSdk: slashes(sdk.path)});

      final roots = await androidSdkRootPaths(
        environment: const {},
        userConfig: androidConfig(workspaceRoot: tempUri.resolve('nowhere/')),
        logger: logger,
        resolver: AndroidNdkResolver.forTests(flutterConfigFile: settings),
      );

      expect(roots, hasLength(1));
      expect(roots.single, isNot(endsWith('/')), reason: 'callers append /cmake/*/bin');
      expect(roots.single, slashes(sdk.path).replaceAll(RegExp(r'/+$'), ''));
      // The pattern the CMake and Ninja resolvers build must address the binary.
      await writeFile(sdk.uri.resolve('cmake/3.22.1/bin/ninja'), '#!/bin/sh\n');
      expect(await Glob('${roots.single}/cmake/*/bin/ninja').list().length, 1);
    });
  });
}
