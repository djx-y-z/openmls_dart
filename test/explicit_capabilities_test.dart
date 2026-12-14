import 'dart:typed_data';

import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Explicit capabilities may list only the ciphersuites this build runs:
/// peers may pick any suite a leaf lists.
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

  MlsCapabilities listing(List<int> ciphersuites) => MlsCapabilities(
    versions: Uint16List(0),
    ciphersuites: Uint16List.fromList(ciphersuites),
    extensions: Uint16List(0),
    proposals: Uint16List(0),
    credentials: Uint16List(0),
  );

  Future<CreateGroupResult> createListing(List<int> ciphersuites) =>
      alice.createGroupWithBuilder(
        config: defaultConfig(),
        signerBytes: aliceId.signerBytes,
        credentialIdentity: aliceId.credentialIdentity,
        signerPublicKey: aliceId.publicKey,
        capabilities: listing(ciphersuites),
      );

  test('a suite this build cannot run is refused, and named', () async {
    // MLS_256_DHKEMP521_AES256GCM_SHA512_P521: OpenMLS knows it, this build
    // does not run it.
    await expectLater(
      createListing([0x0001, 0x0005]),
      throwsA(
        isA<Object>().having(
          (e) => e.toString(),
          'message',
          allOf(contains('0x0005'), contains('supportedCiphersuites()')),
        ),
      ),
    );
  });

  test('a list of suites this build runs is accepted', () async {
    final created = await createListing([0x0001, 0x0003]);
    final leaf = await alice.groupOwnLeafNode(groupIdBytes: created.groupId);
    expect(leaf.capabilities.ciphersuites, [0x0001, 0x0003]);
  });
}
