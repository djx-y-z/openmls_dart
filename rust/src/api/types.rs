//! Shared enums and value types for the OpenMLS FRB API.

use openmls::prelude::*;

/// MLS ciphersuite selection.
///
/// The `Dhkem` variants (0x0001, 0x0002, 0x0003 and 0x0007) are IANA-registered
/// MLS 1.0 ciphersuites (RFC 9420 §17.1) and are the right choice for
/// interoperable deployments.
///
/// # The post-quantum suites are experimental
///
/// Every other variant is a post-quantum or hybrid suite. Eight come from
/// [draft-ietf-mls-pq-ciphersuites][draft], and carry the code points its
/// revision 08 asks IANA to register. Two are not in that draft:
/// `mls256XwingChacha20Poly1305Sha256Ed25519`, from an expired individual
/// draft, and `mls256Mlkem1024Aes256GcmSha512Mldsa87`, which it dropped and
/// which keeps a value of OpenMLS's own. They share these limitations, and
/// each carries the full warning on its own documentation:
///
/// - **The code points are provisional and not registered with IANA.** They may
///   be renumbered or withdrawn. The numeric value is stated on each variant so
///   that a renumbering is visible in a diff rather than silent.
/// - **Interoperability is limited** to stacks implementing the same draft
///   revision — in practice, OpenMLS-based ones of the same version line.
/// - **Groups created on these suites may not survive an update of this
///   package**, and may need migrating once an official IANA-registered
///   post-quantum suite is standardized.
/// - The underlying ML-KEM / ML-DSA / X-Wing implementations are pre-1.0.
///
/// [draft]: https://datatracker.ietf.org/doc/draft-ietf-mls-pq-ciphersuites
pub enum MlsCiphersuite {
    /// DH KEM X25519 | AES-GCM 128 | SHA2-256 | Ed25519 (0x0001).
    ///
    /// IANA-registered, RFC 9420. The recommended default.
    Mls128DhkemX25519Aes128gcmSha256Ed25519,
    /// DH KEM X25519 | ChaCha20Poly1305 | SHA2-256 | Ed25519 (0x0003).
    ///
    /// IANA-registered, RFC 9420.
    Mls128DhkemX25519Chacha20poly1305Sha256Ed25519,
    /// DH KEM P-256 | AES-GCM 128 | SHA2-256 | ECDSA P-256 (0x0002).
    ///
    /// IANA-registered, RFC 9420.
    Mls128DhkemP256Aes128gcmSha256P256,
    /// **Experimental** hybrid post-quantum ciphersuite based on the X-Wing
    /// KEM (ML-KEM-768 + X25519, draft-connolly-cfrg-xwing-kem-06).
    ///
    /// Provides protection against harvest-now-decrypt-later attacks within
    /// closed deployments. Important limitations:
    ///
    /// - The ciphersuite value (0x004D) is **not registered with IANA** and
    ///   comes from an expired individual draft. Interoperability is limited
    ///   to OpenMLS-based stacks (and ts-mls).
    /// - When an official IANA-registered post-quantum suite is standardized,
    ///   groups using this suite will need to migrate to it.
    /// - The underlying libcrux KEM implementation is pre-1.0 (its ML-KEM
    ///   source is formally verified, but compiled executables carry no
    ///   side-channel-resistance verification).
    ///
    /// This is the only suite whose HPKE operations are delegated to the
    /// libcrux provider; every other suite runs on RustCrypto. The SHAKE256
    /// that derives the key pairs of a commit is libcrux's on every
    /// post-quantum suite.
    Mls256XwingChacha20poly1305Sha256Ed25519,

    // ---------------------------------------------------------------------
    // draft-ietf-mls-pq-ciphersuites. Appended, never reordered: these values
    // cross the FFI boundary by index, so the four above must keep theirs.
    // ---------------------------------------------------------------------
    /// **Experimental** ML-KEM-1024 | AES-GCM 256 | SHA2-384 | ECDSA P-384
    /// (0x0017, provisional).
    ///
    /// Pure post-quantum KEM with a classical signature — no hybrid KEM, so it
    /// carries no classical fallback if ML-KEM is broken. Provisional code
    /// point; see the type-level documentation.
    Mls192Mlkem1024Aes256gcmSha384P384,
    /// **Experimental** ML-KEM-768 + X25519 | AES-GCM 256 | SHA2-384 | Ed25519
    /// (0x0011, provisional).
    ///
    /// Hybrid KEM (the same construction as X-Wing) with a classical signature.
    /// Provisional code point; see the type-level documentation.
    Mls128Mlkem768x25519Aes256gcmSha384Ed25519,
    /// **Experimental** ML-KEM-768 + X25519 | AES-GCM 128 | SHA2-256 | Ed25519
    /// (0x0010, provisional).
    ///
    /// Hybrid KEM (the same construction as X-Wing) with a classical signature.
    /// Provisional code point; see the type-level documentation.
    Mls128Mlkem768x25519Aes128gcmSha256Ed25519,
    /// **Experimental** ML-KEM-768 | AES-GCM 256 | SHA2-384 | ECDSA P-256
    /// (0x0016, provisional).
    ///
    /// Pure post-quantum KEM with a classical signature — no hybrid KEM, so it
    /// carries no classical fallback if ML-KEM is broken. Provisional code
    /// point; see the type-level documentation.
    Mls128Mlkem768Aes256gcmSha384P256,
    /// **Experimental** ML-KEM-768 | AES-GCM 256 | SHA2-384 | ML-DSA-65
    /// (0x0021, provisional).
    ///
    /// Post-quantum KEM *and* signature — no classical fallback in either.
    /// Provisional code point; see the type-level documentation.
    Mls192Mlkem768Aes256gcmSha384Mldsa65,
    /// **Experimental** ML-KEM-768 + X25519 | ChaCha20Poly1305 | SHA2-384 |
    /// ML-DSA-44 (0x0020, provisional).
    ///
    /// Hybrid KEM (the same construction as X-Wing) with a post-quantum
    /// signature. Provisional code point; see the type-level documentation.
    Mls128Mlkem768x25519Chacha20poly1305Sha384Mldsa44,
    /// **Experimental** ML-KEM-1024 | AES-GCM 256 | SHA2-512 | ML-DSA-87
    /// (0x0906, a value of OpenMLS's own; the draft has the SHA-384 suite below
    /// in its place).
    ///
    /// The strongest suite offered: post-quantum KEM *and* signature at the
    /// 256-bit security level — and correspondingly the largest key material
    /// and the slowest. No classical fallback in either primitive. Provisional
    /// code point; see the type-level documentation.
    Mls256Mlkem1024Aes256gcmSha512Mldsa87,
    /// **Experimental** ML-KEM-1024 | AES-GCM 256 | SHA2-384 | ML-DSA-87
    /// (0x0022, provisional).
    ///
    /// As `mls256Mlkem1024Aes256GcmSha512Mldsa87` but with SHA2-384.
    /// Post-quantum KEM *and* signature; no classical fallback in either.
    /// Provisional code point; see the type-level documentation.
    Mls256Mlkem1024Aes256gcmSha384Mldsa87,
    /// **Experimental** ML-KEM-768 | AES-GCM 256 | SHA2-384 | Ed25519
    /// (0x0015, provisional).
    ///
    /// Pure post-quantum KEM with a classical signature — no hybrid KEM, so it
    /// carries no classical fallback if ML-KEM is broken. Provisional code
    /// point; see the type-level documentation.
    Mls128Mlkem768Aes256gcmSha384Ed25519,

