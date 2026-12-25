import 'dart:convert';
import 'dart:typed_data';

import 'package:openmls/openmls.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A member, or somebody who wants to become one.
class _Party {
  _Party(this.engine, this.id);

  final MlsEngine engine;
  final TestIdentity id;

  static Future<_Party> create(String name) async =>
      _Party(await createTestEngine(), TestIdentity.create(name));

  Future<Uint8List> keyPackage() async => (await engine.createKeyPackage(
    ciphersuite: ciphersuite,
    signerBytes: id.signerBytes,
    credentialIdentity: id.credentialIdentity,
    signerPublicKey: id.publicKey,
  )).keyPackageBytes;

  Future<void> joinFromWelcome(Uint8List welcome) => engine
      .joinGroupFromWelcome(config: defaultConfig(), welcomeBytes: welcome);

  Future<ExternalJoinResult> joinFromGroupInfo(
    Uint8List groupInfo, {
    bool v2 = false,
  }) => v2
      ? engine.joinGroupExternalCommitV2(
          config: defaultConfig(),
          groupInfoBytes: groupInfo,
          signerBytes: id.signerBytes,
          credentialIdentity: id.credentialIdentity,
          signerPublicKey: id.publicKey,
          skipLifetimeValidation: false,
        )
      : engine.joinGroupExternalCommit(
          config: defaultConfig(),
          groupInfoBytes: groupInfo,
          signerBytes: id.signerBytes,
          credentialIdentity: id.credentialIdentity,
          signerPublicKey: id.publicKey,
        );

  Future<ProcessedMessageResult> process(Uint8List group, Uint8List message) =>
      engine.processMessage(groupIdBytes: group, messageBytes: message);
}

/// What a call returns: messages for the other members, and what somebody new
/// joins from.
typedef _Made = ({
  List<Uint8List> messages,
  Uint8List? welcome,
  Uint8List? groupInfo,
});

_Made _added(AddMembersResult made) =>
    (messages: [made.commit], welcome: made.welcome, groupInfo: made.groupInfo);

_Made _committed(CommitResult made, {Uint8List? proposal}) => (
  messages: [?proposal, made.commit],
  welcome: made.welcome,
  groupInfo: made.groupInfo,
);

typedef _Call =
    Future<_Made> Function(_Party alice, Uint8List group, _Party erin);

/// A commit that brings [erin] in by taking up a pending proposal.
_Call _afterProposeAdd(
  Future<CommitResult> Function(_Party alice, Uint8List group) commit,
) => (alice, group, erin) async {
  final proposed = await alice.engine.proposeAdd(
    groupIdBytes: group,
    signerBytes: alice.id.signerBytes,
    keyPackageBytes: await erin.keyPackage(),
  );
  return _committed(
    await commit(alice, group),
    proposal: proposed.proposalMessage,
  );
};

/// Every call that commits as a member. Alice makes the commit, Carol is at
/// leaf 2, and Erin comes in with it.
final Map<String, _Call> _commits = {
  'addMembers': (alice, group, erin) async => _added(
    await alice.engine.addMembers(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
      keyPackagesBytes: [await erin.keyPackage()],
    ),
  ),
  'addMembersWithoutUpdate': (alice, group, erin) async => _added(
    await alice.engine.addMembersWithoutUpdate(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
      keyPackagesBytes: [await erin.keyPackage()],
    ),
  ),
  'swapMembers': (alice, group, erin) async => _added(
    await alice.engine.swapMembers(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
      removeIndices: [2],
      addKeyPackagesBytes: [await erin.keyPackage()],
    ),
  ),
  'flexibleCommit': (alice, group, erin) async => _committed(
    await alice.engine.flexibleCommit(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
      options: FlexibleCommitOptions(
        addKeyPackages: [await erin.keyPackage()],
        removeIndices: Uint32List(0),
        forceSelfUpdate: false,
        consumePendingProposals: true,
        createGroupInfo: true,
        useRatchetTreeExtension: true,
      ),
    ),
  ),
  'removeMembers': _afterProposeAdd(
    (alice, group) => alice.engine.removeMembers(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
      memberIndices: [2],
    ),
  ),
  'selfUpdate': _afterProposeAdd(
    (alice, group) => alice.engine.selfUpdate(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
    ),
  ),
  'selfUpdateWithNewSigner': _afterProposeAdd((alice, group) {
    final next = TestIdentity.create('alice');
    return alice.engine.selfUpdateWithNewSigner(
      groupIdBytes: group,
      oldSignerBytes: alice.id.signerBytes,
      newSignerBytes: next.signerBytes,
      newCredentialIdentity: next.credentialIdentity,
      newSignerPublicKey: next.publicKey,
    );
  }),
  'commitToPendingProposals': _afterProposeAdd(
    (alice, group) => alice.engine.commitToPendingProposals(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
    ),
  ),
  'updateGroupContextExtensions': _afterProposeAdd(
    (alice, group) => alice.engine.updateGroupContextExtensions(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
      extensions: [],
    ),
  ),
};

void main() {
  late _Party alice;
  late _Party bob;
  late _Party carol;
  late _Party dave;
  late _Party erin;
  late Uint8List group;

  setUpAll(() async {
    await Openmls.init();
  });

  setUp(() async {
    [alice, bob, carol, dave, erin] = await Future.wait([
      for (final name in ['alice', 'bob', 'carol', 'dave', 'erin'])
        _Party.create(name),
    ]);
    group = (await alice.engine.createGroup(
      config: defaultConfig(),
      signerBytes: alice.id.signerBytes,
      credentialIdentity: alice.id.credentialIdentity,
      signerPublicKey: alice.id.publicKey,
    )).groupId;
    final added = await alice.engine.addMembers(
      groupIdBytes: group,
      signerBytes: alice.id.signerBytes,
      keyPackagesBytes: [await bob.keyPackage(), await carol.keyPackage()],
    );
    await bob.joinFromWelcome(added.welcome);
  });

  /// Dave joins from [groupInfo], and the members read what he writes.
  Future<void> daveJoins(Uint8List groupInfo, List<_Party> members) async {
    final joined = await dave.joinFromGroupInfo(groupInfo);
    final hello = await dave.engine.createMessage(
      groupIdBytes: group,
      signerBytes: dave.id.signerBytes,
      message: utf8.encode('from outside'),
    );
    for (final member in members) {
      await member.process(group, joined.commit);
      final read = await member.process(group, hello.ciphertext);
      expect(utf8.decode(read.applicationMessage!), 'from outside');
    }
  }

  for (final MapEntry(key: name, value: call) in _commits.entries) {
    test('others join from the Welcome and the GroupInfo of $name', () async {
      final made = await call(alice, group, erin);
      await erin.joinFromWelcome(made.welcome!);
      for (final message in made.messages) {
        await bob.process(group, message);
      }
      await daveJoins(made.groupInfo!, [bob, erin]);
    });
  }

  for (final v2 in [false, true]) {
    final name = 'joinGroupExternalCommit${v2 ? 'V2' : ''}';
    test('others join from the GroupInfo of $name', () async {
      final made = await erin.joinFromGroupInfo(
        await alice.engine.exportGroupInfo(
          groupIdBytes: group,
          signerBytes: alice.id.signerBytes,
        ),
        v2: v2,
      );
      await bob.process(group, made.commit);
      await daveJoins(made.groupInfo!, [bob, erin]);
    });
  }
}
