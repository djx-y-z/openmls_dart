// Calls of Openmls.init() while another one is still running, as two widgets make
// them that both call it when they are built. It needs an isolate in which nothing
// has initialized the library yet, so it has a file of its own. On the web,
// example/integration_test/openmls_test.dart initializes in this way.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

void main() {
  final missing = '${Directory.systemTemp.path}/no-such-dir/no-such-library';

  // The first test: the library is not initialized before the second one.
  test('of two calls at once that fail, each gets its own error', () async {
    expect(Openmls.isInitialized, isFalse, reason: 'another test was first');

    final first = Openmls.init(libraryPath: missing);
    // In another error zone, as when `main` calls init() and runs the app in
    // `runZonedGuarded`: an error of the first call would never arrive there.
    final second = Completer<Object?>();
    final uncaught = <Object>[];
    runZonedGuarded(() {
      final call = Openmls.init(libraryPath: missing);
      unawaited(call.then((_) => second.complete(), onError: second.complete));
    }, (error, _) => uncaught.add(error));

    await expectLater(first, throwsArgumentError);
    expect(await second.future, isArgumentError);
    expect(uncaught, isEmpty);
    expect(Openmls.isInitialized, isFalse);
  });

  test('a call that fails does not take the others with it', () async {
    expect(Openmls.isInitialized, isFalse);

    await Future.wait([
      expectLater(Openmls.init(libraryPath: missing), throwsArgumentError),
      Openmls.init(),
      Openmls.init(),
    ]);

    expect(Openmls.isInitialized, isTrue);
    final identity = utf8.encode('alice');
    expect(MlsCredential.basic(identity: identity).identity(), identity);
  });
}
