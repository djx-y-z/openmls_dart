import 'dart:convert';
import 'dart:typed_data';

import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// The additional authenticated data of a message, where it arrives.
void main() {
  late MlsEngine alice;
  late MlsEngine bob;
  late TestIdentity aliceId;
  late TestIdentity bobId;
  late Uint8List group;

  final aad = Uint8List.fromList(utf8.encode('route: room 7'));

  setUpAll(() async {
    await Openmls.init();
  });

  setUp(() async {
    alice = await createTestEngine();
    bob = await createTestEngine();
    aliceId = TestIdentity.create('alice');
    bobId = TestIdentity.create('bob');
    group = (await alice.createGroup(
      config: defaultConfig(),
      signerBytes: aliceId.signerBytes,
      credentialIdentity: aliceId.credentialIdentity,
      signerPublicKey: aliceId.publicKey,
    )).groupId;
    final keyPackage = await bob.createKeyPackage(
      ciphersuite: ciphersuite,
      signerBytes: bobId.signerBytes,
      credentialIdentity: bobId.credentialIdentity,
      signerPublicKey: bobId.publicKey,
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
  });

  Future<Uint8List> send(
    MlsEngine engine,
    TestIdentity id, {
    Uint8List? aad,
  }) async => (await engine.createMessage(
    groupIdBytes: group,
    signerBytes: id.signerBytes,
    message: utf8.encode('hello'),
    aad: aad,
  )).ciphertext;

  Future<CommitResult> commit({
    List<int> remove = const [],
    bool keepPending = false,
  }) => alice.flexibleCommit(
    groupIdBytes: group,
    signerBytes: aliceId.signerBytes,
    options: FlexibleCommitOptions(
      addKeyPackages: const [],
      removeIndices: Uint32List.fromList(remove),
      forceSelfUpdate: true,
      consumePendingProposals: true,
      aad: aad,
      createGroupInfo: false,
      useRatchetTreeExtension: false,
      keepPending: keepPending,
    ),
  );

  Future<Uint8List?> read(MlsEngine engine, Uint8List message) async =>
      (await engine.processMessage(
        groupIdBytes: group,
        messageBytes: message,
      )).aad;

  Future<Uint8List?> inspect(MlsEngine engine, Uint8List message) async =>
      (await engine.inspectMessage(
        groupIdBytes: group,
        messageBytes: message,
      )).aad;

  test(
    'an application message brings it to every call that reads one',
    () async {
      final first = await send(alice, aliceId, aad: aad);
      expect(await inspect(bob, first), aad);
      expect(await read(bob, first), aad);

      final second = await send(alice, aliceId, aad: aad);
      final read2 = await bob.processMessageWithInspect(
        groupIdBytes: group,
        messageBytes: second,
      );
      expect(read2.aad, aad);
    },
  );

  test('a message without it reads empty, right after one with it', () async {
    final withAad = await send(alice, aliceId, aad: aad);
    final without = await send(alice, aliceId);
    expect(await read(bob, withAad), aad);
    expect(await inspect(bob, without), isEmpty);
    expect(await read(bob, without), isEmpty);
  });

  test('a commit brings that of its options, the next message none', () async {
    final made = await commit();
    expect(await inspect(bob, made.commit), aad);
    expect(await read(bob, made.commit), aad);
    expect(await read(bob, await send(alice, aliceId)), isEmpty);
  });

  test('an external commit brings that of the join, the next message '
      'none', () async {
    final dave = await createTestEngine();
    final daveId = TestIdentity.create('dave');
    final joined = await dave.joinGroupExternalCommitV2(
      config: defaultConfig(),
      groupInfoBytes: await alice.exportGroupInfo(
        groupIdBytes: group,
        signerBytes: aliceId.signerBytes,
      ),
      signerBytes: daveId.signerBytes,
      credentialIdentity: daveId.credentialIdentity,
      signerPublicKey: daveId.publicKey,
      aad: aad,
      skipLifetimeValidation: false,
    );
    expect(await inspect(alice, joined.commit), aad);
    expect(await read(alice, joined.commit), aad);
    expect(await read(alice, await send(dave, daveId)), isEmpty);
  });

  test('a proposal carries none', () async {
    final proposed = await bob.proposeSelfUpdate(
      groupIdBytes: group,
      signerBytes: bobId.signerBytes,
    );
    expect(await inspect(alice, proposed.proposalMessage), isEmpty);
    expect(await read(alice, proposed.proposalMessage), isEmpty);
  });

  test('that of a commit refused or dropped goes into no later '
      'message', () async {
    await expectLater(commit(remove: [99]), throwsA(anything));
    expect(await read(bob, await send(alice, aliceId)), isEmpty);

    await commit(keepPending: true);
    await alice.clearPendingCommit(groupIdBytes: group);
    expect(await read(bob, await send(alice, aliceId)), isEmpty);
  });
}
