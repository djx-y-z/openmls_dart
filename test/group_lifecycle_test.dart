import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

void main() {
  late MlsEngine alice;
  late MlsEngine bob;
  late TestIdentity aliceId;
  late TestIdentity bobId;

  setUpAll(() async {
    await Openmls.init();
  });

  setUp(() async {
    alice = await createTestEngine();
    bob = await createTestEngine();
    aliceId = TestIdentity.create('alice');
    bobId = TestIdentity.create('bob');
  });

  group('group lifecycle', () {
    test('creates a group', () async {
      final result = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      expect(result.groupId, isNotEmpty);
    });

    test('creates group with specific group ID', () async {
      final customId = Uint8List.fromList(utf8.encode('my-group'));
      final result = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
        groupId: customId,
      );
      expect(result.groupId, equals(customId));
    });

    test('creates group with builder', () async {
      final result = await alice.createGroupWithBuilder(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      expect(result.groupId, isNotEmpty);
    });
  });

  group('welcome inspection', () {
    test('inspect welcome before joining', () async {
      // Alice creates group
      final groupResult = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );

      // Bob creates key package
      final bobKp = await bob.createKeyPackage(
        ciphersuite: ciphersuite,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
      );

      // Alice adds Bob
      final addResult = await alice.addMembers(
        groupIdBytes: groupResult.groupId,
        signerBytes: aliceId.signerBytes,
        keyPackagesBytes: [bobKp.keyPackageBytes],
      );
      await alice.mergePendingCommit(groupIdBytes: groupResult.groupId);

      // Inspect welcome without joining
      final info = await bob.inspectWelcome(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
      );
      expect(info.groupId, equals(groupResult.groupId));
      expect(info.ciphersuite, equals(ciphersuite));
      expect(info.epoch, equals(BigInt.from(1)));
    });

    test('export a secret from a welcome without joining', () async {
      final groupResult = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      final bobKp = await bob.createKeyPackage(
        ciphersuite: ciphersuite,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
      );
      final addResult = await alice.addMembers(
        groupIdBytes: groupResult.groupId,
        signerBytes: aliceId.signerBytes,
        keyPackagesBytes: [bobKp.keyPackageBytes],
      );
      await alice.mergePendingCommit(groupIdBytes: groupResult.groupId);

      final secret = await bob.exportWelcomeSecret(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        label: 'welcome-handshake',
        context: utf8.encode('ctx'),
        keyLength: 32,
      );
      expect(secret, hasLength(32));
      expect(secret.any((b) => b != 0), isTrue);

      // Same label and context, different length: a different derivation, so
      // the shorter one must not simply be a prefix of the longer.
      final shorter = await bob.exportWelcomeSecret(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        label: 'welcome-handshake',
        context: utf8.encode('ctx'),
        keyLength: 16,
      );
      expect(shorter, hasLength(16));
      expect(shorter, isNot(equals(secret.sublist(0, 16))));
    });

    test('the welcome secret equals the joined group secret', () async {
      final groupResult = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      final bobKp = await bob.createKeyPackage(
        ciphersuite: ciphersuite,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
      );
      final addResult = await alice.addMembers(
        groupIdBytes: groupResult.groupId,
        signerBytes: aliceId.signerBytes,
        keyPackagesBytes: [bobKp.keyPackageBytes],
      );
      await alice.mergePendingCommit(groupIdBytes: groupResult.groupId);

      final fromWelcome = await bob.exportWelcomeSecret(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        label: 'same-label',
        context: utf8.encode('same-context'),
        keyLength: 32,
      );

      await bob.joinGroupFromWelcome(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        signerBytes: bobId.signerBytes,
      );
      final fromGroup = await bob.exportSecret(
        groupIdBytes: groupResult.groupId,
        label: 'same-label',
        context: utf8.encode('same-context'),
        keyLength: 32,
      );

      // Both derive from the exporter secret of the same epoch, so the
      // invitation and the joined group must agree.
      expect(fromWelcome, equals(fromGroup));

      // And Alice, already in that epoch, derives the same value.
      final fromAlice = await alice.exportSecret(
        groupIdBytes: groupResult.groupId,
        label: 'same-label',
        context: utf8.encode('same-context'),
        keyLength: 32,
      );
      expect(fromWelcome, equals(fromAlice));
    });

    test('inspecting and exporting do not consume the key package', () async {
      final groupResult = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      final bobKp = await bob.createKeyPackage(
        ciphersuite: ciphersuite,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
      );
      final addResult = await alice.addMembers(
        groupIdBytes: groupResult.groupId,
        signerBytes: aliceId.signerBytes,
        keyPackagesBytes: [bobKp.keyPackageBytes],
      );
      await alice.mergePendingCommit(groupIdBytes: groupResult.groupId);

      // Processing a Welcome consumes the key package it was addressed to —
      // OpenMLS deletes it from storage. Neither of these two commits, so the
      // delete stays inside the call's snapshot and the join below still finds
      // the key package. If either ever starts committing, this fails with
      // NoMatchingKeyPackage.
      await bob.inspectWelcome(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
      );
      await bob.exportWelcomeSecret(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        label: 'probe',
        context: const <int>[],
        keyLength: 32,
      );

      final joined = await bob.joinGroupFromWelcome(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        signerBytes: bobId.signerBytes,
      );
      expect(joined.groupId, equals(groupResult.groupId));
      expect(
        await bob.groupMembers(groupIdBytes: groupResult.groupId),
        hasLength(2),
      );
    });

    test(
      'exportWelcomeSecret rejects a message that is not a Welcome',
      () async {
        final groupResult = await alice.createGroup(
          config: defaultConfig(),
          signerBytes: aliceId.signerBytes,
          credentialIdentity: aliceId.credentialIdentity,
          signerPublicKey: aliceId.publicKey,
        );
        final groupInfo = await alice.exportGroupInfo(
          groupIdBytes: groupResult.groupId,
          signerBytes: aliceId.signerBytes,
        );
        expect(
          () => bob.exportWelcomeSecret(
            config: defaultConfig(),
            welcomeBytes: groupInfo,
            label: 'l',
            context: const <int>[],
            keyLength: 32,
          ),
          throwsA(isA<Object>()),
        );
      },
    );
  });

  group('join group from welcome with options', () {
    test('join with skip lifetime validation', () async {
      final groupResult = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      final groupIdBytes = groupResult.groupId;

      final bobKp = await bob.createKeyPackage(
        ciphersuite: ciphersuite,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
      );

      final addResult = await alice.addMembers(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        keyPackagesBytes: [bobKp.keyPackageBytes],
      );
      await alice.mergePendingCommit(groupIdBytes: groupIdBytes);

      final joinResult = await bob.joinGroupFromWelcomeWithOptions(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        signerBytes: bobId.signerBytes,
        skipLifetimeValidation: true,
      );
      expect(joinResult.groupId, equals(groupIdBytes));

      final members = await bob.groupMembers(groupIdBytes: joinResult.groupId);
      expect(members, hasLength(2));
    });
  });

  group('external commit join', () {
    late Uint8List groupIdBytes;

    setUp(() async {
      final result = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      groupIdBytes = result.groupId;
    });

    test('join group via external commit (v1)', () async {
      final groupInfo = await alice.exportGroupInfo(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
      );
      final ratchetTree = await alice.exportRatchetTree(
        groupIdBytes: groupIdBytes,
      );

      final joinResult = await bob.joinGroupExternalCommit(
        config: defaultConfig(),
        groupInfoBytes: groupInfo,
        ratchetTreeBytes: ratchetTree,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
      );
      expect(joinResult.groupId, equals(groupIdBytes));
      expect(joinResult.commit, isNotEmpty);

      // Alice processes Bob's external commit
      final processed = await alice.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: joinResult.commit,
      );
      expect(processed.messageType, ProcessedMessageType.stagedCommit);

      final aliceMembers = await alice.groupMembers(groupIdBytes: groupIdBytes);
      final bobMembers = await bob.groupMembers(groupIdBytes: groupIdBytes);
      expect(aliceMembers, hasLength(2));
      expect(bobMembers, hasLength(2));
    });

    test('join group via external commit v2', () async {
      final groupInfo = await alice.exportGroupInfo(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
      );
      final ratchetTree = await alice.exportRatchetTree(
        groupIdBytes: groupIdBytes,
      );

      final joinResult = await bob.joinGroupExternalCommitV2(
        config: defaultConfig(),
        groupInfoBytes: groupInfo,
        ratchetTreeBytes: ratchetTree,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
        aad: Uint8List.fromList(utf8.encode('external-aad')),
        skipLifetimeValidation: true,
      );
      expect(joinResult.groupId, equals(groupIdBytes));
      expect(joinResult.commit, isNotEmpty);

      await alice.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: joinResult.commit,
      );

      final aliceMembers = await alice.groupMembers(groupIdBytes: groupIdBytes);
      expect(aliceMembers, hasLength(2));
    });

    // GHSA-94v4-rg25-x625, fixed in openmls 0.9.2. A client that rejoins with
    // the signature key of an existing leaf makes its external commit remove
    // that leaf. When the removal truncates the tree and the joiner's own leaf
    // extends it again, an affected openmls reads the regrown part back from
    // the tree before the commit, so the removed leaf stays — measured on
    // 0.9.1 through both calls, with index 3 still listed after the commit
    // reported it removed.
    for (final v2 in [false, true]) {
      test(
        'a resync by external commit${v2 ? ' v2' : ''} drops the old leaf',
        () async {
          final carol = await createTestEngine();
          final dave = await createTestEngine();
          final carolId = TestIdentity.create('carol');
          final daveId = TestIdentity.create('dave');
          Future<Uint8List> keyPackage(
            MlsEngine engine,
            TestIdentity id,
          ) async => (await engine.createKeyPackage(
            ciphersuite: ciphersuite,
            signerBytes: id.signerBytes,
            credentialIdentity: id.credentialIdentity,
            signerPublicKey: id.publicKey,
          )).keyPackageBytes;

          // Leaves 0 to 3, then leaf 2 removed: [alice, bob, _, dave].
          final addResult = await alice.addMembers(
            groupIdBytes: groupIdBytes,
            signerBytes: aliceId.signerBytes,
            keyPackagesBytes: [
              await keyPackage(bob, bobId),
              await keyPackage(carol, carolId),
              await keyPackage(dave, daveId),
            ],
          );
          await bob.joinGroupFromWelcome(
            config: defaultConfig(),
            welcomeBytes: addResult.welcome,
            signerBytes: bobId.signerBytes,
          );
          final removeResult = await alice.removeMembers(
            groupIdBytes: groupIdBytes,
            signerBytes: aliceId.signerBytes,
            memberIndices: [2],
          );
          await bob.processMessage(
            groupIdBytes: groupIdBytes,
            messageBytes: removeResult.commit,
          );

          // Dave's state is lost; a fresh engine rejoins with his signer.
          final groupInfo = await alice.exportGroupInfo(
            groupIdBytes: groupIdBytes,
            signerBytes: aliceId.signerBytes,
          );
          final ratchetTree = await alice.exportRatchetTree(
            groupIdBytes: groupIdBytes,
          );
          final rejoined = await createTestEngine();
          final joinResult = v2
              ? await rejoined.joinGroupExternalCommitV2(
                  config: defaultConfig(),
                  groupInfoBytes: groupInfo,
                  ratchetTreeBytes: ratchetTree,
                  signerBytes: daveId.signerBytes,
                  credentialIdentity: daveId.credentialIdentity,
                  signerPublicKey: daveId.publicKey,
                  skipLifetimeValidation: false,
                )
              : await rejoined.joinGroupExternalCommit(
                  config: defaultConfig(),
                  groupInfoBytes: groupInfo,
                  ratchetTreeBytes: ratchetTree,
                  signerBytes: daveId.signerBytes,
                  credentialIdentity: daveId.credentialIdentity,
                  signerPublicKey: daveId.publicKey,
                );
          final processed = await alice.processMessageWithInspect(
            groupIdBytes: groupIdBytes,
            messageBytes: joinResult.commit,
          );
          expect(processed.stagedCommitInfo!.removeIndices, equals([3]));
          await bob.processMessage(
            groupIdBytes: groupIdBytes,
            messageBytes: joinResult.commit,
          );

          // The rejoined client took leaf 2, and leaf 3 is gone for everyone.
          for (final engine in [alice, bob, rejoined]) {
            final members = await engine.groupMembers(
              groupIdBytes: groupIdBytes,
            );
            expect(members.map((m) => m.index), equals([0, 1, 2]));
            final keys = members.map((m) => base64.encode(m.signatureKey));
            expect(keys.toSet(), hasLength(members.length));
          }
        },
      );
    }
  });

  group('post-quantum ciphersuite (X-Wing)', () {
    const xwing = MlsCiphersuite.mls256XwingChacha20Poly1305Sha256Ed25519;
    // Function, not a field: FRB sync calls require Openmls.init() (setUpAll),
    // which has not run yet at group-declaration time.
    MlsGroupConfig xwingConfig() => defaultConfig(suite: xwing);

    test('full lifecycle: create, add, welcome join, messaging', () async {
      final aliceXId = TestIdentity.create('alice-pq', ciphersuite: xwing);
      final bobXId = TestIdentity.create('bob-pq', ciphersuite: xwing);

      // Alice creates an X-Wing group.
      final groupResult = await alice.createGroup(
        config: xwingConfig(),
        signerBytes: aliceXId.signerBytes,
        credentialIdentity: aliceXId.credentialIdentity,
        signerPublicKey: aliceXId.publicKey,
      );
      final groupIdBytes = groupResult.groupId;
      expect(groupIdBytes, isNotEmpty);

      // Round-trip: the stored group reports the X-Wing ciphersuite
      // (exercises native_to_ciphersuite for the new variant).
      final cs = await alice.groupCiphersuite(groupIdBytes: groupIdBytes);
      expect(cs, equals(xwing));

      // Bob creates an X-Wing key package.
      final bobKp = await bob.createKeyPackage(
        ciphersuite: xwing,
        signerBytes: bobXId.signerBytes,
        credentialIdentity: bobXId.credentialIdentity,
        signerPublicKey: bobXId.publicKey,
      );
      expect(bobKp.keyPackageBytes, isNotEmpty);

      // Alice adds Bob (commit + Welcome sealed to Bob's X-Wing key).
      final addResult = await alice.addMembers(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceXId.signerBytes,
        keyPackagesBytes: [bobKp.keyPackageBytes],
      );
      await alice.mergePendingCommit(groupIdBytes: groupIdBytes);

      // Welcome inspection reports the X-Wing ciphersuite.
      final info = await bob.inspectWelcome(
        config: xwingConfig(),
        welcomeBytes: addResult.welcome,
      );
      expect(info.ciphersuite, equals(xwing));
      expect(info.groupId, equals(groupIdBytes));

      // Bob joins via Welcome (HPKE open with X-Wing key).
      final joinResult = await bob.joinGroupFromWelcome(
        config: xwingConfig(),
        welcomeBytes: addResult.welcome,
        signerBytes: bobXId.signerBytes,
      );
      expect(joinResult.groupId, equals(groupIdBytes));

      final aliceMembers = await alice.groupMembers(groupIdBytes: groupIdBytes);
      final bobMembers = await bob.groupMembers(groupIdBytes: groupIdBytes);
      expect(aliceMembers, hasLength(2));
      expect(bobMembers, hasLength(2));

      // Alice → Bob application message.
      final plaintext = Uint8List.fromList(utf8.encode('hello bob (xwing)'));
      final encrypted = await alice.createMessage(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceXId.signerBytes,
        message: plaintext,
      );
      final received = await bob.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: encrypted.ciphertext,
      );
      expect(received.messageType, ProcessedMessageType.application);
      expect(received.applicationMessage, equals(plaintext));

      // Bob → Alice application message.
      final reply = Uint8List.fromList(utf8.encode('hi alice (xwing)'));
      final encryptedReply = await bob.createMessage(
        groupIdBytes: groupIdBytes,
        signerBytes: bobXId.signerBytes,
        message: reply,
      );
      final receivedReply = await alice.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: encryptedReply.ciphertext,
      );
      expect(receivedReply.messageType, ProcessedMessageType.application);
      expect(receivedReply.applicationMessage, equals(reply));
    });

    test('classical group is unaffected by X-Wing availability', () async {
      // A classical group continues to work end-to-end with the hybrid
      // provider in place (delegation regression check).
      final groupResult = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      final cs = await alice.groupCiphersuite(
        groupIdBytes: groupResult.groupId,
      );
      expect(cs, equals(ciphersuite));
    });

    test('external commit join on X-Wing', () async {
      // External commits exercise the hpke_setup_sender_and_export /
      // hpke_setup_receiver_and_export delegation arms (external init via
      // schedule/mod.rs) — the only HPKE paths not covered by the
      // Welcome-based lifecycle test.
      final aliceXId = TestIdentity.create('alice-pq-ext', ciphersuite: xwing);
      final bobXId = TestIdentity.create('bob-pq-ext', ciphersuite: xwing);

      final groupResult = await alice.createGroup(
        config: xwingConfig(),
        signerBytes: aliceXId.signerBytes,
        credentialIdentity: aliceXId.credentialIdentity,
        signerPublicKey: aliceXId.publicKey,
      );
      final groupIdBytes = groupResult.groupId;

      final groupInfo = await alice.exportGroupInfo(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceXId.signerBytes,
      );
      final ratchetTree = await alice.exportRatchetTree(
        groupIdBytes: groupIdBytes,
      );

      final joinResult = await bob.joinGroupExternalCommit(
        config: xwingConfig(),
        groupInfoBytes: groupInfo,
        ratchetTreeBytes: ratchetTree,
        signerBytes: bobXId.signerBytes,
        credentialIdentity: bobXId.credentialIdentity,
        signerPublicKey: bobXId.publicKey,
      );
      expect(joinResult.groupId, equals(groupIdBytes));

      final processed = await alice.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: joinResult.commit,
      );
      expect(processed.messageType, ProcessedMessageType.stagedCommit);

      // Both sides share state: encrypted round-trip in both directions.
      final hello = Uint8List.fromList(utf8.encode('post-external (xwing)'));
      final enc = await bob.createMessage(
        groupIdBytes: groupIdBytes,
        signerBytes: bobXId.signerBytes,
        message: hello,
      );
      final dec = await alice.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: enc.ciphertext,
      );
      expect(dec.applicationMessage, equals(hello));
    });

    test('X-Wing group state survives engine close and reopen', () async {
      // Persistence round-trip: X-Wing key material and group state are
      // serialized to the encrypted DB and restored on reopen.
      final dir = Directory.systemTemp.createTempSync('openmls_xwing_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      final dbPath = '${dir.path}/alice.db';
      final dbKey = testEncryptionKey();

      final aliceXId = TestIdentity.create('alice-pq-fs', ciphersuite: xwing);
      final bobXId = TestIdentity.create('bob-pq-fs', ciphersuite: xwing);

      var aliceFs = await MlsEngine.create(
        dbPath: dbPath,
        encryptionKey: dbKey,
      );
      final groupResult = await aliceFs.createGroup(
        config: xwingConfig(),
        signerBytes: aliceXId.signerBytes,
        credentialIdentity: aliceXId.credentialIdentity,
        signerPublicKey: aliceXId.publicKey,
      );
      final groupIdBytes = groupResult.groupId;

      final bobKp = await bob.createKeyPackage(
        ciphersuite: xwing,
        signerBytes: bobXId.signerBytes,
        credentialIdentity: bobXId.credentialIdentity,
        signerPublicKey: bobXId.publicKey,
      );
      final addResult = await aliceFs.addMembers(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceXId.signerBytes,
        keyPackagesBytes: [bobKp.keyPackageBytes],
      );
      await aliceFs.mergePendingCommit(groupIdBytes: groupIdBytes);
      await bob.joinGroupFromWelcome(
        config: xwingConfig(),
        welcomeBytes: addResult.welcome,
        signerBytes: bobXId.signerBytes,
      );

      // Close and reopen Alice's engine from the same encrypted DB file.
      await aliceFs.close();
      aliceFs = await MlsEngine.create(dbPath: dbPath, encryptionKey: dbKey);

      // Restored state still reports X-Wing and can exchange messages.
      final cs = await aliceFs.groupCiphersuite(groupIdBytes: groupIdBytes);
      expect(cs, equals(xwing));

      final msg = Uint8List.fromList(utf8.encode('after reopen (xwing)'));
      final enc = await aliceFs.createMessage(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceXId.signerBytes,
        message: msg,
      );
      final dec = await bob.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: enc.ciphertext,
      );
      expect(dec.applicationMessage, equals(msg));

      final reply = Uint8List.fromList(utf8.encode('to reopened alice'));
      final encReply = await bob.createMessage(
        groupIdBytes: groupIdBytes,
        signerBytes: bobXId.signerBytes,
        message: reply,
      );
      final decReply = await aliceFs.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: encReply.ciphertext,
      );
      expect(decReply.applicationMessage, equals(reply));

      await aliceFs.close();
    });
  });

  group('every advertised ciphersuite', () {
    // supportedCiphersuites() is a promise: a suite listed there is one a
    // caller may build a group on. openmls 0.9.0 grew the underlying provider
    // list from 4 suites to 13 behind a cargo feature, with no signature change
    // on this side, so the list is verified rather than asserted.
    //
    // The Rust-side `all_supported_ciphersuites_full_group_lifecycle` proves the
    // crypto works. This proves the *binding* does: each Dart enum value must
    // cross the FFI to the native suite it names, in both directions. FRB
    // serializes enums by index, so a mis-ordered variant would silently create
    // a group on a different ciphersuite than the caller asked for — no error,
    // wrong crypto.

    // The code points README.md lists. They are what `MlsCapabilities` takes
    // and what peers read, and the post-quantum ones follow a draft: openmls
    // 0.10.0 moved eight of them with no change on this side.
    const codePoints = {
      MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519: 0x0001,
      MlsCiphersuite.mls128DhkemP256Aes128GcmSha256P256: 0x0002,
      MlsCiphersuite.mls128DhkemX25519Chacha20Poly1305Sha256Ed25519: 0x0003,
      MlsCiphersuite.mls256DhkemP384Aes256GcmSha384P384: 0x0007,
      MlsCiphersuite.mls256XwingChacha20Poly1305Sha256Ed25519: 0x004D,
      MlsCiphersuite.mls128Mlkem768X25519Aes128GcmSha256Ed25519: 0x0010,
      MlsCiphersuite.mls128Mlkem768X25519Aes256GcmSha384Ed25519: 0x0011,
      MlsCiphersuite.mls128Mlkem768X25519Chacha20Poly1305Sha384Mldsa44: 0x0020,
      MlsCiphersuite.mls128Mlkem768Aes256GcmSha384Ed25519: 0x0015,
      MlsCiphersuite.mls128Mlkem768Aes256GcmSha384P256: 0x0016,
      MlsCiphersuite.mls192Mlkem768Aes256GcmSha384Mldsa65: 0x0021,
      MlsCiphersuite.mls192Mlkem1024Aes256GcmSha384P384: 0x0017,
      MlsCiphersuite.mls256Mlkem1024Aes256GcmSha384Mldsa87: 0x0022,
      MlsCiphersuite.mls256Mlkem1024Aes256GcmSha512Mldsa87: 0x0906,
    };

    for (final suite in MlsCiphersuite.values) {
      test('$suite: create, add, welcome join, messaging', () async {
        final aliceCs = TestIdentity.create('alice-cs', ciphersuite: suite);
        final bobCs = TestIdentity.create('bob-cs', ciphersuite: suite);
        final config = MlsGroupConfig.defaultConfig(ciphersuite: suite);

        final groupResult = await alice.createGroup(
          config: config,
          signerBytes: aliceCs.signerBytes,
          credentialIdentity: aliceCs.credentialIdentity,
          signerPublicKey: aliceCs.publicKey,
        );
        final groupIdBytes = groupResult.groupId;

        // Round-trip through both conversion directions: the suite the group
        // reports must be the one that was requested.
        expect(
          await alice.groupCiphersuite(groupIdBytes: groupIdBytes),
          equals(suite),
          reason: 'group reports a different ciphersuite than requested',
        );

        final bobKp = await bob.createKeyPackage(
          ciphersuite: suite,
          signerBytes: bobCs.signerBytes,
          credentialIdentity: bobCs.credentialIdentity,
          signerPublicKey: bobCs.publicKey,
        );
        final addResult = await alice.addMembers(
          groupIdBytes: groupIdBytes,
          signerBytes: aliceCs.signerBytes,
          keyPackagesBytes: [bobKp.keyPackageBytes],
        );
        await alice.mergePendingCommit(groupIdBytes: groupIdBytes);

        // inspectWelcome is how an application decides whether to join, and it
        // maps the ciphersuite before returning — so an unnameable suite fails
        // here, before the decision, even though the join itself would succeed.
        final info = await bob.inspectWelcome(
          config: config,
          welcomeBytes: addResult.welcome,
        );
        expect(info.ciphersuite, equals(suite));

        await bob.joinGroupFromWelcome(
          config: config,
          welcomeBytes: addResult.welcome,
          signerBytes: bobCs.signerBytes,
        );
        expect(
          await bob.groupMembers(groupIdBytes: groupIdBytes),
          hasLength(2),
        );

        // Neither side asked for more, so each leaf advertises the one suite it
        // is for.
        for (final engine in [alice, bob]) {
          final leaf = await engine.groupOwnLeafNode(
            groupIdBytes: groupIdBytes,
          );
          expect(leaf.capabilities.ciphersuites, [codePoints[suite]]);
        }

        // Application message both ways: the ratchet actually runs.
        final plaintext = Uint8List.fromList(utf8.encode('hello bob'));
        final encrypted = await alice.createMessage(
          groupIdBytes: groupIdBytes,
          signerBytes: aliceCs.signerBytes,
          message: plaintext,
        );
        final received = await bob.processMessage(
          groupIdBytes: groupIdBytes,
          messageBytes: encrypted.ciphertext,
        );
        expect(received.applicationMessage, equals(plaintext));

        final reply = Uint8List.fromList(utf8.encode('hi alice'));
        final encryptedReply = await bob.createMessage(
          groupIdBytes: groupIdBytes,
          signerBytes: bobCs.signerBytes,
          message: reply,
        );
        final receivedReply = await alice.processMessage(
          groupIdBytes: groupIdBytes,
          messageBytes: encryptedReply.ciphertext,
        );
        expect(receivedReply.applicationMessage, equals(reply));
      });
    }
  });
}
