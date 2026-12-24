import 'dart:typed_data';

import 'package:openmls/openmls.dart';
import 'package:openmls/src/rust/api/init.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(Openmls.init);

  // Shared byte arrays — Uint8List uses identity equality,
  // so we must share the same instance for "equal" tests.
  final b1 = Uint8List.fromList([1, 2, 3]);
  final b2 = Uint8List.fromList([4, 5, 6]);
  final b3 = Uint8List.fromList([7, 8, 9]);
  final b4 = Uint8List.fromList([10, 11, 12]);
  final bOther = Uint8List.fromList([99]);
  final u32 = Uint32List.fromList([0, 1]);
  final u16a = Uint16List.fromList([1]);
  final u16b = Uint16List.fromList([1]);
  final u16c = Uint16List(0);
  final u16d = Uint16List(0);
  final u16e = Uint16List.fromList([1]);

  group('api/init', () {
    test('initOpenmls accepts any library path', () {
      expect(() => initOpenmls(libraryPath: '/some/path'), returnsNormally);
    });

    test('initOpenmls accepts empty library path', () {
      expect(() => initOpenmls(libraryPath: ''), returnsNormally);
    });

    test('isOpenmlsInitialized returns true after init', () {
      expect(isOpenmlsInitialized(), isTrue);
    });
  });

  group('api/types', () {
    test('supportedCiphersuites returns all supported suites', () {
      // unorderedEquals asserts both membership and exact length — adding or
      // removing a suite requires updating exactly this one list.
      expect(
        supportedCiphersuites(),
        unorderedEquals(const [
          // MLS 1.0, IANA-registered (RFC 9420).
          MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
          MlsCiphersuite.mls128DhkemX25519Chacha20Poly1305Sha256Ed25519,
          MlsCiphersuite.mls128DhkemP256Aes128GcmSha256P256,
          MlsCiphersuite.mls256DhkemP384Aes256GcmSha384P384,
          // Experimental post-quantum, provisional code points.
          MlsCiphersuite.mls256XwingChacha20Poly1305Sha256Ed25519,
          MlsCiphersuite.mls192Mlkem1024Aes256GcmSha384P384,
          MlsCiphersuite.mls128Mlkem768X25519Aes256GcmSha384Ed25519,
          MlsCiphersuite.mls128Mlkem768X25519Aes128GcmSha256Ed25519,
          MlsCiphersuite.mls128Mlkem768Aes256GcmSha384P256,
          MlsCiphersuite.mls192Mlkem768Aes256GcmSha384Mldsa65,
          MlsCiphersuite.mls128Mlkem768X25519Chacha20Poly1305Sha384Mldsa44,
          MlsCiphersuite.mls256Mlkem1024Aes256GcmSha512Mldsa87,
          MlsCiphersuite.mls256Mlkem1024Aes256GcmSha384Mldsa87,
          MlsCiphersuite.mls128Mlkem768Aes256GcmSha384Ed25519,
        ]),
      );
    });

    test('supportedCiphersuites covers every MlsCiphersuite value', () {
      // The Rust-side bijection guard (api_list_matches_provider_support) ties
      // this list to the crypto provider. This ties it to the Dart enum: a
      // variant that exists but is never advertised would be dead API.
      expect(supportedCiphersuites(), unorderedEquals(MlsCiphersuite.values));
    });
  });

  group('MlsGroupConfig equality', () {
    test('equal configs', () {
      final cfg1 = MlsGroupConfig(
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        wireFormatPolicy: MlsWireFormatPolicy.ciphertext,
        useRatchetTreeExtension: true,
        maxPastEpochs: 0,
        paddingSize: 0,
        senderRatchetMaxOutOfOrder: 10,
        senderRatchetMaxForwardDistance: 1000,
        numberOfResumptionPsks: 0,
      );
      final cfg2 = MlsGroupConfig(
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        wireFormatPolicy: MlsWireFormatPolicy.ciphertext,
        useRatchetTreeExtension: true,
        maxPastEpochs: 0,
        paddingSize: 0,
        senderRatchetMaxOutOfOrder: 10,
        senderRatchetMaxForwardDistance: 1000,
        numberOfResumptionPsks: 0,
      );
      expect(cfg1, equals(cfg2));
      expect(cfg1.hashCode, equals(cfg2.hashCode));
      expect(cfg1, equals(cfg1));
    });

    test('unequal configs', () {
      final cfg1 = MlsGroupConfig(
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        wireFormatPolicy: MlsWireFormatPolicy.ciphertext,
        useRatchetTreeExtension: true,
        maxPastEpochs: 0,
        paddingSize: 0,
        senderRatchetMaxOutOfOrder: 10,
        senderRatchetMaxForwardDistance: 1000,
        numberOfResumptionPsks: 0,
      );
      final cfg2 = MlsGroupConfig(
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        wireFormatPolicy: MlsWireFormatPolicy.plaintext,
        useRatchetTreeExtension: true,
        maxPastEpochs: 0,
        paddingSize: 0,
        senderRatchetMaxOutOfOrder: 10,
        senderRatchetMaxForwardDistance: 1000,
        numberOfResumptionPsks: 0,
      );
      expect(cfg1, isNot(equals(cfg2)));
    });

    test('wrong type', () {
      final cfg = MlsGroupConfig(
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        wireFormatPolicy: MlsWireFormatPolicy.ciphertext,
        useRatchetTreeExtension: true,
        maxPastEpochs: 0,
        paddingSize: 0,
        senderRatchetMaxOutOfOrder: 10,
        senderRatchetMaxForwardDistance: 1000,
        numberOfResumptionPsks: 0,
      );
      // ignore: unrelated_type_equality_checks
      expect(cfg == 'not a config', isFalse);
    });
  });

  group('FlexibleCommitOptions equality', () {
    test('equal options', () {
      final kps = [b1];
      final o1 = FlexibleCommitOptions(
        addKeyPackages: kps,
        removeIndices: u32,
        forceSelfUpdate: false,
        consumePendingProposals: true,
        createGroupInfo: true,
        useRatchetTreeExtension: true,
      );
      final o2 = FlexibleCommitOptions(
        addKeyPackages: kps,
        removeIndices: u32,
        forceSelfUpdate: false,
        consumePendingProposals: true,
        createGroupInfo: true,
        useRatchetTreeExtension: true,
      );
      expect(o1, equals(o2));
      expect(o1.hashCode, equals(o2.hashCode));
      expect(o1, equals(o1));
    });

    test('unequal options', () {
      final kps = <Uint8List>[];
      final idx = Uint32List(0);
      final o1 = FlexibleCommitOptions(
        addKeyPackages: kps,
        removeIndices: idx,
        forceSelfUpdate: false,
        consumePendingProposals: true,
        createGroupInfo: true,
        useRatchetTreeExtension: true,
      );
      final o2 = FlexibleCommitOptions(
        addKeyPackages: kps,
        removeIndices: idx,
        forceSelfUpdate: true,
        consumePendingProposals: true,
        createGroupInfo: true,
        useRatchetTreeExtension: true,
      );
      expect(o1, isNot(equals(o2)));
    });
  });

  group('KeyPackageOptions equality', () {
    test('equal options', () {
      final o1 = KeyPackageOptions(lastResort: false);
      final o2 = KeyPackageOptions(lastResort: false);
      expect(o1, equals(o2));
      expect(o1.hashCode, equals(o2.hashCode));
      expect(o1, equals(o1));
    });

    test('unequal options', () {
      final o1 = KeyPackageOptions(lastResort: false);
      final o2 = KeyPackageOptions(lastResort: true);
      expect(o1, isNot(equals(o2)));
    });
  });

  group('MlsCapabilities equality', () {
    test('equal capabilities', () {
      final c1 = MlsCapabilities(
        versions: u16a,
        ciphersuites: u16b,
        extensions: u16c,
        proposals: u16d,
        credentials: u16e,
      );
      final c2 = MlsCapabilities(
        versions: u16a,
        ciphersuites: u16b,
        extensions: u16c,
        proposals: u16d,
        credentials: u16e,
      );
      expect(c1, equals(c2));
      expect(c1.hashCode, equals(c2.hashCode));
      expect(c1, equals(c1));
    });

    test('unequal capabilities', () {
      final c1 = MlsCapabilities(
        versions: u16a,
        ciphersuites: u16b,
        extensions: u16c,
        proposals: u16d,
        credentials: u16e,
      );
      final c2 = MlsCapabilities(
        versions: Uint16List.fromList([99]),
        ciphersuites: u16b,
        extensions: u16c,
        proposals: u16d,
        credentials: u16e,
      );
      expect(c1, isNot(equals(c2)));
    });
  });

  group('MlsExtension equality', () {
    test('equal extensions', () {
      final e1 = MlsExtension(extensionType: 1, data: b1);
      final e2 = MlsExtension(extensionType: 1, data: b1);
      expect(e1, equals(e2));
      expect(e1.hashCode, equals(e2.hashCode));
      expect(e1, equals(e1));
    });

    test('unequal extensions', () {
      final e1 = MlsExtension(extensionType: 1, data: b1);
      final e2 = MlsExtension(extensionType: 2, data: b1);
      expect(e1, isNot(equals(e2)));
    });
  });

  group('MlsGroupContextInfo equality', () {
    test('equal contexts', () {
      final c1 = MlsGroupContextInfo(
        groupId: b1,
        epoch: BigInt.one,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        treeHash: b2,
        confirmedTranscriptHash: b3,
        extensions: b4,
      );
      final c2 = MlsGroupContextInfo(
        groupId: b1,
        epoch: BigInt.one,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        treeHash: b2,
        confirmedTranscriptHash: b3,
        extensions: b4,
      );
      expect(c1, equals(c2));
      expect(c1.hashCode, equals(c2.hashCode));
      expect(c1, equals(c1));
    });

    test('unequal contexts', () {
      final c1 = MlsGroupContextInfo(
        groupId: b1,
        epoch: BigInt.one,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        treeHash: b2,
        confirmedTranscriptHash: b3,
        extensions: b4,
      );
      final c2 = MlsGroupContextInfo(
        groupId: b1,
        epoch: BigInt.two,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        treeHash: b2,
        confirmedTranscriptHash: b3,
        extensions: b4,
      );
      expect(c1, isNot(equals(c2)));
    });
  });

  group('MlsLeafNodeInfo equality', () {
    test('equal leaf nodes', () {
      final caps = MlsCapabilities(
        versions: u16a,
        ciphersuites: u16b,
        extensions: u16c,
        proposals: u16d,
        credentials: u16e,
      );
      final exts = <MlsExtension>[];
      final n1 = MlsLeafNodeInfo(
        credential: b1,
        signatureKey: b2,
        encryptionKey: b3,
        capabilities: caps,
        extensions: exts,
      );
      final n2 = MlsLeafNodeInfo(
        credential: b1,
        signatureKey: b2,
        encryptionKey: b3,
        capabilities: caps,
        extensions: exts,
      );
      expect(n1, equals(n2));
      expect(n1.hashCode, equals(n2.hashCode));
      expect(n1, equals(n1));
    });

    test('unequal leaf nodes', () {
      final caps = MlsCapabilities(
        versions: u16a,
        ciphersuites: u16b,
        extensions: u16c,
        proposals: u16d,
        credentials: u16e,
      );
      final n1 = MlsLeafNodeInfo(
        credential: b1,
        signatureKey: b2,
        encryptionKey: b3,
        capabilities: caps,
        extensions: [],
      );
      final n2 = MlsLeafNodeInfo(
        credential: bOther,
        signatureKey: b2,
        encryptionKey: b3,
        capabilities: caps,
        extensions: [],
      );
      expect(n1, isNot(equals(n2)));
    });
  });

  group('MlsMemberInfo equality', () {
    test('equal members', () {
      final m1 = MlsMemberInfo(index: 0, credential: b1, signatureKey: b2);
      final m2 = MlsMemberInfo(index: 0, credential: b1, signatureKey: b2);
      expect(m1, equals(m2));
      expect(m1.hashCode, equals(m2.hashCode));
      expect(m1, equals(m1));
    });

    test('unequal members', () {
      final m1 = MlsMemberInfo(index: 0, credential: b1, signatureKey: b2);
      final m2 = MlsMemberInfo(index: 1, credential: b1, signatureKey: b2);
      expect(m1, isNot(equals(m2)));
    });
  });

  group('MlsPendingProposalInfo equality', () {
    test('equal proposals', () {
      final p1 = MlsPendingProposalInfo(
        proposalType: MlsProposalType.add,
        senderIndex: 0,
      );
      final p2 = MlsPendingProposalInfo(
        proposalType: MlsProposalType.add,
        senderIndex: 0,
      );
      expect(p1, equals(p2));
      expect(p1.hashCode, equals(p2.hashCode));
      expect(p1, equals(p1));
    });

    test('unequal proposals', () {
      final p1 = MlsPendingProposalInfo(
        proposalType: MlsProposalType.add,
        senderIndex: 0,
      );
      final p2 = MlsPendingProposalInfo(
        proposalType: MlsProposalType.remove,
        senderIndex: 0,
      );
      expect(p1, isNot(equals(p2)));
    });
  });

  group('StagedCommitInfo equality', () {
    test('equal infos', () {
      final creds = [b1];
      final s1 = StagedCommitInfo(
        addCredentials: creds,
        removeIndices: u32,
        hasUpdate: false,
        selfRemoved: false,
        pskCount: 0,
      );
      final s2 = StagedCommitInfo(
        addCredentials: creds,
        removeIndices: u32,
        hasUpdate: false,
        selfRemoved: false,
        pskCount: 0,
      );
      expect(s1, equals(s2));
      expect(s1.hashCode, equals(s2.hashCode));
      expect(s1, equals(s1));
    });

    test('unequal infos', () {
      final creds = <Uint8List>[];
      final idx = Uint32List(0);
      final s1 = StagedCommitInfo(
        addCredentials: creds,
        removeIndices: idx,
        hasUpdate: false,
        selfRemoved: false,
        pskCount: 0,
      );
      final s2 = StagedCommitInfo(
        addCredentials: creds,
        removeIndices: idx,
        hasUpdate: true,
        selfRemoved: false,
        pskCount: 0,
      );
      expect(s1, isNot(equals(s2)));
    });
  });

  group('WelcomeInspectResult equality', () {
    test('equal results', () {
      final w1 = WelcomeInspectResult(
        groupId: b1,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        pskCount: 0,
        epoch: BigInt.one,
      );
      final w2 = WelcomeInspectResult(
        groupId: b1,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        pskCount: 0,
        epoch: BigInt.one,
      );
      expect(w1, equals(w2));
      expect(w1.hashCode, equals(w2.hashCode));
      expect(w1, equals(w1));
    });

    test('unequal results', () {
      final w1 = WelcomeInspectResult(
        groupId: b1,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        pskCount: 0,
        epoch: BigInt.one,
      );
      final w2 = WelcomeInspectResult(
        groupId: bOther,
        ciphersuite: MlsCiphersuite.mls128DhkemX25519Aes128GcmSha256Ed25519,
        pskCount: 0,
        epoch: BigInt.one,
      );
      expect(w1, isNot(equals(w2)));
    });
  });

  // --- engine.dart result types ---

  group('AddMembersResult equality', () {
    test('equal results', () {
      final r1 = AddMembersResult(commit: b1, welcome: b2);
      final r2 = AddMembersResult(commit: b1, welcome: b2);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = AddMembersResult(commit: b1, welcome: b2);
      final r2 = AddMembersResult(commit: bOther, welcome: b2);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('CommitResult equality', () {
    test('equal results', () {
      final r1 = CommitResult(commit: b1);
      final r2 = CommitResult(commit: b1);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = CommitResult(commit: b1);
      final r2 = CommitResult(commit: bOther);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('CreateGroupResult equality', () {
    test('equal results', () {
      final r1 = CreateGroupResult(groupId: b1);
      final r2 = CreateGroupResult(groupId: b1);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = CreateGroupResult(groupId: b1);
      final r2 = CreateGroupResult(groupId: bOther);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('CreateMessageResult equality', () {
    test('equal results', () {
      final r1 = CreateMessageResult(ciphertext: b1);
      final r2 = CreateMessageResult(ciphertext: b1);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = CreateMessageResult(ciphertext: b1);
      final r2 = CreateMessageResult(ciphertext: bOther);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('ExternalJoinResult equality', () {
    test('equal results', () {
      final r1 = ExternalJoinResult(groupId: b1, commit: b2);
      final r2 = ExternalJoinResult(groupId: b1, commit: b2);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = ExternalJoinResult(groupId: b1, commit: b2);
      final r2 = ExternalJoinResult(groupId: bOther, commit: b2);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('JoinGroupResult equality', () {
    test('equal results', () {
      final r1 = JoinGroupResult(groupId: b1);
      final r2 = JoinGroupResult(groupId: b1);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = JoinGroupResult(groupId: b1);
      final r2 = JoinGroupResult(groupId: bOther);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('KeyPackageResult equality', () {
    test('equal results', () {
      final r1 = KeyPackageResult(keyPackageBytes: b1);
      final r2 = KeyPackageResult(keyPackageBytes: b1);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = KeyPackageResult(keyPackageBytes: b1);
      final r2 = KeyPackageResult(keyPackageBytes: bOther);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('LeaveGroupResult equality', () {
    test('equal results', () {
      final r1 = LeaveGroupResult(message: b1);
      final r2 = LeaveGroupResult(message: b1);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = LeaveGroupResult(message: b1);
      final r2 = LeaveGroupResult(message: bOther);
      expect(r1, isNot(equals(r2)));
    });
  });

  group('ProcessedMessageInspectResult equality', () {
    test('equal results', () {
      final r1 = ProcessedMessageInspectResult(
        messageType: ProcessedMessageType.application,
        epoch: BigInt.one,
        applicationMessage: b1,
      );
      final r2 = ProcessedMessageInspectResult(
        messageType: ProcessedMessageType.application,
        epoch: BigInt.one,
        applicationMessage: b1,
      );
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = ProcessedMessageInspectResult(
        messageType: ProcessedMessageType.application,
        epoch: BigInt.one,
      );
      final r2 = ProcessedMessageInspectResult(
        messageType: ProcessedMessageType.stagedCommit,
        epoch: BigInt.one,
      );
      expect(r1, isNot(equals(r2)));
    });
  });

  group('ProcessedMessageResult equality', () {
    test('equal results', () {
      final r1 = ProcessedMessageResult(
        messageType: ProcessedMessageType.application,
        epoch: BigInt.one,
        hasStagedCommit: false,
        hasProposal: false,
      );
      final r2 = ProcessedMessageResult(
        messageType: ProcessedMessageType.application,
        epoch: BigInt.one,
        hasStagedCommit: false,
        hasProposal: false,
      );
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = ProcessedMessageResult(
        messageType: ProcessedMessageType.application,
        epoch: BigInt.one,
        hasStagedCommit: false,
        hasProposal: false,
      );
      final r2 = ProcessedMessageResult(
        messageType: ProcessedMessageType.application,
        epoch: BigInt.one,
        hasStagedCommit: true,
        hasProposal: false,
      );
      expect(r1, isNot(equals(r2)));
    });
  });

  group('ProposalResult equality', () {
    test('equal results', () {
      final r1 = ProposalResult(proposalMessage: b1, proposalRef: b1);
      final r2 = ProposalResult(proposalMessage: b1, proposalRef: b1);
      expect(r1, equals(r2));
      expect(r1.hashCode, equals(r2.hashCode));
      expect(r1, equals(r1));
    });

    test('unequal results', () {
      final r1 = ProposalResult(proposalMessage: b1, proposalRef: b1);
      final r2 = ProposalResult(proposalMessage: bOther, proposalRef: b1);
      expect(r1, isNot(equals(r2)));
      final r3 = ProposalResult(proposalMessage: b1, proposalRef: bOther);
      expect(r1, isNot(equals(r3)));
    });
  });

  group('cross-type equality', () {
    test('different types are not equal', () {
      final create = CreateGroupResult(groupId: b1);
      final join = JoinGroupResult(groupId: b1);
      // ignore: unrelated_type_equality_checks
      expect(create == join, isFalse);
      // ignore: unrelated_type_equality_checks
      expect(create == 'string', isFalse);
      // ignore: unrelated_type_equality_checks
      expect(create == 42, isFalse);
    });
  });
}