    // Also appended, for the same reason, and so apart from the other
    // registered suites.
    /// DH KEM P-384 | AES-GCM 256 | SHA2-384 | ECDSA P-384 (0x0007).
    ///
    /// IANA-registered, RFC 9420.
    Mls256DhkemP384Aes256gcmSha384P384,
}

/// Wire format policy for MLS messages.
pub enum MlsWireFormatPolicy {
    Plaintext,
    Ciphertext,
}

/// Type of a processed incoming message.
pub enum ProcessedMessageType {
    Application,
    Proposal,
    StagedCommit,
}

/// MLS proposal types.
pub enum MlsProposalType {
    Add,
    Remove,
    Update,
    PreSharedKey,
    /// Ends the group in favour of a successor with other parameters. This
    /// package has no call that creates or joins the successor.
    ///
    /// A commit made here leaves such a proposal out, whoever sent it. Once a
    /// commit of another member that carries one is applied, the group is
    /// closed for good and `groupIsActive` returns false.
    Reinit,
    ExternalInit,
    GroupContextExtensions,
    Custom,
}

/// Information about a group member.
pub struct MlsMemberInfo {
    pub index: u32,
    /// TLS-serialized Credential. Deserialize with `MlsCredential.deserialize()`.
    pub credential: Vec<u8>,
    pub signature_key: Vec<u8>,
}

/// An MLS extension (type + data).
pub struct MlsExtension {
    pub extension_type: u16,
    pub data: Vec<u8>,
}

/// Information about a pending proposal in the group.
pub struct MlsPendingProposalInfo {
    /// The type of proposal.
    pub proposal_type: MlsProposalType,
    /// Sender's leaf index (if sender is a group member).
    pub sender_index: Option<u32>,
    /// For a pre-shared key proposal, the ID of the external key it asks for,
    /// which `storeExternalPsk` takes. `None` for any other proposal, and for a
    /// key that MLS derives itself.
    pub external_psk_id: Option<Vec<u8>>,
}

/// Capabilities advertised by a leaf node.
///
/// All fields are lists of u16 values representing the supported types.
///
/// An **empty** list is not "advertise nothing": it stands for what the leaf
/// uses itself, which is the least a valid leaf can advertise. A list that is
/// not empty is advertised as given and has to cover what the leaf uses. A
/// leaf that leaves some of it out would be refused by every other member, so
/// the call that would create it fails instead.
pub struct MlsCapabilities {
    /// Supported protocol versions (1 = MLS 1.0). Empty: MLS 1.0. A list that
    /// leaves MLS 1.0 out gets it added, since there is no other version yet.
    pub versions: Vec<u16>,
    /// Supported ciphersuites, as raw MLS code points. Empty: the one
    /// ciphersuite the leaf is for.
    ///
    /// Members check this list against their group's own ciphersuite and
    /// nothing else, so a leaf needs no other entry. List more to tell whoever
    /// reads the leaf that this client can take part in groups on those
    /// ciphersuites too, and include the leaf's own.
    ///
    /// A list you give may name only what `supportedCiphersuites` returns
    /// (each `MlsCiphersuite` value's documentation has its code point). A
    /// suite this build does not run, such as 0x0005, is refused: whoever reads
    /// the leaf may pick any suite it lists. Read back from a leaf, the list is
    /// whatever that leaf advertises.
    pub ciphersuites: Vec<u16>,
    /// Supported extension types. Empty: the types of the extensions the leaf,
    /// and the key package around it, carry.
    ///
    /// Extensions of the application's own in a group's context are not among
    /// those: a client has to list their types to create or join such a group.
    pub extensions: Vec<u16>,
    /// Supported proposal types. Empty: none beyond those every MLS client
    /// supports.
    pub proposals: Vec<u16>,
    /// Supported credential types. Empty: the type of the leaf's own
    /// credential. In a group whose members use several types, every leaf has
    /// to list them all.
    pub credentials: Vec<u16>,
}

