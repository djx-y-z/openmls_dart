import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// What an external join leaves in storage before anyone has accepted its
/// commit, and how a joiner whose commit lost gets back in.
void main() {
  setUpAll(() async {
    await Openmls.init();
  });

  for (final v2 in [false, true]) {
    final name = v2 ? 'joinGroupExternalCommitV2' : 'joinGroupExternalCommit';

    test('$name stores the group as joined, and a retry has to replace '
        'it', () async {
      final alice = await createTestEngine();
      final dave = await createTestEngine();
      final aliceId = TestIdentity.create('alice');
      final daveId = TestIdentity.create('dave');
      final created = await alice.createGroup(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
      );
      final gid = created.groupId;
      final groupInfo = await alice.exportGroupInfo(
        groupIdBytes: gid,
        signerBytes: aliceId.signerBytes,
      );
      final tree = await alice.exportRatchetTree(groupIdBytes: gid);

      Future<ExternalJoinResult> join({bool? replace}) => v2
          ? dave.joinGroupExternalCommitV2(
              config: defaultConfig(),
              groupInfoBytes: groupInfo,
              ratchetTreeBytes: tree,
              signerBytes: daveId.signerBytes,
              credentialIdentity: daveId.credentialIdentity,
              signerPublicKey: daveId.publicKey,
              skipLifetimeValidation: false,
              replaceStoredGroup: replace,
            )
          : dave.joinGroupExternalCommit(
              config: defaultConfig(),
              groupInfoBytes: groupInfo,
              ratchetTreeBytes: tree,
              signerBytes: daveId.signerBytes,
              credentialIdentity: daveId.credentialIdentity,
              signerPublicKey: daveId.publicKey,
              replaceStoredGroup: replace,
            );

      // The commit goes nowhere: Alice never sees it, as when the delivery
      // service gives the epoch to another commit.
      await join();
      final aliceEpoch = await alice.groupEpoch(groupIdBytes: gid);

      // Dave's engine is already in the epoch his commit would have made.
      expect(
        await dave.groupEpoch(groupIdBytes: gid),
        equals(aliceEpoch + BigInt.one),
      );
      expect(await dave.groupIsActive(groupIdBytes: gid), isTrue);
      expect(await dave.groupMembers(groupIdBytes: gid), hasLength(2));

      // A first join, and still the retry is refused: the attempt that lost
      // is the group stored under this ID.
      await expectLater(
        join,
        throwsA(
          isA<Object>().having(
            (e) => e.toString(),
            'message',
            contains('replaceStoredGroup'),
          ),
        ),
      );

      await join(replace: true);
      expect(await dave.groupIsActive(groupIdBytes: gid), isTrue);
    });
  }
}
