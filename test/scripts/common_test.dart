import 'dart:io';

import 'package:test/test.dart';

import '../../scripts/src/common.dart';

/// The body GitHub sends when the per-IP quota for anonymous callers is spent.
/// The status is 403, which is also what a genuine permission failure returns —
/// which is exactly why the message and the headers have to survive.
const rateLimitBody = '''
{
  "message": "API rate limit exceeded for 20.1.2.3.",
  "documentation_url": "https://docs.github.com/rest/overview/rate-limiting"
}''';

void main() {
  final url = Uri.parse(
    'https://api.github.com/repos/owner/repo/releases/latest',
  );

  group('describeGithubFailure', () {
    test("keeps the status, the URL and GitHub's own explanation", () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 403,
        body: rateLimitBody,
        authenticated: false,
      );

      expect(message, contains('403'));
      expect(message, contains(url.toString()));
      expect(message, contains('API rate limit exceeded for 20.1.2.3.'));
    });

    test('names the exhausted quota and when it resets', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 403,
        body: rateLimitBody,
        authenticated: false,
        rateLimitRemaining: '0',
        // 2026-08-17T11:00:00Z
        rateLimitReset: '1786964400',
      );

      expect(message, contains('Rate limit exhausted'));
      expect(message, contains('2026-08-17T11:00:00.000Z'));
    });

    // This function only ever runs while a failure is already being reported,
    // so a throw here costs the diagnosis and replaces it with noise about the
    // diagnosis. `x-ratelimit-reset` is only trustworthy when GitHub wrote it;
    // an intermediary or a proxy error page can put anything there, and
    // `int.tryParse` accepts up to 2^63 while `* 1000` wraps silently.
    for (final hostile in const [
      '99999999999999999', // wraps, then DateTime throws RangeError
      '9223372036854775807', // wraps to 1969 — a silent lie, not a crash
      '-9999999999999999',
      '0x10', // int.tryParse reads this as 16 without an explicit radix
      'not-a-number',
      '',
    ]) {
      test('survives an unusable x-ratelimit-reset: "$hostile"', () {
        String? message;
        expect(
          () => message = describeGithubFailure(
            url: url,
            statusCode: 403,
            body: rateLimitBody,
            authenticated: true,
            rateLimitRemaining: '0',
            rateLimitReset: hostile,
          ),
          returnsNormally,
        );

        // The quota is still reported — only the timestamp is dropped.
        expect(message, contains('Rate limit exhausted'));
        expect(message, isNot(contains(' until ')));
        expect(message, contains('API rate limit exceeded for 20.1.2.3.'));
      });
    }

    test('reports that the call was anonymous, since that is the fix', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 403,
        body: rateLimitBody,
        authenticated: false,
      );

      expect(message, contains('unauthenticated'));
      expect(message, contains('GITHUB_TOKEN'));
    });

    test('does not blame the token when a token was used', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 404,
        body: '{"message":"Not Found"}',
        authenticated: true,
      );

      expect(message, contains('Not Found'));
      expect(message, isNot(contains('unauthenticated')));
    });

    test('says nothing about a quota that is not exhausted', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 404,
        body: '{"message":"Not Found"}',
        authenticated: true,
        rateLimitRemaining: '58',
        rateLimitReset: '1786964400',
      );

      expect(message, isNot(contains('Rate limit')));
    });

    test('falls back to the raw body when it is not the documented JSON', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 502,
        body: '<html><body>Bad gateway</body></html>',
        authenticated: true,
      );

      expect(message, contains('Bad gateway'));
    });

    test('truncates a body long enough to bury the rest of the report', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 502,
        body: 'x' * 5000,
        authenticated: true,
      );

      expect(message.length, lessThan(600));
      expect(message, contains('…'));
    });

    test('cuts a long body on a code point, never on half a character', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 502,
        // The emoji is the 200th code point, straddling the cut. Counted in
        // UTF-16 units — which is what `substring` counts — its two halves sit
        // on either side of it.
        body: '${'x' * 199}🙂${'x' * 500}',
        authenticated: true,
      );

      expect(message, contains('🙂'));
      expect(
        message.runes.any((r) => r >= 0xD800 && r <= 0xDFFF),
        isFalse,
        reason: 'a lone surrogate means the cut split a character in half',
      );
    });

    test('survives an empty body', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 500,
        body: '',
        authenticated: true,
      );

      expect(message, contains('500'));
      expect(message, contains(url.toString()));
    });
  });

  group('GithubApiException', () {
    test('prints the diagnosis alone, with no exception prefix', () {
      final message = describeGithubFailure(
        url: url,
        statusCode: 403,
        body: rateLimitBody,
        authenticated: false,
      );

      expect(GithubApiException(message).toString(), message);
    });
  });

  group('githubApiGet', () {
    late HttpServer server;

    setUp(() async {
      server = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          final response = request.response;
          if (request.uri.path == '/ok') {
            response.write('{"tag_name":"v1.2.3"}');
          } else {
            // Not valid UTF-8. An error page from something in front of the
            // API is the realistic source — the API itself always sends JSON.
            response
              ..statusCode = 500
              ..add([0xff, 0xfe, 0x41, 0x42]);
          }
          await response.close();
        });
    });

    tearDown(() => server.close(force: true));

    Uri at(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');

    Future<String> get(String path) => githubApiGet(
      at(path),
      accept: 'application/vnd.github.v3+json',
      userAgent: 'common-test',
    );

    test('returns the body on 200', () async {
      expect(await get('/ok'), '{"tag_name":"v1.2.3"}');
    });

    // The decode happens before the status code is read, so a strict decoder
    // throws `FormatException` and takes the status and the URL with it —
    // less than the bare status code this function was written to replace,
    // and not the type its contract promises.
    test('keeps the status and the URL when the body is not UTF-8', () async {
      await expectLater(
        get('/broken'),
        throwsA(
          isA<GithubApiException>()
              .having((e) => e.message, 'message', contains('500'))
              .having((e) => e.message, 'message', contains('/broken')),
        ),
      );
    });
  });

  group('compareVersions', () {
    test('orders releases by their numbers, with or without a v', () {
      expect(compareVersions('0.9.0', '0.9.1'), lessThan(0));
      expect(compareVersions('v1.10.0', '1.9.9'), greaterThan(0));
      expect(compareVersions('v1.2.3', '1.2.3'), 0);
    });

    test('orders prereleases as SemVer does', () {
      expect(compareVersions('1.0.0-beta.2', '1.0.0-beta.10'), lessThan(0));
      expect(compareVersions('1.0.0-alpha', '1.0.0-alpha.1'), lessThan(0));
      expect(compareVersions('1.0.0-1', '1.0.0-alpha'), lessThan(0));
      expect(compareVersions('1.0.0-rc.1', '1.0.0'), lessThan(0));
    });

    test('ignores build metadata', () {
      expect(compareVersions('300.6.1+3.6.3', '300.6.1'), 0);
      expect(compareVersions('300.6.1+3.6.3', '300.6.2+3.6.4'), lessThan(0));
    });
  });

  group('wrapListItem', () {
    // Every line of [text] fits in 80 code points, unless it is one token that
    // cannot be broken.
    void expectFits(String text) {
      for (final line in text.split('\n')) {
        if (line.runes.length <= 80) continue;
        expect(line.trim().contains(' '), isFalse, reason: 'too wide: $line');
      }
    }

    // The words of [text], whatever its line breaks.
    String words(String text) =>
        text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).join(' ');

    test('reflows a long first line, continuing two columns in', () {
      final item =
          '- **The update keeps every refusal this package exposes** — the '
          'range changes one file in the crates it builds, and that file only '
          'moves a version string, so nothing a caller sees changes.';
      final wrapped = wrapListItem(item);
      expectFits(wrapped);
      expect(wrapped.split('\n').first, startsWith('- **The update'));
      for (final line in wrapped.split('\n').skip(1)) {
        expect(line, startsWith('  '));
        expect(line, isNot(startsWith('   ')));
      }
      expect(words(wrapped), words(item));
    });

    test('keeps paragraphs, blank lines and their indent', () {
      const item =
          '- **Summary** — first paragraph that is long enough to need a '
          'second line when it is wrapped at eighty columns, surely.\n'
          '\n'
          '  Second paragraph, indented two spaces as the house style writes '
          'continuation paragraphs, and also long enough to wrap twice over.';
      final wrapped = wrapListItem(item);
      expectFits(wrapped);
      final paragraphs = wrapped.split('\n\n');
      expect(paragraphs, hasLength(2));
      for (final line in paragraphs[1].split('\n')) {
        expect(line, startsWith('  '));
        expect(line, isNot(startsWith('   ')));
      }
    });

    test('never breaks inside a code span, a link or an autolink', () {
      const span = '`make analyze ARGS="--fatal-infos" in the package root`';
      const url = 'https://example.com/a/very/long/path/to/the/release/notes';
      const link = '[the upstream release notes for this version]($url)';
      const auto = '<https://example.com/compare/v1.2.3...v1.2.4>';
      const item =
          '- **Summary** — words words words words words words $span '
          'words words words words $link words words words $auto words.';
      final wrapped = wrapListItem(item);
      final flat = wrapped.replaceAll('\n  ', ' ').replaceAll('\n', ' ');
      expect(flat, contains(span));
      expect(flat, contains(link));
      expect(flat, contains(auto));
      for (final line in wrapped.split('\n')) {
        expect('`'.allMatches(line).length.isEven, isTrue, reason: line);
      }
    });

    test('puts a token wider than the line on a line of its own, uncut', () {
      final long = 'x' * 100;
      final wrapped = wrapListItem('- **Summary** — before $long after');
      expect(wrapped.split('\n'), contains('  $long'));
    });

    test('never opens a line with a list marker, a heading or a quote', () {
      // `- ` and 77 columns of filler leave no room for ` <leader>` on the
      // first line, so a plain greedy wrap would open the second with it.
      for (final leader in ['-', '+', '*', '1.', '2)', '#', '>']) {
        final filler = 'a' * 77;
        final item = '- $filler $leader more words here';
        final wrapped = wrapListItem(item);
        for (final line in wrapped.split('\n').skip(1)) {
          expect(
            RegExp(r'^\s*(?:[-+*]|\d+[.)]|#+|>)(?:\s|$)').hasMatch(line),
            isFalse,
            reason: 'leader $leader opens: $line',
          );
        }
        expect(words(wrapped), words(item));
      }
    });

    test('keeps a dash with the summary it follows', () {
      // The summary ends where the line does, so a plain greedy wrap would
      // open the next line with the dash.
      final item = '- **${'a' * 74}** — the range ([compare](https://x.y/z)).';
      final lines = wrapListItem(item).split('\n');
      expect(lines.first, endsWith('** —'));
      for (final line in lines.skip(1)) {
        expect(line.trimLeft(), isNot(startsWith('—')));
      }
    });

    test('counts code points, not bytes', () {
      // 78 code points of Cyrillic and em-dashes: one line, though it is far
      // wider than 80 in UTF-8 bytes.
      final item = '- ${List.filled(12, 'слово —').join(' ').substring(0, 76)}';
      expect(item.runes.length, lessThanOrEqualTo(80));
      expect(wrapListItem(item), item);
    });

    test('indents a nested item four columns', () {
      const item =
          '- **Summary** — detail.\n'
          '  - a nested point that is long enough to need a second line when '
          'it is wrapped at eighty columns';
      final wrapped = wrapListItem(item);
      expectFits(wrapped);
      final nested = wrapped.split('\n').skip(1).toList();
      expect(nested.first, startsWith('  - a nested'));
      for (final line in nested.skip(1)) {
        expect(line, startsWith('    '));
      }
    });

    test('leaves a fenced code block exactly as it is', () {
      final code = '  ```\n  ${'y ' * 60}\n  ```';
      final item = '- **Summary** — detail.\n\n$code';
      expect(wrapListItem(item), endsWith(code));
    });

    test('changes nothing when run on its own output', () {
      final spans =
          '- **Summary** — ${'word ' * 50}`a code span` '
          '[a link](https://x.y/z) - dash 1. number';
      final nested =
          '- **Summary** — detail.\n\n  ${'more ' * 40}\n  - nested ${'n ' * 50}';
      final inputs = [spans, nested];
      for (final input in inputs) {
        final once = wrapListItem(input);
        expect(wrapListItem(once), once);
        expectFits(once);
      }
    });
  });
}