/// Options for creating a key package with the builder API.
pub struct KeyPackageOptions {
    /// Lifetime in seconds. None = default (84 days).
    pub lifetime_seconds: Option<u64>,
    /// Mark as last-resort key package.
    ///
    /// The key package then carries the last_resort extension (`0x000a`), and
    /// RFC 9420 (§10) requires every extension of a key package to be listed
    /// among its leaf's capabilities: that type is added to `capabilities`, or
    /// to the defaults when none are given.
    pub last_resort: bool,
    /// Custom capabilities. None = what the leaf uses itself, as for an empty
    /// list in `MlsCapabilities`.
    pub capabilities: Option<MlsCapabilities>,
    /// Extensions on the leaf node.
    pub leaf_node_extensions: Option<Vec<MlsExtension>>,
    /// Extensions on the key package itself.
    pub key_package_extensions: Option<Vec<MlsExtension>>,
}

/// Information extracted from a Welcome message before joining.
pub struct WelcomeInspectResult {
    /// The group ID the Welcome is for.
    pub group_id: Vec<u8>,
    /// The ciphersuite used by the group.
    pub ciphersuite: MlsCiphersuite,
    /// Number of PSKs required to join. This engine has all of them: a Welcome
    /// that needs one it has not cannot be inspected either.
    pub psk_count: u32,
    /// The group epoch at time of Welcome.
    pub epoch: u64,
}

/// What `welcomeGroupInfoExtensions` read from a Welcome.
pub struct WelcomeGroupInfoExtensions {
    /// The extensions in the Welcome's GroupInfo, the ratchet tree and
    /// external public key extensions aside.
    pub extensions: Vec<MlsExtension>,
    /// The member that signed the GroupInfo, as the ratchet tree that came
    /// with the Welcome has it: its leaf index, credential and signature key.
    ///
    /// The signature proves the extensions are what this member wrote, not
    /// who the member is. Usually it is the committer. But any member of the
    /// new epoch can sign a Welcome that passes, and anyone holding one of
    /// this client's key packages can invite it into a group of their own.
    ///
    /// Authenticate the member by `signatureKey`, which the signature binds,
    /// before acting on the extensions. A basic credential's identity is
    /// whatever its owner claims.
    pub signer: MlsMemberInfo,
}

/// Full information about the own leaf node.
pub struct MlsLeafNodeInfo {
    /// TLS-serialized Credential. Deserialize with `MlsCredential.deserialize()`.
    pub credential: Vec<u8>,
    pub signature_key: Vec<u8>,
    pub encryption_key: Vec<u8>,
    pub capabilities: MlsCapabilities,
    pub extensions: Vec<MlsExtension>,
}

/// Full group context information.
pub struct MlsGroupContextInfo {
    pub group_id: Vec<u8>,
    pub epoch: u64,
    pub ciphersuite: MlsCiphersuite,
    pub tree_hash: Vec<u8>,
    pub confirmed_transcript_hash: Vec<u8>,
    /// All extensions of the group context, encoded as one list:
    /// `decodeGroupContextExtensions` takes it apart.
    pub extensions: Vec<u8>,
}

/// Information about a staged commit before merging.
// The fields after `psk_count` default to empty, so code that builds one
// itself (a test double) keeps compiling; the struct-level attribute is what
// lets the fields carry `#[frb(..)]`.
#[flutter_rust_bridge::frb]
pub struct StagedCommitInfo {
    /// TLS-serialized Credentials of members being added.
    pub add_credentials: Vec<Vec<u8>>,
    /// Leaf indices of members being removed, in the epoch the commit ends.
    /// Once the commit is applied a member it adds may hold one of them:
    /// tell who was removed by `removeCredentials`.
    pub remove_indices: Vec<u32>,
    /// Whether a self-update is included.
    pub has_update: bool,
    /// Whether the local member was removed.
    pub self_removed: bool,
    /// Number of PSK proposals.
    pub psk_count: u32,
    /// TLS-serialized Credentials of the members being removed, as they stood
    /// before the commit — one per entry of `remove_indices`, in the same
    /// order. After the merge those leaves are gone, so this is where an
    /// application learns *whose* device a Remove takes out.
    #[frb(default = [])]
    pub remove_credentials: Vec<Vec<u8>>,
    /// Every proposal the commit applies, with who proposed it. A commit can
    /// carry proposals by reference from other members, so the committer is
    /// not necessarily the author of each change: an access-control policy
    /// judges each proposal by its own sender.
    #[frb(default = [])]
    pub proposals: Vec<StagedProposalInfo>,
    /// The committer's new leaf credential when the commit has an update
    /// path, TLS-serialized. A path can replace the committer's credential,
    /// which an application binding credentials to identities must check.
    pub committer_credential: Option<Vec<u8>>,
    /// The signature key in that leaf, which the credential has to be checked
    /// with: anyone can put another's name in a credential, and only the
    /// application can tell whose key it is. For a commit from outside the
    /// group, nothing else shows the joiner's key before the commit is applied.
    pub committer_signature_key: Option<Vec<u8>>,
    /// The extensions of the group context the commit leads to — whether or
    /// not it carries a GroupContextExtensions proposal — so an application
    /// can check what it binds there (the head of an access-control list,
    /// say) before accepting the commit.
    ///
    /// Every extension, including the types OpenMLS interprets itself:
    /// `RequiredCapabilities` (0x0003), `ExternalSenders` (0x0005), … — each
    /// in its wire form, as `MlsExtension` takes it. The data was chosen by
    /// the committer and is not vouched for by anyone else.
    #[frb(default = [])]
    pub group_context_extensions: Vec<MlsExtension>,
    /// The external senders the group context the commit leads to admits —
    /// its `ExternalSenders` extension, decoded. Each may send proposals
    /// (adds and removes among them) without being a member, so a change
    /// here hands that power to a new party: compare it with the current
    /// group context before accepting the commit.
    #[frb(default = [])]
    pub external_senders: Vec<MlsExternalSenderInfo>,
}

