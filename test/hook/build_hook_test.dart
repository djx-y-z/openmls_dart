import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../../hook/build.dart' as build_hook;

/// On a line of its own, so that no other line's length depends on it.
const _packageName = 'openmls';

void main() {
  group('downloadCacheSubdir', () {
    test('distinguishes iOS device from iOS simulator', () {
      final device = build_hook.downloadCacheSubdir(
        version: '1.5.0',
        targetOS: OS.iOS,
        targetArchitecture: Architecture.arm64,
        iosSdk: IOSSdk.iPhoneOS,
      );
      final simulator = build_hook.downloadCacheSubdir(
        version: '1.5.0',
        targetOS: OS.iOS,
        targetArchitecture: Architecture.arm64,
        iosSdk: IOSSdk.iPhoneSimulator,
      );

      expect(
        device,
        isNot(equals(simulator)),
        reason:
            'iOS device and simulator builds share targetOS and '
            'targetArchitecture on Apple-silicon hosts. If they also share '
            'a cache key, whichever platform builds first poisons the cache '
            'for the other and dyld rejects the binary at runtime '
            "(incompatible platform: have 'iOS-simulator', need 'iOS').",
      );
    });

    test('distinguishes crate versions', () {
      String subdirFor(String version) => build_hook.downloadCacheSubdir(
        version: version,
        targetOS: OS.macOS,
        targetArchitecture: Architecture.arm64,
      );

      expect(
        subdirFor('1.4.0'),
        isNot(equals(subdirFor('1.5.0'))),
        reason: 'A version bump must not reuse a previously cached binary.',
      );
    });

    test('distinguishes architectures', () {
      final arm64 = build_hook.downloadCacheSubdir(
        version: '1.5.0',
        targetOS: OS.iOS,
        targetArchitecture: Architecture.arm64,
        iosSdk: IOSSdk.iPhoneSimulator,
      );
      final x64 = build_hook.downloadCacheSubdir(
        version: '1.5.0',
        targetOS: OS.iOS,
        targetArchitecture: Architecture.x64,
        iosSdk: IOSSdk.iPhoneSimulator,
      );

      expect(arm64, isNot(equals(x64)));
    });

    test('matches the release artifact identity', () {
      expect(
        build_hook.downloadCacheSubdir(
          version: '1.5.0',
          targetOS: OS.iOS,
          targetArchitecture: Architecture.arm64,
          iosSdk: IOSSdk.iPhoneOS,
        ),
        '1.5.0-ios-device-arm64',
      );
      expect(
        build_hook.downloadCacheSubdir(
          version: '1.5.0',
          targetOS: OS.iOS,
          targetArchitecture: Architecture.arm64,
          iosSdk: IOSSdk.iPhoneSimulator,
        ),
        '1.5.0-ios-simulator-arm64',
      );
      expect(
        build_hook.downloadCacheSubdir(
          version: '1.5.0',
          targetOS: OS.android,
          targetArchitecture: Architecture.arm64,
        ),
        '1.5.0-android-arm64-v8a',
      );
      expect(
        build_hook.downloadCacheSubdir(
          version: '1.5.0',
          targetOS: OS.windows,
          targetArchitecture: Architecture.x64,
        ),
        '1.5.0-windows-x86_64',
      );
    });

    test('refuses a Windows architecture with no release', () {
      // Only x86_64 is released for Windows. Handing that library to an arm64
      // app on Windows on Arm made the build pass and the app fail to load it.
      for (final architecture in [Architecture.arm64, Architecture.ia32]) {
        expect(
          () => build_hook.downloadCacheSubdir(
            version: '1.5.0',
            targetOS: OS.windows,
            targetArchitecture: architecture,
          ),
          throwsA(
            isA<build_hook.HookException>().having(
              (e) => e.message,
              'message',
              contains('Unsupported Windows architecture'),
            ),
          ),
          reason: '$architecture',
        );
      }
    });
  });

  group('localBuildDirectory', () {
    String? directoryFor(
      OS targetOS,
      Architecture targetArchitecture, {
      IOSSdk? iosSdk,
    }) => build_hook.localBuildDirectory(
      targetOS: targetOS,
      targetArchitecture: targetArchitecture,
      iosSdk: iosSdk,
      hostOS: OS.macOS,
      hostArchitecture: Architecture.arm64,
    );

    test('the host reads the directory make build writes', () {
      expect(
        directoryFor(OS.macOS, Architecture.arm64),
        'rust/target/release/',
      );
    });

    test('another architecture of the host OS is a cross build', () {
      // `flutter build macos` builds both architectures. The host's library in
      // the other slice is an architecture error, so it must not read it.
      expect(
        directoryFor(OS.macOS, Architecture.x64),
        'rust/target/x86_64-apple-darwin/release/',
      );
    });

    test('a device or a simulator never reads the host build', () {
      for (final directory in [
        directoryFor(OS.iOS, Architecture.arm64, iosSdk: IOSSdk.iPhoneOS),
        directoryFor(
          OS.iOS,
          Architecture.arm64,
          iosSdk: IOSSdk.iPhoneSimulator,
        ),
        directoryFor(OS.android, Architecture.arm64),
      ]) {
        expect(directory, isNot('rust/target/release/'));
      }
    });

    test('iOS device and simulator do not share a directory', () {
      // They share the OS and, on Apple silicon, the architecture. A device
      // library in a simulator is rejected by dyld at launch.
      expect(
        directoryFor(OS.iOS, Architecture.arm64, iosSdk: IOSSdk.iPhoneOS),
        'rust/target/aarch64-apple-ios/release/',
      );
      expect(
        directoryFor(
          OS.iOS,
          Architecture.arm64,
          iosSdk: IOSSdk.iPhoneSimulator,
        ),
        'rust/target/aarch64-apple-ios-sim/release/',
      );
      expect(
        directoryFor(OS.iOS, Architecture.x64, iosSdk: IOSSdk.iPhoneSimulator),
        'rust/target/x86_64-apple-ios/release/',
      );
    });

    test('every Android ABI has the directory cargo-ndk writes', () {
      expect(
        directoryFor(OS.android, Architecture.arm64),
        'rust/target/aarch64-linux-android/release/',
      );
      expect(
        directoryFor(OS.android, Architecture.arm),
        'rust/target/armv7-linux-androideabi/release/',
      );
      expect(
        directoryFor(OS.android, Architecture.x64),
        'rust/target/x86_64-linux-android/release/',
      );
    });

    test('names the triples build-openmls.yml builds', () {
      // A name here the release does not use is a directory no make target
      // ever writes, and the hook would quietly download instead.
      final workflow = File(
        '.github/workflows/build-$_packageName.yml',
      ).readAsStringSync();
      for (final (os, arch, sdk) in [
        (OS.android, Architecture.arm64, null),
        (OS.android, Architecture.arm, null),
        (OS.android, Architecture.x64, null),
        (OS.iOS, Architecture.arm64, IOSSdk.iPhoneOS),
        (OS.iOS, Architecture.arm64, IOSSdk.iPhoneSimulator),
        (OS.iOS, Architecture.x64, IOSSdk.iPhoneSimulator),
        (OS.macOS, Architecture.x64, null),
        (OS.linux, Architecture.arm64, null),
        (OS.linux, Architecture.x64, null),
        (OS.windows, Architecture.x64, null),
      ]) {
        final triple = directoryFor(os, arch, iosSdk: sdk)!.split('/')[2];
        expect(workflow, contains(triple), reason: '$os $arch $sdk');
      }
    });

    test('a target with no release has no directory', () {
      expect(directoryFor(OS.windows, Architecture.arm64), isNull);
      expect(directoryFor(OS.android, Architecture.riscv64), isNull);
    });
  });

  group('local build crate stamp', () {
    // The hook prefers a local build over the released one, so the stamp is
    // the only thing standing between a developer and a silently stale
    // library or module. `rustContentHash` does not cover it: that value
    // hashes only the bridged functions' names, which a patch release leaves
    // unchanged while the vendored native code moves underneath them.
    test('accepts a build stamped with the same crate version', () {
      expect(
        build_hook.localBuildMatchesCrate(stamped: '1.5.0', version: '1.5.0'),
        isTrue,
      );
    });

    test('rejects a build stamped with another crate version', () {
      expect(
        build_hook.localBuildMatchesCrate(stamped: '1.4.0', version: '1.5.0'),
        isFalse,
      );
    });

    test(
      'rejects an UNSTAMPED build, which is every one built before this',
      () {
        // The case that motivated the check: a build directory that predates
        // its stamp carries no version at all and used to be used regardless.
        expect(
          build_hook.localBuildMatchesCrate(stamped: null, version: '1.5.0'),
          isFalse,
        );
      },
    );

    test('tolerates the trailing newline the make targets actually write', () {
      // `make build` and `make build-web` stamp with `grep | sed > file`, which
      // terminates the line. A check that compared raw contents would reject
      // every real build.
      expect(
        build_hook.localBuildMatchesCrate(stamped: '1.5.0\n', version: '1.5.0'),
        isTrue,
      );
    });

    test('readLocalBuildStamp returns null when the stamp is absent', () {
      final dir = Directory.systemTemp.createTempSync('build_stamp_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      expect(build_hook.readLocalBuildStamp(dir), isNull);
    });

    test('readLocalBuildStamp reads and trims the stamp', () {
      final dir = Directory.systemTemp.createTempSync('build_stamp_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      File(
        '${dir.path}/${build_hook.localBuildStampName}',
      ).writeAsStringSync('1.5.0\n');
      expect(build_hook.readLocalBuildStamp(dir), equals('1.5.0'));
    });
  });

  group('local build lock copy', () {
    // An upstream update moves rust/Cargo.lock under an unchanged crate
    // version, so the version stamp alone accepts a build made before it.
    const lock =
        '# This file is automatically @generated by Cargo.\n'
        'version = 4\n';

    test('accepts a build made from the lock file the tree has now', () {
      expect(
        build_hook.localBuildMatchesLock(built: lock, current: lock),
        isTrue,
      );
    });

    test('rejects a build made from another lock file', () {
      expect(
        build_hook.localBuildMatchesLock(
          built: lock,
          current: '$lock[[package]]\nname = "moved"\n',
        ),
        isFalse,
      );
    });

    test(
      'rejects a build without the copy, which is every one made before it',
      () {
        expect(
          build_hook.localBuildMatchesLock(built: null, current: lock),
          isFalse,
        );
      },
    );

    test('rejects a build when the tree has no lock file at all', () {
      expect(
        build_hook.localBuildMatchesLock(built: lock, current: null),
        isFalse,
      );
    });

    test('compares exactly: a trailing newline is a difference', () {
      // `make build` copies the file with cp, so the copy is byte-identical
      // to what it was made from; nothing here should need normalizing.
      expect(
        build_hook.localBuildMatchesLock(built: lock, current: '$lock\n'),
        isFalse,
      );
    });

    test(
      'readIfPresent returns null for a missing file and the text otherwise',
      () {
        final dir = Directory.systemTemp.createTempSync('build_lock_test');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = File('${dir.path}/${build_hook.localBuildLockName}');
        expect(build_hook.readIfPresent(file), isNull);
        file.writeAsStringSync(lock);
        expect(build_hook.readIfPresent(file), equals(lock));
      },
    );
  });

  group('downloads', () {
    test('pause a minute in all before the build gives up', () {
      const delays = build_hook.downloadRetryDelays;
      expect(delays, hasLength(5));
      for (var i = 1; i < delays.length; i++) {
        expect(delays[i], greaterThanOrEqualTo(delays[i - 1]));
      }
      expect(
        delays.fold(Duration.zero, (a, b) => a + b),
        equals(const Duration(minutes: 1)),
      );
    });

    test('cannot skip the checksum', () {
      // Hook runners give a hook only a fixed list of environment variables,
      // so the OPENMLS_ALLOW_UNVERIFIED_DOWNLOAD this hook used to read never
      // reached it, on any SDK. Nothing that reads one is to come back.
      final source = File('hook/build.dart').readAsStringSync();
      expect(source, isNot(contains('ALLOW_UNVERIFIED')));
      expect(source, isNot(contains('Platform.environment')));
    });

    // Against a server on this machine that answers with [statuses] in turn,
    // the last of them from then on, and with [body] when the status is 200.
    final noPauses = List.filled(5, Duration.zero);
    HttpServer? server;
    late String base;
    late int requests;
    late Directory dir;

    Future<void> serve(List<int> statuses, [String body = '']) async {
      requests = 0;
      final s = server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = 'http://${s.address.address}:${s.port}';
      s.listen((request) async {
        final status =
            statuses[requests < statuses.length
                ? requests
                : statuses.length - 1];
        requests++;
        request.response
          ..statusCode = status
          ..write(status == 200 ? body : '');
        await request.response.close();
      });
    }

    setUp(() => dir = Directory.systemTemp.createTempSync('hook_download'));
    tearDown(() async {
      await server?.close(force: true);
      server = null;
      dir.deleteSync(recursive: true);
    });

    Matcher failsWith(String text) => throwsA(
      isA<build_hook.HookException>().having(
        (e) => e.message,
        'message',
        contains(text),
      ),
    );

    test('are tried again after a 5xx, and succeed', () async {
      await serve([503, 502, 200], 'library');
      final file = File('${dir.path}/archive');
      await build_hook.downloadWithRetry(
        '$base/archive',
        file,
        delays: noPauses,
      );
      expect(file.readAsStringSync(), equals('library'));
      expect(requests, equals(3));
    });

    test('stop at a 404', () async {
      await serve([404]);
      await expectLater(
        build_hook.downloadWithRetry(
          '$base/archive',
          File('${dir.path}/archive'),
          delays: noPauses,
        ),
        failsWith('HTTP 404'),
      );
      expect(requests, equals(1));
    });

    test('give up after the last try, and say how many', () async {
      await serve([503]);
      await expectLater(
        build_hook.downloadWithRetry(
          '$base/archive',
          File('${dir.path}/archive'),
          delays: noPauses,
        ),
        failsWith('after 6 attempts'),
      );
      expect(requests, equals(6));
    });

    test('do not try again a file they cannot write', () async {
      await serve([200], 'library');
      await expectLater(
        build_hook.downloadWithRetry(
          '$base/archive',
          File('${dir.path}/missing/archive'),
          delays: noPauses,
        ),
        failsWith('Could not write'),
      );
      expect(requests, equals(1));
    });

    group('from a server that stops answering', () {
      // Each connection the server took, done once the hook has closed it.
      late List<Future<void>> closed;

      // A server that answers each connection with the headers of [status]
      // and part of a body, or with nothing at all, and never closes it.
      Future<void> serveStalling(String? status) async {
        requests = 0;
        closed = [];
        final sockets = <Socket>[];
        final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() {
          for (final socket in sockets) {
            socket.destroy();
          }
          return s.close();
        });
        base = 'http://${s.address.address}:${s.port}';
        s.listen((socket) {
          requests++;
          sockets.add(socket);
          if (status != null) {
            socket.write(
              'HTTP/1.1 $status\r\nContent-Length: 1000\r\n\r\npart of it',
            );
          }
          closed.add(socket.drain<void>().catchError((Object _) {}));
        });
      }

      // Three attempts, and every connection closed by the time the hook
      // gives up. One left open to a server that never answered kept the
      // process of a build that had given up alive: still there 36 seconds
      // on, when it was stopped.
      Future<void> expectEveryAttemptClosed() async {
        expect(requests, equals(3));
        await Future.wait(closed).timeout(const Duration(seconds: 5));
      }

      const stall = Duration(milliseconds: 200);
      const answers = {
        'before its answer': null,
        'halfway through the file': '200 OK',
        'halfway through a 503': '503 Service Unavailable',
      };
      for (final when in answers.keys) {
        test('$when: the library is tried again, then given up', () async {
          await serveStalling(answers[when]);
          await expectLater(
            build_hook.downloadWithRetry(
              '$base/archive',
              File('${dir.path}/archive'),
              delays: [Duration.zero, Duration.zero],
              stall: stall,
            ),
            failsWith('after 3 attempts'),
          );
          await expectEveryAttemptClosed();
        });

        // The first request of every build, so the first to meet a stall.
        test('$when: the checksums are tried again, then given up', () async {
          await serveStalling(answers[when]);
          await expectLater(
            build_hook.resolveExpectedChecksum(
              base,
              '8.0.0',
              'crate-8.0.0-macos-arm64.tar.gz',
              delays: [Duration.zero, Duration.zero],
              stall: stall,
            ),
            failsWith('Refusing to use an unverified native library'),
          );
          await expectEveryAttemptClosed();
        });
      }

      test('wait a minute for each answer and each piece of the file', () {
        expect(build_hook.downloadStallTimeout, const Duration(minutes: 1));
      });
    });

    group('a certificate this machine does not trust', () {
      test('is not tried again', () async {
        // A server with a certificate of its own making, as a proxy would
        // show: the real exception, not one made up to match the check.
        final certificate = await _selfSignedCertificate(dir);
        if (certificate == null) {
          markTestSkipped('openssl is not on this machine');
          return;
        }
        final context = SecurityContext()
          ..useCertificateChain(certificate.chain)
          ..usePrivateKey(certificate.key);
        final s = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          context,
        );
        addTearDown(() => s.close(force: true));
        s.listen((request) => request.response.close());

        // A retry would first wait out the half minute.
        final clock = Stopwatch()..start();
        await expectLater(
          build_hook.downloadWithRetry(
            'https://localhost:${s.port}/archive',
            File('${dir.path}/archive'),
            delays: const [Duration(seconds: 30)],
          ),
          failsWith('is not one this machine trusts'),
        );
        expect(clock.elapsed, lessThan(const Duration(seconds: 20)));
      });

      test('is told apart from a handshake the network broke off', () {
        expect(
          build_hook.isCertificateFailure(
            const HandshakeException(
              'Handshake error in client',
              OSError(
                'CERTIFICATE_VERIFY_FAILED: application verification '
                'failure(handshake.cc:298)',
              ),
            ),
          ),
          isTrue,
        );
        expect(
          build_hook.isCertificateFailure(
            const HandshakeException('Connection terminated during handshake'),
          ),
          isFalse,
        );
        expect(
          build_hook.isCertificateFailure(
            const SocketException('Failed host lookup: github.com'),
          ),
          isFalse,
        );
      });
    });

    group('checksum', () {
      const hash =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

      Future<String> resolve() => build_hook.resolveExpectedChecksum(
        base,
        '8.0.0',
        'crate-8.0.0-macos-arm64.tar.gz',
        delays: noPauses,
      );

      test('is the one the file gives the archive', () async {
        await serve([200], '$hash  crate-8.0.0-macos-arm64.tar.gz\n');
        expect(await resolve(), equals(hash));
      });

      test('refuses an archive the file has no entry for', () async {
        await serve([200], '$hash  crate-8.0.0-linux-x64.tar.gz\n');
        await expectLater(resolve(), failsWith('has no entry'));
      });

      test('refuses a page that is not a checksums file', () async {
        await serve([200], '<html><body>Sign in to continue</body></html>');
        await expectLater(resolve(), failsWith('not a checksums file'));
        expect(requests, equals(1));
      });

      test('refuses to go on when the file cannot be had', () async {
        await serve([503]);
        await expectLater(
          resolve(),
          failsWith('Refusing to use an unverified native library'),
        );
        expect(requests, equals(6));
      });
    });
  });

  group('the web build', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('hook_web'));
    tearDown(() => dir.deleteSync(recursive: true));

    group('reads web_app_root', () {
      // What hooks before 2.2.0 do with the value: resolve it as a URI
      // reference against the pubspec.yaml it came from.
      Uri? Function() against(String base, Object? raw) =>
          () => raw is String ? Uri.parse(base).resolve(raw) : null;
      const posix = 'file:///home/u/ws/pubspec.yaml';
      const windows = 'file:///C:/ws/pubspec.yaml';
      Uri? read(Object? raw, {String base = posix, bool onWindows = false}) =>
          build_hook.webAppRootFromDefine(
            raw: raw,
            resolve: against(base, raw),
            windows: onWindows,
          );
      Matcher refused(String why) => throwsA(
        isA<build_hook.HookException>().having(
          (e) => e.message,
          'message',
          allOf(contains(build_hook.webAppRootKey), contains(why)),
        ),
      );

      test('as nothing when it is not set', () {
        expect(read(null), isNull);
      });

      test("under the name the README and init()'s error give it", () {
        expect(build_hook.webAppRootKey, 'web_app_root');
      });

      test('as a directory, whether or not it ends in a slash', () {
        // Without the slash, web/pkg/ resolved beside the app: apps/web/pkg/.
        for (final raw in ['apps/a', 'apps/a/']) {
          expect(
            read(raw).toString(),
            'file:///home/u/ws/apps/a/',
            reason: raw,
          );
          expect(
            read(raw)!.resolve('web/pkg/').toString(),
            'file:///home/u/ws/apps/a/web/pkg/',
            reason: raw,
          );
        }
        expect(read('.').toString(), 'file:///home/u/ws/');
        expect(read('../x').toString(), 'file:///home/u/x/');
        expect(read('/abs/a').toString(), 'file:///abs/a/');
      });

      test('with spaces and letters outside ASCII as they are', () {
        expect(
          read('apps/my app')!.toFilePath(windows: false),
          '/home/u/ws/apps/my app/',
        );
        expect(
          read('apps/приложение')!.toFilePath(windows: false),
          '/home/u/ws/apps/приложение/',
        );
      });

      test('refusing what a URI reading would cut short or decode', () {
        // Read as a URI, apps/a#old is apps/a and apps/a?x=1 is apps/a: a
        // directory that may well exist, and not the one meant.
        for (final raw in ['apps/a#old', 'apps/a?x=1', 'apps/a%20b', '100%']) {
          expect(() => read(raw), refused('not accepted'), reason: raw);
        }
      });

      test('refusing a value that is not a path', () {
        for (final raw in [
          '',
          '  ',
          42,
          true,
          ['apps/a'],
        ]) {
          expect(() => read(raw), refused('must be the path'), reason: '$raw');
        }
      });

      test('reading a Windows drive letter itself', () {
        // hooks before 2.2.0 took the drive letter for a URI scheme:
        // C:\ws\apps\a came back as c:/ws/apps/a.
        for (final raw in [r'C:\ws\apps\a', 'C:/ws/apps/a', r'c:\ws\apps\a\']) {
          expect(
            read(
              raw,
              base: windows,
              onWindows: true,
            )!.toFilePath(windows: true),
            endsWith(r'ws\apps\a\'),
            reason: raw,
          );
        }
        expect(
          read(r'apps\a', base: windows, onWindows: true).toString(),
          'file:///C:/ws/apps/a/',
        );
      });

      test('refusing a drive letter anywhere else', () {
        expect(
          () => read(r'C:\ws\apps\a'),
          refused('as a path on this machine'),
        );
      });

      test('reading a network share on Windows only', () {
        // A file URI with a host: a UNC path on Windows, nothing elsewhere,
        // where File.fromUri would throw rather than the hook explain.
        expect(
          read(r'\\server\share\a', base: windows, onWindows: true).toString(),
          'file://server/share/a/',
        );
        expect(
          () => read('//server/share/a'),
          refused('as a path on this machine'),
        );
      });

      test('refusing what the hooks package cannot read', () {
        expect(
          () => build_hook.webAppRootFromDefine(
            raw: 'apps/a',
            resolve: () => throw const FormatException('bad'),
            windows: false,
          ),
          refused('as a path on this machine'),
        );
      });
    });

    group('the app', () {
      Directory app(String path, {bool pubspec = true, bool web = true}) {
        final d = Directory('${dir.path}/$path')..createSync(recursive: true);
        if (pubspec) {
          File('${d.path}/pubspec.yaml').writeAsStringSync('name: x\n');
        }
        if (web) Directory('${d.path}/web').createSync();
        return d;
      }

      test('is the one web_app_root names, without a search', () {
        final named = app('named');
        app('found');
        expect(
          build_hook.chooseWebAppRoot(
            defined: named.uri,
            search: () => fail('searched with web_app_root set'),
          ),
          named.uri,
        );
      });

      test('is what the search finds when nothing is named', () {
        final found = app('found');
        expect(
          build_hook.chooseWebAppRoot(defined: null, search: () => found.uri),
          found.uri,
        );
      });

      test('named must be a Flutter app with web support', () {
        for (final (path, pubspec, web, missing) in [
          ('no-web', true, false, 'no web/'),
          ('no-pubspec', false, true, 'no pubspec.yaml'),
        ]) {
          final named = app(path, pubspec: pubspec, web: web);
          expect(
            () => build_hook.chooseWebAppRoot(
              defined: named.uri,
              search: () => fail('searched'),
            ),
            throwsA(
              isA<build_hook.HookException>().having(
                (e) => e.message,
                'message',
                contains(missing),
              ),
            ),
            reason: path,
          );
          expect(Directory('${named.path}/web/pkg').existsSync(), isFalse);
        }
      });
    });

    group('finds the project root', () {
      test('as the nearest directory with .dart_tool/package_config.json', () {
        File(
          '${dir.path}/outer/.dart_tool/package_config.json',
        ).createSync(recursive: true);
        File(
          '${dir.path}/outer/ws/.dart_tool/package_config.json',
        ).createSync(recursive: true);
        final shared = Directory(
          '${dir.path}/outer/ws/.dart_tool/hooks_runner/shared/x/build',
        )..createSync(recursive: true);
        expect(
          build_hook.findProjectRoot(shared.uri),
          Directory('${dir.path}/outer/ws').uri,
        );
      });

      test('as none when no directory above has one', () {
        // Only where nothing above the temporary directory is a project root.
        final above = build_hook.findProjectRoot(dir.uri);
        if (above != null) {
          markTestSkipped('$above, above the temporary directory, is one');
          return;
        }
        final shared = Directory('${dir.path}/a/b')
          ..createSync(recursive: true);
        expect(build_hook.findProjectRoot(shared.uri), isNull);
      });

      test('and depends on its pubspec.yaml while there is one', () {
        // So that a build which found no app runs again once the app names
        // the package there.
        final root = Directory('${dir.path}/ws')..createSync();
        expect(build_hook.appRootNotFoundDependencies(root.uri), isEmpty);
        File('${root.path}/pubspec.yaml').writeAsStringSync('name: x\n');
        expect(build_hook.appRootNotFoundDependencies(root.uri), [
          root.uri.resolve('pubspec.yaml'),
        ]);
        expect(build_hook.appRootNotFoundDependencies(null), isEmpty);
      });

      test('and names its pubspec.yaml where the app is to be named', () {
        final root = Directory('${dir.path}/ws')..createSync();
        final message = build_hook.appRootNotFoundMessage(root.uri);
        expect(
          message,
          contains(File.fromUri(root.uri.resolve('pubspec.yaml')).path),
        );
        expect(message, contains('${build_hook.webAppRootKey}:'));
        expect(message, contains('One app per workspace'));
      });
    });

    group('searches for the app', () {
      const package = 'openmls';
      // A directory with a pubspec.yaml naming [deps], a web/ unless [web] is
      // false, and the .dart_tool/package_config.json of a project root if
      // [root].
      Directory project(
        String path, {
        List<String> deps = const [],
        bool web = true,
        bool root = false,
      }) {
        final d = Directory('${dir.path}/$path')..createSync(recursive: true);
        final names = deps.map((n) => '  $n: any\n').join();
        File(
          '${d.path}/pubspec.yaml',
        ).writeAsStringSync('name: x\ndependencies:\n$names');
        if (web) Directory('${d.path}/web').createSync();
        if (root) {
          File(
            '${d.path}/.dart_tool/package_config.json',
          ).createSync(recursive: true);
        }
        return d;
      }

      Uri shared(Directory root) => (Directory(
        '${root.path}/.dart_tool/hooks_runner/shared/$package/build',
      )..createSync(recursive: true)).uri;

      test('and finds the project being built when it names the package', () {
        final app = project('app', deps: [package], root: true);
        expect(build_hook.findAppRoot(shared(app)), app.uri);
      });

      test('and stops at the project root, never looking above it', () {
        // Measured: an app with the package only through another one, inside
        // an app that names it, had the outer app's web/pkg/ laid out.
        project('outer', deps: [package]);
        final app = project('outer/nested/app', deps: ['mid'], root: true);
        expect(build_hook.findAppRoot(shared(app)), isNull);
      });

      test('and finds nothing in a workspace whose root is no web app', () {
        final ws = project('ws', web: false, root: true);
        project('ws/apps/a', deps: [package]);
        expect(build_hook.findAppRoot(shared(ws)), isNull);
      });

      test('and finds nothing where no project root can be recognised', () {
        // Only where nothing above the temporary directory is a project root.
        final above = build_hook.findProjectRoot(dir.uri);
        if (above != null) {
          markTestSkipped('$above, above the temporary directory, is one');
          return;
        }
        final outer = project('outer', deps: [package]);
        final build = Directory('${outer.path}/somewhere/build')
          ..createSync(recursive: true);
        expect(build_hook.findAppRoot(build.uri), isNull);
      });
    });

    group('depends on a local build', () {
      Uri local(String name) => dir.uri.resolve('rust/target/wasm32/$name');
      void make(String name) =>
          File.fromUri(local(name)).createSync(recursive: true);

      test('not at all when there is none', () {
        // A consumer's package, from pub.dev, has no rust/target/: a missing
        // file declared made every web build of the app run the hook again.
        expect(build_hook.existingLocalWasmBuildFiles(dir.uri), isEmpty);
      });

      test('only on the files that are there', () {
        make(build_hook.localBuildStampName);
        expect(build_hook.existingLocalWasmBuildFiles(dir.uri), [
          local(build_hook.localBuildStampName),
        ]);
        make(build_hook.localBuildLockName);
        expect(build_hook.existingLocalWasmBuildFiles(dir.uri), [
          local(build_hook.localBuildStampName),
          local(build_hook.localBuildLockName),
        ]);
      });
    });

    group('download cache', () {
      const files = ['module.js', 'module_bg.wasm'];
      HttpServer? server;
      late String url;
      late String checksum;
      late int requests;

      File cached(String name) => File('${dir.path}/cache/$name');

      Future<void> provision({Future<String> Function()? expected}) =>
          build_hook.provisionWasmCache(
            cacheDir: Directory('${dir.path}/cache/').uri,
            url: url,
            archiveFileName: 'module.tar.gz',
            expectedChecksum: expected ?? () async => checksum,
            files: files,
          );

      // A release's archive of [files], served from this machine.
      setUp(() async {
        final source = Directory('${dir.path}/source')..createSync();
        File('${source.path}/module.js').writeAsStringSync('loader');
        File('${source.path}/module_bg.wasm').writeAsStringSync('the module');
        final archive = File('${dir.path}/module.tar.gz');
        final tar = await Process.run('tar', [
          '-czf',
          archive.path,
          '-C',
          source.path,
          ...files,
        ]);
        expect(tar.exitCode, equals(0), reason: '${tar.stderr}');
        final bytes = archive.readAsBytesSync();
        checksum = sha256.convert(bytes).toString();

        requests = 0;
        final s = server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        url = 'http://${s.address.address}:${s.port}/module.tar.gz';
        s.listen((request) async {
          requests++;
          request.response.add(bytes);
          await request.response.close();
        });
      });
      tearDown(() async {
        await server?.close(force: true);
        server = null;
      });

      test('replaces what an interrupted extraction left', () async {
        // Every file there, the module cut short, and no completeness marker:
        // only the files that were missing used to be downloaded, so this one
        // went to web/pkg/ under the version's marker and stayed.
        cached('module.js')
          ..createSync(recursive: true)
          ..writeAsStringSync('loader');
        cached('module_bg.wasm').writeAsStringSync('the mod');

        await provision();

        expect(cached('module_bg.wasm').readAsStringSync(), 'the module');
        expect(requests, equals(1));
      });

      test('reuses a complete one, without asking for a checksum', () async {
        await provision();
        await provision(expected: () => fail('asked for a checksum'));
        expect(requests, equals(1));
      });

      test('loses its completeness marker before a new download', () async {
        // A complete entry that lost a file is downloaded again. Should that
        // be cut off, the marker it had must not vouch for what is left.
        await provision();
        final marker = File('${dir.path}/cache/.download-complete');
        expect(marker.existsSync(), isTrue);
        cached('module_bg.wasm').deleteSync();
        await server?.close(force: true);
        final s = server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        url = 'http://${s.address.address}:${s.port}/module.tar.gz';
        s.listen((request) async {
          request.response.statusCode = 404;
          await request.response.close();
        });

        await expectLater(
          provision(),
          throwsA(isA<build_hook.HookException>()),
        );
        expect(marker.existsSync(), isFalse);
      });

      group('web/pkg/', () {
        late Directory pkg;
        File marker() => File('${pkg.path}/.wasm-version');

        setUp(() async {
          await provision();
          pkg = Directory('${dir.path}/app/web/pkg')
            ..createSync(recursive: true);
        });

        test('gets the files, then a marker naming their source', () async {
          await build_hook.refreshWebPkg(
            Directory('${dir.path}/cache/').uri,
            pkg,
            '2.0.0',
            files: files,
          );
          expect(
            File('${pkg.path}/module_bg.wasm').readAsStringSync(),
            'the module',
          );
          expect(marker().readAsStringSync(), '2.0.0\n');
        });

        test('loses its old marker before a file is replaced', () async {
          // The marker of the version this build provisions is what lets the
          // next one skip it. Left in place through a copy that fails, it
          // would vouch for whatever the copy left.
          marker().writeAsStringSync('2.0.0\n');
          // A file the copy cannot write over.
          Directory('${pkg.path}/module_bg.wasm').createSync();
          await expectLater(
            build_hook.refreshWebPkg(
              Directory('${dir.path}/cache/').uri,
              pkg,
              '2.0.0',
              files: files,
            ),
            throwsA(isA<FileSystemException>()),
          );
          expect(marker().existsSync(), isFalse);
        });

        Future<void> refresh({File? derivedFrom}) => build_hook.refreshWebPkg(
          Directory('${dir.path}/cache/').uri,
          pkg,
          '2.0.0',
          files: files,
          derivedFrom: derivedFrom,
        );
        File copied(String name) => File('${pkg.path}/$name');
        // A time no write of these tests can leave on a file.
        final longAgo = DateTime(2001);

        test('is left untouched when it holds all of it already', () async {
          // hooks_runner takes a dependency written while the hook ran for
          // one that changed under it, and holds the hook's result for stale.
          // The marker is such a dependency, and a local build was laid out
          // on every run of the hook, so one run reported that way led to
          // the next.
          await refresh();
          final all = [marker(), ...files.map(copied)];
          for (final file in all) {
            file.setLastModifiedSync(longAgo);
          }

          await refresh();

          for (final file in all) {
            expect(file.lastModifiedSync(), longAgo, reason: file.path);
          }
        });

        test('is laid out again when a file differs', () async {
          // A local build's marker is the same sentinel after every rebuild,
          // so it cannot say the copy is the build that is there now, and
          // neither can a length: this one is the same.
          await refresh();
          copied('module_bg.wasm').writeAsStringSync('THE MODULE');

          await refresh();

          expect(copied('module_bg.wasm').readAsStringSync(), 'the module');
          expect(marker().readAsStringSync(), '2.0.0\n');
        });

        test('is laid out again when a file is gone', () async {
          await refresh();
          copied('module.js').deleteSync();

          await refresh();

          expect(copied('module.js').readAsStringSync(), 'loader');
        });

        test('gets a marker as old as its source', () async {
          // A file the hook has just written is newer than the moment
          // hooks_runner started the hook, which is all it takes to be
          // reported as modified during the build.
          final manifest = File('${dir.path}/Cargo.toml')
            ..writeAsStringSync('version = "2.0.0"\n')
            ..setLastModifiedSync(longAgo);

          await refresh(derivedFrom: manifest);

          expect(marker().readAsStringSync(), '2.0.0\n');
          expect(marker().lastModifiedSync(), longAgo);
        });
      });

      test('fails when the archive lacks a file', () async {
        await expectLater(
          build_hook.provisionWasmCache(
            cacheDir: Directory('${dir.path}/cache/').uri,
            url: url,
            archiveFileName: 'module.tar.gz',
            expectedChecksum: () async => checksum,
            files: [...files, 'module.d.ts'],
          ),
          throwsA(
            isA<build_hook.HookException>().having(
              (e) => e.message,
              'message',
              contains('Failed to download WASM file: module.d.ts'),
            ),
          ),
        );
      });
    });
  });
}

/// A certificate for `localhost` that nothing trusts, made in [dir] with
/// openssl; null where there is no openssl.
Future<({String chain, String key})?> _selfSignedCertificate(
  Directory dir,
) async {
  final chain = '${dir.path}/cert.pem';
  final key = '${dir.path}/key.pem';
  try {
    final made = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      key,
      '-out',
      chain,
      '-days',
      '1',
      '-subj',
      '/CN=localhost',
    ]);
    if (made.exitCode != 0) return null;
  } on ProcessException {
    return null;
  }
  return (chain: chain, key: key);
}
