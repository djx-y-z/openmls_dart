import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_test/flutter_test.dart';
import 'package:openmls/openmls.dart';

import '../support/harness.dart';
import '../support/party.dart';
import '../support/web_module.dart';

/// Which page frees an object of Rust's: `lib/src/platform/rust_api_web.dart`.
void webModuleCapabilities() {
  if (!kIsWeb) return;
  group('the WASM module', () {
    capability('frees nothing for a page that is gone', () async {
      // Chrome runs the finalizers of a page after another one has taken its place,
      // and they find the new page's module. A real function would now read outside
      // of the module's memory, and throw.
      final functions = freeingFunctions();
      expect(functions, hasLength(3), reason: 'one for each type');
      for (final function in functions) {
        callByName(function, 0);
      }
    });

    capability('frees what its own page disposes of', () async {
      const size = 1 << 20;
      const count = 64;
      void use() {
        final credential = MlsCredential.basic(identity: Uint8List(size));
        expect(credential.identity(), hasLength(size));
        credential.dispose();
      }

      use();
      final before = (await moduleMemory()).length;
      for (var i = 0; i < count; i++) {
        use();
      }
      final grown = (await moduleMemory()).length - before;
      expect(grown, lessThan(count * size ~/ 4));

      // An engine is too small to see, but one without a function would throw.
      final engine = await MlsEngine.create(
        dbPath: ':memory:',
        encryptionKey: freshKey(),
      );
      engine.dispose();
    });

    capability('wipes the private key of a pair it disposes of', () async {
      final keys = MlsSignatureKeyPair.generate(ciphersuite: defaultSuite);
      final secret = keys.privateKey();
      // Not its beginning: the allocator can write over that when it frees the key.
      final end = Uint8List.sublistView(secret, secret.length - 8);
      // The buffers it has come through keep theirs: SECURITY.md, limitation 10.
      final before = _copiesOf(end, await moduleMemory());
      keys.dispose();
      expect(_copiesOf(end, await moduleMemory()), lessThan(before));
    });
  });
}

/// How many times [memory] holds [bytes].
int _copiesOf(Uint8List bytes, Uint8List memory) {
  var copies = 0;
  final last = memory.length - bytes.length;
  for (var at = 0; at <= last; at++) {
    var same = 0;
    while (same < bytes.length && memory[at + same] == bytes[same]) {
      same++;
    }
    if (same == bytes.length) copies++;
  }
  return copies;
}