/// One proposal of a staged commit, or a proposal inspected on its own.
///
/// Everything here except `sender` and `affectedMember` is what the proposer
/// claims. MLS proves *who signed* it, not that a credential names who it says
/// it does: binding a credential to an identity is the application's job.
pub struct StagedProposalInfo {
    pub proposal_type: MlsProposalType,
    /// The proposer's leaf index when a group member proposed it; `None` for
    /// an external sender or a new member — `sender` tells those apart. It is
    /// an index in the epoch the commit ends: once the commit is applied the
    /// same leaf may hold another member, so tell the proposer by
    /// `senderMember`.
    pub sender_index: Option<u32>,
    /// Who proposed it, external senders and new members included.
    pub sender: MlsSenderInfo,
    /// The member that proposed it, as this client's own tree has it before
    /// the change — its credential and signature key. `None` for an external
    /// sender or a new member. Unlike `senderIndex`, it still names the
    /// proposer after the commit is applied, when that leaf may have been
    /// removed and given to another member.
    pub sender_member: Option<MlsMemberInfo>,
    /// Whether the commit carries it by reference — a proposal sent earlier
    /// on its own — rather than inline.
    pub by_reference: bool,
    /// The leaf node the proposal introduces: the new member's for an Add,
    /// the proposer's replacement leaf for an Update — its credential,
    /// signature key and encryption key. OpenMLS does not check that an
    /// Update keeps the proposer's identity; compare this credential with
    /// `affectedMember`'s.
    pub leaf: Option<MlsLeafNodeInfo>,
    /// The member the proposal acts on, as this client's own tree has it
    /// before the change: the member being removed for a Remove, the member
    /// whose leaf an Update replaces.
    pub affected_member: Option<MlsMemberInfo>,
    /// The extensions a GroupContextExtensions proposal sets, every type
    /// included, in wire form.
    pub extensions: Vec<MlsExtension>,
    /// The ID of the external pre-shared key a PreSharedKey proposal names: the
    /// one `storeExternalPsk` has to have stored before the commit.
    pub external_psk_id: Option<Vec<u8>>,
}

/// Who sent a message or a proposal.
pub enum MlsSenderKind {
    /// A member of the group; the index is its leaf index.
    Member,
    /// A party listed in the group's `ExternalSenders` extension, not a
    /// member; the index is its position in that list.
    External,
    /// A new member proposing to add itself (an external join proposal).
    NewMemberProposal,
    /// A new member joining through an external commit.
    NewMemberCommit,
}

/// The sender of a message or a proposal, as MLS authenticated it.
pub struct MlsSenderInfo {
    pub kind: MlsSenderKind,
    /// The leaf index for `member`, in the epoch the message was sent in: for
    /// the proposals of a commit, the epoch before the commit, after which
    /// the same leaf may hold another member. For `external`, the position in the
    /// `ExternalSenders` extension of the group context the message was sent
    /// in, which OpenMLS verified it against — for the proposals of a commit,
    /// the context before the commit, not the list
    /// `StagedCommitInfo.externalSenders` reports, which is the one after it.
    /// `None` for a new member.
    pub index: Option<u32>,
}

/// One entry of an `ExternalSenders` group context extension.
pub struct MlsExternalSenderInfo {
    /// TLS-serialized Credential. Deserialize with `MlsCredential.deserialize()`.
    pub credential: Vec<u8>,
    pub signature_key: Vec<u8>,
}

/// Options for the flexible commit builder.
// The struct-level attribute is what lets a field carry `#[frb(..)]`: it
// rewrites them before rustc sees them, which a field attribute alone cannot.
#[flutter_rust_bridge::frb]
pub struct FlexibleCommitOptions {
    /// TLS-serialized KeyPackages to add.
    pub add_key_packages: Vec<Vec<u8>>,
    /// Leaf indices to remove.
    pub remove_indices: Vec<u32>,
    /// Force a self-update even if no other proposals.
    pub force_self_update: bool,
    /// Whether the commit takes up the pending proposals, whoever sent them,
    /// except a ReInit. Those it leaves out are gone once it is applied, at every
    /// member: a proposal is for one epoch.
    pub consume_pending_proposals: bool,
    /// The new extensions of the group context: the whole list, as
    /// `updateGroupContextExtensions` takes it. Null proposes no change.
    pub group_context_extensions: Option<Vec<MlsExtension>>,
    /// Additional authenticated data of the commit, signed but not encrypted:
    /// the members that process it find it in `ProcessedMessageResult.aad`.
    pub aad: Option<Vec<u8>>,
    /// Whether to create a GroupInfo message (default: true).
    ///
    /// With `groupInfoExtensions`, this alone decides whether that GroupInfo
    /// — which carries them unencrypted — is created.
    pub create_group_info: bool,
    /// Whether to include the ratchet tree extension in GroupInfo.
    ///
    /// On its own this also turns the exported GroupInfo on. Not with
    /// `groupInfoExtensions`: see there.
    pub use_ratchet_tree_extension: bool,
    /// Leave the commit pending instead of merging it (default: false).
    ///
    /// With a delivery service that orders commits, a commit only becomes the
    /// next epoch once the service accepts it: another member's commit to the
    /// same epoch may win. Kept pending, the group stays in its current epoch
    /// until the application calls `mergePendingCommit` (accepted) or
    /// `clearPendingCommit` (lost), so a lost race leaves nothing to repair.
    /// Another member's commit processed meanwhile replaces it.
    ///
    /// While a commit is pending, `flexibleCommit` refuses to create another
    /// one — with or without this option. Replacing a commit that may already
    /// have reached other members would fork the group: they would apply one
    /// commit, this member another. Resolve the pending one first.
    ///
    /// Send the result's Welcome, and publish its GroupInfo, only after
    /// `mergePendingCommit`, once the delivery service accepted the commit;
    /// see `CommitResult.welcome`.
    #[frb(default = false)]
    pub keep_pending: bool,
    /// Extensions of the application's own for the GroupInfo this commit
    /// creates (default: none; an empty list is the same).
    ///
    /// The members the commit adds read them before they join, with
    /// `welcomeGroupInfoExtensions`, from the GroupInfo inside the Welcome:
    /// signed by the committer and encrypted under the welcome secret.
    ///
    /// That secret is not the newcomers' alone. Every member that processes
    /// the commit derives it too (RFC 9420 §12.4.2), and all the members one
    /// commit adds get the same copy. So these are for what the whole new
    /// epoch may know, never for one invitee only. A party outside the group,
    /// such as a delivery service that is not a member, cannot read the
    /// Welcome's copy.
    ///
    /// They also go into the exported GroupInfo (`CommitResult.groupInfo`),
    /// which is not encrypted. Whoever it is published to reads them in the
    /// clear, including a delivery service that serves external joins. With
    /// extensions given, that GroupInfo is created only when
    /// `createGroupInfo` asks for it, even when `useRatchetTreeExtension` is
    /// set. A commit that adds no member has no
    /// Welcome: without `createGroupInfo` it is refused, rather than the
    /// extensions dropped. Extension types a GroupInfo may not carry are
    /// refused too, the ratchet tree and external public key among them.
    pub group_info_extensions: Option<Vec<MlsExtension>>,
}

