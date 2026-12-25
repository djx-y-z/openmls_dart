import 'dart:convert';
import 'dart:typed_data';

import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A config identical to the default except for how many past epochs it keeps.
MlsGroupConfig configKeeping(int maxPastEpochs) => MlsGroupConfig(
  ciphersuite: ciphersuite,
  wireFormatPolicy: MlsWireFormatPolicy.ciphertext,
  useRatchetTreeExtension: true,
  maxPastEpochs: maxPastEpochs,
  paddingSize: 0,
  senderRatchetMaxOutOfOrder: 5,
  senderRatchetMaxForwardDistance: 1000,
  numberOfResumptionPsks: 0,
);

String identityOf(List<int> credential) =>
    utf8.decode(identityFromCredential(credential));

/// What a processed message says about where it came from: `messageEpoch` and
/// `senderCredential`, next to `epoch` and `senderIndex`.
void main() {
  late MlsEngine alice;
  late MlsEngine bob;
  late MlsEngine dave;
  late TestIdentity aliceId;
  late TestIdentity bobId;
  late TestIdentity daveId;

  setUpAll(() async {
    await Openmls.init();
  });

  setUp(() async {
    alice = await createTestEngine();
    bob = await createTestEngine();
    dave = await createTestEngine();
    aliceId = TestIdentity.create('alice');
    bobId = TestIdentity.create('bob');
    daveId = TestIdentity.create('dave');
  });

  Future<Uint8List> createGroup(MlsGroupConfig config) async {
    final created = await alice.createGroup(
      config: config,
      signerBytes: aliceId.signerBytes,
      credentialIdentity: aliceId.credentialIdentity,
      signerPublicKey: aliceId.publicKey,
    );
    return created.groupId;
  }

  /// Alice adds [engine] and it joins. Returns the commit, for the members
  /// that have to follow.
  Future<Uint8List> add(
    Uint8List gid,
    MlsGroupConfig config,
    MlsEngine engine,
    TestIdentity id,
  ) async {
    final kp = await engine.createKeyPackage(
      ciphersuite: ciphersuite,
      signerBytes: id.signerBytes,
      credentialIdentity: id.credentialIdentity,
      signerPublicKey: id.publicKey,
    );
    final added = await alice.addMembers(
      groupIdBytes: gid,
      signerBytes: aliceId.signerBytes,
      keyPackagesBytes: [kp.keyPackageBytes],
    );
    await alice.mergePendingCommit(groupIdBytes: gid);
    await engine.joinGroupFromWelcome(
      config: config,
      welcomeBytes: added.welcome,
    );
    return added.commit;
  }

  Future<Uint8List> says(
    MlsEngine engine,
    TestIdentity id,
    Uint8List gid,
    String text,
  ) async {
    final msg = await engine.createMessage(
      groupIdBytes: gid,
      signerBytes: id.signerBytes,
      message: Uint8List.fromList(utf8.encode(text)),
    );
    return msg.ciphertext;
  }

  /// Alice and Bob form a group, Alice removes Bob without Bob learning of
  /// it, and Dave joins into the leaf Bob had. Returns the group ID and the
  /// leaf index Bob had and Dave has.
  Future<(Uint8List, int)> bobRemovedAndLeafReused(
    MlsGroupConfig config,
  ) async {
    final gid = await createGroup(config);
    await add(gid, config, bob, bobId);
    final bobIndex = await bob.groupOwnIndex(groupIdBytes: gid);

    await alice.removeMembers(
      groupIdBytes: gid,
      signerBytes: aliceId.signerBytes,
      memberIndices: [bobIndex],
    );
    await alice.mergePendingCommit(groupIdBytes: gid);

    await add(gid, config, dave, daveId);
    expect(
      await dave.groupOwnIndex(groupIdBytes: gid),
      equals(bobIndex),
      reason: 'the scenario needs Dave in the leaf Bob had',
    );
    return (gid, bobIndex);
  }

  group('a message from the current epoch', () {
    test('names the epoch it is processed in and its sender', () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);

      final processed = await alice.processMessage(
        groupIdBytes: gid,
        messageBytes: await says(bob, bobId, gid, 'hello'),
      );

      final epoch = await alice.groupEpoch(groupIdBytes: gid);
      expect(processed.epoch, equals(epoch));
      expect(processed.messageEpoch, equals(epoch));
      expect(identityOf(processed.senderCredential!), equals('bob'));

      // In the current epoch the index and the credential agree.
      final atIndex = await alice.groupMemberAt(
        groupIdBytes: gid,
        leafIndex: processed.senderIndex!,
      );
      expect(atIndex!.credential, equals(processed.senderCredential));
    });

    test('is reported the same way by both inspecting calls', () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final message = await says(bob, bobId, gid, 'hello');
      final epoch = await alice.groupEpoch(groupIdBytes: gid);

      final inspected = await alice.inspectMessage(
        groupIdBytes: gid,
        messageBytes: message,
      );
      expect(inspected.messageEpoch, equals(epoch));
      expect(identityOf(inspected.senderCredential!), equals('bob'));

      final processed = await alice.processMessageWithInspect(
        groupIdBytes: gid,
        messageBytes: message,
      );
      expect(processed.messageEpoch, equals(epoch));
      expect(processed.senderCredential, equals(inspected.senderCredential));
    });
  });

  group('a commit', () {
    test('names the epoch it applies to and its committer', () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final before = await bob.groupEpoch(groupIdBytes: gid);

      final update = await alice.selfUpdate(
        groupIdBytes: gid,
        signerBytes: aliceId.signerBytes,
      );
      await alice.mergePendingCommit(groupIdBytes: gid);

      final inspected = await bob.inspectMessage(
        groupIdBytes: gid,
        messageBytes: update.commit,
      );
      expect(inspected.messageEpoch, equals(before));
      expect(identityOf(inspected.senderCredential!), equals('alice'));

      final processed = await bob.processMessage(
        groupIdBytes: gid,
        messageBytes: update.commit,
      );
      expect(processed.epoch, equals(before));
      expect(processed.messageEpoch, equals(before));
      expect(identityOf(processed.senderCredential!), equals('alice'));
      expect(
        await bob.groupEpoch(groupIdBytes: gid),
        equals(before + BigInt.one),
      );
    });
  });

  group('a proposal', () {
    test('names its epoch and its proposer', () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final epoch = await alice.groupEpoch(groupIdBytes: gid);

      final proposal = await bob.proposeSelfUpdate(
        groupIdBytes: gid,
        signerBytes: bobId.signerBytes,
      );
      final processed = await alice.processMessage(
        groupIdBytes: gid,
        messageBytes: proposal.proposalMessage,
      );
      expect(processed.messageEpoch, equals(epoch));
      expect(identityOf(processed.senderCredential!), equals('bob'));
    });
  });

  group('a message a removed member writes after its leaf was reused', () {
    test('is refused when no past epochs are kept', () async {
      final (gid, _) = await bobRemovedAndLeafReused(configKeeping(0));
      final late = await says(bob, bobId, gid, 'from bob, after removal');

      await expectLater(
        () => alice.processMessage(groupIdBytes: gid, messageBytes: late),
        throwsA(
          isA<Object>().having(
            (e) => e.toString(),
            'message',
            contains('Failed to process message'),
          ),
        ),
      );
    });

    test("names the removed member, not the leaf's new holder", () async {
      final (gid, leaf) = await bobRemovedAndLeafReused(configKeeping(5));
      final bobEpoch = await bob.groupEpoch(groupIdBytes: gid);
      final aliceEpoch = await alice.groupEpoch(groupIdBytes: gid);
      expect(bobEpoch, lessThan(aliceEpoch));

      // Bob still holds the secrets of the epoch he was removed from, and
      // writes a new message with them.
      final late = await says(bob, bobId, gid, 'from bob, after removal');
      final processed = await alice.processMessage(
        groupIdBytes: gid,
        messageBytes: late,
      );

      expect(
        processed.applicationMessage,
        equals(Uint8List.fromList(utf8.encode('from bob, after removal'))),
      );
      expect(processed.epoch, equals(aliceEpoch));
      expect(processed.messageEpoch, equals(bobEpoch));
      expect(identityOf(processed.senderCredential!), equals('bob'));

      // The index is Bob's in his epoch. In the current group it is Dave's:
      // looking it up there names the wrong member, which is what
      // senderCredential is for.
      expect(processed.senderIndex, equals(leaf));
      final atIndex = await alice.groupMemberAt(
        groupIdBytes: gid,
        leafIndex: processed.senderIndex!,
      );
      expect(identityOf(atIndex!.credential), equals('dave'));
    });

    test('is reported the same way by both inspecting calls', () async {
      final (gid, leaf) = await bobRemovedAndLeafReused(configKeeping(5));
      final bobEpoch = await bob.groupEpoch(groupIdBytes: gid);
      final aliceEpoch = await alice.groupEpoch(groupIdBytes: gid);
      final late = await says(bob, bobId, gid, 'from bob, after removal');

      final inspected = await alice.inspectMessage(
        groupIdBytes: gid,
        messageBytes: late,
      );
      expect(inspected.epoch, equals(aliceEpoch));
      expect(inspected.messageEpoch, equals(bobEpoch));
      expect(identityOf(inspected.senderCredential!), equals('bob'));
      expect(inspected.senderIndex, equals(leaf));
      expect(inspected.sender!.index, equals(leaf));

      final processed = await alice.processMessageWithInspect(
        groupIdBytes: gid,
        messageBytes: late,
      );
      expect(processed.messageEpoch, equals(bobEpoch));
      expect(identityOf(processed.senderCredential!), equals('bob'));
    });

    test("is told apart from a message of the leaf's new holder", () async {
      final (gid, leaf) = await bobRemovedAndLeafReused(configKeeping(5));
      final aliceEpoch = await alice.groupEpoch(groupIdBytes: gid);

      final fromDave = await alice.processMessage(
        groupIdBytes: gid,
        messageBytes: await says(dave, daveId, gid, 'from dave'),
      );
      final fromBob = await alice.processMessage(
        groupIdBytes: gid,
        messageBytes: await says(bob, bobId, gid, 'from bob'),
      );

      // Same leaf index, same `epoch`: only the two new fields differ.
      expect(fromDave.senderIndex, equals(leaf));
      expect(fromBob.senderIndex, equals(leaf));
      expect(fromDave.epoch, equals(fromBob.epoch));
      expect(fromDave.messageEpoch, equals(aliceEpoch));
      expect(fromBob.messageEpoch, lessThan(aliceEpoch));
      expect(identityOf(fromDave.senderCredential!), equals('dave'));
      expect(identityOf(fromBob.senderCredential!), equals('bob'));
    });
  });

  group('a message from a removed member whose leaf is blank', () {
    test('names the removed member, and the index names nobody', () async {
      final config = configKeeping(5);
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final bobIndex = await bob.groupOwnIndex(groupIdBytes: gid);
      await alice.removeMembers(
        groupIdBytes: gid,
        signerBytes: aliceId.signerBytes,
        memberIndices: [bobIndex],
      );
      await alice.mergePendingCommit(groupIdBytes: gid);

      final processed = await alice.processMessage(
        groupIdBytes: gid,
        messageBytes: await says(bob, bobId, gid, 'late'),
      );
      expect(identityOf(processed.senderCredential!), equals('bob'));
      expect(processed.senderIndex, equals(bobIndex));
      expect(
        await alice.groupMemberAt(groupIdBytes: gid, leafIndex: bobIndex),
        isNull,
      );
    });
  });

  group('a message from an epoch older than the ones kept', () {
    test('is refused', () async {
      final config = configKeeping(1);
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final old = await says(bob, bobId, gid, 'from two epochs back');

      // Two commits Bob does not follow: his epoch is now the second one
      // back, and one is kept.
      for (var i = 0; i < 2; i++) {
        await alice.selfUpdate(
          groupIdBytes: gid,
          signerBytes: aliceId.signerBytes,
        );
        await alice.mergePendingCommit(groupIdBytes: gid);
      }

      await expectLater(
        () => alice.processMessage(groupIdBytes: gid, messageBytes: old),
        throwsA(
          isA<Object>().having(
            (e) => e.toString(),
            'message',
            contains('Failed to process message'),
          ),
        ),
      );
    });
  });

  group('an external commit', () {
    test('carries its own credential and has no sender index', () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final epoch = await alice.groupEpoch(groupIdBytes: gid);
      final groupInfo = await alice.exportGroupInfo(
        groupIdBytes: gid,
        signerBytes: aliceId.signerBytes,
      );
      final tree = await alice.exportRatchetTree(groupIdBytes: gid);

      final joined = await dave.joinGroupExternalCommitV2(
        config: config,
        groupInfoBytes: groupInfo,
        ratchetTreeBytes: tree,
        signerBytes: daveId.signerBytes,
        credentialIdentity: daveId.credentialIdentity,
        signerPublicKey: daveId.publicKey,
        skipLifetimeValidation: false,
      );

      final inspected = await alice.inspectMessage(
        groupIdBytes: gid,
        messageBytes: joined.commit,
      );
      expect(inspected.sender!.kind, equals(MlsSenderKind.newMemberCommit));
      expect(inspected.senderIndex, isNull);
      expect(inspected.messageEpoch, equals(epoch));
      expect(identityOf(inspected.senderCredential!), equals('dave'));
      expect(
        inspected.senderCredential,
        equals(inspected.stagedCommitInfo!.committerCredential),
      );
      expect(
        inspected.stagedCommitInfo!.committerSignatureKey,
        equals(daveId.publicKey),
      );
    });

    test('comes from the member it removes only if both the signature key and '
        "the credential are that member's", () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final bobIndex = await bob.groupOwnIndex(groupIdBytes: gid);

      /// What Alice sees of the commit with which [id] joins from outside.
      Future<StagedCommitInfo> joining(TestIdentity id, {String? as}) async {
        final joined = await (await createTestEngine())
            .joinGroupExternalCommitV2(
              config: config,
              groupInfoBytes: await alice.exportGroupInfo(
                groupIdBytes: gid,
                signerBytes: aliceId.signerBytes,
              ),
              signerBytes: id.signerBytes,
              credentialIdentity: as == null
                  ? id.credentialIdentity
                  : utf8.encode(as),
              signerPublicKey: id.publicKey,
              skipLifetimeValidation: false,
            );
        final inspected = await alice.inspectMessage(
          groupIdBytes: gid,
          messageBytes: joined.commit,
        );
        return inspected.stagedCommitInfo!;
      }

      // Bob has lost his state and joins again, on the key he had: the commit
      // takes his earlier leaf out.
      final rejoin = await joining(bobId);
      final removed = rejoin.proposals
          .singleWhere((p) => p.proposalType == MlsProposalType.remove)
          .affectedMember!;
      expect(removed.index, equals(bobIndex));
      expect(rejoin.committerCredential, equals(removed.credential));
      expect(rejoin.committerSignatureKey, equals(removed.signatureKey));

      // Someone else takes his name. The credential is the same.
      final namesake = await joining(TestIdentity.create('bob'));
      expect(namesake.committerCredential, equals(removed.credential));
      expect(namesake.committerSignatureKey, isNot(removed.signatureKey));

      // Bob comes back on his key under another name. The key is the same.
      final renamed = await joining(bobId, as: 'alice');
      expect(renamed.removeIndices, [bobIndex]);
      expect(renamed.committerSignatureKey, equals(removed.signatureKey));
      expect(renamed.committerCredential, isNot(removed.credential));
    });
  });

  group('a proposal a commit carries by reference', () {
    test('names its proposer as a member, not only by index', () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final bobIndex = await bob.groupOwnIndex(groupIdBytes: gid);

      final proposal = await bob.proposeSelfUpdate(
        groupIdBytes: gid,
        signerBytes: bobId.signerBytes,
      );
      await alice.processMessage(
        groupIdBytes: gid,
        messageBytes: proposal.proposalMessage,
      );
      final commit = await alice.commitToPendingProposals(
        groupIdBytes: gid,
        signerBytes: aliceId.signerBytes,
      );
      await alice.mergePendingCommit(groupIdBytes: gid);

      for (final result in [
        await bob.inspectMessage(
          groupIdBytes: gid,
          messageBytes: commit.commit,
        ),
        await bob.processMessageWithInspect(
          groupIdBytes: gid,
          messageBytes: commit.commit,
        ),
      ]) {
        final carried = result.stagedCommitInfo!.proposals.single;
        expect(carried.byReference, isTrue);
        expect(carried.senderIndex, equals(bobIndex));
        expect(carried.senderMember!.index, equals(bobIndex));
        expect(identityOf(carried.senderMember!.credential), equals('bob'));
        expect(carried.senderMember!.signatureKey, equals(bobId.publicKey));
      }
    });
  });

  group("a commit that changes its committer's credential", () {
    test('is signed under the old one and leads to the new one', () async {
      final config = defaultConfig();
      final gid = await createGroup(config);
      await add(gid, config, bob, bobId);
      final renamed = TestIdentity.create('alice-renamed');

      final update = await alice.selfUpdateWithNewSigner(
        groupIdBytes: gid,
        oldSignerBytes: aliceId.signerBytes,
        newSignerBytes: renamed.signerBytes,
        newCredentialIdentity: renamed.credentialIdentity,
        newSignerPublicKey: renamed.publicKey,
      );
      await alice.mergePendingCommit(groupIdBytes: gid);

      final inspected = await bob.inspectMessage(
        groupIdBytes: gid,
        messageBytes: update.commit,
      );
      expect(identityOf(inspected.senderCredential!), equals('alice'));
      expect(
        identityOf(inspected.stagedCommitInfo!.committerCredential!),
        equals('alice-renamed'),
      );
      expect(
        inspected.stagedCommitInfo!.committerSignatureKey,
        equals(renamed.publicKey),
      );
    });
  });
}
