/// Common utilities for build scripts.
// ignore_for_file: avoid_classes_with_only_static_members
library;

import 'dart:convert';
import 'dart:io';

// =============================================================================
// ANSI Colors for terminal output
// =============================================================================

/// ANSI color utilities for terminal output.
class Colors {
  static const reset = '\x1B[0m';
  static const red = '\x1B[31m';
  static const green = '\x1B[32m';
  static const yellow = '\x1B[33m';
  static const blue = '\x1B[34m';
  static const cyan = '\x1B[36m';
  static const bold = '\x1B[1m';

  static bool get supportsAnsi =>
      stdout.supportsAnsiEscapes &&
      !Platform.environment.containsKey('NO_COLOR');

  static String colorize(String text, String color) {
    if (!supportsAnsi) return text;
    return '$color$text$reset';
  }
}

void logInfo(String message) =>
    print(Colors.colorize('[INFO] $message', Colors.blue));
void logStep(String message) =>
    print(Colors.colorize('[STEP] $message', Colors.cyan));
void logWarn(String message) =>
    print(Colors.colorize('[WARN] $message', Colors.yellow));
void logWarning(String message) => logWarn(message); // Alias for compatibility
void logError(String message) =>
    print(Colors.colorize('[ERROR] $message', Colors.red));
void logSuccess(String message) =>
    print(Colors.colorize('[SUCCESS] $message', Colors.green));

void logPlatform(String platform, String message) =>
    print(Colors.colorize('[$platform] $message', Colors.cyan));

void printBuildHeader(String platform) {
  // The name through a constant, not inline: inline, whether the line fits
  // depends on the package name's length, and `dart format` then lays the
  // rendered file out differently from this source in some projects.
  const package = 'openmls';
  final separator = '=' * 60;
  print('');
  print(Colors.colorize(separator, Colors.bold));
  print(Colors.colorize('  Building $package for $platform', Colors.bold));
  print(Colors.colorize(separator, Colors.bold));
  print('');
}

void printBuildSummary(String platform, String outputDir) {
  print('');
  logSuccess('Build complete for $platform!');
  logInfo('Output: $outputDir');
  print('');
}

// =============================================================================
// Directory utilities
// =============================================================================

/// Gets the package root directory.
Directory getPackageDir() {
  // Find package root by looking for pubspec.yaml
  final startDir = Directory.current;
  var dir = startDir;
  while (!File('${dir.path}/pubspec.yaml').existsSync()) {
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw Exception(
        'Could not find package root (pubspec.yaml not found)\n'
        'Started search from: ${startDir.path}\n'
        'Searched up to filesystem root.',
      );
    }
    dir = parent;
  }
  return dir;
}

/// Gets a temporary build directory.
String getTempBuildDir() {
  final packageDir = getPackageDir();
  return '${packageDir.path}/temp';
}

/// Ensures a directory exists.
Future<void> ensureDir(String path) async {
  final dir = Directory(path);
  if (!dir.existsSync()) {
    await dir.create(recursive: true);
  }
}

/// Removes a directory if it exists.
Future<void> removeDir(String path) async {
  final dir = Directory(path);
  if (dir.existsSync()) {
    await dir.delete(recursive: true);
  }
}

/// Copies a file.
Future<void> copyFile(String source, String destination) async {
  final sourceFile = File(source);
  if (!sourceFile.existsSync()) {
    throw Exception('Source file not found: $source');
  }

  final destDir = Directory(File(destination).parent.path);
  if (!destDir.existsSync()) {
    await destDir.create(recursive: true);
  }

  await sourceFile.copy(destination);
}

// =============================================================================
// Version utilities
// =============================================================================

/// Gets the crate version from rust/Cargo.toml [package] section.
///
/// This is the version of the openmls_frb crate, used for native library releases.
String getCrateVersion() {
  final packageDir = getPackageDir();
  final cargoPath = '${packageDir.path}/rust/Cargo.toml';
  final cargoFile = File(cargoPath);

  if (!cargoFile.existsSync()) {
    throw Exception(
      'rust/Cargo.toml not found at: $cargoPath\n'
      'Package root: ${packageDir.path}\n'
      'Make sure you are running this from the correct directory.',
    );
  }

  final content = cargoFile.readAsStringSync();

  final versionMatch = RegExp(
    r'^version\s*=\s*"([^"]+)"',
    multiLine: true,
  ).firstMatch(content);

  if (versionMatch == null) {
    throw Exception(
      'version field not found in rust/Cargo.toml\n'
      'File: $cargoPath\n'
      'Expected format: version = "X.Y.Z"',
    );
  }

  return versionMatch.group(1)!.trim();
}