// ═══════════════════════════════════════════════════════════════
// Conversion helpers
// ═══════════════════════════════════════════════════════════════

pub(crate) fn ciphersuite_to_native(cs: &MlsCiphersuite) -> Ciphersuite {
    match cs {
        MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519 => {
            Ciphersuite::MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519
        }
        MlsCiphersuite::Mls128DhkemX25519Chacha20poly1305Sha256Ed25519 => {
            Ciphersuite::MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519
        }
        MlsCiphersuite::Mls128DhkemP256Aes128gcmSha256P256 => {
            Ciphersuite::MLS_128_DHKEMP256_AES128GCM_SHA256_P256
        }
        MlsCiphersuite::Mls256XwingChacha20poly1305Sha256Ed25519 => {
            Ciphersuite::MLS_256_XWING_CHACHA20POLY1305_SHA256_Ed25519
        }
        MlsCiphersuite::Mls192Mlkem1024Aes256gcmSha384P384 => {
            Ciphersuite::MLS_192_MLKEM1024_AES256GCM_SHA384_P384
        }
        MlsCiphersuite::Mls128Mlkem768x25519Aes256gcmSha384Ed25519 => {
            Ciphersuite::MLS_128_MLKEM768X25519_AES256GCM_SHA384_Ed25519
        }
        MlsCiphersuite::Mls128Mlkem768x25519Aes128gcmSha256Ed25519 => {
            Ciphersuite::MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519
        }
        MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384P256 => {
            Ciphersuite::MLS_128_MLKEM768_AES256GCM_SHA384_P256
        }
        MlsCiphersuite::Mls192Mlkem768Aes256gcmSha384Mldsa65 => {
            Ciphersuite::MLS_192_MLKEM768_AES256GCM_SHA384_MLDSA65
        }
        MlsCiphersuite::Mls128Mlkem768x25519Chacha20poly1305Sha384Mldsa44 => {
            Ciphersuite::MLS_128_MLKEM768X25519_CHACHA20POLY1305_SHA384_MLDSA44
        }
        MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha512Mldsa87 => {
            Ciphersuite::MLS_256_MLKEM1024_AES256GCM_SHA512_MLDSA87
        }
        MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha384Mldsa87 => {
            Ciphersuite::MLS_256_MLKEM1024_AES256GCM_SHA384_MLDSA87
        }
        MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384Ed25519 => {
            Ciphersuite::MLS_128_MLKEM768_AES256GCM_SHA384_Ed25519
        }
        MlsCiphersuite::Mls256DhkemP384Aes256gcmSha384P384 => {
            Ciphersuite::MLS_256_DHKEMP384_AES256GCM_SHA384_P384
        }
    }
}

pub(crate) fn native_to_ciphersuite(cs: Ciphersuite) -> Result<MlsCiphersuite, String> {
    match cs {
        Ciphersuite::MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519 => {
            Ok(MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519)
        }
        Ciphersuite::MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519 => {
            Ok(MlsCiphersuite::Mls128DhkemX25519Chacha20poly1305Sha256Ed25519)
        }
        Ciphersuite::MLS_128_DHKEMP256_AES128GCM_SHA256_P256 => {
            Ok(MlsCiphersuite::Mls128DhkemP256Aes128gcmSha256P256)
        }
        Ciphersuite::MLS_256_XWING_CHACHA20POLY1305_SHA256_Ed25519 => {
            Ok(MlsCiphersuite::Mls256XwingChacha20poly1305Sha256Ed25519)
        }
        Ciphersuite::MLS_192_MLKEM1024_AES256GCM_SHA384_P384 => {
            Ok(MlsCiphersuite::Mls192Mlkem1024Aes256gcmSha384P384)
        }
        Ciphersuite::MLS_128_MLKEM768X25519_AES256GCM_SHA384_Ed25519 => {
            Ok(MlsCiphersuite::Mls128Mlkem768x25519Aes256gcmSha384Ed25519)
        }
        Ciphersuite::MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519 => {
            Ok(MlsCiphersuite::Mls128Mlkem768x25519Aes128gcmSha256Ed25519)
        }
        Ciphersuite::MLS_128_MLKEM768_AES256GCM_SHA384_P256 => {
            Ok(MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384P256)
        }
        Ciphersuite::MLS_192_MLKEM768_AES256GCM_SHA384_MLDSA65 => {
            Ok(MlsCiphersuite::Mls192Mlkem768Aes256gcmSha384Mldsa65)
        }
        Ciphersuite::MLS_128_MLKEM768X25519_CHACHA20POLY1305_SHA384_MLDSA44 => {
            Ok(MlsCiphersuite::Mls128Mlkem768x25519Chacha20poly1305Sha384Mldsa44)
        }
        Ciphersuite::MLS_256_MLKEM1024_AES256GCM_SHA512_MLDSA87 => {
            Ok(MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha512Mldsa87)
        }
        Ciphersuite::MLS_256_MLKEM1024_AES256GCM_SHA384_MLDSA87 => {
            Ok(MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha384Mldsa87)
        }
        Ciphersuite::MLS_128_MLKEM768_AES256GCM_SHA384_Ed25519 => {
            Ok(MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384Ed25519)
        }
        Ciphersuite::MLS_256_DHKEMP384_AES256GCM_SHA384_P384 => {
            Ok(MlsCiphersuite::Mls256DhkemP384Aes256gcmSha384P384)
        }
        _ => Err(format!("Unsupported ciphersuite: {:?}", cs)),
    }
}

