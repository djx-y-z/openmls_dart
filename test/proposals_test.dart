import 'dart:convert';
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

  group('proposals', () {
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

    test('propose and commit self-update', () async {
      final proposal = await alice.proposeSelfUpdate(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
      );
      expect(proposal.proposalMessage, isNotEmpty);

      final has = await alice.groupHasPendingProposals(
        groupIdBytes: groupIdBytes,
      );
      expect(has, isTrue);

      final commit = await alice.commitToPendingProposals(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
      );
      expect(commit.commit, isNotEmpty);

      await alice.mergePendingCommit(groupIdBytes: groupIdBytes);

      final epoch = await alice.groupEpoch(groupIdBytes: groupIdBytes);
      expect(epoch, equals(BigInt.from(1)));
    });
  });

  group('standalone proposals', () {
    late Uint8List groupIdBytes;

    setUp(() async {
      // Create group with Alice and Bob
      final result = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      groupIdBytes = result.groupId;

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
      await bob.joinGroupFromWelcome(
        config: defaultConfig(),
        welcomeBytes: addResult.welcome,
        signerBytes: bobId.signerBytes,
      );
    });

    test('propose add member', () async {
      final charlieId = TestIdentity.create('charlie');
      final charlie = await createTestEngine();
      final charlieKp = await charlie.createKeyPackage(
        ciphersuite: ciphersuite,
        signerBytes: charlieId.signerBytes,
        credentialIdentity: charlieId.credentialIdentity,
        signerPublicKey: charlieId.publicKey,
      );

      final proposal = await alice.proposeAdd(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        keyPackageBytes: charlieKp.keyPackageBytes,
      );
      expect(proposal.proposalMessage, isNotEmpty);

      // Check pending proposals
      final proposals = await alice.groupPendingProposals(
        groupIdBytes: groupIdBytes,
      );
      expect(proposals, hasLength(1));
      expect(proposals.first.proposalType, MlsProposalType.add);
    });

    test('propose remove member', () async {
      final bobIdx = await alice.groupMemberLeafIndex(
        groupIdBytes: groupIdBytes,
        credentialBytes: bobId.serializedCredential,
      );

      final proposal = await alice.proposeRemove(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        memberIndex: bobIdx!,
      );
      expect(proposal.proposalMessage, isNotEmpty);
    });

    test('propose remove member by credential', () async {
      final proposal = await alice.proposeRemoveMemberByCredential(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        credentialBytes: bobId.serializedCredential,
      );
      expect(proposal.proposalMessage, isNotEmpty);
    });

    test('propose custom proposal', () async {
      final proposal = await alice.proposeCustomProposal(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        proposalType: 0xF001, // private-use range
        payload: utf8.encode('custom-data'),
      );
      expect(proposal.proposalMessage, isNotEmpty);
    });

    test('a pending proposal is withdrawn by the reference its result '
        'carries, and only that one', () async {
      Future<ProposalResult> propose(int type) => alice.proposeCustomProposal(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        proposalType: type,
        payload: utf8.encode('custom-$type'),
      );
      final first = await propose(0xF001);
      final second = await propose(0xF002);
      // A SHA-256 suite's reference, as a variable-length vector: its length,
      // 32, then the hash.
      expect(first.proposalRef, hasLength(33));
      expect(first.proposalRef.first, 0x20);
      expect(first.proposalRef, isNot(equals(second.proposalRef)));

      await alice.removePendingProposal(
        groupIdBytes: groupIdBytes,
        proposalRefBytes: first.proposalRef,
      );
      final left = await alice.groupPendingProposals(
        groupIdBytes: groupIdBytes,
      );
      expect(left, hasLength(1));
      // It is gone: withdrawing it again finds nothing to take.
      await expectLater(
        alice.removePendingProposal(
          groupIdBytes: groupIdBytes,
          proposalRefBytes: first.proposalRef,
        ),
        throwsA(isA<Object>()),
      );
      await alice.removePendingProposal(
        groupIdBytes: groupIdBytes,
        proposalRefBytes: second.proposalRef,
      );
      expect(
        await alice.groupHasPendingProposals(groupIdBytes: groupIdBytes),
        isFalse,
      );
    });

    test("a custom proposal under a type that is not the application's own "
        'is refused, and nothing is stored', () async {
      Future<void> refused(List<int> types, String why) async {
        for (final type in types) {
          await expectLater(
            alice.proposeCustomProposal(
              groupIdBytes: groupIdBytes,
              signerBytes: aliceId.signerBytes,
              proposalType: type,
              payload: utf8.encode('not really custom'),
            ),
            throwsA(
              predicate(
                (e) =>
                    '$e'.contains("not a type of the application's own") &&
                    '$e'.contains(why),
              ),
            ),
            reason: 'type $type',
          );
        }
      }

      // What OpenMLS reads as its own: the types RFC 9420 registers, the
      // SelfRemove of the MLS extensions draft, and a GREASE value (RFC 9420
      // §13.5).
      await refused([
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        0x000a,
        0x0A0A,
      ], 'OpenMLS reads it as');
      // What it reads as custom, and MLS keeps for itself: 0x0000, which RFC
      // 9420 reserves, and 0x0008 and 0x0009, which the MLS extensions draft
      // takes. OpenMLS reads those two as its own only with its draft
      // extensions: should that change, this fails, and the documentation
      // has to follow.
      await refused([0, 8, 9], 'reserved for MLS');
      expect(
        await alice.groupHasPendingProposals(groupIdBytes: groupIdBytes),
        isFalse,
      );

      // The first number past them is the application's.
      final accepted = await alice.proposeCustomProposal(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        proposalType: 0x000b,
        payload: utf8.encode('custom'),
      );
      expect(accepted.proposalMessage, isNotEmpty);
    });

    test('propose self-update with a new signer', () async {
      final rotated = TestIdentity.create('alice-rotated');

      final proposal = await alice.proposeSelfUpdateWithNewSigner(
        groupIdBytes: groupIdBytes,
        oldSignerBytes: aliceId.signerBytes,
        newSignerBytes: rotated.signerBytes,
        newCredentialIdentity: rotated.credentialIdentity,
        newSignerPublicKey: rotated.publicKey,
      );
      expect(proposal.proposalMessage, isNotEmpty);

      final proposals = await alice.groupPendingProposals(
        groupIdBytes: groupIdBytes,
      );
      expect(proposals, hasLength(1));
      expect(proposals.first.proposalType, MlsProposalType.update);
    });

    test('a committed new-signer proposal rotates the leaf key', () async {
      final rotated = TestIdentity.create('alice-rotated');

      final proposal = await alice.proposeSelfUpdateWithNewSigner(
        groupIdBytes: groupIdBytes,
        oldSignerBytes: aliceId.signerBytes,
        newSignerBytes: rotated.signerBytes,
        newCredentialIdentity: rotated.credentialIdentity,
        newSignerPublicKey: rotated.publicKey,
      );

      // Bob is the one who commits it: an Update proposal has to be carried by
      // somebody else's commit, which is the whole reason the proposal form of
      // the key rotation exists next to selfUpdateWithNewSigner.
      final received = await bob.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: proposal.proposalMessage,
      );
      expect(received.messageType, ProcessedMessageType.proposal);
      expect(received.proposalType, MlsProposalType.update);

      final commit = await bob.commitToPendingProposals(
        groupIdBytes: groupIdBytes,
        signerBytes: bobId.signerBytes,
      );
      await alice.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: commit.commit,
      );

      // The envelope was signed by the old key, the leaf inside it by the new
      // one. After the commit, Alice's leaf carries the new key and credential.
      final leaf = await alice.groupOwnLeafNode(groupIdBytes: groupIdBytes);
      expect(leaf.signatureKey, equals(rotated.publicKey));
      expect(
        identityFromCredential(leaf.credential),
        equals(rotated.credentialIdentity),
      );

      // And the new signer is the one that works from here on.
      final msg = await alice.createMessage(
        groupIdBytes: groupIdBytes,
        signerBytes: rotated.signerBytes,
        message: utf8.encode('after rotation'),
      );
      final decoded = await bob.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: msg.ciphertext,
      );
      expect(
        utf8.decode(decoded.applicationMessage!),
        equals('after rotation'),
      );
    });

    test('propose self-update with a new signer and leaf parameters', () async {
      final rotated = TestIdentity.create('alice-rotated');
      final cred = MlsCredential.basic(identity: rotated.credentialIdentity);

      final proposal = await alice.proposeSelfUpdateWithNewSigner(
        groupIdBytes: groupIdBytes,
        oldSignerBytes: aliceId.signerBytes,
        newSignerBytes: rotated.signerBytes,
        newCredentialIdentity: rotated.credentialIdentity,
        newSignerPublicKey: rotated.publicKey,
        newCredentialBytes: cred.serialize(),
        leafNodeCapabilities: MlsCapabilities(
          versions: Uint16List.fromList([1]),
          ciphersuites: Uint16List.fromList([1]),
          extensions: Uint16List(0),
          proposals: Uint16List(0),
          credentials: Uint16List(0),
        ),
      );
      expect(proposal.proposalMessage, isNotEmpty);
    });

    test(
      'proposeSelfUpdateWithNewSigner rejects a malformed new signer',
      () async {
        expect(
          () => alice.proposeSelfUpdateWithNewSigner(
            groupIdBytes: groupIdBytes,
            oldSignerBytes: aliceId.signerBytes,
            newSignerBytes: Uint8List.fromList([0xFF, 0xFF]),
            newCredentialIdentity: utf8.encode('x'),
            newSignerPublicKey: aliceId.publicKey,
          ),
          throwsA(isA<Object>()),
        );
      },
    );
  });

  group('clear operations', () {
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

    test('clear pending proposals', () async {
      // Create a proposal
      await alice.proposeSelfUpdate(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
      );
      expect(
        await alice.groupHasPendingProposals(groupIdBytes: groupIdBytes),
        isTrue,
      );

      // Clear it
      await alice.clearPendingProposals(groupIdBytes: groupIdBytes);
      expect(
        await alice.groupHasPendingProposals(groupIdBytes: groupIdBytes),
        isFalse,
      );
    });

    test('clear pending commit does not error', () async {
      // Note: selfUpdate and commitToPendingProposals auto-merge in our API,
      // so there's no pending commit to clear. But clearPendingCommit should
      // not error even when there's nothing to clear.
      await alice.clearPendingCommit(groupIdBytes: groupIdBytes);

      final epoch = await alice.groupEpoch(groupIdBytes: groupIdBytes);
      expect(epoch, equals(BigInt.zero));
    });
  });

  group('PSK operations', () {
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

    Future<ProposalResult> propose() => alice.proposeExternalPsk(
      groupIdBytes: groupIdBytes,
      signerBytes: aliceId.signerBytes,
      pskId: utf8.encode('my-psk-id'),
    );

    Matcher failsSaying(String text) =>
        throwsA(isA<Object>().having((e) => '$e', 'message', contains(text)));

    Future<void> addBob() async {
      final bobKeyPackage = await bob.createKeyPackage(
        ciphersuite: ciphersuite,
        signerBytes: bobId.signerBytes,
        credentialIdentity: bobId.credentialIdentity,
        signerPublicKey: bobId.publicKey,
      );
      final added = await alice.addMembers(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        keyPackagesBytes: [bobKeyPackage.keyPackageBytes],
      );
      await alice.mergePendingCommit(groupIdBytes: groupIdBytes);
      await bob.joinGroupFromWelcome(
        config: defaultConfig(),
        welcomeBytes: added.welcome,
        signerBytes: bobId.signerBytes,
      );
    }

    Future<Uint8List> secret(MlsEngine engine) => engine.exportSecret(
      groupIdBytes: groupIdBytes,
      label: 'psk',
      context: Uint8List(0),
      keyLength: 32,
    );

    test('an external PSK both members stored takes them into the next '
        'epoch', () async {
      await addBob();
      final id = utf8.encode('my-psk-id');
      final key = testEncryptionKey();
      await alice.storeExternalPsk(pskId: id, psk: key);
      final proposal = await propose();
      final inspected = await bob.inspectMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: proposal.proposalMessage,
      );
      expect(inspected.proposalInfo!.externalPskId, id);

      await bob.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: proposal.proposalMessage,
      );
      final commit = await alice.commitToPendingProposals(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
      );
      Future<void> follow() => bob.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: commit.commit,
      );
      await expectLater(follow(), throwsA(isA<Object>()));
      await bob.storeExternalPsk(pskId: id, psk: key);
      await follow();

      expect(await secret(bob), await secret(alice));

      expect(await bob.deleteExternalPsk(pskId: id), isTrue);
      expect(await bob.deleteExternalPsk(pskId: id), isFalse);
    });

    test('an external PSK is proposed only if a commit could take it '
        'up', () async {
      await expectLater(propose(), failsSaying('storeExternalPsk'));

      final id = utf8.encode('my-psk-id');
      await expectLater(
        alice.storeExternalPsk(pskId: id, psk: Uint8List(0)),
        failsSaying('must not be empty'),
      );
      expect(
        await alice.groupHasPendingProposals(groupIdBytes: groupIdBytes),
        isFalse,
      );

      await alice.storeExternalPsk(pskId: id, psk: testEncryptionKey());
      await propose();
      final proposals = await alice.groupPendingProposals(
        groupIdBytes: groupIdBytes,
      );
      expect(proposals.single.proposalType, MlsProposalType.preSharedKey);
      expect(proposals.single.externalPskId, id);
      await alice.commitToPendingProposals(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
      );
    });

    test('a member without the key can commit without the proposal, and in '
        'no other way', () async {
      await addBob();
      await alice.storeExternalPsk(
        pskId: utf8.encode('my-psk-id'),
        psk: testEncryptionKey(),
      );
      await bob.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: (await propose()).proposalMessage,
      );

      await expectLater(
        bob.createMessage(
          groupIdBytes: groupIdBytes,
          signerBytes: bobId.signerBytes,
          message: utf8.encode('hello'),
        ),
        throwsA(isA<Object>()),
      );
      await expectLater(
        bob.selfUpdate(
          groupIdBytes: groupIdBytes,
          signerBytes: bobId.signerBytes,
        ),
        throwsA(isA<Object>()),
      );
      final commit = await bob.flexibleCommit(
        groupIdBytes: groupIdBytes,
        signerBytes: bobId.signerBytes,
        options: FlexibleCommitOptions(
          addKeyPackages: const [],
          removeIndices: Uint32List(0),
          forceSelfUpdate: true,
          consumePendingProposals: false,
          createGroupInfo: false,
          useRatchetTreeExtension: false,
        ),
      );
      await alice.processMessage(
        groupIdBytes: groupIdBytes,
        messageBytes: commit.commit,
      );
      expect(await secret(alice), await secret(bob));
    });

    test('get past resumption PSK at epoch 0', () async {
      // The resumption PSK for the current epoch is available
      final psk = await alice.getPastResumptionPsk(
        groupIdBytes: groupIdBytes,
        epoch: BigInt.zero,
      );
      expect(psk, isNotNull);
      expect(psk, isNotEmpty);
    });
  });

  group('group context extensions', () {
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

    test('propose group context extensions', () async {
      final ext = MlsExtension(
        extensionType: 0xFF01, // private-use range
        data: Uint8List.fromList(utf8.encode('ext-data')),
      );
      final proposal = await alice.proposeGroupContextExtensions(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        extensions: [ext],
      );
      expect(proposal.proposalMessage, isNotEmpty);

      final proposals = await alice.groupPendingProposals(
        groupIdBytes: groupIdBytes,
      );
      expect(proposals, hasLength(1));
      expect(
        proposals.first.proposalType,
        MlsProposalType.groupContextExtensions,
      );
    });

    test('update group context extensions via commit', () async {
      // Update with empty extensions (clears custom extensions)
      final result = await alice.updateGroupContextExtensions(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        extensions: [],
      );
      expect(result.commit, isNotEmpty);

      // updateGroupContextExtensions auto-merges, so epoch should advance
      final epoch = await alice.groupEpoch(groupIdBytes: groupIdBytes);
      expect(epoch, equals(BigInt.from(1)));
    });
  });

  group('set configuration', () {
    test('update group configuration', () async {
      final result = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      final groupIdBytes = result.groupId;

      // Set a new config (same ciphersuite, different wire format)
      final newConfig = defaultConfig();
      await alice.setConfiguration(
        groupIdBytes: groupIdBytes,
        config: newConfig,
      );

      // Should not error — group still works
      final active = await alice.groupIsActive(groupIdBytes: groupIdBytes);
      expect(active, isTrue);
    });
  });

  group('flexible commit', () {
    test('add member via flexible commit', () async {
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

      final options = FlexibleCommitOptions(
        addKeyPackages: [bobKp.keyPackageBytes],
        removeIndices: Uint32List(0),
        forceSelfUpdate: false,
        consumePendingProposals: true,
        createGroupInfo: true,
        useRatchetTreeExtension: true,
      );

      final result = await alice.flexibleCommit(
        groupIdBytes: groupIdBytes,
        signerBytes: aliceId.signerBytes,
        options: options,
      );
      expect(result.commit, isNotEmpty);
      expect(result.welcome, isNotEmpty);

      await alice.mergePendingCommit(groupIdBytes: groupIdBytes);

      final members = await alice.groupMembers(groupIdBytes: groupIdBytes);
      expect(members, hasLength(2));
    });
  });
}