/// Gets the crate name from rust/Cargo.toml `[package]` section.
///
/// This is the `[[package]]` name used in `rust/Cargo.lock`, needed to keep the
/// lockfile's own version stanza in sync when the crate version is bumped.
String getCrateName() {
  final packageDir = getPackageDir();
  final cargoPath = '${packageDir.path}/rust/Cargo.toml';
  final cargoFile = File(cargoPath);

  if (!cargoFile.existsSync()) {
    throw Exception('rust/Cargo.toml not found at: $cargoPath');
  }

  final content = cargoFile.readAsStringSync();

  final nameMatch = RegExp(
    r'^name\s*=\s*"([^"]+)"',
    multiLine: true,
  ).firstMatch(content);

  if (nameMatch == null) {
    throw Exception(
      'name field not found in rust/Cargo.toml\n'
      'File: $cargoPath\n'
      'Expected format: name = "crate_name"',
    );
  }

  return nameMatch.group(1)!.trim();
}

/// Gets the package version from the pubspec.yaml `version:` field.
///
/// This is the version of the published Dart package, used for pub.dev releases
/// (stage 2). Distinct from [getCrateVersion] (the native `openmls_frb`
/// crate, stage 1).
String getPackageVersion() {
  final packageDir = getPackageDir();
  final pubspecPath = '${packageDir.path}/pubspec.yaml';
  final pubspecFile = File(pubspecPath);

  if (!pubspecFile.existsSync()) {
    throw Exception('pubspec.yaml not found at: $pubspecPath');
  }

  final content = pubspecFile.readAsStringSync();

  final versionMatch = RegExp(
    r'^version:\s*(.+)$',
    multiLine: true,
  ).firstMatch(content);

  if (versionMatch == null) {
    throw Exception(
      'version field not found in pubspec.yaml\n'
      'File: $pubspecPath\n'
      'Expected format: version: X.Y.Z',
    );
  }

  return versionMatch.group(1)!.trim();
}

/// Compares two semantic versions.
///
/// Returns:
/// - negative if [a] < [b]
/// - zero if [a] == [b]
/// - positive if [a] > [b]
///
/// Handles versions with or without 'v' prefix. Orders prereleases as SemVer
/// 2.0 does ("1.0.0-beta.2" < "1.0.0-beta.10" < "1.0.0") and ignores build
/// metadata ("300.6.1+3.6.3" == "300.6.1"): the upstream advisory check decides
/// by this comparison whether a locked version is affected.
int compareVersions(String a, String b) {
  final aNorm = _normalizeVersion(a);
  final bNorm = _normalizeVersion(b);

  // Split into main version and prerelease
  final aParts = _parseVersionParts(aNorm);
  final bParts = _parseVersionParts(bNorm);

  // Compare main version parts
  final maxLen = aParts.mainParts.length > bParts.mainParts.length
      ? aParts.mainParts.length
      : bParts.mainParts.length;

  for (var i = 0; i < maxLen; i++) {
    final aNum = i < aParts.mainParts.length ? aParts.mainParts[i] : 0;
    final bNum = i < bParts.mainParts.length ? bParts.mainParts[i] : 0;
    if (aNum != bNum) {
      return aNum - bNum;
    }
  }

  // If main versions are equal, compare prereleases
  // A prerelease version is less than a release version
  if (aParts.prerelease != null && bParts.prerelease == null) {
    return -1; // a is prerelease, b is release
  }
  if (aParts.prerelease == null && bParts.prerelease != null) {
    return 1; // a is release, b is prerelease
  }
  if (aParts.prerelease != null && bParts.prerelease != null) {
    return _comparePrerelease(aParts.prerelease!, bParts.prerelease!);
  }

  return 0;
}

/// Normalizes a version string by removing 'v' prefix.
String _normalizeVersion(String version) {
  if (version.startsWith('v') || version.startsWith('V')) {
    return version.substring(1);
  }
  return version;
}

/// Parsed version with main parts and optional prerelease.
class _VersionParts {
  _VersionParts(this.mainParts, this.prerelease);