/// The ciphersuites openmls 0.10 gave another code point, each with the one it
/// had before.
const FORMER_CODE_POINTS: [(u16, Ciphersuite); 8] = [
    (0x004F, Ciphersuite::MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519),
    (0x004E, Ciphersuite::MLS_128_MLKEM768X25519_AES256GCM_SHA384_Ed25519),
    (0x0052, Ciphersuite::MLS_128_MLKEM768X25519_CHACHA20POLY1305_SHA384_MLDSA44),
    (0xF042, Ciphersuite::MLS_128_MLKEM768_AES256GCM_SHA384_Ed25519),
    (0x0050, Ciphersuite::MLS_128_MLKEM768_AES256GCM_SHA384_P256),
    (0x0051, Ciphersuite::MLS_192_MLKEM768_AES256GCM_SHA384_MLDSA65),
    (0x0042, Ciphersuite::MLS_192_MLKEM1024_AES256GCM_SHA384_P384),
    (0x0907, Ciphersuite::MLS_256_MLKEM1024_AES256GCM_SHA384_MLDSA87),
];

/// Whether openmls 0.10 gave `cs` another code point than it had before.
pub(crate) fn was_renumbered(cs: Ciphersuite) -> bool {
    FORMER_CODE_POINTS.iter().any(|(_, suite)| *suite == cs)
}

/// The ciphersuite that had this code point, as it is on the wire, before
/// openmls 0.10 gave it another one.
pub(crate) fn suite_of_former_code_point(on_the_wire: [u8; 2]) -> Option<Ciphersuite> {
    let former = u16::from_be_bytes(on_the_wire);
    FORMER_CODE_POINTS.iter().find(|(code_point, _)| *code_point == former).map(|(_, suite)| *suite)
}

pub(crate) fn wire_format_to_native(wf: &MlsWireFormatPolicy) -> WireFormatPolicy {
    match wf {
        MlsWireFormatPolicy::Plaintext => PURE_PLAINTEXT_WIRE_FORMAT_POLICY,
        MlsWireFormatPolicy::Ciphertext => PURE_CIPHERTEXT_WIRE_FORMAT_POLICY,
    }
}

/// What a leaf uses itself, and so has to list among its capabilities to be
/// valid (RFC 9420 §7.2).
// The fields are `pub(crate)` because codegen reads this module: with `pub`
// ones it gave this struct a class and accessors in the Dart API.
pub(crate) struct LeafUses {
    pub(crate) ciphersuite: Ciphersuite,
    pub(crate) credential: CredentialType,
    /// The types of the extensions on the leaf and on the key package around
    /// it.
    pub(crate) extensions: Vec<ExtensionType>,
    /// Whether the key package is marked last-resort. The extension that marks
    /// it is OpenMLS's doing and not something the caller attached, so its type
    /// goes into a list the caller gave as well.
    pub(crate) last_resort: bool,
}

/// `caps` as OpenMLS takes them, with an empty list standing for what `leaf`
/// uses.
///
/// Resolved here, list by list, and not left to OpenMLS. There an empty list is
/// a statement that nothing is supported, which no leaf survives, and the
/// policy that repairs one (`CapabilitiesPolicy::Widen`) also adds to the lists
/// that are not empty, where something missing is the caller's mistake.
pub(crate) fn capabilities_to_native(
    caps: &MlsCapabilities,
    leaf: &LeafUses,
) -> Result<Capabilities, String> {
    let versions: Option<Vec<ProtocolVersion>> = (!caps.versions.is_empty())
        .then(|| caps.versions.iter().map(|&v| ProtocolVersion::from(v)).collect());
    // Whoever starts a group may pick any suite a leaf lists, so one listed here
    // has to be one this build runs. That is more than OpenMLS knowing it.
    // Checked against `supported_ciphersuites()` and not the provider, which
    // would start libcrux for a call that does no cryptography;
    // `given_capabilities_agree_with_the_provider` (hybrid_crypto.rs) holds the
    // two to the same answer.
    let ciphersuites: Vec<Ciphersuite> = if caps.ciphersuites.is_empty() {
        vec![leaf.ciphersuite]
    } else {
        let runs: Vec<Ciphersuite> =
            supported_ciphersuites().iter().map(ciphersuite_to_native).collect();
        caps.ciphersuites
            .iter()
            .map(|&c| {
                Ciphersuite::try_from(c).ok().filter(|suite| runs.contains(suite)).ok_or_else(
                    || {
                        format!(
                            "Ciphersuite 0x{c:04x} is not one this build runs: capabilities may \
                             list only what supportedCiphersuites() returns"
                        )
                    },
                )
            })
            .collect::<Result<_, _>>()?
    };
    let mut extensions: Vec<ExtensionType> = Vec::new();
    if caps.extensions.is_empty() {
        for &used in &leaf.extensions {
            // The leaf and its key package may carry the same type.
            if !is_default_extension_type(used) && !extensions.contains(&used) {
                extensions.push(used);
            }
        }
    } else {
        extensions.extend(caps.extensions.iter().map(|&e| ExtensionType::from(e)));
        // OpenMLS checks the leaf's own extensions against the list, but not
        // those of the key package around it: that one is made, and whoever adds
        // it refuses it.
        let missing = leaf
            .extensions
            .iter()
            .find(|&&used| !is_default_extension_type(used) && !extensions.contains(&used));
        if let Some(&missing) = missing {
            return Err(format!(
                "Extension type 0x{:04x} is used by the leaf or its key package but not listed in \
                 the extensions of the capabilities",
                u16::from(missing)
            ));
        }
    }
    if leaf.last_resort && !extensions.contains(&ExtensionType::LastResort) {
        extensions.push(ExtensionType::LastResort);
    }
    let proposals: Vec<ProposalType> =
        caps.proposals.iter().map(|&p| ProposalType::from(p)).collect();
    let credentials: Vec<CredentialType> = if caps.credentials.is_empty() {
        vec![leaf.credential]
    } else {
        caps.credentials.iter().map(|&c| CredentialType::from(c)).collect()
    };

    Ok(Capabilities::new(
        versions.as_deref(),
        Some(&ciphersuites),
        Some(&extensions),
        Some(&proposals),
        Some(&credentials),
    ))
}

