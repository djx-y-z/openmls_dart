import 'dart:typed_data';

import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A list of ciphersuites given in capabilities may name only the suites this
/// build runs: whoever reads the leaf may pick any of them for a group.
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

  Future<CreateGroupResult> createListing(List<int> ciphersuites) =>
      alice.createGroupWithBuilder(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
        capabilities: MlsCapabilities(
          versions: Uint16List(0),
          ciphersuites: Uint16List.fromList(ciphersuites),
          extensions: Uint16List(0),
          proposals: Uint16List(0),
          credentials: Uint16List(0),
        ),
      );

  for (final (codePoint, what) in [
    // MLS_256_DHKEMP521_AES256GCM_SHA512_P521: OpenMLS knows it, this build
    // does not run it.
    ('0x0005', 'a suite this build does not run'),
    // mls128Mlkem768X25519Aes128GcmSha256Ed25519, 0x0010 since openmls 0.10.
    ('0x004f', 'the code point a suite had up to 4.2.0'),
  ]) {
    test('$what is refused, and the error names it', () async {
      await expectLater(
        createListing([0x0001, int.parse(codePoint)]),
        throwsA(
          isA<Object>().having(
            (e) => '$e',
            'message',
            stringContainsInOrder([codePoint, 'supportedCiphersuites()']),
          ),
        ),
      );
    });
  }

  for (final v2 in [false, true]) {
    final name = v2 ? 'joinGroupExternalCommitV2' : 'joinGroupExternalCommit';

    test('$name gets into a group whose context has an extension type of the '
        "application's once the leaf lists it", () async {
      const appExtension = 0xff01; // private use
      final listed = MlsCapabilities(
        versions: Uint16List(0),
        ciphersuites: Uint16List(0),
        extensions: Uint16List.fromList([appExtension]),
        proposals: Uint16List(0),
        credentials: Uint16List(0),
      );
      final group = (await alice.createGroupWithBuilder(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
        groupContextExtensions: [
          MlsExtension(
            extensionType: appExtension,
            data: Uint8List.fromList([1, 2, 3]),
          ),
        ],
        capabilities: listed,
      )).groupId;
      final groupInfo = await alice.exportGroupInfo(
        groupIdBytes: group,
        signerBytes: aliceId.signerBytes,
      );
      final tree = await alice.exportRatchetTree(groupIdBytes: group);

      final bob = await createTestEngine();
      final bobId = TestIdentity.create('bob');
      Future<ExternalJoinResult> join([MlsCapabilities? capabilities]) => v2
          ? bob.joinGroupExternalCommitV2(
              config: defaultConfig(),
              groupInfoBytes: groupInfo,
              ratchetTreeBytes: tree,
              signerBytes: bobId.signerBytes,
              credentialIdentity: bobId.credentialIdentity,
              signerPublicKey: bobId.publicKey,
              skipLifetimeValidation: false,
              leafNodeCapabilities: capabilities,
            )
          : bob.joinGroupExternalCommit(
              config: defaultConfig(),
              groupInfoBytes: groupInfo,
              ratchetTreeBytes: tree,
              signerBytes: bobId.signerBytes,
              credentialIdentity: bobId.credentialIdentity,
              signerPublicKey: bobId.publicKey,
              leafNodeCapabilities: capabilities,
            );

      await expectLater(join(), throwsA(isA<Object>()));
      final joined = await join(listed);
      await alice.processMessage(
        groupIdBytes: group,
        messageBytes: joined.commit,
      );
      expect(await alice.groupMembers(groupIdBytes: group), hasLength(2));
      final leaf = await bob.groupOwnLeafNode(groupIdBytes: group);
      expect(leaf.capabilities.extensions, [appExtension]);
    });
  }

  test('a list of suites this build runs is accepted', () async {
    final created = await createListing([0x0001, 0x0007, 0x0010]);
    final leaf = await alice.groupOwnLeafNode(groupIdBytes: created.groupId);
    expect(leaf.capabilities.ciphersuites, [0x0001, 0x0007, 0x0010]);
  });
}