  final List<int> mainParts;
  final String? prerelease;
}

/// Parses a version string into components.
_VersionParts _parseVersionParts(String version) {
  // Build metadata carries no precedence (SemVer 2.0 §10). Left in, the `1+3`
  // of `300.6.1+3.6.3` became a main part that parsed as 0.
  final plusIndex = version.indexOf('+');
  final core = plusIndex == -1 ? version : version.substring(0, plusIndex);

  // Split by hyphen to separate prerelease
  final dashIndex = core.indexOf('-');
  String mainVersion;
  String? prerelease;

  if (dashIndex != -1) {
    mainVersion = core.substring(0, dashIndex);
    prerelease = core.substring(dashIndex + 1);
  } else {
    mainVersion = core;
  }

  // Parse main version numbers
  final parts = mainVersion.split('.').map((p) {
    final num = int.tryParse(p);
    return num ?? 0;
  }).toList();

  return _VersionParts(parts, prerelease);
}

/// SemVer 2.0 §11: prerelease identifiers compared one by one — numeric ones
/// as numbers and below any alphanumeric one, the rest in ASCII order — and a
/// shorter list that the longer one starts with comes first. A plain string
/// comparison put `beta.10` before `beta.2`.
int _comparePrerelease(String a, String b) {
  final left = a.split('.');
  final right = b.split('.');
  for (var i = 0; i < left.length && i < right.length; i++) {
    final l = int.tryParse(left[i]);
    final r = int.tryParse(right[i]);
    final c = l != null && r != null
        ? l.compareTo(r)
        : l != null
        ? -1
        : r != null
        ? 1
        : left[i].compareTo(right[i]);
    if (c != 0) return c;
  }
  return left.length.compareTo(right.length);
}

// =============================================================================
// Command execution
// =============================================================================

/// Checks if a command exists in PATH.
Future<bool> commandExists(String command) async {
  final result = await Process.run(Platform.isWindows ? 'where' : 'which', [
    command,
  ]);
  return result.exitCode == 0;
}

/// Checks if a command is available, throws if not.
Future<void> requireCommand(String command) async {
  if (!await commandExists(command)) {
    final pathEnv = Platform.environment['PATH'] ?? 'not set';
    throw Exception(
      'Required command not found: $command\n'
      'Make sure $command is installed and available in your PATH.\n'
      'Current PATH: $pathEnv',
    );
  }
}

/// Runs a command and returns the result.
Future<ProcessResult> runCommand(
  String command,
  List<String> args, {
  String? workingDirectory,
  Map<String, String>? environment,
}) async {
  logInfo('Running: $command ${args.join(' ')}');
  return Process.run(
    command,
    args,
    workingDirectory: workingDirectory,
    environment: environment,
  );
}

/// Runs a command and throws if it fails.
Future<void> runCommandOrFail(
  String command,
  List<String> args, {
  String? workingDirectory,
  Map<String, String>? environment,
}) async {
  final result = await runCommand(
    command,
    args,
    workingDirectory: workingDirectory,
    environment: environment,
  );

  if (result.exitCode != 0) {
    final stdout = result.stdout.toString().trim();
    final stderr = result.stderr.toString().trim();
    final fullCommand = '$command ${args.join(' ')}';
    final cwd = workingDirectory ?? Directory.current.path;

    throw Exception(
      'Command failed with exit code ${result.exitCode}\n'
      'Command: $fullCommand\n'
      'Working directory: $cwd\n'
      '${stdout.isNotEmpty ? 'stdout:\n$stdout\n' : ''}'
      '${stderr.isNotEmpty ? 'stderr:\n$stderr' : ''}',
    );
  }
}

// =============================================================================
// Git utilities
// =============================================================================

/// Clones a git repository.
Future<void> gitClone({
  required String url,
  required String targetDir,
  String? branch,
  int depth = 1,
}) async {
  final args = ['clone', '--depth', depth.toString()];

  if (branch != null) {
    args.addAll(['--branch', branch]);
  }

  args.addAll([url, targetDir]);

  await runCommandOrFail('git', args);
}

// =============================================================================
// GitHub API
// =============================================================================