/// Whether every MLS client supports `extension_type`, so that a leaf does not
/// list it (RFC 9420 §7.2). OpenMLS keeps the same list to itself.
fn is_default_extension_type(extension_type: ExtensionType) -> bool {
    matches!(
        extension_type,
        ExtensionType::ApplicationId
            | ExtensionType::RatchetTree
            | ExtensionType::RequiredCapabilities
            | ExtensionType::ExternalPub
            | ExtensionType::ExternalSenders
    )
}

/// The extensions `exts` stand for, typed where OpenMLS knows their type.
///
/// Each one is decoded from its wire form exactly as OpenMLS decodes a
/// received extension, so a type it defines — `RequiredCapabilities`
/// (0x0003), `ExternalSenders` (0x0005), … — becomes its typed variant, and
/// only the rest stays `Extension::Unknown`. Passing every type as unknown
/// would make those unusable: OpenMLS looks for the typed variants, and for
/// instance refuses an application's group-context extension unless a typed
/// `RequiredCapabilities` lists it.
pub(crate) fn extensions_from_mls(exts: &[MlsExtension]) -> Result<Vec<Extension>, String> {
    exts.iter().map(extension_from_mls).collect()
}

fn extension_from_mls(ext: &MlsExtension) -> Result<Extension, String> {
    use openmls::prelude::tls_codec::{DeserializeBytes, Serialize, VLBytes};
    let mut wire = ext.extension_type.to_be_bytes().to_vec();
    wire.extend(
        VLBytes::new(ext.data.clone())
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to encode extension 0x{:04x}: {}", ext.extension_type, e))?,
    );
    Extension::tls_deserialize_exact_bytes(&wire)
        .map_err(|e| format!("Invalid extension 0x{:04x}: {}", ext.extension_type, e))
}

/// `ext` in the form `MlsExtension` holds — the inverse of
/// `extension_from_mls`, for typed and unknown extensions alike.
pub(crate) fn extension_to_mls(ext: &Extension) -> Result<MlsExtension, String> {
    use openmls::prelude::tls_codec::{DeserializeBytes, Serialize, VLBytes};
    let extension_type = u16::from(ext.extension_type());
    let wire = ext
        .tls_serialize_detached()
        .map_err(|e| format!("Failed to encode extension 0x{:04x}: {}", extension_type, e))?;
    // Two bytes of type, then the data behind its variable-length prefix. A
    // serialized extension is never shorter than three bytes, so `get` cannot
    // miss here; it is the slice that cannot panic, which on wasm32 would
    // abort the module.
    let body = wire
        .get(2..)
        .ok_or_else(|| format!("Failed to encode extension 0x{:04x}: too short", extension_type))?;
    let data = VLBytes::tls_deserialize_exact_bytes(body)
        .map_err(|e| format!("Failed to decode extension 0x{:04x}: {}", extension_type, e))?;
    Ok(MlsExtension { extension_type, data: data.as_slice().to_vec() })
}

/// Takes apart the list of extensions that `groupExtensions` and
/// `exportGroupContext` return: each with its type and data, in the order of
/// the list.
///
/// `updateGroupContextExtensions` and `proposeGroupContextExtensions` replace
/// the whole list. To change one extension and keep the others, give them this
/// one with that extension changed, read in the epoch the change is made in: an
/// older one undoes what another member has changed since.
#[flutter_rust_bridge::frb(sync)]
pub fn decode_group_context_extensions(data: Vec<u8>) -> Result<Vec<MlsExtension>, String> {
    use openmls::prelude::tls_codec::DeserializeBytes;
    Extensions::<openmls::group::GroupContext>::tls_deserialize_exact_bytes(&data)
        .map_err(|e| format!("Invalid group context extensions: {}", e))?
        .iter()
        .map(extension_to_mls)
        .collect()
}

