// Calls of Openmls.init() while another one is still running, as two widgets make
// them that both call it when they are built. It needs an isolate in which nothing
// has initialized the library yet, so it has a file of its own.
library;

import 'dart:async';
import 'dart:io';

import 'package:openmls/openmls.dart';
import 'package:openmls/src/rust/frb_generated.dart';
import 'package:test/test.dart';

/// Stands in for the bindings, which nothing here calls.
class _NoApi implements RustLibApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  // Short names for both, so that the lines below are as long in every project.
  const init = Openmls.init;
  bool initialized() => Openmls.isInitialized;
  final missing = '${Directory.systemTemp.path}/no-such-dir/no-such-library';

  // These come first: once a call has succeeded, none can fail in this isolate.
  Future<void> bothFail(String? libraryPath, Matcher error) async {
    expect(initialized(), isFalse, reason: 'another test was first');

    final first = init(libraryPath: libraryPath);
    // In another error zone, as when `main` calls init() and runs the app in
    // `runZonedGuarded`: an error of the first call would never arrive there.
    final second = Completer<Object?>();
    final uncaught = <Object>[];
    runZonedGuarded(() {
      final call = init(libraryPath: libraryPath);
      unawaited(call.then((_) => second.complete(), onError: second.complete));
    }, (error, _) => uncaught.add(error));

    await expectLater(first, throwsA(error));
    expect(await second.future, error);
    expect(uncaught, isEmpty);
    expect(initialized(), isFalse);
  }

  test('two calls at once that do not find the library both say so', () async {
    await bothFail(missing, isArgumentError);
  });

  test('two calls at once that cannot set it up both say so', () async {
    // flutter_rust_bridge refuses to be initialized once more.
    RustLib.initMock(api: _NoApi());
    addTearDown(RustLib.dispose);
    await bothFail(null, isStateError);
  });

  test('a call that fails does not take the others with it', () async {
    expect(initialized(), isFalse);

    await Future.wait([
      expectLater(init(libraryPath: missing), throwsArgumentError),
      init(),
      init(),
    ]);

    expect(initialized(), isTrue);
  });
}