/// The token to authenticate GitHub API calls with, or `null` when none is set.
///
/// `GITHUB_TOKEN` is what a workflow exports; `GH_TOKEN` is what the
/// [`gh`](https://cli.github.com) CLI uses, so running the same script locally
/// picks up an existing login instead of needing its own setup.
String? githubToken() {
  for (final name in const ['GITHUB_TOKEN', 'GH_TOKEN']) {
    final value = Platform.environment[name];
    if (value != null && value.isNotEmpty) return value;
  }
  return null;
}

/// Thrown by [githubApiGet] for any response other than 200.
///
/// [toString] is the message alone, so what reaches the terminal is the
/// diagnosis rather than `Exception: ` in front of it.
class GithubApiException implements Exception {
  GithubApiException(this.message);

  /// The full, already formatted explanation — see [describeGithubFailure].
  final String message;

  @override
  String toString() => message;
}

/// `GET`s [url] from the GitHub API, authenticating whenever a token is
/// available, and returns the response body.
///
/// The token is about quota, not access: every repository these scripts read is
/// public. Unauthenticated requests are counted per **source IP** at 60/hour,
/// and GitHub-hosted runners share their egress addresses with every other job
/// on them — so a daily check that asks for nothing but a public release can be
/// refused with a 403 that reads exactly like a permission problem, on a
/// schedule nobody can predict. Reading public data needs no permission beyond
/// the default, so a job's own `GITHUB_TOKEN` is enough even when the
/// repository being read is not the one the job runs in.
///
/// Throws [GithubApiException] on any non-200 response.
Future<String> githubApiGet(
  Uri url, {
  required String accept,
  required String userAgent,
}) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(url);
    request.headers.set('Accept', accept);
    request.headers.set('User-Agent', userAgent);

    final token = githubToken();
    if (token != null) {
      request.headers.set('Authorization', 'Bearer $token');
    }

    final response = await request.close();
    // `allowMalformed`, because this runs *before* the status code is looked
    // at. The strict decoder turns a non-UTF-8 error page — which is what
    // something in front of the API returns, not the API itself — into a
    // `FormatException: Invalid UTF-8 byte` carrying neither the status nor the
    // URL: strictly less than the bare status code this function replaced, and
    // not the type its own contract below promises.
    final body = await response
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();

    if (response.statusCode == 200) return body;

    throw GithubApiException(
      describeGithubFailure(
        url: url,
        statusCode: response.statusCode,
        body: body,
        authenticated: token != null,
        rateLimitRemaining: _firstHeader(
          response.headers,
          'x-ratelimit-remaining',
        ),
        rateLimitReset: _firstHeader(response.headers, 'x-ratelimit-reset'),
      ),
    );
  } finally {
    client.close();
  }
}

/// A `GET` of [url] from the GitHub API, authenticated whenever a token is
/// available, answered with its status and body whatever the status: for a
/// caller that tells "no such file" (404) apart from a failure itself.
/// [githubApiGet] is the one that throws on anything but 200.
Future<({int status, String body})> githubApiFetch(
  Uri url, {
  required String accept,
  required String userAgent,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  try {
    final request = await client.getUrl(url);
    request.headers.set('Accept', accept);
    request.headers.set('User-Agent', userAgent);
    final token = githubToken();
    if (token != null) {
      request.headers.set('Authorization', 'Bearer $token');
    }
    final response = await request.close();
    final body = await response
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    return (status: response.statusCode, body: body);
  } finally {
    client.close();
  }
}

/// The first value of header [name], or `null` when it is absent.
///
/// Not `HttpHeaders.value`, which *throws* when a header arrives more than
/// once. This runs while already reporting a failure, and a second exception
/// raised there would replace the diagnosis with noise about the diagnosis.
String? _firstHeader(HttpHeaders headers, String name) {
  final values = headers[name];
  return values == null || values.isEmpty ? null : values.first;
}

/// Builds the message for a failed GitHub API call.
///
/// Pure, and public because it carries the whole diagnosis. A bare status code
/// cannot tell "the quota for this runner's IP is spent" apart from "that
/// repository does not exist", and those call for opposite responses — one is
/// waited out, the other is a typo in a variable. GitHub states the reason in
/// the response body and the quota in `x-ratelimit-*`; both are kept here
/// instead of being discarded with the response.
String describeGithubFailure({
  required Uri url,
  required int statusCode,
  required String body,
  required bool authenticated,
  String? rateLimitRemaining,
  String? rateLimitReset,
}) {
  final lines = <String>[
    'GitHub API request failed with HTTP $statusCode',
    '  GET $url',
  ];

  final message = _githubErrorMessage(body);
  if (message != null) {
    lines.add('  $message');
  }

  if (rateLimitRemaining == '0') {
    final reset = _formatEpochSeconds(rateLimitReset);
    final until = reset == null ? '' : ' until $reset';
    lines.add('  Rate limit exhausted$until.');
  }

  if (!authenticated) {
    lines.add(
      '  The request was unauthenticated: 60/hour, counted per source IP and '
      'shared with every other job on the same runner. Set GITHUB_TOKEN to use '
      'your own quota.',
    );
  }

  return lines.join('\n');
}

/// The `message` field GitHub puts in an error body, or a snippet of the body
/// when it is not the JSON object the API documents.
String? _githubErrorMessage(String body) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) return null;

  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map<String, dynamic>) {
      final message = decoded['message'];
      if (message is String && message.isNotEmpty) return message;
    }
  } on FormatException {
    // Not JSON at all — an HTML error page from something in front of the API,
    // most likely. A snippet of it still beats reporting nothing.
  }

  // Cut on code points rather than UTF-16 units, so a body that is not the
  // documented JSON — an HTML page, most likely — cannot end the message on
  // half a character.
  if (trimmed.runes.length <= 200) return trimmed;
  return '${String.fromCharCodes(trimmed.runes.take(200))}…';
}