/// The entries of an `ExternalSenders` extension. OpenMLS keeps their fields
/// to itself, so each is read back from its wire form: the signature key,
/// then the credential.
pub(crate) fn external_senders_to_mls(
    senders: &ExternalSendersExtension,
) -> Result<Vec<MlsExternalSenderInfo>, String> {
    use openmls::prelude::tls_codec::{DeserializeBytes, Serialize, VLBytes};
    senders
        .iter()
        .map(|sender| {
            let wire = sender
                .tls_serialize_detached()
                .map_err(|e| format!("Failed to encode external sender: {}", e))?;
            let (signature_key, credential) = VLBytes::tls_deserialize_bytes(&wire)
                .map_err(|e| format!("Failed to decode external sender: {}", e))?;
            Ok(MlsExternalSenderInfo {
                credential: credential.to_vec(),
                signature_key: signature_key.as_slice().to_vec(),
            })
        })
        .collect()
}

/// Decodes the data of an `ExternalSenders` extension (type 0x0005), as
/// `StagedCommitInfo.groupContextExtensions` and
/// `decodeGroupContextExtensions` report it, into its entries.
///
/// It takes the data of that one extension. `groupExtensions` and
/// `exportGroupContext` return all extensions encoded as one list: given that
/// list, this call fails, or returns an entry the group does not have.
#[flutter_rust_bridge::frb(sync)]
pub fn decode_external_senders(data: Vec<u8>) -> Result<Vec<MlsExternalSenderInfo>, String> {
    match extension_from_mls(&MlsExtension { extension_type: 0x0005, data })? {
        Extension::ExternalSenders(senders) => external_senders_to_mls(&senders),
        _ => Err("Not an ExternalSenders extension".to_string()),
    }
}

/// Makes a `RequiredCapabilities` extension (type 0x0003) for the list that
/// `createGroupWithBuilder` and `updateGroupContextExtensions` take: what
/// every member of the group has to support, by the numbers the MLS registry
/// or the application gives them. An empty list asks for nothing of its kind.
///
/// Extensions of the application's own need their types here. The extension and
/// proposal types that RFC 9420 defines need not be named, since every client
/// supports them.
///
/// Before it sets this in a group that has members already, the application has
/// to make sure that the leaf of each of them lists everything named here. The
/// `capabilities` a leaf is made with say what it lists.
#[flutter_rust_bridge::frb(sync)]
pub fn required_capabilities_extension(
    extension_types: Vec<u16>,
    proposal_types: Vec<u16>,
    credential_types: Vec<u16>,
) -> Result<MlsExtension, String> {
    let extensions: Vec<_> = extension_types.into_iter().map(ExtensionType::from).collect();
    let proposals: Vec<_> = proposal_types.into_iter().map(ProposalType::from).collect();
    let credentials: Vec<_> = credential_types.into_iter().map(CredentialType::from).collect();
    extension_to_mls(&Extension::RequiredCapabilities(RequiredCapabilitiesExtension::new(
        &extensions,
        &proposals,
        &credentials,
    )))
}

/// Makes an `ExternalSenders` extension (type 0x0005) for the list that
/// `createGroupWithBuilder` and `updateGroupContextExtensions` take: who
/// may send proposals to the group without being a member. The reverse of
/// `decodeExternalSenders`.
///
/// A proposal names its sender by the position in this list, counted from zero
/// (`MlsSenderInfo.index`).
///
/// Fails for an entry without a signature key and for a credential that cannot
/// be read. Whether a key belongs to the name in its credential, only the
/// application can tell.
#[flutter_rust_bridge::frb(sync)]
pub fn external_senders_extension(
    senders: Vec<MlsExternalSenderInfo>,
) -> Result<MlsExtension, String> {
    use openmls::prelude::tls_codec::DeserializeBytes;
    let senders = senders
        .into_iter()
        .enumerate()
        .map(|(i, sender)| {
            if sender.signature_key.is_empty() {
                return Err(format!("External sender {} has no signature key", i));
            }
            let credential = Credential::tls_deserialize_exact_bytes(&sender.credential)
                .map_err(|e| format!("Invalid credential of external sender {}: {}", i, e))?;
            Ok(ExternalSender::new(sender.signature_key.into(), credential))
        })
        .collect::<Result<ExternalSendersExtension, String>>()?;
    extension_to_mls(&Extension::ExternalSenders(senders))
}

/// Returns every ciphersuite this build can execute.
///
/// Every entry is covered by a full group-lifecycle test. A leaf node does not
/// advertise them all: only the one it is for, unless
/// `MlsCapabilities.ciphersuites` lists more. Note that most of them are
/// **experimental** post-quantum suites on provisional code points — see
/// `MlsCiphersuite`.
// The tests are `all_supported_ciphersuites_full_group_lifecycle`
// (rust/src/hybrid_crypto.rs) and the loop over `MlsCiphersuite.values` in
// test/group_lifecycle_test.dart. Kept out of the doc comment: FRB copies that
// into the published Dart API, where a pointer to a private Rust test module is
// noise for consumers.
#[flutter_rust_bridge::frb(sync)]
pub fn supported_ciphersuites() -> Vec<MlsCiphersuite> {
    vec![
        MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519,
        MlsCiphersuite::Mls128DhkemX25519Chacha20poly1305Sha256Ed25519,
        MlsCiphersuite::Mls128DhkemP256Aes128gcmSha256P256,
        MlsCiphersuite::Mls256XwingChacha20poly1305Sha256Ed25519,
        MlsCiphersuite::Mls192Mlkem1024Aes256gcmSha384P384,
        MlsCiphersuite::Mls128Mlkem768x25519Aes256gcmSha384Ed25519,
        MlsCiphersuite::Mls128Mlkem768x25519Aes128gcmSha256Ed25519,
        MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384P256,
        MlsCiphersuite::Mls192Mlkem768Aes256gcmSha384Mldsa65,
        MlsCiphersuite::Mls128Mlkem768x25519Chacha20poly1305Sha384Mldsa44,
        MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha512Mldsa87,
        MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha384Mldsa87,
        MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384Ed25519,
        MlsCiphersuite::Mls256DhkemP384Aes256gcmSha384P384,
    ]
}
