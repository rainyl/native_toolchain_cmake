// Copyright (c) 2026, rainyl. All rights reserved. Use of this source code is governed by a
// Apache-2.0 license that can be found in the LICENSE file.

import 'package:code_assets/code_assets.dart';

import '../tool/tool_instance.dart';

/// The base class of the failures this package reports deliberately, instead of
/// letting a `List.first` or a null check blow up somewhere below it.
///
/// See [NativeToolNotFoundException], the only subclass so far.
sealed class NativeToolchainException implements Exception {
  const NativeToolchainException();

  /// The report to show a user, without a Dart stack trace.
  String get description;

  @override
  String toString() => description;
}

/// A tool required to build a native asset was not found.
///
/// Every consumer of a resolver instead funnels through
/// [requireTool], which throws this exception carrying
///
/// * what was searched for and for which target,
/// * [probed]: every location, environment variable and `PATH` lookup that was
///   tried, in priority order,
/// * [howToFix]: steps the user can paste into a shell or a `pubspec.yaml`.
///
/// The [description] is written for a build log: it is read by whoever runs
/// `flutter build`, not by a debugger attached to this package.
///
/// The report deliberately carries no documentation or issue link: those go
/// stale, and a link to one regression would be shown to every user of every
/// tool. Provenance belongs in the CHANGELOG and in the tests.
class NativeToolNotFoundException extends NativeToolchainException {
  /// What could not be found; normally a `Tool.name`, e.g. `CMake` or `Ninja`.
  final String toolName;

  /// The platform the build was targeting, when the caller knows one; it is
  /// what tells the reader *why* the tool was needed at all.
  final OS? targetOS;

  /// The architecture the build was targeting, when one was selected.
  final Architecture? targetArchitecture;

  /// Everything discovery looked at, in priority order. Entries are
  /// human-readable one-liners: a variable and whether it was set, a directory
  /// that does not exist, a `PATH` lookup that found nothing.
  final List<String> probed;

  /// Remediation steps, in the order the user should try them.
  ///
  /// Supplied by the caller, which is the only place that knows what the tool is
  /// and how it is installed; this class deliberately invents nothing, so that a
  /// missing host tool is never told to install an unrelated platform component.
  final List<String> howToFix;

  NativeToolNotFoundException({
    required this.toolName,
    this.targetOS,
    this.targetArchitecture,
    this.probed = const <String>[],
    this.howToFix = const <String>[],
  });

  /// A header such as `Android NDK not found (needed to build for OS.android / arm)`.
  String get headline {
    final target = [
      if (targetOS != null) targetOS.toString(),
      if (targetArchitecture != null) targetArchitecture.toString(),
    ].join(' / ');
    if (target.isEmpty) {
      return '$toolName not found.';
    }
    return '$toolName not found (needed to build for $target).';
  }

  @override
  String get description {
    final buffer = StringBuffer()..writeln(headline);
    if (probed.isNotEmpty) {
      buffer.writeln();
      buffer.writeln('Probed, in priority order:');
      for (final entry in probed) {
        buffer.writeln('  - $entry');
      }
    }
    if (howToFix.isNotEmpty) {
      buffer.writeln();
      buffer.writeln('How to fix:');
      for (var index = 0; index < howToFix.length; index++) {
        buffer.writeln('  ${index + 1}. ${howToFix[index]}');
      }
    }
    return buffer.toString().trimRight();
  }
}

/// Returns the first element of [tools], or throws a
/// [NativeToolNotFoundException] describing the empty result.
///
/// This is the single place where a resolver's empty list turns into an error,
/// so that no call site can produce `Bad state: No element` again.
T requireTool<T extends ToolInstance>(
  List<T> tools, {
  required String toolName,
  OS? targetOS,
  Architecture? targetArchitecture,
  List<String> probed = const <String>[],
  List<String> howToFix = const <String>[],
}) {
  if (tools.isEmpty) {
    throw NativeToolNotFoundException(
      toolName: toolName,
      targetOS: targetOS,
      targetArchitecture: targetArchitecture,
      probed: probed,
      howToFix: howToFix,
    );
  }
  return tools.first;
}