/// Renders an `x-ratelimit-reset` header (Unix seconds) as a UTC timestamp, or
/// `null` when the header does not hold one.
///
/// Both guards are load-bearing, and both only matter for a response GitHub did
/// not write — a proxy error page, an intermediary, GHES — which is exactly
/// when the message is worth having. `radix: 10` because `int.tryParse`
/// otherwise reads `0x10` as 16. The range check because it accepts anything up
/// to 2^63 while `seconds * 1000` wraps silently, after which
/// `DateTime.fromMillisecondsSinceEpoch` throws — and a throw here replaces the
/// diagnosis with noise about the diagnosis, the same failure [_firstHeader]
/// avoids by not using `HttpHeaders.value`.
String? _formatEpochSeconds(String? value) {
  final seconds = int.tryParse(value ?? '', radix: 10);
  if (seconds == null) return null;

  // The widest instant `DateTime` accepts, in seconds.
  const maxSeconds = 8640000000000000 ~/ 1000;
  if (seconds < -maxSeconds || seconds > maxSeconds) return null;

  return DateTime.fromMillisecondsSinceEpoch(
    seconds * 1000,
    isUtc: true,
  ).toIso8601String();
}

// =============================================================================
// Markdown list items, wrapped to the house width
// =============================================================================

/// The width CHANGELOG entries are wrapped to.
const changelogWidth = 80;

/// [text] with typographic quotes and apostrophes made straight, as everything
/// else in the CHANGELOG is. Pure; exposed for testing.
///
/// A model writing prose reaches for `’` whatever the prompt shows, and the
/// entry then mixes it with the straight apostrophes around it. Replayed on the
/// last three upstream bumps, gpt-6-luna did that in two entries of three; a
/// template adoption's entry did it too. The meaning never changes, so both
/// writers settle it here rather than ask for it.
String withStraightQuotes(String text) =>
    text.replaceAll(RegExp('[‘’ʼ]'), "'").replaceAll(RegExp('[“”]'), '"');

/// A whole token that must not open a line: one that would turn it into a
/// list item (`-`, `+`, `*`, `1.`, `1)`), a heading (`#`) or a quote (`>`),
/// and a dash, which reads as a stray mark there and belongs after the bold
/// summary it follows.
final _markdownLeader = RegExp(r'^(?:[-+*]|\d+[.)]|#+|>|—|–)$');

