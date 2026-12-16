// Copyright (c) 2026, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.

// Regression tests for https://github.com/rainyl/native_toolchain_cmake/issues/51
//
// Before the fix, an Android build in an environment where the NDK cannot be
// found (typically a CI image whose SDK lives outside the default location, or
// where the NDK is only installed lazily by the Android Gradle plugin) died
// with `Bad state: No element` from `List.first` in
// `RunCMakeBuilder.androidToolchainCmake`, with the actual reason logged at
// `Level.fine` and therefore invisible.
//
// These tests pin the two properties the issue asks for:
//   * the failure is a typed exception, not a `StateError`,
//   * the message says what was probed and how to fix it.

import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:native_toolchain_cmake/src/builder/exception.dart';
import 'package:native_toolchain_cmake/src/builder/user_config.dart';
import 'package:native_toolchain_cmake/src/native_toolchain/android_ndk.dart';
import 'package:test/test.dart';

import '../helpers.dart';

/// A [UserConfig] that never picks up the host machine's `ANDROID_HOME`, so
/// these tests describe the same behaviour on every machine.
UserConfig isolatedConfig({String? ndkVersion}) =>
    UserConfig(targetOS: OS.android, ndkVersion: ndkVersion, envVarAndroidHomeAsDefault: false);

String pathOf(Directory dir) => dir.absolute.path.replaceAll(r'\', '/');

/// Discovery without any machine state: no `$HOME/Android/Sdk`, no reverse
/// lookup from `aapt`/`adb`/`ndk-build` on `PATH`, and no `flutter config` or
/// `android/local.properties` from the machine running the test.
///
/// Without this, a host that has an Android SDK installed would resolve the real
/// one and the "nothing was found" assertions below would not hold.
void useIsolatedDiscovery() {
  final original = androidNdk.defaultResolver;
  androidNdk.defaultResolver = const AndroidNdkResolver.forTests();
  addTearDown(() => androidNdk.defaultResolver = original);
}

void main() {
  setUp(useIsolatedDiscovery);

  group('issue-51 diagnostics', () {
    test('SDK without an NDK throws a typed exception, not Bad state', () async {
      final tempUri = await tempDirForTest();
      final sdkDir = await createFakeSdk(tempUri.resolve('opt/android-sdk/'));
      // Deliberately no ndk/ directory: this is the state of a CI image where
      // only the Android Gradle plugin would install the NDK, later than the
      // build hook runs.

      await expectLater(
        resolveAndroidNdk(
          logger: logger,
          userConfig: isolatedConfig(),
          environment: {kAndroidHome: sdkDir.absolute.path},
        ),
        allOf(throwsA(isA<NativeToolNotFoundException>()), throwsA(isNot(isStateError))),
      );
    });

    test('the message names the missing NDK directory and the SDK root', () async {
      final tempUri = await tempDirForTest();
      final sdkDir = await createFakeSdk(tempUri.resolve('opt/android-sdk/'));

      final error = await captureNotFound(
        userConfig: isolatedConfig(),
        environment: {kAndroidHome: sdkDir.absolute.path},
      );

      final message = error.toString().replaceAll(r'\', '/');
      expect(message, contains('Android NDK'));
      expect(message, contains(pathOf(sdkDir)));
      expect(message, contains('/ndk'), reason: 'must show which ndk dir was probed');
      expect(message.toLowerCase(), contains('android_home'));
      // The SDK exists here, so the advice must be about installing an NDK
      // into it - not about installing an SDK.
      expect(message, contains('Install an NDK into'));
      expect(message, contains('Gradle'), reason: 'must explain the lazy Gradle install');
    });

    test('the message lists the environment variables checked and their state', () async {
      final tempUri = await tempDirForTest();

      final error = await captureNotFound(
        userConfig: isolatedConfig(),
        environment: {kAndroidHome: tempUri.resolve('nowhere/').toFilePath()},
      );

      final message = error.toString();
      for (final key in const [kAndroidHome, kAndroidSdkRoot, kAndroidNdkHome, kAndroidNdkRoot]) {
        expect(message, contains(key), reason: 'every checked variable must be listed');
      }
    });

    test('the message is a multi-line report without a Dart stack trace', () async {
      final error = await captureNotFound(userConfig: isolatedConfig(), environment: {});

      final message = error.toString();
      expect(message.split('\n').length, greaterThanOrEqualTo(4));
      expect(message, isNot(contains('dart:core-patch')));
      expect(message, isNot(contains('Bad state')));
      expect(message, contains('Install'), reason: 'must tell the user to install it');
      // How one installs differs per platform and per taste (Android Studio, the
      // command-line tools, a system package, a baked image), so the report says
      // what is missing and leaves the method alone.
      for (final method in ['sdkmanager', 'Android Studio', 'brew', 'apt', 'pacman', 'choco']) {
        expect(message, isNot(contains(method)));
      }
      expect(message, contains('android_home'), reason: 'must suggest user_defines override');
      // The report must stand on its own: no documentation or issue link, which
      // would go stale and would show one regression's issue to every user.
      expect(message, isNot(contains('http')));
    });

    test('an NDK version pin reports which candidates it filtered out', () async {
      final tempUri = await tempDirForTest();
      final sdkDir = await createFakeSdk(tempUri.resolve('opt/android-sdk/'));
      await createFakeNdk(sdkDir.uri, '27.2.12479018');

      final error = await captureNotFound(
        userConfig: isolatedConfig(ndkVersion: '28.2.13676358'),
        environment: {kAndroidHome: sdkDir.absolute.path},
      );

      final message = error.toString().replaceAll(r'\', '/');
      expect(message, contains('28.2.13676358'), reason: 'the requested version');
      expect(message, contains('27.2.12479018'), reason: 'the version actually installed');
    });

    test('the discovery report records every probed SDK root', () async {
      final tempUri = await tempDirForTest();
      final sdkDir = await createFakeSdk(tempUri.resolve('opt/android-sdk/'));
      await createFakeNdk(sdkDir.uri, '28.2.13676358');

      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: isolatedConfig(),
        environment: {kAndroidHome: sdkDir.absolute.path},
      );

      expect(resolved.instance.tool, androidNdk);
      final probed = resolved.discovery.probedSdkRoots.map((e) => e.replaceAll(r'\', '/')).toList();
      expect(probed, anyElement(startsWith(pathOf(sdkDir))), reason: 'entry: $probed');
    });
  });

  group('issue-51 discovery parity with the Flutter tool', () {
    test('ANDROID_SDK_ROOT alone discovers the SDK', () async {
      final tempUri = await tempDirForTest();
      final sdkDir = await createFakeSdk(tempUri.resolve('opt/android-sdk/'));
      await createFakeNdk(sdkDir.uri, '28.2.13676358');

      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: isolatedConfig(),
        environment: {kAndroidSdkRoot: sdkDir.absolute.path},
      );

      expect(
        resolved.instance.uri.toFilePath().replaceAll(r'\', '/'),
        contains('/ndk/28.2.13676358/'),
        reason: 'the Flutter tool honours ANDROID_SDK_ROOT, so must we',
      );
    });

    test('ANDROID_HOME wins over ANDROID_SDK_ROOT', () async {
      final tempUri = await tempDirForTest();
      final homeSdk = await createFakeSdk(tempUri.resolve('from_home/'));
      await createFakeNdk(homeSdk.uri, '28.2.13676358');
      final rootSdk = await createFakeSdk(tempUri.resolve('from_root/'));
      await createFakeNdk(rootSdk.uri, '27.2.12479018');

      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: isolatedConfig(),
        environment: {kAndroidHome: homeSdk.absolute.path, kAndroidSdkRoot: rootSdk.absolute.path},
      );

      expect(resolved.instance.uri.toFilePath().replaceAll(r'\', '/'), contains('/from_home/'));
    });

    test('ANDROID_NDK_LATEST_HOME is honoured', () async {
      final tempUri = await tempDirForTest();
      final ndkDir = await Directory.fromUri(
        tempUri.resolve('side_by_side/28.2.13676358/'),
      ).create(recursive: true);
      await Directory.fromUri(ndkDir.uri.resolve('toolchains/llvm/prebuilt/')).create(recursive: true);

      final resolved = await resolveAndroidNdk(
        logger: logger,
        userConfig: isolatedConfig(),
        environment: {kAndroidNdkLatestHome: ndkDir.absolute.path},
      );

      expect(
        resolved.instance.uri.toFilePath().replaceAll(r'\', '/'),
        contains('/side_by_side/28.2.13676358/'),
        reason: 'hooks_runner forwards ANDROID_NDK_LATEST_HOME and GitHub runners set it',
      );
    });
  });
}

/// Resolves and fails, returning the [NativeToolNotFoundException].
Future<NativeToolNotFoundException> captureNotFound({
  required UserConfig userConfig,
  required Map<String, String> environment,
}) async {
  try {
    await resolveAndroidNdk(logger: logger, userConfig: userConfig, environment: environment);
  } on NativeToolNotFoundException catch (error) {
    return error;
  }
  throw StateError('expected resolveAndroidNdk to throw NativeToolNotFoundException');
}
