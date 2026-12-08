// Copyright (c) 2026, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.
/// Locations where the Flutter tool and Gradle remember the Android SDK/NDK.
///
/// Paths and keys verified against flutter/flutter master:
/// * `base/config.dart`, `Config._configPath`: home is `$HOME` (POSIX) or
///   `%APPDATA%` (Windows); the legacy `<home>/.flutter_settings` wins while it
///   exists, else `$XDG_CONFIG_HOME/settings`, else
///   `~/.config/flutter/settings`. The file is JSON with no `.json` suffix, and
///   the legacy file is not read on Windows.
/// * `android/android_sdk.dart`, `AndroidSdk._sdkLocation`: keys `android-sdk`
///   and `android-ndk`, both ahead of the environment.
/// * `android/gradle_utils.dart`, `updateLocalProperties` / `escapePath`:
///   `sdk.dir`, `ndk.dir` and `flutter.sdk` in `<project>/android/local.properties`,
///   with backslashes doubled.
library;

import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

/// Keys of the Flutter tool settings file that concern the Android toolchain.
abstract final class FlutterConfigKeys {
  /// Set by `flutter config --android-sdk`.
  static const String androidSdk = 'android-sdk';

  /// Read by the Flutter tool; not settable through `flutter config`, but
  /// honoured when present.
  static const String androidNdk = 'android-ndk';
}

/// The file the Flutter tool reads and writes its settings to, or `null` when
/// no home directory can be determined.
///
/// [environment] and [operatingSystem] default to the current ones; the
/// location depends on both.
Uri? flutterSettingsFile({Map<String, String>? environment, String? operatingSystem}) {
  final env = environment ?? Platform.environment;
  final isWindows = (operatingSystem ?? Platform.operatingSystem) == 'windows';
  final base = isWindows ? env['APPDATA'] : env['HOME'];
  if (base == null || base.isEmpty) {
    return null;
  }
  final legacy = File(p.join(base, '.flutter_settings'));
  if (isWindows) {
    return legacy.uri;
  }
  if (legacy.existsSync()) {
    return legacy.uri;
  }
  final xdgConfigHome = env['XDG_CONFIG_HOME'];
  if (xdgConfigHome != null && xdgConfigHome.isNotEmpty) {
    // `Config._configPath` appends `settings` directly, without an
    // intermediate `flutter` directory.
    return File(p.join(xdgConfigHome, 'settings')).uri;
  }
  return File(p.join(base, '.config', 'flutter', 'settings')).uri;
}

/// A string value from the Flutter settings file, or `null`.
///
/// A missing, unreadable or malformed settings file yields `null` rather than
/// an error: discovery simply falls through to its next source.
String? flutterSetting(
  String key, {
  Map<String, String>? environment,
  String? operatingSystem,
  Uri? settingsFile,
  Logger? logger,
}) {
  final file = File(
    (settingsFile ?? flutterSettingsFile(environment: environment, operatingSystem: operatingSystem))
            ?.toFilePath() ??
        '',
  );
  if (!file.existsSync()) {
    logger?.fine('Flutter settings file ${file.path} does not exist.');
    return null;
  }
  Object? decoded;
  try {
    decoded = jsonDecode(file.readAsStringSync());
  } catch (e) {
    logger?.warning('Flutter settings file ${file.path} is not readable as JSON, ignoring: $e');
    return null;
  }
  if (decoded is! Map) {
    logger?.warning('Flutter settings file ${file.path} does not contain a JSON object, ignoring.');
    return null;
  }
  final value = decoded[key];
  return value is String && value.isNotEmpty ? value : null;
}

/// What `<project>/android/local.properties` says about the Android SDK and NDK.
final class AndroidLocalProperties {
  AndroidLocalProperties({this.sdkDir, this.ndkDir, this.file});

  /// `sdk.dir`, as written by `flutter build` / Android Studio.
  final String? sdkDir;

  /// `ndk.dir`, deprecated by the Android Gradle plugin but honoured when a
  /// project pins one.
  final String? ndkDir;

  /// The file they came from, for diagnostics.
  final File? file;
}

/// Reads `sdk.dir` / `ndk.dir` from the nearest `android/local.properties` at or
/// above [startDirectory] (the current directory by default).
///
/// This file is generated per project by the Flutter tool, so it names the SDK
/// the Gradle build of that application uses - and unlike the environment, it
/// survives a filtered build hook.
AndroidLocalProperties? findAndroidLocalProperties({Uri? startDirectory, Logger? logger}) {
  var directory = p.dirname(p.fromUri(startDirectory ?? p.toUri(Directory.current.path)));
  while (true) {
    for (final candidate in [
      File(p.join(directory, 'android', 'local.properties')),
      File(p.join(directory, 'local.properties')),
    ]) {
      if (!candidate.existsSync()) continue;
      final properties = parseLocalProperties(candidate.readAsStringSync());
      final sdkDir = properties['sdk.dir'];
      final ndkDir = properties['ndk.dir'];
      if ((sdkDir != null && sdkDir.isNotEmpty) || (ndkDir != null && ndkDir.isNotEmpty)) {
        logger?.fine('Found Android local.properties at ${candidate.path}.');
        return AndroidLocalProperties(sdkDir: sdkDir, ndkDir: ndkDir, file: candidate);
      }
    }
    final parent = p.dirname(directory);
    if (parent == directory) break;
    directory = parent;
  }
  logger?.fine('No android/local.properties found above $directory.');
  return null;
}

/// Parses the Java properties subset these files actually use: `key=value` (or
/// `key:value`), `#`/`!` comments, and backslash escapes.
Map<String, String> parseLocalProperties(String contents) {
  final result = <String, String>{};
  for (final line in const LineSplitter().convert(contents)) {
    final trimmed = line.trimLeft();
    if (trimmed.isEmpty || trimmed.startsWith('#') || trimmed.startsWith('!')) continue;
    final separator = _indexOfSeparator(trimmed);
    if (separator == null) continue;
    result[trimmed.substring(0, separator).trimRight()] = _decodeEscapes(
      trimmed.substring(separator + 1).trimLeft(),
    );
  }
  return result;
}

/// The first `=` or `:` that is not escaped with a backslash.
int? _indexOfSeparator(String line) {
  for (var i = 0; i < line.length; i++) {
    if (line[i] == r'\') {
      i++;
      continue;
    }
    if (line[i] == '=' || line[i] == ':') {
      return i;
    }
  }
  return null;
}

/// Undoes the escapes `gradle_utils.escapePath` (backslashes doubled) and
/// IntelliJ (`\:` as well) write into Windows paths.
String _decodeEscapes(String value) {
  final buffer = StringBuffer();
  for (var i = 0; i < value.length; i++) {
    final char = value[i];
    if (char != r'\' || i + 1 >= value.length) {
      buffer.write(char);
      continue;
    }
    switch (value[++i]) {
      case 'n':
        buffer.write('\n');
      case 't':
        buffer.write('\t');
      case 'r':
        buffer.write('\r');
      default:
        // `\\`, `\:`, `\=` and, per the specification, any other escape: the
        // character itself.
        buffer.write(value[i]);
    }
  }
  return buffer.toString();
}