/// [item], a Markdown list item, wrapped to [width] columns. Pure; exposed for
/// testing.
///
/// A model asked to wrap at 80 does not: the adoption entry's prompt asks for
/// it in so many words, and an entry came back as one line per paragraph, up to
/// 400 columns. Wrapped here, in code, whatever wrote the text.
///
/// - Each paragraph is reflowed. A list item keeps its marker on its first line
///   and continues two columns past the marker's start (`- ` → two spaces, a
///   nested `  - ` → four); any other paragraph keeps its own indent. Blank
///   lines are kept, and a fenced code block is left exactly as it is.
/// - Never broken: a code span, a link or image (`[text](url)`), an autolink
///   (`<url>`). A token wider than [width] stands on a line of its own rather
///   than being cut.
/// - A line never begins with a token that would make it a list item, a heading
///   or a quote, nor with a lone dash; such a token stays with the word before
///   it.
/// - Widths count code points, as an editor shows them: an em-dash is one
///   column, not three bytes.
/// - Wrapping a wrapped item changes nothing.
String wrapListItem(String item, {int width = changelogWidth}) {
  final out = <String>[];
  final lines = item.split('\n');
  var inFence = false;
  // The paragraph being collected: its first line's prefix, the indent of its
  // other lines, and its words so far.
  String? prefix;
  var indent = '';
  final words = <String>[];

  void flush() {
    if (prefix == null) return;
    final tokens = _wrapTokens(words.join(' '));
    var line = prefix!;
    var empty = true;
    for (final token in tokens) {
      final fits =
          line.runes.length + (empty ? 0 : 1) + token.runes.length <= width;
      if (empty || fits) {
        line = empty ? '$line$token' : '$line $token';
      } else {
        out.add(line);
        line = '$indent$token';
      }
      empty = false;
    }
    out.add(line);
    prefix = null;
    words.clear();
  }

  final listItem = RegExp(r'^(\s*)([-+*]|\d+[.)])\s+(.*)$');
  for (final raw in lines) {
    final line = raw.trimRight();
    if (inFence || line.trimLeft().startsWith('```')) {
      flush();
      out.add(raw);
      if (line.trimLeft().startsWith('```')) inFence = !inFence;
      continue;
    }
    if (line.trim().isEmpty) {
      flush();
      out.add('');
      continue;
    }
    final start = listItem.firstMatch(line);
    if (start != null) {
      flush();
      final lead = start.group(1)!;
      final marker = start.group(2)!;
      prefix = '$lead$marker ';
      indent = ' ' * (lead.length + marker.length + 1);
      words.add(start.group(3)!.trim());
      continue;
    }
    if (prefix == null) {
      final lead = line.substring(0, line.length - line.trimLeft().length);
      prefix = lead;
      indent = lead;
    }
    words.add(line.trim());
  }
  flush();
  return out.join('\n');
}

/// [text] split into the tokens [wrapListItem] may break between: at spaces,
/// except inside a code span, a link or image, or an autolink. A token that
/// must not open a line is joined to the one before it.
List<String> _wrapTokens(String text) {
  final tokens = <String>[];
  final current = StringBuffer();
  var i = 0;

  // The index just past the construct opening at [at], or -1 if none does.
  int skipConstruct(int at) {
    final c = text[at];
    if (c == '`') {
      var ticks = 0;
      while (at + ticks < text.length && text[at + ticks] == '`') {
        ticks++;
      }
      final fence = '`' * ticks;
      final close = text.indexOf(fence, at + ticks);
      return close < 0 ? -1 : close + ticks;
    }
    if (c == '<') {
      final close = text.indexOf('>', at + 1);
      if (close < 0) return -1;
      final inner = text.substring(at + 1, close);
      return inner.contains(' ') || !inner.contains(':') ? -1 : close + 1;
    }
    if (c == '[' || (c == '!' && at + 1 < text.length && text[at + 1] == '[')) {
      final open = c == '!' ? at + 1 : at;
      var depth = 0;
      for (var j = open; j < text.length; j++) {
        if (text[j] == '[') depth++;
        if (text[j] == ']') {
          depth--;
          if (depth == 0) {
            if (j + 1 < text.length && text[j + 1] == '(') {
              final close = text.indexOf(')', j + 2);
              return close < 0 ? -1 : close + 1;
            }
            return -1;
          }
        }
      }
      return -1;
    }
    return -1;
  }

  void push() {
    if (current.isEmpty) return;
    final token = current.toString();
    current.clear();
    if (tokens.isNotEmpty && _markdownLeader.hasMatch(token)) {
      tokens[tokens.length - 1] = '${tokens.last} $token';
    } else {
      tokens.add(token);
    }
  }

  while (i < text.length) {
    final c = text[i];
    if (c == ' ') {
      push();
      i++;
      continue;
    }
    final end = skipConstruct(i);
    if (end > i) {
      current.write(text.substring(i, end));
      i = end;
      continue;
    }
    current.write(c);
    i++;
  }
  push();
  return tokens;
}
