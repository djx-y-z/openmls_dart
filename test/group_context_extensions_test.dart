import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show PanicException;
import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Two extension types of an application's own, from the range for private use,
/// and those of RequiredCapabilities and ExternalSenders (RFC 9420 §11.1 and
/// §12.1.8.1).
const _appType = 0xff01;
const _otherAppType = 0xff02;
const _requiredCapabilitiesType = 0x0003;
const _externalSendersType = 0x0005;

/// An error of the library, which comes as text, and not a panic.
final _refused = throwsA(isA<String>());

/// The capabilities of a leaf that lists the extension [types].
MlsCapabilities listing(List<int> types) => MlsCapabilities(
  versions: Uint16List(0),
  ciphersuites: Uint16List(0),
  extensions: Uint16List.fromList(types),
  proposals: Uint16List(0),
  credentials: Uint16List(0),
);

/// The extensions of a group's context: read as a list, and changed.
void main() {
  late MlsEngine alice;
  late TestIdentity aliceId;

  setUpAll(() async {
    await Openmls.init();
  });

  setUp(() async {
    alice = await createTestEngine();
    aliceId = TestIdentity.create('alice');
  });

  /// A group with [extensions] in its context, on a leaf that lists the
  /// application's types.
  Future<Uint8List> groupWith(List<MlsExtension> extensions) async =>
      (await alice.createGroupWithBuilder(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
        groupContextExtensions: extensions,
        capabilities: listing([_appType, _otherAppType]),
      )).groupId;

  Future<List<MlsExtension>> extensionsOf(Uint8List group) async =>
      decodeGroupContextExtensions(
        data: await alice.groupExtensions(groupIdBytes: group),
      );

  MlsExtension extension(int type, List<int> data) =>
      MlsExtension(extensionType: type, data: Uint8List.fromList(data));

  /// A RequiredCapabilities extension that asks for the extension [types], and
  /// for no proposal or credential types.
  MlsExtension requiring(List<int> types) =>
      extension(_requiredCapabilitiesType, [
        types.length * 2,
        for (final type in types) ...[type >> 8, type & 0xff],
        0,
        0,
      ]);

  Future<void> update(Uint8List group, List<MlsExtension> extensions) =>
      alice.updateGroupContextExtensions(
        groupIdBytes: group,
        signerBytes: aliceId.signerBytes,
        extensions: extensions,
      );

  /// Type and data of each, for a comparison by content: `MlsExtension` holds
  /// a list, and Dart compares lists by identity.
  List<List<Object>> contentOf(List<MlsExtension> extensions) => [
    for (final e in extensions) [e.extensionType, e.data],
  ];

  test('gives the extensions as they were set, in their order', () async {
    final sender = TestIdentity.create('delivery-service');
    final credential = MlsCredential.basic(
      identity: sender.credentialIdentity,
    ).serialize();
    final entry = [sender.publicKey.length, ...sender.publicKey, ...credential];
    final set = [
      // Long enough for a length of two bytes.
      extension(_appType, List.generate(300, (i) => i & 0xff)),
      extension(_externalSendersType, [entry.length, ...entry]),
      extension(_otherAppType, const []),
    ];
    final group = await groupWith(set);
    final context = await alice.exportGroupContext(groupIdBytes: group);

    for (final read in [
      await extensionsOf(group),
      decodeGroupContextExtensions(data: context.extensions),
    ]) {
      expect(contentOf(read), contentOf(set));
      final admitted = decodeExternalSenders(data: read[1].data).single;
      expect(admitted.signatureKey, sender.publicKey);
      expect(admitted.credential, credential);
    }
  });

  test('gives none for a group without any', () async {
    final created = await alice.createGroup(
      config: defaultConfig(),
      signerBytes: aliceId.signerBytes,
      credentialIdentity: aliceId.credentialIdentity,
      signerPublicKey: aliceId.publicKey,
    );
    expect(await extensionsOf(created.groupId), isEmpty);
  });

  test('lets one extension change while the others stay', () async {
    final kept = [
      requiring([_appType, _otherAppType]),
      extension(_appType, [1, 2, 3]),
    ];
    final group = await groupWith([
      ...kept,
      extension(_otherAppType, [4]),
    ]);
    final changed = extension(_otherAppType, [5, 6]);

    await update(group, [
      for (final e in await extensionsOf(group))
        e.extensionType == _otherAppType ? changed : e,
    ]);
    expect(contentOf(await extensionsOf(group)), contentOf([...kept, changed]));
  });

  /// Bob, on a leaf that lists [types], in [group].
  Future<(MlsEngine, TestIdentity)> join(
    Uint8List group, {
    List<int> types = const [],
  }) async {
    final bob = await createTestEngine();
    final bobId = TestIdentity.create('bob');
    final keyPackage = await bob.createKeyPackageWithOptions(
      ciphersuite: ciphersuite,
      signerBytes: bobId.signerBytes,
      credentialIdentity: bobId.credentialIdentity,
      signerPublicKey: bobId.publicKey,
      options: KeyPackageOptions(
        lastResort: false,
        capabilities: listing(types),
      ),
    );
    final added = await alice.addMembers(
      groupIdBytes: group,
      signerBytes: aliceId.signerBytes,
      keyPackagesBytes: [keyPackage.keyPackageBytes],
    );
    await alice.mergePendingCommit(groupIdBytes: group);
    await bob.joinGroupFromWelcome(
      config: defaultConfig(),
      welcomeBytes: added.welcome,
    );
    return (bob, bobId);
  }

  Future<CommitResult> flexible(
    Uint8List group,
    List<MlsExtension> extensions,
  ) => alice.flexibleCommit(
    groupIdBytes: group,
    signerBytes: aliceId.signerBytes,
    options: FlexibleCommitOptions(
      addKeyPackages: const [],
      removeIndices: Uint32List(0),
      forceSelfUpdate: false,
      consumePendingProposals: false,
      groupContextExtensions: extensions,
      createGroupInfo: false,
      useRatchetTreeExtension: false,
    ),
  );

  test("takes an extension of the application's own only with its type in "
      'RequiredCapabilities', () async {
    final own = extension(_appType, [1]);
    // A group can be created with one alone. A commit cannot keep it that way.
    final group = await groupWith([own]);
    final asItIs = await extensionsOf(group);
    await expectLater(update(group, asItIs), _refused);
    await expectLater(flexible(group, asItIs), _refused);

    final list = [
      requiring([_appType]),
      own,
    ];
    await update(group, list);
    expect(contentOf(await extensionsOf(group)), contentOf(list));
    await flexible(group, list);
    expect(contentOf(await extensionsOf(group)), contentOf(list));
  });

  test('a proposal without that type goes out, and holds up the commits of '
      'every member that has it, until the member drops it', () async {
    final group = await groupWith(const []);
    final (bob, bobId) = await join(group, types: [_appType]);
    final proposed = await alice.proposeGroupContextExtensions(
      groupIdBytes: group,
      signerBytes: aliceId.signerBytes,
      extensions: [
        extension(_appType, [1]),
      ],
    );
    await bob.processMessage(
      groupIdBytes: group,
      messageBytes: proposed.proposalMessage,
    );

    for (final (engine, id) in [(alice, aliceId), (bob, bobId)]) {
      Future<CommitResult> commit() => engine.commitToPendingProposals(
        groupIdBytes: group,
        signerBytes: id.signerBytes,
      );
      await expectLater(commit(), _refused);
    }
    await alice.removePendingProposal(
      groupIdBytes: group,
      proposalRefBytes: proposed.proposalRef,
    );
    await bob.clearPendingProposals(groupIdBytes: group);
    final commit = await bob.selfUpdate(
      groupIdBytes: group,
      signerBytes: bobId.signerBytes,
    );
    await alice.processMessage(
      groupIdBytes: group,
      messageBytes: commit.commit,
    );
    expect(await alice.groupEpoch(groupIdBytes: group), BigInt.two);
  });

  test("takes an extension of the application's own only when the leaf of "
      'every current member lists its type', () async {
    final group = await groupWith(const []);
    await join(group);
    final list = [
      requiring([_appType]),
      extension(_appType, [1]),
    ];
    await expectLater(update(group, list), _refused);
    await expectLater(flexible(group, list), _refused);

    // Without that member the same list goes in.
    await alice.removeMembers(
      groupIdBytes: group,
      signerBytes: aliceId.signerBytes,
      memberIndices: [1],
    );
    await update(group, list);
    expect(contentOf(await extensionsOf(group)), contentOf(list));
  });

  // The bytes are the caller's, and on the web a panic aborts the module.
  test('answers bytes that are no such list with an error, never a '
      'panic', () async {
    final group = await groupWith([
      extension(_appType, [1, 2, 3]),
    ]);
    final valid = await alice.groupExtensions(groupIdBytes: group);
    // The length of the list, then type, length and data of its one entry.
    expect(valid, [6, 0xff, 0x01, 3, 1, 2, 3]);
    final one = valid.sublist(1);

    /// What the decoder read, or null when it refused the bytes.
    List<MlsExtension>? decode(List<int> bytes) {
      try {
        return decodeGroupContextExtensions(data: bytes);
      } on PanicException catch (error) {
        fail('panicked on ${bytes.length} bytes: $error');
      } catch (_) {
        return null;
      }
    }

    for (var n = 0; n < valid.length; n++) {
      expect(decode(valid.sublist(0, n)), isNull, reason: 'first $n bytes');
    }
    for (final (what, bytes) in [
      ('data after the list', [...valid, 0]),
      ('one type twice', [12, ...one, ...one]),
      // A ratchet tree (type 2) has no place in a group context.
      ('a type of another object', [4, 0, 2, 1, 0]),
      ('a length of 1 GiB', [0xbf, 0xff, 0xff, 0xff, ...one]),
      ('data of 1 GiB', [6, 0xff, 0x01, 0xbf, 0xff, 0xff, 0xff]),
    ]) {
      expect(decode(bytes), isNull, reason: what);
    }

    final random = Random(57);
    for (var i = 0; i < 2000; i++) {
      decode(List.generate(random.nextInt(300), (_) => random.nextInt(256)));
    }
  });

  group('requiredCapabilitiesExtension', () {
    MlsExtension made({
      List<int> extensions = const [],
      List<int> proposals = const [],
      List<int> credentials = const [],
    }) => requiredCapabilitiesExtension(
      extensionTypes: extensions,
      proposalTypes: proposals,
      credentialTypes: credentials,
    );

    test('puts each list in its place', () {
      final all = made(
        extensions: [_appType, _otherAppType],
        proposals: [0xf001],
        credentials: [1, 2],
      );
      expect(all.extensionType, _requiredCapabilitiesType);
      expect(all.data, [
        ...[4, 0xff, 0x01, 0xff, 0x02],
        ...[2, 0xf0, 0x01],
        ...[4, 0, 1, 0, 2],
      ]);
      expect(made().data, [0, 0, 0]);
      expect(made(extensions: [_appType]).data, requiring([_appType]).data);
    });

    test('lets an extension of the application into a group, and holds those '
        'who join to it', () async {
      final group = await groupWith(const []);
      await update(group, [
        made(extensions: [_appType]),
        extension(_appType, [7]),
      ]);
      await expectLater(join(group), _refused);
      await join(group, types: [_appType]);
      expect(await alice.groupMembers(groupIdBytes: group), hasLength(2));
    });
  });

  group('externalSendersExtension', () {
    MlsExternalSenderInfo sender(String name, {List<int>? key}) {
      final id = TestIdentity.create(name);
      return MlsExternalSenderInfo(
        credential: MlsCredential.basic(
          identity: id.credentialIdentity,
        ).serialize(),
        signatureKey: Uint8List.fromList(key ?? id.publicKey),
      );
    }

    test('makes what decodeExternalSenders reads, in the same order', () async {
      final senders = [sender('first'), sender('second')];
      final made = externalSendersExtension(senders: senders);
      expect(made.extensionType, _externalSendersType);
      final group = await groupWith([made]);
      final read = decodeExternalSenders(
        data: (await extensionsOf(group)).single.data,
      );
      expect(read, hasLength(2));
      for (final (i, expected) in senders.indexed) {
        expect(read[i].signatureKey, expected.signatureKey);
        expect(read[i].credential, expected.credential);
      }
      expect(externalSendersExtension(senders: const []).data, [0]);
    });

    test('refuses an entry nobody could use', () {
      final good = sender('good');
      final cut = good.credential.sublist(0, good.credential.length - 1);
      for (final bad in [
        sender('no key', key: const []),
        for (final credential in [
          Uint8List(0),
          cut,
          Uint8List.fromList([...good.credential, 0]),
        ])
          MlsExternalSenderInfo(
            credential: credential,
            signatureKey: good.signatureKey,
          ),
      ]) {
        expect(
          () => externalSendersExtension(senders: [good, bad]),
          throwsA(isA<String>().having((e) => e, 'text', contains('sender 1'))),
        );
      }
    });
  });
}
