// Copyright (c) 2026, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.

import 'package:code_assets/code_assets.dart';
import 'package:logging/logging.dart';
import 'package:native_toolchain_cmake/src/builder/exception.dart';
import 'package:native_toolchain_cmake/src/builder/run_builder.dart';
import 'package:native_toolchain_cmake/src/builder/user_config.dart';
import 'package:native_toolchain_cmake/src/native_toolchain/android_ndk.dart';
import 'package:native_toolchain_cmake/src/native_toolchain/cmake.dart';
import 'package:native_toolchain_cmake/src/native_toolchain/ninja.dart';
import 'package:native_toolchain_cmake/src/tool/tool.dart';
import 'package:native_toolchain_cmake/src/tool/tool_instance.dart';
import 'package:native_toolchain_cmake/src/tool/tool_resolver.dart';
import 'package:test/test.dart';

import '../helpers.dart';

class _EmptyResolver implements ToolResolver {
  @override
  Future<List<ToolInstance>> resolve({
    required Logger? logger,
    UserConfig? userConfig,
    Map<String, String>? environment,
  }) async => const [];
}

void stubResolver(Tool tool, ToolResolver replacement) {
  final original = tool.defaultResolver;
  tool.defaultResolver = replacement;
  addTearDown(() => tool.defaultResolver = original);
}

RunCMakeBuilder builderForTest() => RunCMakeBuilder(
  sourceDir: Uri.directory('.'),
  outDir: Uri.directory('.'),
  targetOS: OS.android,
  targetArchitecture: Architecture.arm,
  logger: logger,
  userConfig: UserConfig(targetOS: OS.android, envVarAndroidHomeAsDefault: false),
);

void main() {
  group('requireTool', () {
    test('returns the first instance when available', () {
      final instance = ToolInstance(
        tool: Tool(name: 'Demo'),
        uri: Uri.file('/bin/demo'),
      );
      expect(requireTool([instance], toolName: 'Demo', targetOS: OS.android), same(instance));
    });

    test('throws a typed exception on an empty list', () {
      expect(
        () => requireTool<ToolInstance>([], toolName: 'Demo', targetOS: OS.android),
        throwsA(isA<NativeToolNotFoundException>()),
      );
    });

    test('the report carries tool, target, probes and remediation', () {
      final error = NativeToolNotFoundException(
        toolName: 'Android NDK',
        targetOS: OS.android,
        targetArchitecture: Architecture.arm,
        probed: const ['ANDROID_HOME=<unset>', '/opt/android-sdk/ndk: missing'],
        howToFix: const ['sdkmanager "ndk;28.2.13676358"'],
      );

      expect(error.toolName, 'Android NDK');
      expect(error.targetOS, OS.android);
      expect(error.targetArchitecture, Architecture.arm);
      expect(error.probed, hasLength(2));
      expect(error.howToFix, hasLength(1));

      final message = error.toString();
      expect(message, contains('Android NDK'));
      expect(message, contains('android'), reason: 'the target OS must be reported');
      expect(message, contains('arm'), reason: 'the target architecture must be reported');
      expect(message, contains('ANDROID_HOME=<unset>'));
      expect(message, contains('/opt/android-sdk/ndk: missing'));
      expect(message, contains('sdkmanager "ndk;28.2.13676358"'));
    });

    test('invents no remediation of its own', () {
      final error = NativeToolNotFoundException(toolName: 'Demo', probed: const ['/opt/demo/bin: missing']);

      expect(error.howToFix, isEmpty, reason: 'the caller supplies advice, the class does not guess');
      final message = error.toString();
      expect(message, contains('Demo not found.'));
      expect(message, isNot(contains('How to fix')));
      for (final word in ['Android', 'NDK', 'Xcode', 'sdkmanager', 'ANDROID_HOME', 'brew', 'pacman']) {
        expect(message, isNot(contains(word)), reason: 'a generic exception stays platform-neutral');
      }
    });
  });

  group('RunCMakeBuilder call sites no longer crash with Bad state', () {
    test('cmakePath', () async {
      stubResolver(cmake, _EmptyResolver());
      await expectLater(
        builderForTest().cmakePath(),
        allOf(throwsA(isA<NativeToolNotFoundException>()), throwsA(isNot(isStateError))),
      );
    });

    test('ninjaPath', () async {
      stubResolver(ninja, _EmptyResolver());
      await expectLater(
        builderForTest().ninjaPath(),
        allOf(throwsA(isA<NativeToolNotFoundException>()), throwsA(isNot(isStateError))),
      );
    });

    test('androidToolchainCmake', () async {
      stubResolver(androidNdk, _EmptyResolver());
      await expectLater(
        builderForTest().androidToolchainCmake(),
        allOf(throwsA(isA<NativeToolNotFoundException>()), throwsA(isNot(isStateError))),
      );
    });
  });
}
