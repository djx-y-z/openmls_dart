//! Engine-based API — uses Rust-owned encrypted DB instead of Dart callbacks.
//!
//! `MlsEngine` wraps an `EncryptedDb` and provides all MLS operations as
//! async methods. Storage is managed entirely in Rust — Dart never sees raw
//! key-value data.
//!
//! Functions are `async` because DB I/O is async (SQLCipher on native,
//! IndexedDB on WASM).

use std::time::Duration;
// `Lifetime::validate_with_time` takes a `SystemTime`, and *which* `SystemTime`
// that is depends on the target: openmls picks `web_time`'s under
// `cfg(target_arch = "wasm32")` and `std`'s everywhere else. The two are
// unrelated types, so the epoch we add to has to be selected the same way.
#[cfg(not(target_arch = "wasm32"))]
use std::time::{SystemTime, UNIX_EPOCH};
#[cfg(target_arch = "wasm32")]
use web_time::{SystemTime, UNIX_EPOCH};

use openmls::prelude::*;
use openmls::prelude::tls_codec::{
    DeserializeBytes as TlsDeserializeBytes, Serialize as TlsSerialize,
};
use openmls::ciphersuite::hash_ref::{make_key_package_ref, KeyPackageRef, ProposalRef};
use openmls::messages::group_info::VerifiableGroupInfo;
use openmls::schedule::{ExternalPsk, PreSharedKeyId, Psk};
use openmls_basic_credential::SignatureKeyPair;
use openmls_traits::OpenMlsProvider;
use openmls_traits::storage::StorageProvider;
use zeroize::Zeroizing;

use super::config::MlsGroupConfig;
use super::keys::signer_from_bytes;
use super::types::{
    ciphersuite_to_native, native_to_ciphersuite, capabilities_to_native, extension_to_mls,
    extensions_from_mls, external_senders_to_mls, suite_of_former_code_point, was_renumbered, LeafUses,
    FlexibleCommitOptions, KeyPackageOptions, MlsCapabilities, MlsCiphersuite, MlsExtension,
    MlsGroupContextInfo, MlsLeafNodeInfo, MlsMemberInfo, MlsPendingProposalInfo, MlsProposalType,
    MlsSenderInfo, MlsSenderKind, MlsWireFormatPolicy, ProcessedMessageType, StagedCommitInfo,
    StagedProposalInfo, WelcomeGroupInfoExtensions, WelcomeInspectResult,
};
use crate::snapshot_storage::{
    stored_group_id, SnapshotOpenMlsProvider, SnapshotStorageProvider, STORED_GROUP_KEY_PREFIX,
};

// ═══════════════════════════════════════════════════════════════
// HELPERS
// ═══════════════════════════════════════════════════════════════

/// Build a `CredentialWithKey` either from a TLS-serialized `Credential` (for X.509 or custom
/// credential types) or by creating a `BasicCredential` from the identity bytes.
fn build_credential_with_key(
    credential_identity: &[u8],
    signer_public_key: &[u8],
    credential_bytes: Option<&[u8]>,
) -> Result<CredentialWithKey, String> {
    let credential = match credential_bytes {
        Some(bytes) => Credential::tls_deserialize_exact_bytes(bytes)
            .map_err(|e| format!("Failed to deserialize credential: {e}"))?,
        None => BasicCredential::new(credential_identity.to_vec()).into(),
    };
    Ok(CredentialWithKey {
        credential,
        signature_key: SignaturePublicKey::from(signer_public_key.to_vec()),
    })
}

/// Load an MlsGroup from the provider's storage.
///
/// Refuses one that names itself by another ID than the one it is stored under.
/// On the Web each stored value is authenticated and its place is not, so
/// whoever can write to the database can put one group's entries in another's
/// place, and the application would go on to send that group what it meant for
/// this one. The ID is in one of the entries, the group context: moving all but
/// that one goes unnoticed (SECURITY.md, "Anti-rollback storage").
fn load_group<P: OpenMlsProvider>(group_id: &[u8], provider: &P) -> Result<MlsGroup, String> {
    let gid = GroupId::from_slice(group_id);
    let group = MlsGroup::load(provider.storage(), &gid)
        .map_err(|e| format!("Failed to load group: {}", e))?
        .ok_or_else(|| "No group found in storage".to_string())?;
    if group.group_id() != &gid {
        return Err(format!(
            "The group stored under this ID is another one, with the ID {}",
            hex(group.group_id().as_slice())
        ));
    }
    Ok(group)
}

/// Takes everything stored for the group `group_id` out of `storage`, whether or
/// not the group loads.
///
/// The private keys of its own update proposals are global entries, and only its
/// leaf nodes lead to them. The key of a leaf node that does not read stays, as
/// nothing else tells whose it is.
fn forget_group(storage: &SnapshotStorageProvider, group_id: &GroupId) -> Result<(), String> {
    let own_leaves: Vec<LeafNode> = storage.readable_own_leaf_nodes(group_id);
    for leaf in &own_leaves {
        storage
            .delete_encryption_key_pair(leaf.encryption_key())
            .map_err(|e| format!("Failed to delete a key of the group's: {e}"))?;
    }
    storage.forget_group(group_id.as_slice());
    Ok(())
}

/// [`load_group`] for a call that makes something for the other members: a
/// message, a proposal, a commit, a GroupInfo.
///
/// Refuses a group made before openmls 0.10 on a suite that release renumbered.
/// Such a group loads, because the suite is stored by its name. What this
/// member makes in it is signed over the new number, and the others check it
/// against the epoch as they stored it, under the old one. So OpenMLS reports
/// success, and the message is one that nobody can read. The own leaf tells the
/// group apart: a leaf lists its group's suite (RFC 9420 §7.2), and this one
/// lists the old number.
///
/// Reading the group, processing the application messages of its epoch and
/// deleting it go through [`load_group`]: they work, and an application needs
/// them to move on. A commit of an earlier release OpenMLS refuses by itself.
fn load_group_to_send<P: OpenMlsProvider>(
    group_id: &[u8],
    provider: &P,
) -> Result<MlsGroup, String> {
    let group = load_group(group_id, provider)?;
    let suite = group.ciphersuite();
    let lists_it = |leaf: &LeafNode| {
        leaf.capabilities().ciphersuites().iter().any(|listed| listed.value() == u16::from(suite))
    };
    if was_renumbered(suite) && group.own_leaf_node().is_some_and(|leaf| !lists_it(leaf)) {
        return Err("This group was made by an earlier release on an ML-KEM ciphersuite that has \
                    changed since, so no other member could take what this call makes. Delete it \
                    with deleteGroup and create a new group: see \"Post-quantum groups from \
                    package 4.2.0 and earlier\" in the README."
            .to_string());
    }
    Ok(group)
}

/// Whether `proposal` would end the group.
fn is_reinit(proposal: &QueuedProposal) -> bool {
    matches!(proposal.proposal(), Proposal::ReInit(_))
}

/// [`load_group_to_send`] for a call that makes a commit and applies it at
/// once, with the pending ReInit proposals taken out.
///
/// A commit takes up every pending proposal, and since openmls 0.10 one that
/// carries a ReInit closes the group for good, while with another proposal
/// beside it the commit fails. OpenMLS leaves it to its caller to pick, and the
/// caller is this crate: the Dart API has no such filter. It takes the rest and
/// never the ReInit, because there is no call here that makes the successor
/// group. Before 0.10 OpenMLS dropped them itself.
///
/// Not for a commit that stays pending: another member's may win, and carry
/// one of these proposals by reference. `flexible_commit` filters instead.
fn load_group_to_commit(group_id: &[u8], provider: &OpSession<'_>) -> Result<MlsGroup, String> {
    let mut group = load_group_to_send(group_id, provider)?;
    let reinits: Vec<ProposalRef> = group
        .pending_proposals()
        .filter(|proposal| is_reinit(proposal))
        .map(|proposal| proposal.proposal_reference_ref().clone())
        .collect();
    for proposal_ref in reinits {
        group
            .remove_pending_proposal(provider.storage(), &proposal_ref)
            .map_err(|e| format!("Failed to set a ReInit proposal aside: {}", e))?;
    }
    Ok(group)
}

/// The bytes of a GroupInfo as the external joins read them: as an MLS message.
/// Some calls of OpenMLS return that message, others the GroupInfo alone.
fn group_info_message(
    group_info: Option<impl Into<MlsMessageOut>>,
) -> Result<Option<Vec<u8>>, String> {
    group_info
        .map(|group_info| group_info.into().tls_serialize_detached())
        .transpose()
        .map_err(|e| format!("Failed to serialize group info: {}", e))
}

/// Takes the pre-shared key proposals out of the loaded `group`, for a commit
/// that leaves the pending proposals out. The stored ones stay: the commit may
/// be kept pending, and lose to one that takes them up.
///
/// OpenMLS loads the key of every proposal it has, also of those the commit
/// does not carry (`CommitBuilder::load_psks`), so without the key this member
/// could make no commit at all.
fn leave_out_psk_proposals(group: &mut MlsGroup) -> Result<(), String> {
    let psk_proposals: Vec<ProposalRef> = group
        .pending_proposals()
        .filter(|proposal| matches!(proposal.proposal(), Proposal::PreSharedKey(_)))
        .map(|proposal| proposal.proposal_reference_ref().clone())
        .collect();
    // OpenMLS deletes a proposal from the storage it is given as well, so it
    // gets an empty one.
    let no_storage = SnapshotStorageProvider::from_entries(Vec::new());
    for proposal_ref in psk_proposals {
        group
            .remove_pending_proposal(&no_storage, &proposal_ref)
            .map_err(|e| format!("Failed to leave a pre-shared key proposal out: {}", e))?;
    }
    Ok(())
}

/// Refuses a signer of another signature algorithm than the one of `suite`.
///
/// OpenMLS checks that where a key package is made and where a member changes
/// its signer, but not where a group is created or joined from outside. There
/// the call would succeed, and nobody else would accept what this member signs:
/// those it invites could not join, and the members refuse its external commit.
fn check_signer_suits(signer: &SignatureKeyPair, suite: Ciphersuite) -> Result<(), String> {
    if signer.signature_scheme() == suite.signature_algorithm() {
        return Ok(());
    }
    Err(format!(
        "The signer is a key pair for {:?}, but the group's ciphersuite signs with {:?}: make a \
         signature key pair for that ciphersuite",
        signer.signature_scheme(),
        suite.signature_algorithm(),
    ))
}

/// Why a group cannot be created or joined under an ID this engine already
/// stores.
///
/// OpenMLS refuses it itself (`NewGroupError::GroupAlreadyExists`,
/// `WelcomeError::GroupAlreadyExists`), provided the stored group is in the
/// snapshot it looks in — which is why the create and join paths below load
/// that group's rows. The message adds what the caller can do about it.
const GROUP_ALREADY_EXISTS: &str = "A group with this ID already exists in this engine's \
    storage. To replace it (for example one this client has left or been removed from), \
    delete it with deleteGroup first";

/// Why an external join into a group this engine already stores is refused:
/// OpenMLS does not check, so the engine does (`load_for_external_join`).
const EXTERNAL_JOIN_STORED_GROUP: &str = "A group with this ID already exists in this engine's \
    storage. To rejoin it from this GroupInfo, replacing what is stored, pass \
    replaceStoredGroup: true, and only for a GroupInfo whose source speaks for that group";

/// A group ID as an error message shows it.
fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

type StorageError = crate::snapshot_storage::SnapshotStorageError;

fn new_group_error(error: NewGroupError<StorageError>) -> String {
    match error {
        NewGroupError::GroupAlreadyExists => {
            format!("Failed to create group: {GROUP_ALREADY_EXISTS}")
        }
        other => format!("Failed to create group: {other}"),
    }
}

fn welcome_error(context: &str, error: WelcomeError<StorageError>) -> String {
    match error {
        WelcomeError::GroupAlreadyExists => {
            format!("Failed to join group from welcome: {GROUP_ALREADY_EXISTS}")
        }
        other => format!("{context}: {other}"),
    }
}

/// The highest proposal type MLS keeps for itself: RFC 9420 reserves
/// `0x0000` and registers `0x0001` to `0x0007`, and the MLS extensions draft
/// (draft-ietf-mls-extensions) takes `0x0008` to `0x000a` for its own
/// proposals. None of them is an application's own.
const LAST_RESERVED_PROPOSAL_TYPE: u16 = 0x000a;

/// The types of `extensions`, as a leaf lists them among its capabilities.
fn extension_types(extensions: Option<&[MlsExtension]>) -> impl Iterator<Item = ExtensionType> {
    extensions.unwrap_or_default().iter().map(|ext| ExtensionType::from(ext.extension_type))
}

/// The leaf capabilities a key package built from `options` advertises, or
/// `None` when the caller gave none: OpenMLS then lists what the leaf and the
/// key package use, the last_resort extension included.
fn key_package_capabilities(
    options: &KeyPackageOptions,
    ciphersuite: Ciphersuite,
    credential: CredentialType,
) -> Result<Option<Capabilities>, String> {
    let Some(capabilities) = &options.capabilities else {
        return Ok(None);
    };
    let uses = LeafUses {
        ciphersuite,
        credential,
        extensions: extension_types(options.leaf_node_extensions.as_deref())
            .chain(extension_types(options.key_package_extensions.as_deref()))
            .collect(),
        last_resort: options.last_resort,
    };
    capabilities_to_native(capabilities, &uses).map(Some)
}

/// The capabilities of the leaf an external commit brings into the group of
/// `group_info`, or `None` when the caller gave none: OpenMLS then lists what
/// the leaf uses.
fn external_joiner_capabilities(
    capabilities: Option<&MlsCapabilities>,
    group_info: &VerifiableGroupInfo,
    credential: CredentialType,
) -> Result<Option<Capabilities>, String> {
    let Some(capabilities) = capabilities else {
        return Ok(None);
    };
    let uses = LeafUses {
        ciphersuite: group_info.ciphersuite(),
        credential,
        extensions: Vec::new(),
        last_resort: false,
    };
    capabilities_to_native(capabilities, &uses).map(Some)
}

/// The parameters of an update of this member's leaf in `group`. `credential`
/// is the type of the credential the update brings, `None` when it keeps the
/// one the leaf has.
fn update_leaf_parameters(
    group: &MlsGroup,
    credential: Option<CredentialType>,
    capabilities: Option<&MlsCapabilities>,
    extensions: Option<&[MlsExtension]>,
) -> Result<LeafNodeParameters, String> {
    let mut builder = LeafNodeParameters::builder();
    if let Some(capabilities) = capabilities {
        let leaf = group.own_leaf_node().ok_or("No own leaf node found")?;
        let uses = LeafUses {
            ciphersuite: group.ciphersuite(),
            credential: credential.unwrap_or_else(|| leaf.credential().credential_type()),
            extensions: match extensions {
                Some(new) => extension_types(Some(new)).collect(),
                None => leaf.extensions().iter().map(Extension::extension_type).collect(),
            },
            last_resort: false,
        };
        builder = builder.with_capabilities(capabilities_to_native(capabilities, &uses)?);
    }
    if let Some(extensions) = extensions {
        let extensions = Extensions::from_vec(extensions_from_mls(extensions)?)
            .map_err(|e| format!("Failed to create leaf node extensions: {}", e))?;
        builder = builder.with_extensions(extensions);
    }
    Ok(builder.build())
}

/// A proposal's reference as `removePendingProposal` reads it.
fn serialize_proposal_ref(proposal_ref: &ProposalRef) -> Result<Vec<u8>, String> {
    proposal_ref
        .tls_serialize_detached()
        .map_err(|e| format!("Failed to serialize proposal ref: {e}"))
}

/// The binding's name for a proposal's type.
fn proposal_type_of(proposal: &Proposal) -> MlsProposalType {
    match proposal {
        Proposal::Add(_) => MlsProposalType::Add,
        Proposal::Remove(_) => MlsProposalType::Remove,
        Proposal::Update(_) => MlsProposalType::Update,
        Proposal::PreSharedKey(_) => MlsProposalType::PreSharedKey,
        Proposal::ReInit(_) => MlsProposalType::Reinit,
        Proposal::ExternalInit(_) => MlsProposalType::ExternalInit,
        Proposal::GroupContextExtensions(_) => MlsProposalType::GroupContextExtensions,
        _ => MlsProposalType::Custom,
    }
}

/// The ID of the external pre-shared key `proposal` asks for, if it asks for one.
fn external_psk_id(proposal: &Proposal) -> Option<Vec<u8>> {
    match proposal {
        Proposal::PreSharedKey(proposal) => match proposal.psk().psk() {
            Psk::External(psk) => Some(psk.psk_id().to_vec()),
            _ => None,
        },
        _ => None,
    }
}

/// The error for a PrivateMessage this client authored itself, which the
/// encryption-only sender ratchet cannot read back.
///
/// `looks_like_own_commit` only picks the wording. It comes from the content
/// type in the message header, which is not authenticated until decryption —
/// and this message is never decrypted — so it must not decide anything. Nor
/// is the sender: every member holds the sender-data key, so any of them can
/// send a message that names this member's leaf. The hint says so, so that no
/// application merges on the strength of this error.
fn own_private_message_error(looks_like_own_commit: bool) -> String {
    if looks_like_own_commit {
        "Cannot decrypt own message: its header names this member as the sender of a \
         commit, but any member can write such a header, so the message proves nothing. \
         If the delivery service confirmed this member's pending commit, apply it with \
         mergePendingCommit"
            .to_string()
    } else {
        "Cannot decrypt own message: the sender ratchet is encryption-only, \
         so a PrivateMessage this client authored cannot be read back"
            .to_string()
    }
}

/// The epoch `processed` was sent in and its sender's credential, serialized,
/// both as OpenMLS authenticated them. For a message from a past epoch they
/// come from that epoch's stored members, not from the current tree, which is
/// why they are read here and not looked up by the sender's leaf index.
fn message_origin(processed: &ProcessedMessage) -> Result<(Option<u64>, Option<Vec<u8>>), String> {
    let credential = processed
        .credential()
        .tls_serialize_detached()
        .map_err(|e| format!("Failed to serialize sender credential: {}", e))?;
    Ok((Some(processed.epoch().as_u64()), Some(credential)))
}

/// The binding's form of a sender, as MLS authenticated it.
fn sender_info(sender: &Sender) -> Result<MlsSenderInfo, String> {
    Ok(match sender {
        Sender::Member(index) => MlsSenderInfo { kind: MlsSenderKind::Member, index: Some(index.u32()) },
        Sender::External(index) => {
            // OpenMLS keeps the number to itself; on the wire it is a u32.
            let wire = index
                .tls_serialize_detached()
                .map_err(|e| format!("Failed to serialize external sender index: {}", e))?;
            let index = <[u8; 4]>::try_from(wire.as_slice())
                .map_err(|_| "External sender index is not four bytes".to_string())?;
            MlsSenderInfo { kind: MlsSenderKind::External, index: Some(u32::from_be_bytes(index)) }
        }
        Sender::NewMemberProposal => MlsSenderInfo { kind: MlsSenderKind::NewMemberProposal, index: None },
        Sender::NewMemberCommit => MlsSenderInfo { kind: MlsSenderKind::NewMemberCommit, index: None },
    })
}

/// `leaf`'s credential, keys, capabilities and extensions. With
/// `only_unknown_extensions`, only the extensions OpenMLS does not interpret
/// itself — the application's own.
fn leaf_node_info(leaf: &LeafNode, only_unknown_extensions: bool) -> Result<MlsLeafNodeInfo, String> {
    let cred_bytes = leaf.credential()
        .tls_serialize_detached()
        .map_err(|e| format!("Failed to serialize credential: {}", e))?;

    let caps = leaf.capabilities();
    let capabilities = MlsCapabilities {
        versions: caps.versions().iter().map(|v| match v {
            ProtocolVersion::Mls10 => 1u16,
            ProtocolVersion::Other(n) => *n,
        }).collect(),
        ciphersuites: caps.ciphersuites().iter().map(|c| c.value()).collect(),
        extensions: caps.extensions().iter().map(|e| u16::from(*e)).collect(),
        proposals: caps.proposals().iter().map(|p| u16::from(*p)).collect(),
        credentials: caps.credentials().iter().map(|c| u16::from(*c)).collect(),
    };

    let mut extensions = Vec::new();
    for ext in leaf.extensions().iter() {
        if let Extension::Unknown(ext_type, data) = ext {
            extensions.push(MlsExtension {
                extension_type: *ext_type,
                data: data.0.clone(),
            });
        } else if !only_unknown_extensions {
            extensions.push(extension_to_mls(ext)?);
        }
    }

    let encryption_key_bytes = leaf
        .encryption_key()
        .tls_serialize_detached()
        .map_err(|e| format!("Failed to serialize encryption key: {}", e))?;

    Ok(MlsLeafNodeInfo {
        credential: cred_bytes,
        signature_key: leaf.signature_key().as_slice().to_vec(),
        encryption_key: encryption_key_bytes,
        capabilities,
        extensions,
    })
}

/// The member at `index` in `group`'s current tree, if there is one.
fn member_info(group: &MlsGroup, index: LeafNodeIndex) -> Result<Option<MlsMemberInfo>, String> {
    group.member_at(index)
        .map(|member| {
            let credential = member.credential
                .tls_serialize_detached()
                .map_err(|e| format!("Failed to serialize member credential: {}", e))?;
            Ok(MlsMemberInfo {
                index: member.index.u32(),
                credential,
                signature_key: member.signature_key.clone(),
            })
        })
        .transpose()
}

/// What `queued` proposes, and who it affects in `group` as it stands — which
/// must still be the epoch the proposal belongs to.
fn proposal_info(group: &MlsGroup, queued: &QueuedProposal) -> Result<StagedProposalInfo, String> {
    let (leaf, affected_member, extensions) = match queued.proposal() {
        Proposal::Add(add) => (Some(leaf_node_info(add.key_package().leaf_node(), false)?), None, Vec::new()),
        Proposal::Update(update) => {
            let affected = match queued.sender() {
                Sender::Member(index) => member_info(group, *index)?,
                _ => None,
            };
            (Some(leaf_node_info(update.leaf_node(), false)?), affected, Vec::new())
        }
        Proposal::Remove(remove) => (None, member_info(group, remove.removed())?, Vec::new()),
        Proposal::GroupContextExtensions(gce) => {
            let extensions = gce.extensions().iter()
                .map(extension_to_mls)
                .collect::<Result<_, _>>()?;
            (None, None, extensions)
        }
        _ => (None, None, Vec::new()),
    };
    Ok(StagedProposalInfo {
        proposal_type: proposal_type_of(queued.proposal()),
        sender_index: match queued.sender() {
            Sender::Member(index) => Some(index.u32()),
            _ => None,
        },
        sender: sender_info(queued.sender())?,
        sender_member: match queued.sender() {
            Sender::Member(index) => member_info(group, *index)?,
            _ => None,
        },
        by_reference: matches!(queued.proposal_or_ref_type(), ProposalOrRefType::Reference),
        leaf,
        affected_member,
        extensions,
        external_psk_id: external_psk_id(queued.proposal()),
    })
}

/// Everything an application may want to judge about `staged` before it is
/// merged into `group` — which must still be in the epoch the commit ends, so
/// the leaves it removes can still be looked up.
fn staged_commit_info(group: &MlsGroup, staged: &StagedCommit) -> Result<StagedCommitInfo, String> {
    let mut add_credentials = Vec::new();
    for add in staged.add_proposals() {
        let cred_bytes = add.add_proposal().key_package().leaf_node().credential()
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize add credential: {}", e))?;
        add_credentials.push(cred_bytes);
    }

    let mut remove_indices = Vec::new();
    let mut remove_credentials = Vec::new();
    for remove in staged.remove_proposals() {
        let removed = remove.remove_proposal().removed();
        let member = group.member_at(removed)
            .ok_or_else(|| format!("Commit removes leaf {} which holds no member", removed.u32()))?;
        let cred_bytes = member.credential
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize removed member's credential: {}", e))?;
        remove_indices.push(removed.u32());
        remove_credentials.push(cred_bytes);
    }

    let proposals = staged.queued_proposals()
        .map(|queued| proposal_info(group, queued))
        .collect::<Result<_, _>>()?;

    let committer_credential = staged.update_path_leaf_node()
        .map(|leaf| leaf.credential().tls_serialize_detached())
        .transpose()
        .map_err(|e| format!("Failed to serialize committer credential: {}", e))?;
    let committer_signature_key =
        staged.update_path_leaf_node().map(|leaf| leaf.signature_key().as_slice().to_vec());

    // Every extension, OpenMLS's own types included: `ExternalSenders` in
    // particular decides who may propose without being a member, so hiding
    // the typed ones would hide exactly the change a policy has to see.
    let context_extensions = staged.group_context().extensions();
    let group_context_extensions = context_extensions.iter()
        .map(extension_to_mls)
        .collect::<Result<_, _>>()?;
    let external_senders = match context_extensions.external_senders() {
        Some(senders) => external_senders_to_mls(senders)?,
        None => Vec::new(),
    };

    Ok(StagedCommitInfo {
        add_credentials,
        remove_indices,
        has_update: staged.update_proposals().next().is_some(),
        self_removed: staged.self_removed(),
        psk_count: staged.psk_proposals().count() as u32,
        remove_credentials,
        proposals,
        committer_credential,
        committer_signature_key,
        group_context_extensions,
        external_senders,
    })
}

// ═══════════════════════════════════════════════════════════════
// RESULT TYPES
// ═══════════════════════════════════════════════════════════════

pub struct CreateGroupResult {
    pub group_id: Vec<u8>,
}

pub struct JoinGroupResult {
    pub group_id: Vec<u8>,
}

pub struct ExternalJoinResult {
    pub group_id: Vec<u8>,
    pub commit: Vec<u8>,
    /// The GroupInfo of the epoch the commit creates, as `exportGroupInfo`
    /// returns it: from it the next client can join. `CommitResult.groupInfo`
    /// says when to hand one out and who can use it. Null when
    /// `useRatchetTreeExtension` is off in the `config` of the join.
    pub group_info: Option<Vec<u8>>,
}

pub struct AddMembersResult {
    pub commit: Vec<u8>,
    pub welcome: Vec<u8>,
    /// The GroupInfo of the epoch the commit creates, as `exportGroupInfo`
    /// returns it: from it a client can join by external commit.
    /// `CommitResult.groupInfo` says when to hand one out and who can use it.
    /// Null when `useRatchetTreeExtension` is off in the group's configuration.
    pub group_info: Option<Vec<u8>>,
}

pub struct CommitResult {
    pub commit: Vec<u8>,
    /// The Welcome for the members the commit adds, if any.
    ///
    /// Send it only once the delivery service has accepted `commit`. A
    /// Welcome sent earlier admits its recipients into an epoch that never
    /// happens if another commit wins the race — they join a group nobody
    /// else is in. With `FlexibleCommitOptions.keepPending` the order is:
    /// send the commit, wait for the delivery service to accept it,
    /// `mergePendingCommit`, then send the Welcome.
    pub welcome: Option<Vec<u8>>,
    /// The GroupInfo of the epoch the commit creates, as the MLS message the
    /// external joins read. `flexibleCommit` makes one as its options ask, the
    /// other calls when `useRatchetTreeExtension` is on in the group's
    /// configuration. One that `flexibleCommit` makes with its option
    /// `useRatchetTreeExtension` off has no ratchet tree in it, and who joins
    /// from it needs `ratchetTreeBytes` too.
    ///
    /// Publish it, like the Welcome, only once the delivery service has
    /// accepted `commit`: a party joining by external commit from it would
    /// otherwise enter an epoch that may never happen.
    ///
    /// It is not encrypted, and whoever has it can join the group by external
    /// commit. With `FlexibleCommitOptions.groupInfoExtensions` it carries
    /// those extensions, and it is created only when `createGroupInfo` asks for
    /// it.
    pub group_info: Option<Vec<u8>>,
}

pub struct ProposalResult {
    pub proposal_message: Vec<u8>,
    /// The proposal's reference (RFC 9420 §5.2), serialized: what
    /// `removePendingProposal` takes to withdraw it from this member's store
    /// before a commit carries it.
    ///
    /// Withdrawing is local. The other members keep the proposal they
    /// received, a commit of theirs can still carry it by reference, and this
    /// member then cannot process that commit. So withdraw only a proposal
    /// whose message has not been sent.
    pub proposal_ref: Vec<u8>,
}

pub struct CreateMessageResult {
    pub ciphertext: Vec<u8>,
}

pub struct ProcessedMessageResult {
    pub message_type: ProcessedMessageType,
    /// The sender's leaf index when a member sent it, **in the epoch the
    /// message was sent in** (`messageEpoch`), which need not be the group's
    /// current one. With past epochs kept (`maxPastEpochs` above zero), an
    /// application message from an earlier epoch is still accepted, and the
    /// leaf it names may since have been given to another member:
    /// `groupMemberAt` with this index then returns that other member. Tell
    /// who sent a message by `senderCredential`, never by looking this index
    /// up in the current group.
    pub sender_index: Option<u32>,
    /// The epoch the group was in when the message was processed — for a
    /// commit, the epoch it was applied to. It is **not** the epoch of an
    /// application message that arrives from an earlier epoch: that is
    /// `messageEpoch`.
    pub epoch: u64,
    pub application_message: Option<Vec<u8>>,
    pub has_staged_commit: bool,
    pub has_proposal: bool,
    pub proposal_type: Option<MlsProposalType>,
    /// The epoch the message was sent in, as MLS authenticated it. Lower than
    /// `epoch` for an application message from a past epoch, which the engine
    /// accepts only while that epoch's secrets are kept (`maxPastEpochs`);
    /// a commit or a proposal is accepted in the current epoch alone. Always
    /// set by the engine; optional only so code that builds a result itself
    /// keeps compiling.
    pub message_epoch: Option<u64>,
    /// The credential the message's signature was verified under,
    /// serialized. Where it comes from depends on who sent the message, which
    /// `processMessageWithInspect` and `inspectMessage` report as `sender`:
    /// - a member: the credential in that member's leaf **in the group of
    ///   `messageEpoch`**. A member removed since then is still named here by
    ///   its own credential, whoever holds its leaf now;
    /// - an external sender: its entry in that epoch's `ExternalSenders`;
    /// - a new member joining by an external commit: the credential the
    ///   commit itself carries. Nothing but the commit vouches for it.
    ///
    /// For a commit it is the committer's credential before the commit, which
    /// a commit that changes the committer's credential replaces.
    ///
    /// What this does **not** say: that the sender is a member now — a
    /// message from a past epoch is accepted from a member since removed;
    /// that the credential belongs to one member only — MLS keeps signature
    /// keys unique, not credentials; or that it names who it claims to, which
    /// is for the application to check against its own source of trust.
    ///
    /// Always set by the engine; optional only so code that builds a result
    /// itself keeps compiling.
    pub sender_credential: Option<Vec<u8>>,
    /// The additional authenticated data the sender attached to the message,
    /// empty when there is none. With this package it is the `aad` given to
    /// `createMessage`, `flexibleCommit` or `joinGroupExternalCommitV2`. A
    /// sender on another MLS implementation can attach it to a proposal too.
    ///
    /// It is signed with the message, so it is worth as much as
    /// `senderCredential` is. It is not encrypted: whoever delivers the
    /// message can read it. Always set by the engine; optional only so code
    /// that builds a result itself keeps compiling.
    pub aad: Option<Vec<u8>>,
}

pub struct ProcessedMessageInspectResult {
    pub message_type: ProcessedMessageType,
    /// The sender's leaf index when a member sent it; `None` for an external
    /// sender or a new member — `sender` tells those apart. The index is the
    /// sender's **in the epoch the message was sent in** (`messageEpoch`):
    /// with past epochs kept (`maxPastEpochs` above zero), the leaf it names
    /// may since have been given to another member, whom `groupMemberAt` then
    /// returns for it. Identify the sender by `senderCredential`, never by
    /// looking this index up in the current group.
    pub sender_index: Option<u32>,
    /// The epoch the group was in when the message was processed — for a
    /// commit, the epoch it applies to. It is **not** the epoch of an
    /// application message that arrives from an earlier epoch: that is
    /// `messageEpoch`.
    pub epoch: u64,
    pub application_message: Option<Vec<u8>>,
    pub staged_commit_info: Option<StagedCommitInfo>,
    pub proposal_type: Option<MlsProposalType>,
    /// Who sent the message, as MLS authenticated it — external senders and
    /// new members included. Always set by the engine; optional only so code
    /// that builds a result itself keeps compiling.
    pub sender: Option<MlsSenderInfo>,
    /// For a proposal message: what it proposes — the new leaf of an Update,
    /// the extensions of a GroupContextExtensions proposal, the member a
    /// Remove takes out — as `stagedCommitInfo.proposals` reports them for a
    /// commit.
    pub proposal_info: Option<StagedProposalInfo>,
    /// The epoch the message was sent in, as MLS authenticated it. Lower than
    /// `epoch` for an application message from a past epoch, which the engine
    /// accepts only while that epoch's secrets are kept (`maxPastEpochs`);
    /// a commit or a proposal is accepted in the current epoch alone. Always
    /// set by the engine; optional only so code that builds a result itself
    /// keeps compiling.
    pub message_epoch: Option<u64>,
    /// The credential the message's signature was verified under,
    /// serialized. Where it comes from depends on `sender` (in
    /// `processMessageWithInspect` and `inspectMessage`):
    /// - a member: the credential in that member's leaf **in the group of
    ///   `messageEpoch`**. A member removed since then is still named here by
    ///   its own credential, whoever holds its leaf now;
    /// - an external sender: its entry in that epoch's `ExternalSenders`;
    /// - a new member joining by an external commit: the credential the
    ///   commit itself carries. Nothing but the commit vouches for it.
    ///
    /// For a commit it is the committer's credential before the commit, which
    /// a commit that changes the committer's credential replaces:
    /// `stagedCommitInfo.committerCredential` is the one after it.
    ///
    /// What this does **not** say: that the sender is a member now — a
    /// message from a past epoch is accepted from a member since removed;
    /// that the credential belongs to one member only — MLS keeps signature
    /// keys unique, not credentials; or that it names who it claims to, which
    /// is for the application to check against its own source of trust.
    ///
    /// Always set by the engine; optional only so code that builds a result
    /// itself keeps compiling.
    pub sender_credential: Option<Vec<u8>>,
    /// The additional authenticated data the sender attached to the message,
    /// empty when there is none. With this package it is the `aad` given to
    /// `createMessage`, `flexibleCommit` or `joinGroupExternalCommitV2`. A
    /// sender on another MLS implementation can attach it to a proposal too.
    ///
    /// It is signed with the message, so it is worth as much as
    /// `senderCredential` is. It is not encrypted: whoever delivers the
    /// message can read it. Always set by the engine; optional only so code
    /// that builds a result itself keeps compiling.
    pub aad: Option<Vec<u8>>,
}

pub struct KeyPackageResult {
    pub key_package_bytes: Vec<u8>,
}

pub struct LeaveGroupResult {
    pub message: Vec<u8>,
}

pub struct GroupConfigurationResult {
    pub ciphersuite: MlsCiphersuite,
    pub wire_format_policy: MlsWireFormatPolicy,
    pub padding_size: u32,
    pub sender_ratchet_max_out_of_order: u32,
    pub sender_ratchet_max_forward_distance: u32,
}

// ═══════════════════════════════════════════════════════════════
// PAST EPOCH SECRETS
// ═══════════════════════════════════════════════════════════════

/// How many past epochs' message secrets a group keeps, as
/// `pastEpochDeletionPolicy` reports it.
///
/// An application message is encrypted under the epoch its sender was in. Once
/// a commit advances the group, a message that was already in flight can only
/// be read from the secrets of the epoch it was sent in — so a group that
/// keeps none of them discards such a message. Keeping a few is what lets a
/// delivery service reorder or delay messages across a commit.
///
/// ⚠ **Keeping any is a forward-secrecy trade-off, not a tuning knob.** The
/// secrets of a past epoch decrypt every message of that epoch, including ones
/// an attacker recorded earlier, for as long as they remain stored. OpenMLS
/// asks for the number to be as low as the delivery service allows; the
/// default keeps none.
pub struct PastEpochDeletionPolicyResult {
    /// True when the group keeps every past epoch's secrets — the state
    /// `setPastEpochDeletionPolicyKeepAll` puts it in. `maxEpochs` says
    /// nothing then.
    pub keep_all: bool,
    /// How many past epochs' secrets are kept, when `keepAll` is false. Zero
    /// — the default for a new group — keeps none.
    pub max_epochs: u32,
}

/// Reads OpenMLS's policy into the pair Dart sees.
///
/// Everything this cannot report as a number is reported as keep-all, which
/// keeps the surface total in both directions: the number that comes out is
/// always one `max_epochs_to_native` would take back in.
///
/// Two quite different inputs land in that arm.
///
/// ⚠ The first is not an edge case on every target. OpenMLS serializes
/// `KeepAll` as `usize::MAX` and deserializes only `u64::MAX` back into it, so
/// where `usize` is 32 bits — the Web, 32-bit Android — a stored `KeepAll`
/// comes back as `MaxEpochs(usize::MAX)` instead. Mapping it here is what makes
/// the Dart surface answer the same way on every platform.
///
/// The second is a number too large to be one of ours: everything this crate
/// writes came through `max_epochs_to_native` and so fits a `u32` with room to
/// spare, and a store written by another OpenMLS application could hold more.
/// Keep-all is the honest summary of such a value — it is more epochs than
/// anything will ever hold — and it beats reporting a number the setter would
/// refuse.
fn native_to_past_epoch_policy(policy: &PastEpochDeletionPolicy) -> PastEpochDeletionPolicyResult {
    let keep_all = PastEpochDeletionPolicyResult { keep_all: true, max_epochs: 0 };
    match policy {
        PastEpochDeletionPolicy::KeepAll => keep_all,
        PastEpochDeletionPolicy::MaxEpochs(n) => match u32::try_from(*n) {
            Ok(max_epochs) if max_epochs < u32::MAX => PastEpochDeletionPolicyResult {
                keep_all: false,
                max_epochs,
            },
            _ => keep_all,
        },
    }
}

fn max_epochs_to_native(max_epochs: u32) -> Result<PastEpochDeletionPolicy, String> {
    if max_epochs == u32::MAX {
        return Err(format!(
            "maxEpochs must be below {}: that value is what OpenMLS stores to mean \
             keep-all on a 32-bit target, so the two settings would be one stored \
             value there and two everywhere else. Use \
             setPastEpochDeletionPolicyKeepAll instead.",
            u32::MAX
        ));
    }
    Ok(PastEpochDeletionPolicy::MaxEpochs(max_epochs as usize))
}

/// Applies the optional "and keep at most this many" modifier.
///
/// Only the three selective deletions take it. `PastEpochDeletion::delete_all`
/// carries no time config, and OpenMLS applies the modifier only to requests
/// that have one — so `delete_all().max_past_epochs(n)` deletes everything and
/// ignores `n`. `deleteAllPastEpochSecrets` therefore does not offer it.
fn with_cap(deletion: PastEpochDeletion, max_past_epochs: Option<u32>) -> PastEpochDeletion {
    match max_past_epochs {
        Some(n) => deletion.max_past_epochs(n as usize),
        None => deletion,
    }
}

// ═══════════════════════════════════════════════════════════════
// MLS ENGINE
// ═══════════════════════════════════════════════════════════════

pub struct MlsEngine {
    db: parking_lot::RwLock<Option<std::sync::Arc<crate::encrypted_db::EncryptedDb>>>,
    /// Serializes the load → operate → save sequence of every operation.
    ///
    /// Each method loads a snapshot of the stored group state, lets OpenMLS
    /// mutate it in memory, then writes back the diff. Two calls that overlap
    /// would load the same base snapshot and the later write-back would drop
    /// the other one's changes — a merged commit, an advanced ratchet or a
    /// stored proposal would silently disappear and desynchronize the group.
    ///
    /// This is an async mutex on purpose: the guarded span contains `.await`
    /// points, and a blocking mutex would deadlock the single-threaded WASM
    /// event loop (where the same interleaving happens without threads).
    op_lock: futures::lock::Mutex<()>,
}

/// Exclusive session over one engine's storage.
///
/// Owns the snapshot provider *and* the engine-wide operation lock, so a
/// provider cannot exist without the lock being held. The guard lives until
/// the session is consumed by [`MlsEngine::commit`] (or dropped by a method
/// that only reads), which keeps the whole load → operate → save span
/// serialized.
struct OpSession<'a> {
    locks: OpLocks<'a>,
    provider: SnapshotOpenMlsProvider,
}

/// Everything an [`OpSession`] holds besides its snapshot.
///
/// Kept as one value so a method that has to move the provider out of the
/// session can bind the locks in the same `let` and keep them alive across the
/// write-back. Destructuring with `..` instead would drop them right there,
/// releasing the lock while the save is still running — which is the exact
/// interleaving this guards against.
struct OpLocks<'a> {
    /// Serializes operations on THIS engine — see [`MlsEngine::op_lock`].
    _guard: futures::lock::MutexGuard<'a, ()>,
    /// Serializes operations across browsing contexts of one origin, which the
    /// mutex above cannot see: another tab is another WASM instance with
    /// another engine, addressing the same IndexedDB database. Native needs no
    /// counterpart — its sidecar lock file refuses the second opener outright.
    #[cfg(target_arch = "wasm32")]
    _web_lock: crate::web_lock::WebLockGuard,
}

/// Delegates to the wrapped snapshot provider so `OpSession` can be handed to
/// OpenMLS directly — call sites never see the guard.
impl OpenMlsProvider for OpSession<'_> {
    type CryptoProvider = <SnapshotOpenMlsProvider as OpenMlsProvider>::CryptoProvider;
    type RandProvider = <SnapshotOpenMlsProvider as OpenMlsProvider>::RandProvider;
    type StorageProvider = <SnapshotOpenMlsProvider as OpenMlsProvider>::StorageProvider;

    fn storage(&self) -> &Self::StorageProvider {
        self.provider.storage()
    }

    fn crypto(&self) -> &Self::CryptoProvider {
        self.provider.crypto()
    }

    fn rand(&self) -> &Self::RandProvider {
        self.provider.rand()
    }
}

impl MlsEngine {
    // ═══════════════════════════════════════════════════════════
    // CONSTRUCTOR
    // ═══════════════════════════════════════════════════════════

    /// Create a new MlsEngine backed by an encrypted database.
    ///
    /// # Arguments
    ///
    /// * `dbPath` — Database location.
    ///   - **Native**: file path for SQLCipher (e.g. `"path/to/mls.db"`).
    ///     Use `":memory:"` for an ephemeral in-memory database (destroyed on drop,
    ///     useful for tests). A `"file:…"` URI is rejected: the path it resolves
    ///     to cannot be recovered without parsing the URI, so such a database
    ///     would get neither owner-only permissions nor the lock file below.
    ///   - **WASM**: IndexedDB database name (e.g. `"mls_account_123"`).
    ///     `":memory:"` stands for a new name with every engine, so no two share
    ///     a database. ⚠ It is not in memory: the database stays in the browser,
    ///     encrypted, until the site's data is cleared.
    ///   - Tip: include an account identifier in the path to isolate data per user
    ///     (e.g. `"mls_{account_id}.db"` on native, `"mls_{account_id}"` on web).
    ///
    /// * `encryptionKey` — 32-byte AES-256 key that protects data at rest.
    ///   The caller is responsible for generating, storing, and providing this key.
    ///   Recommended pattern: generate a random key on first launch and persist it
    ///   in platform secure storage (e.g. Keychain on iOS/macOS, Android Keystore,
    ///   or `flutter_secure_storage`).
    ///
    /// # One engine per database file
    ///
    /// On native the database is locked exclusively. A second engine on the same
    /// file — another instance, isolate or process — fails with "Database is
    /// already open by another connection or process" rather than silently
    /// overwriting this one's group state. `MlsEngine.close` releases the
    /// lock; an overlapping opener waits out a five-second timeout first, so
    /// handing the file over during teardown still works.
    ///
    /// On Unix this is held partly by a lock file next to the database, named
    /// `<db_path>.lock`, which the engine creates and never deletes. An empty
    /// file beside the database is expected; deleting it while an engine is
    /// running removes the protection.
    ///
    /// On the Web the shape is different, because the unit is a browser tab and
    /// not a process: tabs are opened and closed by the person using the
    /// application, so a second one is not refused. Every operation takes an
    /// exclusive Web Lock named after the IndexedDB database instead, which
    /// serializes the load → operate → save cycles of every tab on the origin.
    /// One that cannot get in within five seconds fails with "Database is busy"
    /// rather than waiting behind a wedged tab forever. A browser older than Web
    /// Locks (Chrome 69, Firefox 96, Safari 15.4) runs the operations without
    /// that guarantee.
    ///
    /// Calls on one engine are safe to make concurrently: each runs its
    /// load → operate → save cycle under an engine-wide lock.
    ///
    /// # On the web
    ///
    /// The page has to be served over `https`, or from `localhost`: on any other
    /// the browser offers no `crypto.subtle`, and this fails. An engine cannot be
    /// created in a web worker.
    ///
    /// A database that openmls 5.0.0 or an earlier release made is upgraded here,
    /// once: every value is encrypted again, for the entry it is stored under. No
    /// earlier release can open it after that. If the upgrade does not succeed,
    /// the database is as it was, the engine works with it as the earlier release
    /// did, and the next call of this tries again. `schemaVersion` tells which of
    /// the two it is. If another tab or other code in the page keeps the database
    /// open for 30 seconds, the browser lets nobody have it, and this fails. So it
    /// does if an upgrade did not succeed and the browser goes on giving the
    /// database the new number, as old versions of Chrome do while other code keeps
    /// it open.
    ///
    /// Only this makes a database. If one is deleted while an engine uses it, the
    /// engine's calls fail until it is created again.
    ///
    /// A browser may delete everything a site has stored, this database included,
    /// when the disk runs full. Ask it not to before you call this: README.md
    /// shows how.
    ///
    /// Whatever this fails with, it leaves the groups in the database as they
    /// were. Do not delete a database because of an error: try again later.
    pub async fn create(db_path: String, encryption_key: Vec<u8>) -> Result<MlsEngine, String> {
        let db = crate::encrypted_db::EncryptedDb::open(db_path, encryption_key).await?;
        Ok(MlsEngine {
            db: parking_lot::RwLock::new(Some(std::sync::Arc::new(db))),
            op_lock: futures::lock::Mutex::new(()),
        })
    }

    // ═══════════════════════════════════════════════════════════
    // INTERNAL HELPERS
    // ═══════════════════════════════════════════════════════════

    fn db(&self) -> Result<std::sync::Arc<crate::encrypted_db::EncryptedDb>, String> {
        self.db.read().as_ref().cloned().ok_or_else(|| "MlsEngine is closed".to_string())
    }

    /// Take every lock an operation needs, in one order everywhere.
    ///
    /// Engine-wide mutex first, cross-context lock second. The order is what
    /// keeps it deadlock-free: taking them the other way round in one of the
    /// two callers would be enough for two operations to hold one each.
    #[cfg(not(target_arch = "wasm32"))]
    async fn acquire_locks(&self) -> Result<OpLocks<'_>, String> {
        Ok(OpLocks { _guard: self.op_lock.lock().await })
    }

    /// See the native twin above. The Web build adds the cross-tab lock, whose
    /// wait can time out — which is why this returns a `Result` on both
    /// targets rather than only here.
    #[cfg(target_arch = "wasm32")]
    async fn acquire_locks(&self) -> Result<OpLocks<'_>, String> {
        let guard = self.op_lock.lock().await;
        let name = self.db()?.lock_name();
        let web_lock =
            crate::web_lock::acquire(&name, crate::web_lock::WEB_LOCK_TIMEOUT_MS).await?;
        Ok(OpLocks { _guard: guard, _web_lock: web_lock })
    }

    /// Take the operation locks and load a group's snapshot under them.
    async fn load_for_group(&self, group_id: &[u8]) -> Result<OpSession<'_>, String> {
        let locks = self.acquire_locks().await?;
        let entries = self.db()?.load_for_group(group_id).await?;
        Ok(OpSession {
            locks,
            provider: SnapshotOpenMlsProvider::new(SnapshotStorageProvider::from_entries(entries)),
        })
    }

    /// Take the operation locks and load the global (group-independent)
    /// snapshot under them.
    async fn load_global(&self) -> Result<OpSession<'_>, String> {
        let locks = self.acquire_locks().await?;
        let entries = self.db()?.load_global().await?;
        Ok(OpSession {
            locks,
            provider: SnapshotOpenMlsProvider::new(SnapshotStorageProvider::from_entries(entries)),
        })
    }

    /// Take the operation locks and load the snapshot a Welcome is joined
    /// in: the global scope *and* the group the Welcome invites into.
    ///
    /// A Welcome names its group only inside the GroupInfo it encrypts, so
    /// it is opened once in the global scope — where the key package it is
    /// addressed to lives — to read the ID, and that snapshot is thrown away
    /// unwritten. The join then runs on one that also holds the stored group
    /// of that ID, if any, so OpenMLS's check that the ID is not already in
    /// use (RFC 9420 §12.4.3.1) can see it. With the global scope alone it
    /// sees nothing, and the join writes over the stored group.
    ///
    /// The locks are held from the first load to the end of the operation,
    /// so nothing can change the group between the two.
    async fn load_for_welcome(
        &self,
        join_config: &MlsGroupJoinConfig,
        welcome: &Welcome,
    ) -> Result<OpSession<'_>, String> {
        let OpSession { locks, provider } = self.load_global().await?;
        let group_id = ProcessedWelcome::new_from_welcome(&provider, join_config, welcome.clone())
            .map_err(|e| format!("Failed to process welcome: {}", e))?
            .unverified_group_info()
            .group_id()
            .clone();
        drop(provider);
        let entries = self.db()?.load_for_group(group_id.as_slice()).await?;
        Ok(OpSession {
            locks,
            provider: SnapshotOpenMlsProvider::new(SnapshotStorageProvider::from_entries(entries)),
        })
    }

    /// Take the operation locks and load the snapshot an external commit
    /// joins in: the global scope and the group the GroupInfo names.
    ///
    /// OpenMLS does not check an external join's group ID against storage,
    /// and an external join is how a client rejoins a group it lost track
    /// of. So a group stored under that ID is refused here unless `replace`.
    /// Then every entry under the ID is taken out of the snapshot before the
    /// join writes the new group — the stored group's when told to replace
    /// it, and otherwise entries no group loads from — and the write that
    /// stores the new group deletes them with it: a join that fails keeps
    /// them. On the global scope alone, as before, the join wrote over the
    /// stored group and left its queued proposals and an earlier epoch's key
    /// pairs behind under the new group's ID.
    async fn load_for_external_join(
        &self,
        group_info: &VerifiableGroupInfo,
        replace: bool,
    ) -> Result<OpSession<'_>, String> {
        let group_id = group_info.group_id().clone();
        let session = self.load_for_group(group_id.as_slice()).await?;
        // Replacing needs no load, so a stored group that no longer loads
        // can be replaced too.
        if !replace
            && MlsGroup::load(session.storage(), &group_id)
                .map_err(|e| {
                    format!(
                        "Failed to join group via external commit: the group stored under \
                         this ID does not load ({e}). To replace it, pass \
                         replaceStoredGroup: true (group ID {})",
                        hex(group_id.as_slice())
                    )
                })?
                .is_some()
        {
            return Err(format!(
                "Failed to join group via external commit: {EXTERNAL_JOIN_STORED_GROUP} \
                 (group ID {})",
                hex(group_id.as_slice())
            ));
        }
        // OpenMLS deletes a group it replaces, and would find none to delete.
        forget_group(session.storage(), &group_id)?;
        Ok(session)
    }

    /// Diff a session's snapshot, write it back, and release the operation
    /// lock.
    async fn commit(&self, session: OpSession<'_>, group_id: Option<&[u8]>) -> Result<(), String> {
        // Binding the locks keeps them alive until this function returns, so
        // the write-back still happens under them.
        let OpSession { locks: _locks, provider } = session;
        let updates = provider.into_storage().into_updates();
        if updates.upserts.is_empty() && updates.deletes.is_empty() {
            return Ok(());
        }
        self.db()?.save_updates(updates, group_id).await
    }

    /// [`Self::commit`] for a call that takes one global entry out. Returns
    /// whether the database held it.
    async fn commit_deletion(&self, session: OpSession<'_>) -> Result<bool, String> {
        let OpSession { locks: _locks, provider } = session;
        let updates = provider.into_storage().into_updates();
        if updates.deletes.is_empty() {
            return Ok(false);
        }
        self.db()?.save_updates(updates, None).await?;
        Ok(true)
    }

    // ═══════════════════════════════════════════════════════════
    // KEY PACKAGES
    // ═══════════════════════════════════════════════════════════

    /// Builds a key package with OpenMLS's defaults for everything except the
    /// ciphersuite and the credential.
    ///
    /// Its leaf advertises that ciphersuite alone, and the credential's type.
    /// To advertise more, to change the lifetime, mark the package last-resort,
    /// or attach extensions, use `createKeyPackageWithOptions` instead:
    /// `KeyPackageOptions.capabilities` is where the lists go.
    pub async fn create_key_package(
        &self,
        ciphersuite: MlsCiphersuite,
        signer_bytes: Vec<u8>,
        credential_identity: Vec<u8>,
        signer_public_key: Vec<u8>,
        credential_bytes: Option<Vec<u8>>,
    ) -> Result<KeyPackageResult, String> {
        let cs = ciphersuite_to_native(&ciphersuite);
        let signer = signer_from_bytes(signer_bytes)?;
        let credential_with_key = build_credential_with_key(
            &credential_identity, &signer_public_key, credential_bytes.as_deref(),
        )?;

        let provider = self.load_global().await?;

        let key_package_bundle = KeyPackage::builder()
            .build(cs, &provider, &signer, credential_with_key)
            .map_err(|e| format!("Failed to create key package: {}", e))?;

        let kp_bytes = key_package_bundle
            .key_package()
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize key package: {}", e))?;

        self.commit(provider, None).await?;

        Ok(KeyPackageResult {
            key_package_bytes: kp_bytes,
        })
    }

    /// Builds a key package, overriding the defaults `createKeyPackage` leaves
    /// alone.
    ///
    /// Every field of `KeyPackageOptions` but `lastResort` is optional.
    /// `capabilities` is the one other clients act on: a group can use only the
    /// extensions, proposals and credential types that every member's leaf
    /// lists. By default the leaf lists what this key package uses itself, so
    /// name there whatever else the client is to be ready for.
    pub async fn create_key_package_with_options(
        &self,
        ciphersuite: MlsCiphersuite,
        signer_bytes: Vec<u8>,
        credential_identity: Vec<u8>,
        signer_public_key: Vec<u8>,
        options: KeyPackageOptions,
        credential_bytes: Option<Vec<u8>>,
    ) -> Result<KeyPackageResult, String> {
        let cs = ciphersuite_to_native(&ciphersuite);
        let signer = signer_from_bytes(signer_bytes)?;
        let credential_with_key = build_credential_with_key(
            &credential_identity, &signer_public_key, credential_bytes.as_deref(),
        )?;

        let provider = self.load_global().await?;
        let mut builder = KeyPackage::builder();

        if let Some(lifetime_secs) = options.lifetime_seconds {
            builder = builder.key_package_lifetime(Lifetime::new(lifetime_secs));
        }
        if options.last_resort {
            builder = builder.mark_as_last_resort();
        }
        let credential_type = credential_with_key.credential.credential_type();
        if let Some(caps) = key_package_capabilities(&options, cs, credential_type)? {
            builder = builder.leaf_node_capabilities(caps);
        }
        if let Some(ref leaf_exts) = options.leaf_node_extensions {
            let extensions = Extensions::from_vec(extensions_from_mls(leaf_exts)?)
                .map_err(|e| format!("Failed to create leaf node extensions: {}", e))?;
            builder = builder.leaf_node_extensions(extensions);
        }
        if let Some(ref kp_exts) = options.key_package_extensions {
            let extensions = Extensions::from_vec(extensions_from_mls(kp_exts)?)
                .map_err(|e| format!("Failed to create key package extensions: {}", e))?;
            builder = builder.key_package_extensions(extensions);
        }

        let key_package_bundle = builder
            .build(cs, &provider, &signer, credential_with_key)
            .map_err(|e| format!("Failed to create key package: {}", e))?;

        let kp_bytes = key_package_bundle
            .key_package()
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize key package: {}", e))?;

        self.commit(provider, None).await?;

        Ok(KeyPackageResult {
            key_package_bytes: kp_bytes,
        })
    }

    // ═══════════════════════════════════════════════════════════
    // GROUP CREATION
    // ═══════════════════════════════════════════════════════════

    /// Creates a group with this client as its only member, under `groupId`
    /// when one is given and a random ID otherwise.
    ///
    /// The signer has to be a key pair for the ciphersuite in `config`: one of
    /// another signature algorithm is refused.
    ///
    /// Fails when this engine already stores a group under `groupId`. To reuse
    /// the ID, delete that group with `deleteGroup` first.
    pub async fn create_group(
        &self,
        config: MlsGroupConfig,
        signer_bytes: Vec<u8>,
        credential_identity: Vec<u8>,
        signer_public_key: Vec<u8>,
        group_id: Option<Vec<u8>>,
        credential_bytes: Option<Vec<u8>>,
    ) -> Result<CreateGroupResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        check_signer_suits(&signer, ciphersuite_to_native(&config.ciphersuite))?;
        let credential_with_key = build_credential_with_key(
            &credential_identity, &signer_public_key, credential_bytes.as_deref(),
        )?;

        // A group stored under the requested ID has to be in the snapshot:
        // that is where OpenMLS looks before it creates one under the same
        // ID, and with the global scope alone the commit below would write
        // over it.
        let provider = match &group_id {
            Some(gid) => self.load_for_group(gid).await?,
            None => self.load_global().await?,
        };
        let create_config = config.to_create_config();

        let mls_group = if let Some(gid) = group_id {
            MlsGroup::new_with_group_id(
                &provider,
                &signer,
                &create_config,
                GroupId::from_slice(&gid),
                credential_with_key,
            )
        } else {
            MlsGroup::new(&provider, &signer, &create_config, credential_with_key)
        };

        let mls_group = mls_group.map_err(new_group_error)?;
        let gid = mls_group.group_id().as_slice().to_vec();

        self.commit(provider, Some(&gid)).await?;

        Ok(CreateGroupResult { group_id: gid })
    }

    /// `createGroup` with the rest of OpenMLS's group builder: lifetime,
    /// extensions and capabilities.
    ///
    /// The creator's leaf has to support the group it starts. The type of
    /// every extension of the application's own in `groupContextExtensions`
    /// has to be in `capabilities.extensions`, and what a RequiredCapabilities
    /// extension there asks for in the list it concerns. No default adds them:
    /// without them the call fails.
    ///
    /// Fails when this engine already stores a group under `groupId`, as
    /// `createGroup` does.
    #[allow(clippy::too_many_arguments)]
    pub async fn create_group_with_builder(
        &self,
        config: MlsGroupConfig,
        signer_bytes: Vec<u8>,
        credential_identity: Vec<u8>,
        signer_public_key: Vec<u8>,
        group_id: Option<Vec<u8>>,
        lifetime_seconds: Option<u64>,
        group_context_extensions: Option<Vec<MlsExtension>>,
        leaf_node_extensions: Option<Vec<MlsExtension>>,
        capabilities: Option<MlsCapabilities>,
        credential_bytes: Option<Vec<u8>>,
    ) -> Result<CreateGroupResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        check_signer_suits(&signer, ciphersuite_to_native(&config.ciphersuite))?;
        let credential_with_key = build_credential_with_key(
            &credential_identity, &signer_public_key, credential_bytes.as_deref(),
        )?;

        // See `create_group`: OpenMLS checks the requested ID against what
        // the snapshot holds.
        let provider = match &group_id {
            Some(gid) => self.load_for_group(gid).await?,
            None => self.load_global().await?,
        };

        let cs = super::types::ciphersuite_to_native(&config.ciphersuite);
        let wf = super::types::wire_format_to_native(&config.wire_format_policy);

        let mut builder = MlsGroup::builder()
            .ciphersuite(cs)
            .with_wire_format_policy(wf)
            .use_ratchet_tree_extension(config.use_ratchet_tree_extension)
            .max_past_epochs(config.max_past_epochs as usize)
            .padding_size(config.padding_size as usize)
            .sender_ratchet_configuration(SenderRatchetConfiguration::new(
                config.sender_ratchet_max_out_of_order,
                config.sender_ratchet_max_forward_distance,
            ));

        if let Some(gid) = group_id {
            builder = builder.with_group_id(GroupId::from_slice(&gid));
        }
        if let Some(lifetime_secs) = lifetime_seconds {
            builder = builder.lifetime(Lifetime::new(lifetime_secs));
        }
        if let Some(ref gc_exts) = group_context_extensions {
            let extensions = Extensions::from_vec(extensions_from_mls(gc_exts)?)
                .map_err(|e| format!("Failed to create group context extensions: {}", e))?;
            builder = builder.with_group_context_extensions(extensions);
        }
        if let Some(ref leaf_exts) = leaf_node_extensions {
            let extensions = Extensions::from_vec(extensions_from_mls(leaf_exts)?)
                .map_err(|e| format!("Failed to create leaf node extensions: {}", e))?;
            builder = builder
                .with_leaf_node_extensions(extensions)
                .map_err(|e| format!("Failed to set leaf node extensions: {}", e))?;
        }
        if let Some(ref caps) = capabilities {
            let uses = LeafUses {
                ciphersuite: cs,
                credential: credential_with_key.credential.credential_type(),
                extensions: extension_types(leaf_node_extensions.as_deref()).collect(),
                last_resort: false,
            };
            builder = builder.with_capabilities(capabilities_to_native(caps, &uses)?);
        }

        let mls_group = builder
            .build(&provider, &signer, credential_with_key)
            .map_err(new_group_error)?;

        let gid = mls_group.group_id().as_slice().to_vec();

        self.commit(provider, Some(&gid)).await?;

        Ok(CreateGroupResult { group_id: gid })
    }

    // ═══════════════════════════════════════════════════════════
    // JOINING A GROUP
    // ═══════════════════════════════════════════════════════════

    /// Joins the group a Welcome invites this client into.
    ///
    /// Fails when this engine already stores a group with the Welcome's
    /// group ID. RFC 9420 has a joiner check that the ID is not one it is
    /// already using, and accepting would replace the stored group with the
    /// one the Welcome describes — whoever sent it. That includes a group
    /// this client has left or been removed from: to accept a new invitation
    /// into it, delete the old state with `deleteGroup` first.
    /// `inspectWelcome` reads the group ID without joining.
    ///
    /// Joining signs nothing, so this takes no signer. The calls that sign for
    /// this member from now on take the one its key package was made with.
    pub async fn join_group_from_welcome(
        &self,
        config: MlsGroupConfig,
        welcome_bytes: Vec<u8>,
        ratchet_tree_bytes: Option<Vec<u8>>,
    ) -> Result<JoinGroupResult, String> {
        let welcome_msg = MlsMessageIn::tls_deserialize_exact_bytes(&welcome_bytes)
            .map_err(|e| format!("Failed to deserialize welcome: {}", e))?;
        let welcome = match welcome_msg.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err("Message is not a Welcome".to_string()),
        };

        let join_config = config.to_join_config();
        let ratchet_tree: Option<RatchetTreeIn> = ratchet_tree_bytes
            .map(|rt_bytes| {
                RatchetTreeIn::tls_deserialize_exact_bytes(&rt_bytes)
                    .map_err(|e| format!("Failed to deserialize ratchet tree: {}", e))
            })
            .transpose()?;

        let provider = self.load_for_welcome(&join_config, &welcome).await?;

        let staged = StagedWelcome::new_from_welcome(&provider, &join_config, welcome, ratchet_tree)
            .map_err(|e| welcome_error("Failed to process welcome", e))?;
        let mls_group = staged
            .into_group(&provider)
            .map_err(|e| format!("Failed to join group from welcome: {}", e))?;

        let gid = mls_group.group_id().as_slice().to_vec();

        self.commit(provider, Some(&gid)).await?;

        Ok(JoinGroupResult { group_id: gid })
    }

    /// `joinGroupFromWelcome` with OpenMLS's join options.
    ///
    /// Fails when this engine already stores a group with the Welcome's
    /// group ID, as `joinGroupFromWelcome` does.
    pub async fn join_group_from_welcome_with_options(
        &self,
        config: MlsGroupConfig,
        welcome_bytes: Vec<u8>,
        ratchet_tree_bytes: Option<Vec<u8>>,
        skip_lifetime_validation: bool,
    ) -> Result<JoinGroupResult, String> {
        let welcome_msg = MlsMessageIn::tls_deserialize_exact_bytes(&welcome_bytes)
            .map_err(|e| format!("Failed to deserialize welcome: {}", e))?;
        let welcome = match welcome_msg.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err("Message is not a Welcome".to_string()),
        };

        let join_config = config.to_join_config();
        let provider = self.load_for_welcome(&join_config, &welcome).await?;

        let mut join_builder = StagedWelcome::build_from_welcome(&provider, &join_config, welcome)
            .map_err(|e| format!("Failed to process welcome: {}", e))?;

        if let Some(rt_bytes) = ratchet_tree_bytes {
            let ratchet_tree = RatchetTreeIn::tls_deserialize_exact_bytes(&rt_bytes)
                .map_err(|e| format!("Failed to deserialize ratchet tree: {}", e))?;
            join_builder = join_builder.with_ratchet_tree(ratchet_tree);
        }
        if skip_lifetime_validation {
            join_builder = join_builder.skip_lifetime_validation();
        }

        let staged = join_builder
            .build()
            .map_err(|e| welcome_error("Failed to build staged welcome", e))?;
        let mls_group = staged
            .into_group(&provider)
            .map_err(|e| format!("Failed to join group from welcome: {}", e))?;

        let gid = mls_group.group_id().as_slice().to_vec();

        self.commit(provider, Some(&gid)).await?;

        Ok(JoinGroupResult { group_id: gid })
    }

    /// Reads which group a Welcome is for, without joining it and without using
    /// up the key package.
    ///
    /// Nothing in the result is authenticated yet. Fails when the Welcome is
    /// for none of this engine's key packages, or needs a pre-shared key it
    /// does not store.
    pub async fn inspect_welcome(
        &self,
        config: MlsGroupConfig,
        welcome_bytes: Vec<u8>,
    ) -> Result<WelcomeInspectResult, String> {
        let provider = self.load_global().await?;

        let welcome_msg = MlsMessageIn::tls_deserialize_exact_bytes(&welcome_bytes)
            .map_err(|e| format!("Failed to deserialize welcome: {}", e))?;
        let welcome = match welcome_msg.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err("Message is not a Welcome".to_string()),
        };

        let join_config = config.to_join_config();
        let processed = ProcessedWelcome::new_from_welcome(&provider, &join_config, welcome)
            .map_err(|e| format!("Failed to process welcome: {}", e))?;

        let vgi = processed.unverified_group_info();
        Ok(WelcomeInspectResult {
            group_id: vgi.group_id().as_slice().to_vec(),
            ciphersuite: native_to_ciphersuite(vgi.ciphersuite())?,
            psk_count: processed.psks().len() as u32,
            epoch: vgi.epoch().as_u64(),
        })
    }

    /// Derives a secret from the epoch a Welcome invites this client into,
    /// **without joining the group**.
    ///
    /// This is `exportSecret` one step earlier: same derivation, same
    /// `label`/`context`/`keyLength` meaning, but reachable while the
    /// invitation is still only an invitation. It is what lets a client agree
    /// a key with the inviter — or prove to a third party that it can read the
    /// epoch — before it decides whether to accept.
    ///
    /// Like `inspectWelcome`, this writes nothing, and that is load-bearing
    /// rather than incidental. Processing a Welcome consumes the key package
    /// it was addressed to: OpenMLS deletes it from storage unless it is
    /// marked last-resort. Here that delete lands in this call's snapshot and
    /// is discarded with it, because neither this function nor `inspectWelcome`
    /// commits — so a later `joinGroupFromWelcome` on the same Welcome still
    /// finds its key package. Committing from either would silently burn the
    /// invitation.
    ///
    /// The secret comes from the unverified group info in the Welcome. The
    /// confirmation tag is only checked when the Welcome is staged into a
    /// group, which happens in `joinGroupFromWelcome` and not here.
    ///
    /// It sees the storage the real join opens the Welcome in: the global
    /// scope, where pre-shared keys live (they are stored ungrouped, like key
    /// packages). So a Welcome that carries PSKs resolves them here or fails
    /// here for the same reason it would there — this function is never the
    /// narrower of the two. The join loads one thing more, the stored group of
    /// the Welcome's ID, and refuses a Welcome whose ID is already stored; this
    /// function does not check that.
    pub async fn export_welcome_secret(
        &self,
        config: MlsGroupConfig,
        welcome_bytes: Vec<u8>,
        label: String,
        context: Vec<u8>,
        key_length: u32,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_global().await?;

        let welcome_msg = MlsMessageIn::tls_deserialize_exact_bytes(&welcome_bytes)
            .map_err(|e| format!("Failed to deserialize welcome: {}", e))?;
        let welcome = match welcome_msg.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err("Message is not a Welcome".to_string()),
        };

        let join_config = config.to_join_config();
        let processed = ProcessedWelcome::new_from_welcome(&provider, &join_config, welcome)
            .map_err(|e| format!("Failed to process welcome: {}", e))?;

        processed
            .export_secret(provider.crypto(), &label, &context, key_length as usize)
            .map(|secret| secret.as_slice().to_vec())
            .map_err(|e| format!("Failed to export secret from welcome: {}", e))
    }

    /// The extensions in the GroupInfo of a Welcome
    /// (`FlexibleCommitOptions.groupInfoExtensions`), and the member that
    /// signed that GroupInfo, read **without joining the group**.
    ///
    /// They are returned only once the Welcome has been staged as
    /// `joinGroupFromWelcome` stages it. Staging checks:
    /// - the GroupInfo's signature, against the leaf the GroupInfo names as
    ///   its signer, in the ratchet tree that came with the Welcome;
    /// - that tree, against the GroupInfo;
    /// - the confirmation tag, against the epoch's secrets.
    ///
    /// A Welcome that fails a check fails here.
    ///
    /// That proves the extensions are what `signer` wrote. It proves nothing
    /// about who `signer` is. Usually it is the committer, but two other
    /// parties can produce a Welcome that passes the same checks:
    /// - any member of the new epoch, under its own signature;
    /// - anyone who holds one of this client's key packages, from a group of
    ///   their own.
    ///
    /// Before acting on the extensions, authenticate `signer` as before any
    /// join: by its signature key, which is what the signature binds. A basic
    /// credential's identity is whatever its owner claims.
    ///
    /// Nor are they a secret the newcomer alone holds: the welcome secret
    /// that encrypts them is derived by every member that processes the
    /// commit (RFC 9420 §12.4.2).
    ///
    /// Writes nothing, like `inspectWelcome` and `exportWelcomeSecret`: the
    /// key package the Welcome is addressed to is still there for the join.
    /// Unlike `joinGroupFromWelcomeWithOptions`, leaf lifetimes are always
    /// checked. A Welcome without a ratchet tree extension needs
    /// `ratchetTreeBytes`: the tree of the epoch the Welcome is for.
    ///
    /// Nor, since it joins nothing, does it check the Welcome's group ID
    /// against the groups this engine stores: extensions are returned for a
    /// Welcome under an ID that is already in use, and `joinGroupFromWelcome`
    /// then refuses that Welcome.
    ///
    /// The ratchet tree extension is left out, since it is the group's tree
    /// rather than something a committer adds. So is the external public key,
    /// which a Welcome's GroupInfo does not carry.
    pub async fn welcome_group_info_extensions(
        &self,
        config: MlsGroupConfig,
        welcome_bytes: Vec<u8>,
        ratchet_tree_bytes: Option<Vec<u8>>,
    ) -> Result<WelcomeGroupInfoExtensions, String> {
        let provider = self.load_global().await?;

        let welcome_msg = MlsMessageIn::tls_deserialize_exact_bytes(&welcome_bytes)
            .map_err(|e| format!("Failed to deserialize welcome: {}", e))?;
        let welcome = match welcome_msg.extract() {
            MlsMessageBodyIn::Welcome(w) => w,
            _ => return Err("Message is not a Welcome".to_string()),
        };

        let join_config = config.to_join_config();
        let processed = ProcessedWelcome::new_from_welcome(&provider, &join_config, welcome)
            .map_err(|e| format!("Failed to process welcome: {}", e))?;
        // Read before staging consumes it; staging below verifies this very
        // GroupInfo, so they count only once it succeeds.
        let extensions = processed.unverified_group_info().extensions().clone();

        let ratchet_tree = ratchet_tree_bytes
            .map(|bytes| {
                RatchetTreeIn::tls_deserialize_exact_bytes(&bytes)
                    .map_err(|e| format!("Failed to deserialize ratchet tree: {}", e))
            })
            .transpose()?;
        let staged = processed
            .into_staged_welcome(&provider, ratchet_tree)
            .map_err(|e| format!("Failed to verify welcome: {}", e))?;

        let signer_leaf = staged
            .welcome_sender()
            .map_err(|e| format!("Failed to read the welcome's signer: {}", e))?;
        let signer = MlsMemberInfo {
            index: staged.welcome_sender_index().u32(),
            credential: signer_leaf
                .credential()
                .tls_serialize_detached()
                .map_err(|e| format!("Failed to serialize the signer's credential: {}", e))?,
            signature_key: signer_leaf.signature_key().as_slice().to_vec(),
        };

        let extensions = extensions
            .iter()
            .filter(|ext| {
                !matches!(ext, Extension::RatchetTree(_) | Extension::ExternalPub(_))
            })
            .map(extension_to_mls)
            .collect::<Result<Vec<_>, _>>()?;

        Ok(WelcomeGroupInfoExtensions { extensions, signer })
    }

    /// Joins the group a GroupInfo describes by an external commit
    /// (RFC 9420 §12.4.3.2), as the member `credentialIdentity` and
    /// `signerPublicKey` name. `joinGroupExternalCommitV2` does the same with
    /// more options.
    ///
    /// Refused, with nothing written, when this engine already stores a group
    /// under the GroupInfo's group ID — unless `replaceStoredGroup` is true,
    /// which is how a client rejoins a group whose state it lost track of.
    /// Every entry stored under that group ID is then deleted, in the write
    /// that stores the new group, so a join that fails keeps them all. The
    /// engine cannot tell a later epoch of the stored group from another
    /// group under the same ID, which anyone can create: replace only from a
    /// GroupInfo whose source the application trusts to speak for that group.
    ///
    /// The leaf this client joins with lists what it uses itself. A group can
    /// ask for more, and refuses a joiner whose leaf does not list it: every
    /// credential type its members use, the types of the extensions in its
    /// context, and what its RequiredCapabilities name. Pass those in
    /// `leafNodeCapabilities`, where an empty list stands for what the leaf
    /// uses. In turn, every member's leaf has to list the type of the joiner's
    /// credential.
    ///
    /// **The group is stored as joined in this call, before the delivery
    /// service has accepted the commit.** If it does not — another commit took
    /// the epoch — this engine holds a state the other members never reach.
    /// Join again from a GroupInfo of the group's current epoch, with
    /// `replaceStoredGroup: true`: the attempt that lost is now the group this
    /// engine stores under that ID, so a plain retry is refused, a first join
    /// included.
    #[allow(deprecated)]
    #[allow(clippy::too_many_arguments)]
    pub async fn join_group_external_commit(
        &self,
        config: MlsGroupConfig,
        group_info_bytes: Vec<u8>,
        ratchet_tree_bytes: Option<Vec<u8>>,
        signer_bytes: Vec<u8>,
        credential_identity: Vec<u8>,
        signer_public_key: Vec<u8>,
        credential_bytes: Option<Vec<u8>>,
        replace_stored_group: Option<bool>,
        leaf_node_capabilities: Option<MlsCapabilities>,
    ) -> Result<ExternalJoinResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let credential_with_key = build_credential_with_key(
            &credential_identity, &signer_public_key, credential_bytes.as_deref(),
        )?;

        let gi_msg = MlsMessageIn::tls_deserialize_exact_bytes(&group_info_bytes)
            .map_err(|e| format!("Failed to deserialize group info: {}", e))?;
        let verifiable_group_info = match gi_msg.extract() {
            MlsMessageBodyIn::GroupInfo(gi) => gi,
            _ => return Err("Not a GroupInfo message".to_string()),
        };
        check_signer_suits(&signer, verifiable_group_info.ciphersuite())?;
        let capabilities = external_joiner_capabilities(
            leaf_node_capabilities.as_ref(),
            &verifiable_group_info,
            credential_with_key.credential.credential_type(),
        )?;

        let provider = self
            .load_for_external_join(&verifiable_group_info, replace_stored_group.unwrap_or(false))
            .await?;
        let join_config = config.to_join_config();

        let ratchet_tree: Option<RatchetTreeIn> = ratchet_tree_bytes
            .map(|rt_bytes| {
                RatchetTreeIn::tls_deserialize_exact_bytes(&rt_bytes)
                    .map_err(|e| format!("Failed to deserialize ratchet tree: {}", e))
            })
            .transpose()?;

        let (mls_group, commit_out, group_info_opt) = MlsGroup::join_by_external_commit(
            &provider, &signer, ratchet_tree, verifiable_group_info, &join_config, capabilities, None, &[], credential_with_key,
        )
        .map_err(|e| match e {
            // Its own text is no more than "Error creating external commit."
            ExternalCommitError::CommitError(reason) => {
                format!("Failed to join group via external commit: {}", reason)
            }
            other => format!("Failed to join group via external commit: {}", other),
        })?;

        let gid = mls_group.group_id().as_slice().to_vec();
        let commit_bytes = commit_out
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&gid)).await?;

        Ok(ExternalJoinResult {
            group_id: gid,
            commit: commit_bytes,
            group_info: gi_bytes,
        })
    }

    /// Joins the group a GroupInfo describes by an external commit, as
    /// `joinGroupExternalCommit` does, with additional authenticated data for
    /// the commit and the option to skip the GroupInfo's lifetime checks.
    ///
    /// A group this engine already stores under the GroupInfo's group ID is
    /// refused and replaced exactly as there: refused, with nothing written,
    /// unless `replaceStoredGroup` is true, and then every entry stored under
    /// that group ID is deleted in the write that stores the new group. The
    /// engine cannot tell a later epoch of the stored group from another group
    /// under the same ID: replace only from a GroupInfo whose source the
    /// application trusts to speak for that group.
    ///
    /// `leafNodeCapabilities` works as there too: a group can ask for more than
    /// a leaf lists by default.
    ///
    /// As there, the group is stored as joined before the delivery service has
    /// accepted the commit: if it does not, join again from a GroupInfo of the
    /// group's current epoch with `replaceStoredGroup: true`.
    #[allow(clippy::too_many_arguments)]
    pub async fn join_group_external_commit_v2(
        &self,
        config: MlsGroupConfig,
        group_info_bytes: Vec<u8>,
        ratchet_tree_bytes: Option<Vec<u8>>,
        signer_bytes: Vec<u8>,
        credential_identity: Vec<u8>,
        signer_public_key: Vec<u8>,
        aad: Option<Vec<u8>>,
        skip_lifetime_validation: bool,
        credential_bytes: Option<Vec<u8>>,
        replace_stored_group: Option<bool>,
        leaf_node_capabilities: Option<MlsCapabilities>,
    ) -> Result<ExternalJoinResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let credential_with_key = build_credential_with_key(
            &credential_identity, &signer_public_key, credential_bytes.as_deref(),
        )?;

        let gi_msg = MlsMessageIn::tls_deserialize_exact_bytes(&group_info_bytes)
            .map_err(|e| format!("Failed to deserialize group info: {}", e))?;
        let verifiable_group_info = match gi_msg.extract() {
            MlsMessageBodyIn::GroupInfo(gi) => gi,
            _ => return Err("Not a GroupInfo message".to_string()),
        };
        check_signer_suits(&signer, verifiable_group_info.ciphersuite())?;
        let capabilities = external_joiner_capabilities(
            leaf_node_capabilities.as_ref(),
            &verifiable_group_info,
            credential_with_key.credential.credential_type(),
        )?;

        let provider = self
            .load_for_external_join(&verifiable_group_info, replace_stored_group.unwrap_or(false))
            .await?;
        let join_config = config.to_join_config();

        let mut ext_builder = MlsGroup::external_commit_builder().with_config(join_config);
        if let Some(rt_bytes) = ratchet_tree_bytes {
            let ratchet_tree = RatchetTreeIn::tls_deserialize_exact_bytes(&rt_bytes)
                .map_err(|e| format!("Failed to deserialize ratchet tree: {}", e))?;
            ext_builder = ext_builder.with_ratchet_tree(ratchet_tree);
        }
        if let Some(aad_bytes) = aad {
            ext_builder = ext_builder.with_aad(aad_bytes);
        }
        if skip_lifetime_validation {
            ext_builder = ext_builder.skip_lifetime_validation();
        }

        let mut leaf_node_parameters = LeafNodeParameters::builder();
        if let Some(capabilities) = capabilities {
            leaf_node_parameters = leaf_node_parameters.with_capabilities(capabilities);
        }
        let commit_builder = ext_builder
            .build_group(&provider, verifiable_group_info, credential_with_key)
            .map_err(|e| format!("Failed to build external commit group: {}", e))?
            .leaf_node_parameters(leaf_node_parameters.build());
        let commit_builder = commit_builder
            .load_psks(provider.storage())
            .map_err(|e| format!("Failed to load PSKs: {}", e))?;
        let commit_builder = commit_builder
            .build(provider.rand(), provider.crypto(), &signer, |_| true)
            .map_err(|e| format!("Failed to build external commit: {}", e))?;
        let (mls_group, bundle) = commit_builder
            .finalize(&provider)
            .map_err(|e| format!("Failed to finalize external commit: {}", e))?;

        let gid = mls_group.group_id().as_slice().to_vec();
        let (commit_out, _welcome_opt, gi_opt) = bundle.into_messages();
        let commit_bytes = commit_out
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let gi_bytes = group_info_message(gi_opt)?;

        self.commit(provider, Some(&gid)).await?;

        Ok(ExternalJoinResult {
            group_id: gid,
            commit: commit_bytes,
            group_info: gi_bytes,
        })
    }

    // ═══════════════════════════════════════════════════════════
    // STATE QUERIES (read-only)
    // ═══════════════════════════════════════════════════════════

    /// The ID of every group this engine stores, in no particular order.
    ///
    /// These are the groups the other methods can load, and the IDs that
    /// `createGroup` and `joinGroupFromWelcome` refuse as already in use, as
    /// do the external joins unless told to replace the group. A group this
    /// client has left or been removed from stays listed until `deleteGroup`
    /// removes it; `groupIsActive` tells the two apart.
    ///
    /// Only storage keys are read, never the group state behind them, so the
    /// cost grows with the number of groups and not with their size. What an
    /// application shows for a group — a title, the last message — is not
    /// MLS state and is not stored here.
    pub async fn group_ids(&self) -> Result<Vec<Vec<u8>>, String> {
        // Under the operation locks like every other call, so the list
        // reflects exactly the calls that took them before this one.
        let _locks = self.acquire_locks().await?;
        let keys = self.db()?.keys_with_prefix(STORED_GROUP_KEY_PREFIX).await?;
        let mut group_ids: Vec<Vec<u8>> = keys.iter().filter_map(|key| stored_group_id(key)).collect();
        group_ids.sort();
        Ok(group_ids)
    }

    pub async fn group_id(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(group.group_id().as_slice().to_vec())
    }

    pub async fn group_epoch(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<u64, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(group.epoch().as_u64())
    }

    pub async fn group_is_active(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<bool, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(group.is_active())
    }

    pub async fn group_members(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<MlsMemberInfo>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        let mut members = Vec::new();
        for member in group.members() {
            let cred_bytes = member.credential
                .tls_serialize_detached()
                .map_err(|e| format!("Failed to serialize member credential: {}", e))?;
            members.push(MlsMemberInfo {
                index: member.index.u32(),
                credential: cred_bytes,
                signature_key: member.signature_key.clone(),
            });
        }
        Ok(members)
    }

    pub async fn group_ciphersuite(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<MlsCiphersuite, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        native_to_ciphersuite(group.ciphersuite())
    }

    pub async fn group_own_index(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<u32, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(group.own_leaf_index().u32())
    }

    pub async fn group_credential(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        let credential = group.credential().map_err(|e| format!("Failed to get credential: {}", e))?;
        credential
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize credential: {}", e))
    }

    /// All extensions of the group's current context, encoded as one list, as
    /// `MlsGroupContextInfo.extensions` holds them:
    /// `decodeGroupContextExtensions` takes it apart.
    pub async fn group_extensions(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        group
            .extensions()
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize extensions: {}", e))
    }

    pub async fn group_pending_proposals(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<MlsPendingProposalInfo>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        let mut proposals = Vec::new();
        for qp in group.pending_proposals() {
            let sender_index = match qp.sender() {
                Sender::Member(idx) => Some(idx.u32()),
                _ => None,
            };
            proposals.push(MlsPendingProposalInfo {
                proposal_type: proposal_type_of(qp.proposal()),
                sender_index,
                external_psk_id: external_psk_id(qp.proposal()),
            });
        }
        Ok(proposals)
    }

    pub async fn group_has_pending_proposals(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<bool, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(group.has_pending_proposals())
    }

    pub async fn group_member_at(
        &self,
        group_id_bytes: Vec<u8>,
        leaf_index: u32,
    ) -> Result<Option<MlsMemberInfo>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        match group.member_at(LeafNodeIndex::new(leaf_index)) {
            Some(member) => {
                let cred_bytes = member.credential
                    .tls_serialize_detached()
                    .map_err(|e| format!("Failed to serialize member credential: {}", e))?;
                Ok(Some(MlsMemberInfo {
                    index: member.index.u32(),
                    credential: cred_bytes,
                    signature_key: member.signature_key.clone(),
                }))
            }
            None => Ok(None),
        }
    }

    pub async fn group_member_leaf_index(
        &self,
        group_id_bytes: Vec<u8>,
        credential_bytes: Vec<u8>,
    ) -> Result<Option<u32>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        let credential = Credential::tls_deserialize_exact_bytes(&credential_bytes)
            .map_err(|e| format!("Failed to deserialize credential: {}", e))?;
        Ok(group.member_leaf_index(&credential).map(|idx| idx.u32()))
    }

    // ═══════════════════════════════════════════════════════════
    // EXPORT OPERATIONS (read-only)
    // ═══════════════════════════════════════════════════════════

    pub async fn export_ratchet_tree(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        group
            .export_ratchet_tree()
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize ratchet tree: {}", e))
    }

    /// The GroupInfo of the group's current epoch, signed by this member, as the
    /// MLS message `joinGroupExternalCommit` and `joinGroupExternalCommitV2`
    /// read. The ratchet tree is in it.
    ///
    /// It is not encrypted, and whoever has it can join the group by external
    /// commit, and remove a member with that commit. What to check before
    /// applying one: `SECURITY.md`, known limitation 7.
    pub async fn export_group_info(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
    ) -> Result<Vec<u8>, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group_to_send(&group_id_bytes, &provider)?;
        let group_info = group
            .export_group_info(provider.crypto(), &signer, true)
            .map_err(|e| format!("Failed to export group info: {}", e))?;
        group_info
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize group info: {}", e))
    }

    pub async fn export_secret(
        &self,
        group_id_bytes: Vec<u8>,
        label: String,
        context: Vec<u8>,
        key_length: u32,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        group
            .export_secret(provider.crypto(), &label, &context, key_length as usize)
            .map(|secret| secret.as_slice().to_vec())
            .map_err(|e| format!("Failed to export secret: {}", e))
    }

    pub async fn export_group_context(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<MlsGroupContextInfo, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        let cs = native_to_ciphersuite(group.ciphersuite())?;
        let ctx = group.public_group().group_context();
        let ext_bytes = ctx
            .extensions()
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize extensions: {}", e))?;
        Ok(MlsGroupContextInfo {
            group_id: group.group_id().as_slice().to_vec(),
            epoch: group.epoch().as_u64(),
            ciphersuite: cs,
            tree_hash: ctx.tree_hash().to_vec(),
            confirmed_transcript_hash: ctx.confirmed_transcript_hash().to_vec(),
            extensions: ext_bytes,
        })
    }

    pub async fn group_confirmation_tag(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        group
            .confirmation_tag()
            .tls_serialize_detached()
            .map_err(|e| format!("Failed to serialize confirmation tag: {}", e))
    }

    pub async fn group_own_leaf_node(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<MlsLeafNodeInfo, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        let leaf = group
            .own_leaf_node()
            .ok_or_else(|| "No own leaf node (group not active?)".to_string())?;
        leaf_node_info(leaf, true)
    }

    pub async fn get_past_resumption_psk(
        &self,
        group_id_bytes: Vec<u8>,
        epoch: u64,
    ) -> Result<Option<Vec<u8>>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(group
            .get_past_resumption_psk(GroupEpoch::from(epoch))
            .map(|psk| psk.as_slice().to_vec()))
    }

    // ═══════════════════════════════════════════════════════════
    // MEMBER MANAGEMENT (mutating)
    // ═══════════════════════════════════════════════════════════

    /// Adds members by their key packages, in one commit.
    ///
    /// The commit goes to the other members, the Welcome to the new ones. A key
    /// package that is not valid, an expired one for example, fails the call for
    /// all of them.
    ///
    /// The commit is applied to this engine's group at once. If the delivery
    /// service then takes another member's commit for the same epoch, this
    /// client is left in an epoch of its own. To wait for the answer, use
    /// `flexibleCommit` with `keepPending`.
    pub async fn add_members(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        key_packages_bytes: Vec<Vec<u8>>,
    ) -> Result<AddMembersResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let mut key_packages = Vec::with_capacity(key_packages_bytes.len());
        for kp_bytes in key_packages_bytes {
            let kp_in = KeyPackageIn::tls_deserialize_exact_bytes(&kp_bytes)
                .map_err(|e| format!("Failed to deserialize key package: {}", e))?;
            let kp = kp_in
                .validate(provider.crypto(), ProtocolVersion::Mls10)
                .map_err(|e| format!("Failed to validate key package: {}", e))?;
            key_packages.push(kp);
        }

        let (commit_out, welcome_out, group_info_opt) = group
            .add_members(&provider, &signer, &key_packages)
            .map_err(|e| format!("Failed to add members: {}", e))?;

        group
            .merge_pending_commit(&provider)
            .map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes = welcome_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(AddMembersResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// `addMembers` with a commit that gives this member no new keys, which makes
    /// it smaller.
    ///
    /// The commit is applied to this engine's group at once. If the delivery
    /// service then takes another member's commit for the same epoch, this
    /// client is left in an epoch of its own. To wait for the answer, use
    /// `flexibleCommit` with `keepPending`.
    pub async fn add_members_without_update(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        key_packages_bytes: Vec<Vec<u8>>,
    ) -> Result<AddMembersResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let mut key_packages = Vec::with_capacity(key_packages_bytes.len());
        for kp_bytes in key_packages_bytes {
            let kp_in = KeyPackageIn::tls_deserialize_exact_bytes(&kp_bytes)
                .map_err(|e| format!("Failed to deserialize key package: {}", e))?;
            let kp = kp_in.validate(provider.crypto(), ProtocolVersion::Mls10)
                .map_err(|e| format!("Failed to validate key package: {}", e))?;
            key_packages.push(kp);
        }

        let (commit_out, welcome_out, group_info_opt) = group
            .add_members_without_update(&provider, &signer, &key_packages)
            .map_err(|e| format!("Failed to add members without update: {}", e))?;
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes = welcome_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(AddMembersResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// Removes the members at `memberIndices` (`MlsMemberInfo.index`), in one
    /// commit.
    ///
    /// The commit is applied to this engine's group at once. If the delivery
    /// service then takes another member's commit for the same epoch, this
    /// client is left in an epoch of its own. To wait for the answer, use
    /// `flexibleCommit` with `keepPending`.
    pub async fn remove_members(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        member_indices: Vec<u32>,
    ) -> Result<CommitResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let indices: Vec<LeafNodeIndex> = member_indices.iter().map(|&i| LeafNodeIndex::new(i)).collect();
        let (commit_out, welcome_opt, group_info_opt) = group
            .remove_members(&provider, &signer, &indices)
            .map_err(|e| format!("Failed to remove members: {}", e))?;
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes: Option<Vec<u8>> = welcome_opt.map(|w: MlsMessageOut| w.tls_serialize_detached()).transpose().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(CommitResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// Gives this member new keys, in a commit.
    ///
    /// The commit is applied to this engine's group at once. If the delivery
    /// service then takes another member's commit for the same epoch, this
    /// client is left in an epoch of its own. To wait for the answer, use
    /// `flexibleCommit` with `keepPending`.
    pub async fn self_update(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
    ) -> Result<CommitResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let bundle = group
            .self_update(&provider, &signer, LeafNodeParameters::default())
            .map_err(|e| format!("Failed to self-update: {}", e))?;
        let (commit_out, welcome_opt, group_info_opt) = bundle.into_messages();
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes: Option<Vec<u8>> = welcome_opt.map(|w: MlsMessageOut| w.tls_serialize_detached()).transpose().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(CommitResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// Gives this member new keys, a new signature key and a new credential, in a
    /// commit. Every later call for this group takes `newSignerBytes` as its
    /// signer.
    ///
    /// The leaf keeps its lists of capabilities. So a credential of a type that
    /// is not among them is refused: list it first, with `proposeSelfUpdate` and
    /// `leafNodeCapabilities`. Every other member's leaf has to list it too.
    ///
    /// The commit is applied to this engine's group at once, and no call makes
    /// the same commit and waits. If the delivery service then takes another
    /// member's commit for the same epoch, this client is left in an epoch of its
    /// own. `proposeSelfUpdateWithNewSigner` leaves the commit to another member.
    pub async fn self_update_with_new_signer(
        &self,
        group_id_bytes: Vec<u8>,
        old_signer_bytes: Vec<u8>,
        new_signer_bytes: Vec<u8>,
        new_credential_identity: Vec<u8>,
        new_signer_public_key: Vec<u8>,
        new_credential_bytes: Option<Vec<u8>>,
    ) -> Result<CommitResult, String> {
        let old_signer = signer_from_bytes(old_signer_bytes)?;
        let new_signer = signer_from_bytes(new_signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let credential_with_key = build_credential_with_key(
            &new_credential_identity, &new_signer_public_key, new_credential_bytes.as_deref(),
        )?;
        let new_signer_bundle = NewSignerBundle { signer: &new_signer, credential_with_key };

        let bundle = group
            .self_update_with_new_signer(&provider, &old_signer, new_signer_bundle, LeafNodeParameters::default())
            .map_err(|e| format!("Failed to self-update with new signer: {}", e))?;
        let (commit_out, welcome_opt, group_info_opt) = bundle.into_messages();
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes: Option<Vec<u8>> = welcome_opt.map(|w: MlsMessageOut| w.tls_serialize_detached()).transpose().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(CommitResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// Removes members and adds others, in one commit. See `removeMembers` and
    /// `addMembers`.
    ///
    /// The commit is applied to this engine's group at once. If the delivery
    /// service then takes another member's commit for the same epoch, this
    /// client is left in an epoch of its own. To wait for the answer, use
    /// `flexibleCommit` with `keepPending`.
    pub async fn swap_members(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        remove_indices: Vec<u32>,
        add_key_packages_bytes: Vec<Vec<u8>>,
    ) -> Result<AddMembersResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let indices: Vec<LeafNodeIndex> = remove_indices.iter().map(|&i| LeafNodeIndex::new(i)).collect();
        let mut key_packages = Vec::with_capacity(add_key_packages_bytes.len());
        for kp_bytes in add_key_packages_bytes {
            let kp_in = KeyPackageIn::tls_deserialize_exact_bytes(&kp_bytes)
                .map_err(|e| format!("Failed to deserialize key package: {}", e))?;
            let kp = kp_in.validate(provider.crypto(), ProtocolVersion::Mls10)
                .map_err(|e| format!("Failed to validate key package: {}", e))?;
            key_packages.push(kp);
        }

        let result = group.swap_members(&provider, &signer, &indices, &key_packages)
            .map_err(|e| format!("Failed to swap members: {}", e))?;
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = result.commit.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes = result.welcome.tls_serialize_detached().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(result.group_info)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(AddMembersResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// Proposes to remove this member. It stays one until another member
    /// commits the proposal: no member can commit its own removal.
    ///
    /// The group stays stored after that, as one that is no longer active.
    /// Delete it with `deleteGroup`.
    pub async fn leave_group(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
    ) -> Result<LeaveGroupResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let msg = group.leave_group(&provider, &signer).map_err(|e| format!("Failed to leave group: {}", e))?;
        let msg_bytes = msg.tls_serialize_detached().map_err(|e| format!("Failed to serialize leave message: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(LeaveGroupResult { message: msg_bytes })
    }

    /// Leaves the group with a SelfRemove proposal (draft-ietf-mls-extensions),
    /// which any member may commit without proposing the removal itself.
    ///
    /// Two things have to hold, or a step fails:
    /// - The group sends its handshake messages in the clear
    ///   (`MlsWireFormatPolicy.plaintext`): OpenMLS refuses to send a
    ///   SelfRemove encrypted.
    /// - Every member's leaf lists the proposal type `0x000a` in
    ///   `MlsCapabilities.proposals`, through `createGroupWithBuilder` and
    ///   `KeyPackageOptions.capabilities`; OpenMLS's default capabilities do
    ///   not. Otherwise the proposal is sent, and the commit that would carry
    ///   it is refused: "The proposal type is not supported by all group
    ///   members".
    ///
    /// `leaveGroup` needs neither: it proposes an ordinary Remove of this
    /// member.
    pub async fn leave_group_via_self_remove(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
    ) -> Result<LeaveGroupResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let msg = group.leave_group_via_self_remove(&provider, &signer).map_err(|e| format!("Failed to leave group via self-remove: {}", e))?;
        let msg_bytes = msg.tls_serialize_detached().map_err(|e| format!("Failed to serialize leave message: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(LeaveGroupResult { message: msg_bytes })
    }

    // ═══════════════════════════════════════════════════════════
    // PROPOSALS (mutating)
    // ═══════════════════════════════════════════════════════════

    /// Proposes to add the client whose key package `keyPackageBytes` is. It
    /// joins with the Welcome of the commit that takes the proposal up.
    pub async fn propose_add(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        key_package_bytes: Vec<u8>,
    ) -> Result<ProposalResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let kp_in = KeyPackageIn::tls_deserialize_exact_bytes(&key_package_bytes)
            .map_err(|e| format!("Failed to deserialize key package: {}", e))?;
        let kp = kp_in.validate(provider.crypto(), ProtocolVersion::Mls10)
            .map_err(|e| format!("Failed to validate key package: {}", e))?;

        let (proposal_out, proposal_ref) = group.propose_add_member(&provider, &signer, &kp)
            .map_err(|e| format!("Failed to propose add: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    /// Proposes to remove the member at `memberIndex` (`MlsMemberInfo.index`),
    /// which stays one until a member commits the proposal.
    pub async fn propose_remove(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        member_index: u32,
    ) -> Result<ProposalResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let (proposal_out, proposal_ref) = group.propose_remove_member(&provider, &signer, LeafNodeIndex::new(member_index))
            .map_err(|e| format!("Failed to propose remove: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    /// Proposes an update of this member's leaf: a new encryption key and,
    /// where given, new capabilities and extensions. It takes effect once
    /// another member commits it.
    ///
    /// What is not given stays as the leaf has it. That includes the lists of
    /// its capabilities, so an extension of a type they do not name makes the
    /// call fail unless `leafNodeCapabilities` is given as well. Those replace
    /// all of the leaf's lists: an empty one stands for what the new leaf uses
    /// itself, so name again whatever else the group needs of this member, such
    /// as a second credential type.
    ///
    /// `proposeSelfUpdateWithNewSigner` replaces the signature key too.
    pub async fn propose_self_update(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        leaf_node_capabilities: Option<MlsCapabilities>,
        leaf_node_extensions: Option<Vec<MlsExtension>>,
    ) -> Result<ProposalResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let leaf_node_params = update_leaf_parameters(
            &group,
            None,
            leaf_node_capabilities.as_ref(),
            leaf_node_extensions.as_deref(),
        )?;

        let (proposal_out, proposal_ref) = group.propose_self_update(&provider, &signer, leaf_node_params)
            .map_err(|e| format!("Failed to propose self-update: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    /// Proposes a self-update that also rotates this member's signature key.
    ///
    /// The proposal form of `selfUpdateWithNewSigner`: the same key rotation,
    /// queued as a proposal instead of committed, so it can be carried by
    /// somebody else's commit.
    ///
    /// Two signers are needed because the message and its payload are
    /// authenticated against different keys. The envelope is signed with
    /// `oldSignerBytes`, since this member's leaf in the group tree still
    /// carries the old signature key at the time the proposal is sent; the new
    /// leaf inside the proposal is self-signed by `newSignerBytes` so that it
    /// verifies against the `signatureKey` it announces. Both must therefore be
    /// real key pairs with private keys.
    ///
    /// Upstream requires that a credential set in the leaf-node parameters
    /// equal the new signer's credential. This wrapper cannot violate that: it
    /// builds leaf-node parameters from `leafNodeCapabilities` and
    /// `leafNodeExtensions` only and never sets a credential there, so the
    /// credential built from `newCredentialIdentity` /
    /// `newSignerPublicKey` / `newCredentialBytes` is always the one that gets
    /// folded in.
    ///
    /// `leafNodeCapabilities` and `leafNodeExtensions` work as in
    /// `proposeSelfUpdate`. A new credential of another type is refused until
    /// every member's leaf lists that type, this member's present one included:
    /// it takes a `proposeSelfUpdate` with the type in its lists first.
    ///
    /// Keep the new signer yourself: once the proposal is committed, every call
    /// for this group takes it as its signer, and no call returns it. Fails if a
    /// commit is already pending.
    // Upstream has this function only without its `virtual-clients-draft` feature,
    // or with `test-utils`, which this crate must not enable (see "Feature Graph
    // Gate" in CLAUDE.md). So that first feature has to stay off as well.
    #[allow(clippy::too_many_arguments)]
    pub async fn propose_self_update_with_new_signer(
        &self,
        group_id_bytes: Vec<u8>,
        old_signer_bytes: Vec<u8>,
        new_signer_bytes: Vec<u8>,
        new_credential_identity: Vec<u8>,
        new_signer_public_key: Vec<u8>,
        new_credential_bytes: Option<Vec<u8>>,
        leaf_node_capabilities: Option<MlsCapabilities>,
        leaf_node_extensions: Option<Vec<MlsExtension>>,
    ) -> Result<ProposalResult, String> {
        let old_signer = signer_from_bytes(old_signer_bytes)?;
        let new_signer = signer_from_bytes(new_signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let credential_with_key = build_credential_with_key(
            &new_credential_identity, &new_signer_public_key, new_credential_bytes.as_deref(),
        )?;
        // OpenMLS refuses this in a commit of the member's own, not in a proposal.
        let taken = group.members().any(|member| {
            member.index != group.own_leaf_index() && member.signature_key == new_signer_public_key
        });
        if taken {
            return Err("Another member has this signature key. A group with one key in two leaves \
                        can be joined by nobody: make a new key pair"
                .to_string());
        }
        let new_credential_type = credential_with_key.credential.credential_type();
        let new_signer_bundle = NewSignerBundle { signer: &new_signer, credential_with_key };

        let leaf_node_params = update_leaf_parameters(
            &group,
            Some(new_credential_type),
            leaf_node_capabilities.as_ref(),
            leaf_node_extensions.as_deref(),
        )?;

        let (proposal_out, proposal_ref) = group
            .propose_self_update_with_new_signer(&provider, &old_signer, new_signer_bundle, leaf_node_params)
            .map_err(|e| format!("Failed to propose self-update with new signer: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    /// Proposes to mix the external pre-shared key stored under `pskId` into the
    /// secrets of the next epoch (RFC 9420 §8.4). Only a member that has the key
    /// can follow the commit that takes the proposal up.
    ///
    /// Refused when this engine stores no key under that ID: see
    /// `storeExternalPsk`.
    ///
    /// ⚠ **Every other member needs the key too, and before it processes this
    /// proposal.** One that does not have it cannot process the commit that takes
    /// the proposal up. Nor can it send a message or make a commit while the
    /// proposal is pending there, except with `flexibleCommit` without
    /// `consumePendingProposals`. Storing the key there ends that. A member on
    /// package 4.2.0 or earlier cannot store it: propose one only when all members
    /// have upgraded.
    pub async fn propose_external_psk(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        psk_id: Vec<u8>,
    ) -> Result<ProposalResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        // OpenMLS looks for the key only when it makes the commit, and then fails
        // every commit for as long as the proposal is pending.
        let psk = Psk::External(ExternalPsk::new(psk_id));
        if !provider.storage().holds_psk(&psk) {
            return Err("No external pre-shared key is stored under this ID, so no commit could \
                        take the proposal up: store it with storeExternalPsk first"
                .to_string());
        }
        let psk = PreSharedKeyId::new(group.ciphersuite(), provider.rand(), psk)
            .map_err(|e| format!("Failed to make a nonce: {}", e))?;
        let (proposal_out, proposal_ref) = group.propose_pre_shared_key(&provider, &signer, psk)
            .map_err(|e| format!("Failed to propose external PSK: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    /// Proposes to replace the extensions of the group context. The list is the
    /// whole of them: one it leaves out is gone once the proposal is committed.
    ///
    /// The list has to be one that `updateGroupContextExtensions` takes, and this
    /// call does not check all of it: with an extension of the application's own
    /// that RequiredCapabilities does not name, the proposal goes out, and every
    /// commit that takes it up fails, until `removePendingProposal` or
    /// `clearPendingProposals` drops it.
    pub async fn propose_group_context_extensions(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        extensions: Vec<MlsExtension>,
    ) -> Result<ProposalResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let ext_vec = extensions_from_mls(&extensions)?;
        let gc_extensions = Extensions::from_vec(ext_vec).map_err(|e| format!("Failed to create extensions: {}", e))?;

        let (proposal_out, proposal_ref) = group.propose_group_context_extensions(&provider, gc_extensions, &signer)
            .map_err(|e| format!("Failed to propose group context extensions: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    /// Proposes an application's own proposal: `payload` under `proposalType`.
    ///
    /// `proposalType` has to be the application's own, or the call is
    /// refused: not `0x0000` to `0x0007`, which RFC 9420 reserves and
    /// registers, not `0x0008` to `0x000a`, which the MLS extensions draft
    /// takes, and not a GREASE value. OpenMLS reads most of those as proposals
    /// of its own, so such a number would go out as that proposal with this
    /// payload: the other members could not decode it ("The content is
    /// malformed"), while this member kept it pending, and a commit of its
    /// pending proposals would refer to a proposal no other member has.
    /// `0x0008` and `0x0009` OpenMLS reads as custom unless it is built with
    /// its draft extensions, but a member whose implementation has them would
    /// not. The private-use range, `0xf000` to `0xffff`, is free for an
    /// application's own types. A commit can carry a custom proposal only when
    /// every member's leaf lists its type in `MlsCapabilities.proposals`.
    pub async fn propose_custom_proposal(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        proposal_type: u16,
        payload: Vec<u8>,
    ) -> Result<ProposalResult, String> {
        // Only what OpenMLS reads as custom passes, so a type it comes to read
        // as its own, in a later release or with a feature, is refused too.
        match ProposalType::from(proposal_type) {
            ProposalType::Custom(_) if proposal_type > LAST_RESERVED_PROPOSAL_TYPE => {}
            ProposalType::Custom(_) => {
                return Err(format!(
                    "proposalType {proposal_type:#06x} is not a type of the application's \
                     own: it is reserved for MLS (RFC 9420 and the MLS extensions draft). \
                     Use a type from the private-use range 0xf000-0xffff."
                ));
            }
            other => {
                return Err(format!(
                    "proposalType {proposal_type:#06x} is not a type of the application's \
                     own: OpenMLS reads it as {other:?}. Use the method for that proposal, \
                     or a type from the private-use range 0xf000-0xffff."
                ));
            }
        }
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let custom = CustomProposal::new(proposal_type, payload);
        let (proposal_out, proposal_ref) = group.propose_custom_proposal_by_reference(&provider, &signer, custom)
            .map_err(|e| format!("Failed to propose custom proposal: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    /// `proposeRemove` for the member with this credential, TLS-serialized
    /// (`MlsCredential.serialize`).
    pub async fn propose_remove_member_by_credential(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        credential_bytes: Vec<u8>,
    ) -> Result<ProposalResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        let credential = Credential::tls_deserialize_exact_bytes(&credential_bytes)
            .map_err(|e| format!("Failed to deserialize credential: {}", e))?;
        let (proposal_out, proposal_ref) = group.propose_remove_member_by_credential(&provider, &signer, &credential)
            .map_err(|e| format!("Failed to propose remove by credential: {}", e))?;
        let msg_bytes = proposal_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize proposal: {}", e))?;
        let proposal_ref = serialize_proposal_ref(&proposal_ref)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProposalResult {
            proposal_message: msg_bytes,
            proposal_ref,
        })
    }

    // ═══════════════════════════════════════════════════════════
    // COMMIT / MERGE OPERATIONS (mutating)
    // ═══════════════════════════════════════════════════════════

    /// Commits every pending proposal, whoever sent it, except a ReInit.
    ///
    /// The commit is applied to this engine's group at once. If the delivery
    /// service then takes another member's commit for the same epoch, this
    /// client is left in an epoch of its own. To wait for the answer, use
    /// `flexibleCommit` with `keepPending`.
    pub async fn commit_to_pending_proposals(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
    ) -> Result<CommitResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let (commit_out, welcome_opt, group_info_opt) = group
            .commit_to_pending_proposals(&provider, &signer)
            .map_err(|e| format!("Failed to commit to pending proposals: {}", e))?;
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes: Option<Vec<u8>> = welcome_opt.map(|w: MlsMessageOut| w.tls_serialize_detached()).transpose().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(CommitResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// Applies the commit that `flexibleCommit` left pending with `keepPending`.
    /// Call it once the delivery service has accepted that commit.
    pub async fn merge_pending_commit(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<(), String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await
    }

    /// Drops the commit that `flexibleCommit` left pending with `keepPending`.
    /// Call it when the delivery service has taken another commit, and never for
    /// one that another member may have applied.
    pub async fn clear_pending_commit(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<(), String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;
        group.clear_pending_commit(provider.storage()).map_err(|e| format!("Failed to clear pending commit: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await
    }

    /// Drops every pending proposal, this member's own ones included.
    ///
    /// ⚠ **The other members keep theirs.** If one of them then commits a
    /// proposal that was dropped here, this client cannot process that commit
    /// until it has processed the proposal's message once more. An encrypted
    /// message cannot be read twice, so after that one it has to join the group
    /// anew; not encrypted are the proposals of external senders and those in a
    /// group with `MlsWireFormatPolicy.plaintext`. So drop a proposal only if no
    /// other member will commit it. To judge one before it is stored, use
    /// `inspectMessage`; to commit without the pending ones, `flexibleCommit`.
    pub async fn clear_pending_proposals(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<(), String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;
        group.clear_pending_proposals(provider.storage()).map_err(|e| format!("Failed to clear pending proposals: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await
    }

    /// Replace the group's runtime configuration.
    ///
    /// Every field of `MlsGroupConfig` is written, including the ones this
    /// call was not made for — the struct carries no "leave as is".
    ///
    /// ⚠ **This resets the past epoch deletion policy.** `maxPastEpochs` is
    /// the same setting as `setPastEpochDeletionPolicyMaxEpochs`, so passing a
    /// config here writes that number as the policy — silently undoing a
    /// `setPastEpochDeletionPolicyKeepAll` made earlier, along with the past
    /// epoch secrets the lower number no longer admits. When both are used,
    /// set the policy after the configuration, not before.
    pub async fn set_configuration(
        &self,
        group_id_bytes: Vec<u8>,
        config: MlsGroupConfig,
    ) -> Result<(), String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;
        let join_config = config.to_join_config();
        group.set_configuration(provider.storage(), &join_config).map_err(|e| format!("Failed to set configuration: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await
    }

    /// Replaces the extensions of the group context, in a commit. The list is the
    /// whole of them: one it leaves out is gone.
    ///
    /// An extension of the application's own, one the group was created with
    /// included, needs its type in the RequiredCapabilities extension (0x0003)
    /// of the same list, which `requiredCapabilitiesExtension` makes. And every
    /// member has to support all that RequiredCapabilities names, one that the
    /// same commit adds included (RFC 9420 §12.1.7). The call fails when the
    /// list lacks the type of such an extension, or when the leaf of a member of
    /// the group does. Making sure of the rest is up to the application.
    ///
    /// The commit is applied to this engine's group at once. If the delivery
    /// service then takes another member's commit for the same epoch, this
    /// client is left in an epoch of its own. To wait for the answer, use
    /// `flexibleCommit` with `keepPending`.
    pub async fn update_group_context_extensions(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        extensions: Vec<MlsExtension>,
    ) -> Result<CommitResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_commit(&group_id_bytes, &provider)?;

        let ext_vec = extensions_from_mls(&extensions)?;
        let gc_extensions = Extensions::from_vec(ext_vec).map_err(|e| format!("Failed to create extensions: {}", e))?;

        let (commit_out, welcome_opt, group_info_opt) = group
            .update_group_context_extensions(&provider, gc_extensions, &signer)
            .map_err(|e| format!("Failed to update group context extensions: {}", e))?;
        group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;

        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes: Option<Vec<u8>> = welcome_opt.map(|w: MlsMessageOut| w.tls_serialize_detached()).transpose().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(group_info_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(CommitResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    /// Makes one commit of what `options` name: members to add and to remove,
    /// the extensions of the group context, new keys for this member, and the
    /// pending proposals, except a ReInit.
    ///
    /// This is the one call that can leave the commit pending. With
    /// `keepPending` the group stays in its epoch until `mergePendingCommit` or
    /// `clearPendingCommit`. Without, the commit is applied to this engine's
    /// group at once. If the delivery service then takes another member's
    /// commit for the same epoch, this client is left in an epoch of its own.
    ///
    /// Fails while a commit of this member is pending.
    pub async fn flexible_commit(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        options: FlexibleCommitOptions,
    ) -> Result<CommitResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        // `commit_builder()` is the one OpenMLS entry point that does not
        // refuse a group with a pending commit: staging replaces it. If the
        // replaced commit already reached other members, this member would
        // then merge a different commit to the same epoch — a fork. The
        // other commit methods are refused by OpenMLS itself.
        if group.pending_commit().is_some() {
            return Err(
                "A commit is already pending for this group: merge it with \
                 mergePendingCommit (the delivery service accepted it) or drop it \
                 with clearPendingCommit (it lost) before creating another"
                    .to_string(),
            );
        }

        if !options.consume_pending_proposals {
            leave_out_psk_proposals(&mut group)?;
        }

        if let Some(aad_bytes) = options.aad {
            group.set_aad(aad_bytes);
        }

        let mut commit_builder = group.commit_builder()
            .consume_proposal_store(options.consume_pending_proposals)
            .force_self_update(options.force_self_update);

        if !options.add_key_packages.is_empty() {
            let mut key_packages = Vec::with_capacity(options.add_key_packages.len());
            for kp_bytes in &options.add_key_packages {
                let kp_in = KeyPackageIn::tls_deserialize_exact_bytes(kp_bytes)
                    .map_err(|e| format!("Failed to deserialize key package: {}", e))?;
                let kp = kp_in.validate(provider.crypto(), ProtocolVersion::Mls10)
                    .map_err(|e| format!("Failed to validate key package: {}", e))?;
                key_packages.push(kp);
            }
            commit_builder = commit_builder.propose_adds(key_packages);
        }

        if !options.remove_indices.is_empty() {
            commit_builder = commit_builder.propose_removals(options.remove_indices.iter().map(|&i| LeafNodeIndex::new(i)));
        }

        if let Some(ref gc_exts) = options.group_context_extensions {
            let ext_vec = extensions_from_mls(gc_exts)?;
            let extensions = Extensions::from_vec(ext_vec).map_err(|e| format!("Failed to create group context extensions: {}", e))?;
            commit_builder = commit_builder.propose_group_context_extensions(extensions).map_err(|e| format!("Failed to propose group context extensions: {}", e))?;
        }

        let commit_builder = commit_builder.load_psks(provider.storage()).map_err(|e| format!("Failed to load PSKs: {}", e))?;
        let mut commit_builder = commit_builder.create_group_info(options.create_group_info).use_ratchet_tree_extension(options.use_ratchet_tree_extension);
        // An empty list is the same as none, so the exported GroupInfo is then
        // created exactly as it is without the option.
        let group_info_extensions = options
            .group_info_extensions
            .as_ref()
            .filter(|extensions| !extensions.is_empty());
        if let Some(gi_exts) = group_info_extensions {
            let ext_vec = extensions_from_mls(gi_exts)?;
            // Adding them turns the exported GroupInfo on, and so does the
            // ratchet tree extension. It is not encrypted, so it is created
            // only when asked for: the Welcome's own GroupInfo carries them
            // either way.
            commit_builder = commit_builder
                .create_group_info_with_extensions(ext_vec)
                .map_err(|e| format!("Failed to add group info extensions: {}", e))?
                .create_group_info(options.create_group_info);
        }
        // See `load_group_to_commit` for why no commit takes up a ReInit.
        let commit_builder = commit_builder
            .build(provider.rand(), provider.crypto(), &signer, |proposal| !is_reinit(proposal))
            .map_err(|e| format!("Failed to build commit: {}", e))?;
        let bundle = commit_builder.stage_commit(&provider).map_err(|e| format!("Failed to stage commit: {}", e))?;
        // A commit that adds no member has no Welcome, and without
        // createGroupInfo no exported GroupInfo either: nothing would carry the
        // extensions. Refused here, before anything is merged or written,
        // rather than dropping them in silence.
        if group_info_extensions.is_some() && bundle.welcome().is_none() && bundle.group_info().is_none() {
            return Err(
                "groupInfoExtensions have nothing to carry them: the commit adds \
                 no member, so it has no Welcome, and createGroupInfo is off"
                    .to_string(),
            );
        }
        if !options.keep_pending {
            group.merge_pending_commit(&provider).map_err(|e| format!("Failed to merge pending commit: {}", e))?;
        }

        let (commit_out, welcome_opt, gi_opt) = bundle.into_messages();
        let commit_bytes = commit_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize commit: {}", e))?;
        let welcome_bytes: Option<Vec<u8>> = welcome_opt.map(|w| w.tls_serialize_detached()).transpose().map_err(|e| format!("Failed to serialize welcome: {}", e))?;
        let gi_bytes = group_info_message(gi_opt)?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(CommitResult { commit: commit_bytes, welcome: welcome_bytes, group_info: gi_bytes })
    }

    // ═══════════════════════════════════════════════════════════
    // MESSAGES (mutating)
    // ═══════════════════════════════════════════════════════════

    /// Encrypts an application message for the group. `aad` goes out with it,
    /// authenticated but not encrypted: its readers find it in
    /// `ProcessedMessageResult.aad`.
    ///
    /// Fails while a proposal is pending: commit it first, or drop it with
    /// `clearPendingProposals`.
    pub async fn create_message(
        &self,
        group_id_bytes: Vec<u8>,
        signer_bytes: Vec<u8>,
        message: Vec<u8>,
        aad: Option<Vec<u8>>,
    ) -> Result<CreateMessageResult, String> {
        let signer = signer_from_bytes(signer_bytes)?;
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group_to_send(&group_id_bytes, &provider)?;

        if let Some(aad_bytes) = aad {
            group.set_aad(aad_bytes);
        }

        let msg_out = group.create_message(&provider, &signer, &message)
            .map_err(|e| format!("Failed to create message: {}", e))?;
        let ciphertext = msg_out.tls_serialize_detached().map_err(|e| format!("Failed to serialize message: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(CreateMessageResult { ciphertext })
    }

    /// Reads a message of another member or an external sender, and applies it:
    /// an application message is decrypted and its key deleted, a proposal is
    /// stored as pending, and a commit moves the group to its next epoch at
    /// once.
    ///
    /// To judge a proposal or a commit first, pass the same bytes to
    /// `inspectMessage`, which changes nothing. Do the same with an application
    /// message that must not be lost, and save its text before you call this:
    /// once this has returned, nobody can decrypt the message again, and an
    /// application killed at that moment has no text and no key. README.md shows
    /// the order. A commit that is applied here
    /// replaces one this member has pending. An encrypted message of this
    /// member's own cannot be read; its own pending commit is applied with
    /// `mergePendingCommit`.
    pub async fn process_message(
        &self,
        group_id_bytes: Vec<u8>,
        message_bytes: Vec<u8>,
    ) -> Result<ProcessedMessageResult, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;

        let msg_in = MlsMessageIn::tls_deserialize_exact_bytes(&message_bytes)
            .map_err(|e| format!("Failed to deserialize message: {}", e))?;
        let protocol_msg = msg_in.try_into_protocol_message()
            .map_err(|e| format!("Not a protocol message: {}", e))?;
        let looks_like_own_commit =
            protocol_msg.content_type() == ContentType::Commit && group.pending_commit().is_some();

        let processed = group.process_message(&provider, protocol_msg)
            .map_err(|e| format!("Failed to process message: {}", e))?;

        let sender_index = match processed.sender() {
            Sender::Member(idx) => Some(idx.u32()),
            _ => None,
        };
        let epoch = group.epoch().as_u64();
        let (message_epoch, sender_credential) = message_origin(&processed)?;
        let aad = Some(processed.aad().to_vec());

        let (message_type, application_message, has_staged_commit, has_proposal, proposal_type) =
            match processed.into_content() {
                ProcessedMessageContent::ApplicationMessage(app_msg) => {
                    (ProcessedMessageType::Application, Some(app_msg.into_bytes()), false, false, None)
                }
                ProcessedMessageContent::StagedCommitMessage(staged_commit) => {
                    group.merge_staged_commit(&provider, *staged_commit)
                        .map_err(|e| format!("Failed to merge staged commit: {}", e))?;
                    (ProcessedMessageType::StagedCommit, None, true, false, None)
                }
                ProcessedMessageContent::ProposalMessage(queued_proposal) => {
                    let prop_type = match queued_proposal.proposal() {
                        Proposal::Add(_) => MlsProposalType::Add,
                        Proposal::Remove(_) => MlsProposalType::Remove,
                        Proposal::Update(_) => MlsProposalType::Update,
                        Proposal::PreSharedKey(_) => MlsProposalType::PreSharedKey,
                        Proposal::ReInit(_) => MlsProposalType::Reinit,
                        Proposal::ExternalInit(_) => MlsProposalType::ExternalInit,
                        Proposal::GroupContextExtensions(_) => MlsProposalType::GroupContextExtensions,
                        _ => MlsProposalType::Custom,
                    };
                    group.store_pending_proposal(provider.storage(), *queued_proposal)
                        .map_err(|e| format!("Failed to store pending proposal: {}", e))?;
                    (ProcessedMessageType::Proposal, None, false, true, Some(prop_type))
                }
                // `OwnPendingCommit`: an incoming commit is this member's own
                // pending one, made with `FlexibleCommitOptions.keepPending`.
                // `mergePendingCommit` applies it; there is nothing to process.
                ProcessedMessageContent::OwnPendingCommit => {
                    return Err(
                        "Own commit fanned back by the delivery service matched this member's \
                         pending commit; merge it with mergePendingCommit instead of \
                         processing it"
                            .to_string(),
                    );
                }
                // `OwnPrivateMessage` replaces 0.8.1's
                // `ValidationError::CannotDecryptOwnMessage`, which that version
                // raised from `process_message` itself. Same input, same
                // outcome, different path: the own sender ratchet is
                // encryption-only, so the content cannot be read back.
                ProcessedMessageContent::OwnPrivateMessage => {
                    return Err(own_private_message_error(looks_like_own_commit));
                }
                _ => return Err("Unknown processed message content type".to_string()),
            };

        self.commit(provider, Some(&group_id_bytes)).await?;

        Ok(ProcessedMessageResult {
            message_type, sender_index, epoch, application_message, has_staged_commit, has_proposal, proposal_type,
            message_epoch, sender_credential, aad,
        })
    }

    /// `processMessage`, with a report of what the proposal or the commit
    /// holds, the one `inspectMessage` gives without applying it.
    pub async fn process_message_with_inspect(
        &self,
        group_id_bytes: Vec<u8>,
        message_bytes: Vec<u8>,
    ) -> Result<ProcessedMessageInspectResult, String> {
        self.process_inspected(group_id_bytes, message_bytes, true).await
    }

    /// Process a message the way `processMessageWithInspect` does — decrypt it,
    /// verify it, stage a commit — and report the same, **without changing
    /// anything**: no commit is merged, no proposal stored, no ratchet
    /// advanced, nothing written to storage.
    ///
    /// For an application that decides whether a commit is acceptable before
    /// it takes effect: an access-control policy over who may add and remove
    /// whom, say, which MLS leaves to the application. Inspect the commit,
    /// judge `stagedCommitInfo` — its `proposals` with their senders, the
    /// credentials of the members it removes, the group context it leads to —
    /// and only then call `processMessage` (or `processMessageWithInspect`) on
    /// the same bytes to apply it. A commit that is refused is simply never
    /// processed by this member.
    ///
    /// The message is processed twice when accepted, which costs one more
    /// decryption and signature check. That is what makes this safe: nothing
    /// staged here can be merged by mistake, because nothing staged here
    /// outlives the call. If the group moves on between the two calls, the
    /// second one fails on the epoch instead of applying something else.
    ///
    /// **A refusal is local.** It keeps *this member* in the current epoch;
    /// it binds nobody else. If any other member accepts the commit, the group
    /// moves on and the member that refused is the one left behind, unable to
    /// read what follows. Which commit becomes the next epoch is decided by
    /// the delivery service, not by a refusal: a policy is only enforced if
    /// every member applies it, or the delivery service does. A malicious
    /// delivery service can also hand different members different commits
    /// for the same epoch; MLS does not prevent that fork, it lets members
    /// detect it — compare `groupEpochAuthenticator` among members.
    ///
    /// **What the result reports is what the sender claims.** MLS proves who
    /// signed the message; it does not prove that a credential in it — a new
    /// member's, an Update's replacement leaf, an external sender's — belongs
    /// to who it names. Verify each against the application's own source of
    /// trust before acting on it.
    ///
    /// **An external commit can remove a member, and nothing checks which.**
    /// A commit whose `sender.kind` is `newMemberCommit` comes from outside
    /// the group — it is how a client joins, or rejoins, from a GroupInfo —
    /// and it may carry a Remove proposal. RFC 9420 §12.4.3.2 leaves it to the
    /// application to check that the member it removes is one the joiner may
    /// replace, and OpenMLS does not check it either. A client that joins again
    /// removes its own earlier leaf and no other, so compare both with the member it
    /// removes, the `affectedMember` of the Remove proposal:
    /// `stagedCommitInfo.committerSignatureKey`, because anyone can put
    /// another's name in a credential, and
    /// `stagedCommitInfo.committerCredential`, because a member can come back
    /// on its own key under another name. If either is new, only the
    /// application can tell whether it is right.
    /// Without that check, whoever can obtain a GroupInfo that admits external
    /// joins can remove any member of the group.
    ///
    /// An application message inspected here is decrypted without being
    /// consumed: its key stays in storage and the same bytes can be processed
    /// (or inspected) again, also after a restart. Save the text you get here
    /// before you process the message, and it cannot get lost in between. A
    /// successful inspection advances no ratchet —
    /// forward secrecy for that message only begins once it is processed —
    /// and is not a delivery or replay record.
    ///
    /// A PrivateMessage this member sent itself cannot be inspected, its own
    /// pending commit under the default ciphertext wire format included: the
    /// sender ratchet is encryption-only. Apply an own commit the delivery
    /// service accepted with `mergePendingCommit`.
    pub async fn inspect_message(
        &self,
        group_id_bytes: Vec<u8>,
        message_bytes: Vec<u8>,
    ) -> Result<ProcessedMessageInspectResult, String> {
        self.process_inspected(group_id_bytes, message_bytes, false).await
    }

    /// The common body of `process_message_with_inspect` (`apply`) and
    /// `inspect_message` (not `apply`: the session is dropped unsaved).
    async fn process_inspected(
        &self,
        group_id_bytes: Vec<u8>,
        message_bytes: Vec<u8>,
        apply: bool,
    ) -> Result<ProcessedMessageInspectResult, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;

        let msg_in = MlsMessageIn::tls_deserialize_exact_bytes(&message_bytes)
            .map_err(|e| format!("Failed to deserialize message: {}", e))?;
        let protocol_msg = msg_in.try_into_protocol_message()
            .map_err(|e| format!("Not a protocol message: {}", e))?;
        let looks_like_own_commit =
            protocol_msg.content_type() == ContentType::Commit && group.pending_commit().is_some();

        let processed = group.process_message(&provider, protocol_msg)
            .map_err(|e| format!("Failed to process message: {}", e))?;

        let sender_index = match processed.sender() {
            Sender::Member(idx) => Some(idx.u32()),
            _ => None,
        };
        let sender = Some(sender_info(processed.sender())?);
        let epoch = group.epoch().as_u64();
        let (message_epoch, sender_credential) = message_origin(&processed)?;
        let aad = Some(processed.aad().to_vec());

        let (message_type, application_message, staged_commit_info, proposal_type, proposal_info) =
            match processed.into_content() {
                ProcessedMessageContent::ApplicationMessage(app_msg) => {
                    (ProcessedMessageType::Application, Some(app_msg.into_bytes()), None, None, None)
                }
                ProcessedMessageContent::StagedCommitMessage(staged_commit) => {
                    // Read before the merge: the leaves it removes are gone after.
                    let info = staged_commit_info(&group, &staged_commit)?;
                    if apply {
                        group.merge_staged_commit(&provider, *staged_commit)
                            .map_err(|e| format!("Failed to merge staged commit: {}", e))?;
                    }
                    (ProcessedMessageType::StagedCommit, None, Some(info), None, None)
                }
                ProcessedMessageContent::ProposalMessage(queued_proposal) => {
                    let prop_type = proposal_type_of(queued_proposal.proposal());
                    let info = proposal_info(&group, &queued_proposal)?;
                    if apply {
                        group.store_pending_proposal(provider.storage(), *queued_proposal)
                            .map_err(|e| format!("Failed to store pending proposal: {}", e))?;
                    }
                    (ProcessedMessageType::Proposal, None, None, Some(prop_type), Some(info))
                }
                // `OwnPendingCommit` is returned when an incoming commit is this
                // member's own pending one — fanned back by the delivery service
                // after a commit made with `FlexibleCommitOptions.keepPending`.
                // There is nothing to process: `mergePendingCommit` applies it.
                // (A commit merged when it was made arrives as
                // `OwnCommitMismatch` instead, as in 0.8.1.)
                ProcessedMessageContent::OwnPendingCommit => {
                    return Err(
                        "Own commit fanned back by the delivery service matched this member's \
                         pending commit; merge it with mergePendingCommit instead of \
                         processing it"
                            .to_string(),
                    );
                }
                // `OwnPrivateMessage` replaces 0.8.1's
                // `ValidationError::CannotDecryptOwnMessage`, which that version
                // raised from `process_message` itself. Same input, same
                // outcome, different path: the own sender ratchet is
                // encryption-only, so the content cannot be read back.
                ProcessedMessageContent::OwnPrivateMessage => {
                    return Err(own_private_message_error(looks_like_own_commit));
                }
                _ => return Err("Unknown processed message content type".to_string()),
            };

        // Not applying: dropping the session discards everything processing
        // touched in its snapshot, and releases the operation lock.
        if apply {
            self.commit(provider, Some(&group_id_bytes)).await?;
        }

        Ok(ProcessedMessageInspectResult {
            message_type, sender_index, epoch, application_message, staged_commit_info, proposal_type,
            sender, proposal_info, message_epoch, sender_credential, aad,
        })
    }

    // ═══════════════════════════════════════════════════════════
    // STORAGE CLEANUP (mutating)
    // ═══════════════════════════════════════════════════════════

    /// Deletes everything this engine stores for the group. The other members do
    /// not learn of it, and to them this client is still one.
    ///
    /// The group does not have to load for this, so the ID of one that no longer
    /// does becomes free again. On the web every call decrypts the whole database
    /// first, so there an entry that does not decrypt fails this one too. Fails
    /// when nothing is stored under the ID.
    ///
    /// Two kinds of private keys of update proposals stay: those that package
    /// 4.2.0 and earlier left behind, and that of a proposal whose stored leaf no
    /// longer reads. `SECURITY.md`, known limitation 22, says what they can open.
    pub async fn delete_group(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<(), String> {
        let session = self.load_for_group(&group_id_bytes).await?;
        if !session.storage().holds_group(&group_id_bytes) {
            return Err("No group found in storage".to_string());
        }
        forget_group(session.storage(), &GroupId::from_slice(&group_id_bytes))?;

        // One transaction for these deletions and the purge of whatever else is
        // filed under the group, so a crash cannot half-delete it.
        let OpSession { locks: _locks, provider } = session;
        let updates = provider.into_storage().into_updates();
        self.db()?
            .save_updates_and_purge_group(updates, &group_id_bytes)
            .await
    }

    /// Deletes a key package and its private keys, and returns whether there was
    /// one. A Welcome made with it can no longer be joined.
    ///
    /// `keyPackageRefBytes` is the key package's reference, which `keyPackageRef`
    /// makes. `false` means that this engine stores no key package under it, for
    /// one because joining from a Welcome already deleted it: that uses up every
    /// key package that is not a last-resort one.
    pub async fn delete_key_package(
        &self,
        key_package_ref_bytes: Vec<u8>,
    ) -> Result<bool, String> {
        let session = self.load_global().await?;
        let hash_ref = KeyPackageRef::tls_deserialize_exact_bytes(&key_package_ref_bytes)
            .map_err(|e| format!("Failed to deserialize key package ref: {}", e))?;
        session
            .storage()
            .delete_key_package(&hash_ref)
            .map_err(|e| format!("Failed to delete key package: {}", e))?;

        self.commit_deletion(session).await
    }

    // ═══════════════════════════════════════════════════════════
    // EXTERNAL PRE-SHARED KEYS
    // ═══════════════════════════════════════════════════════════

    /// Stores an external pre-shared key (RFC 9420 §8.4) under `pskId`, for all
    /// groups of this engine. A key already stored under that ID is replaced.
    ///
    /// A member needs the key to commit a proposal that names it
    /// (`proposeExternalPsk`) and to process such a commit, and whoever such a
    /// commit adds needs it to join from the Welcome, or to inspect that. MLS
    /// never sends the key: how the members come by it, and by its ID, is the
    /// application's.
    ///
    /// `psk` goes into the group's secrets as it is, with nothing that makes
    /// guessing it slow. Use random bytes, 32 of them or more, and no password.
    ///
    /// No call returns the key, and it stays until `deleteExternalPsk`. Delete it
    /// once every commit that names it has been applied.
    pub async fn store_external_psk(
        &self,
        psk_id: Vec<u8>,
        psk: Vec<u8>,
    ) -> Result<(), String> {
        let psk = Zeroizing::new(psk);
        if psk.is_empty() {
            return Err("An external pre-shared key must not be empty".to_string());
        }
        let session = self.load_global().await?;
        // The nonce is a proposal's, and no part of what the key is stored under.
        PreSharedKeyId::external(psk_id, Vec::new())
            .store(&session, &psk)
            .map_err(|e| format!("Failed to store the external pre-shared key: {}", e))?;

        self.commit(session, None).await
    }

    /// Deletes the external pre-shared key stored under `pskId`, and returns
    /// whether there was one.
    ///
    /// Without it, this client can no longer commit a proposal that names it,
    /// process such a commit or join from the Welcome of one.
    pub async fn delete_external_psk(&self, psk_id: Vec<u8>) -> Result<bool, String> {
        let session = self.load_global().await?;
        session
            .storage()
            .delete_psk(&Psk::External(ExternalPsk::new(psk_id)))
            .map_err(|e| format!("Failed to delete the external pre-shared key: {}", e))?;

        self.commit_deletion(session).await
    }

    // ═══════════════════════════════════════════════════════════
    // ADDITIONAL STATE QUERIES / MUTATING
    // ═══════════════════════════════════════════════════════════

    /// Withdraws one pending proposal from this member's store: the one whose
    /// reference is `proposalRefBytes`, as `ProposalResult.proposalRef`
    /// returns it for a proposal of this member's.
    ///
    /// Only this member's copy goes. The other members keep a proposal they
    /// received, a commit of theirs can still carry it by reference, and this
    /// member then fails to process that commit, having nothing it refers to.
    /// So withdraw only a proposal whose message has not been sent. The engine
    /// reports no reference for a received proposal: to keep one out of this
    /// member's next commit, inspect the message before processing it
    /// (`inspectMessage`), or drop every pending proposal with
    /// `clearPendingProposals`.
    pub async fn remove_pending_proposal(
        &self,
        group_id_bytes: Vec<u8>,
        proposal_ref_bytes: Vec<u8>,
    ) -> Result<(), String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;
        let proposal_ref = ProposalRef::tls_deserialize_exact_bytes(&proposal_ref_bytes)
            .map_err(|e| format!("Failed to deserialize proposal ref: {}", e))?;
        group.remove_pending_proposal(provider.storage(), &proposal_ref)
            .map_err(|e| format!("Failed to remove pending proposal: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await
    }

    pub async fn group_epoch_authenticator(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<Vec<u8>, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(group.epoch_authenticator().as_slice().to_vec())
    }

    pub async fn group_configuration(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<GroupConfigurationResult, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        let join_config = group.configuration();
        let cs = native_to_ciphersuite(group.ciphersuite())?;
        let wf = if join_config.wire_format_policy() == PURE_PLAINTEXT_WIRE_FORMAT_POLICY {
            super::types::MlsWireFormatPolicy::Plaintext
        } else {
            super::types::MlsWireFormatPolicy::Ciphertext
        };
        let sr_config = join_config.sender_ratchet_configuration();
        Ok(GroupConfigurationResult {
            ciphersuite: cs,
            wire_format_policy: wf,
            padding_size: join_config.padding_size() as u32,
            sender_ratchet_max_out_of_order: sr_config.out_of_order_tolerance(),
            sender_ratchet_max_forward_distance: sr_config.maximum_forward_distance(),
        })
    }

    // ═══════════════════════════════════════════════════════════
    // PAST EPOCH SECRETS
    // ═══════════════════════════════════════════════════════════

    /// Read how many past epochs' message secrets this group keeps.
    ///
    /// A group that was never told otherwise reports the `maxPastEpochs` its
    /// `MlsGroupConfig` carried when it was created or joined — the two are
    /// the same setting.
    pub async fn past_epoch_deletion_policy(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<PastEpochDeletionPolicyResult, String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let group = load_group(&group_id_bytes, &provider)?;
        Ok(native_to_past_epoch_policy(group.past_epoch_deletion_policy()))
    }

    /// Keep the message secrets of at most `maxEpochs` past epochs, deleting
    /// the oldest as newer ones arrive.
    ///
    /// Takes effect at once: a number below what the group already holds
    /// deletes the surplus inside this call rather than at the next commit.
    ///
    /// ⚠ Above 0 this keeps material that decrypts past traffic — see
    /// `PastEpochDeletionPolicyResult` for the trade-off. Zero, the default
    /// for a new group, keeps none.
    ///
    /// ⚠ **`setConfiguration` resets this**, because `MlsGroupConfig` carries
    /// the same setting as `maxPastEpochs`. When both are used, set the policy
    /// after the configuration, not before.
    ///
    /// Errors when `maxEpochs` is 4294967295. That one value is refused rather
    /// than stored because it is what OpenMLS writes to mean keep-all where
    /// `usize` is 32 bits — the Web and 32-bit Android — so accepting it would
    /// make two settings one stored value there and two everywhere else. Use
    /// `setPastEpochDeletionPolicyKeepAll` if that is what you mean.
    pub async fn set_past_epoch_deletion_policy_max_epochs(
        &self,
        group_id_bytes: Vec<u8>,
        max_epochs: u32,
    ) -> Result<(), String> {
        // Validated before the snapshot is loaded, so a rejected value costs no
        // database work and holds no lock.
        let policy = max_epochs_to_native(max_epochs)?;
        self.apply_past_epoch_policy(group_id_bytes, policy).await
    }

    /// Keep every past epoch's message secrets, deleting none automatically.
    ///
    /// ⚠ **Deletion becomes the application's job.** Nothing in this package
    /// removes past epoch secrets while this is set, so the group's stored
    /// state grows with every commit for as long as the group lives, and every
    /// epoch it ever had stays decryptable by anyone who obtains that store.
    /// Pair it with one of the `deletePastEpochSecrets…` methods on a schedule
    /// of your own — a retention window with
    /// `deletePastEpochSecretsOlderThan`, say — or this is a leak rather than
    /// a feature.
    ///
    /// It does not bring back what an earlier policy already discarded, and
    /// like the one above it is reset by `setConfiguration`.
    pub async fn set_past_epoch_deletion_policy_keep_all(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<(), String> {
        self.apply_past_epoch_policy(group_id_bytes, PastEpochDeletionPolicy::KeepAll)
            .await
    }

    /// Delete the message secrets of every past epoch, keeping the policy as
    /// it is.
    ///
    /// The group's current epoch is untouched: messages of the current epoch
    /// keep decrypting. Everything older stops, irreversibly.
    ///
    /// ⚠ It clears what has accumulated; it does not stop accumulation. Under
    /// `setPastEpochDeletionPolicyKeepAll` the next commit starts recording
    /// past epochs again, so this is a sweep to be repeated rather than a
    /// switch. To stop it, set a `maxEpochs` policy.
    pub async fn delete_all_past_epoch_secrets(
        &self,
        group_id_bytes: Vec<u8>,
    ) -> Result<(), String> {
        self.apply_past_epoch_deletion(group_id_bytes, PastEpochDeletion::delete_all())
            .await
    }

    /// Delete the message secrets of past epochs recorded more than `seconds`
    /// ago, keeping the policy as it is.
    ///
    /// Age is measured from when the secrets were stored, by this device's
    /// clock, not from anything in the protocol. `maxPastEpochs` additionally
    /// caps what survives at that many of the newest past epochs; omit it to
    /// apply no cap.
    ///
    /// ⚠ **Entries that carry no timestamp are skipped in silence** — the
    /// store cannot tell how old an undated one is. Such entries exist only
    /// where an application ran a version of this package built on OpenMLS
    /// 0.8.1 or earlier *and* had `maxPastEpochs` above zero, since the
    /// default records no past epochs at all; in a group that outlived that
    /// upgrade they sit alongside dated ones and a retention window built only
    /// out of this method keeps them forever.
    /// `deletePastEpochSecretsWithoutTimestamps` is the step that clears them.
    pub async fn delete_past_epoch_secrets_older_than(
        &self,
        group_id_bytes: Vec<u8>,
        seconds: u64,
        max_past_epochs: Option<u32>,
    ) -> Result<(), String> {
        self.apply_past_epoch_deletion(
            group_id_bytes,
            with_cap(
                PastEpochDeletion::older_than_duration(Duration::from_secs(seconds)),
                max_past_epochs,
            ),
        )
        .await
    }

    /// Delete the message secrets of past epochs recorded before
    /// `unixSeconds`, counted from the Unix epoch, keeping the policy as it is.
    ///
    /// `maxPastEpochs` additionally caps what survives at that many of the
    /// newest past epochs; omit it to apply no cap. Undated entries are
    /// skipped here too — see `deletePastEpochSecretsOlderThan`.
    ///
    /// ⚠ Seconds, not milliseconds. Dart offers `millisecondsSinceEpoch`
    /// first, and a present-day millisecond count is about a thousand times
    /// too large: that lands past the year 9999 and is refused here, rather
    /// than quietly deleting every past epoch the group has.
    pub async fn delete_past_epoch_secrets_before(
        &self,
        group_id_bytes: Vec<u8>,
        unix_seconds: u64,
        max_past_epochs: Option<u32>,
    ) -> Result<(), String> {
        // Validated before the snapshot is loaded — see above.
        let cutoff = unix_seconds_to_system_time(unix_seconds)?;
        self.apply_past_epoch_deletion(
            group_id_bytes,
            with_cap(PastEpochDeletion::before_timestamp(cutoff), max_past_epochs),
        )
        .await
    }

    /// Delete the message secrets of past epochs that carry no timestamp,
    /// keeping the policy as it is.
    ///
    /// This is a migration step, not an exotic option. Secrets recorded by a
    /// version of this package built on OpenMLS 0.8.1 or earlier have no
    /// timestamp, so neither `deletePastEpochSecretsOlderThan` nor
    /// `deletePastEpochSecretsBefore` will ever remove them; a deployment that
    /// keeps past epochs and has upgraded across that boundary should run this
    /// once. Where `maxPastEpochs` was left at its default of zero, no past
    /// epochs were recorded at all and there is nothing here to clear.
    ///
    /// `maxPastEpochs` additionally caps what survives at that many of the
    /// newest past epochs; omit it to apply no cap.
    pub async fn delete_past_epoch_secrets_without_timestamps(
        &self,
        group_id_bytes: Vec<u8>,
        max_past_epochs: Option<u32>,
    ) -> Result<(), String> {
        self.apply_past_epoch_deletion(
            group_id_bytes,
            with_cap(
                PastEpochDeletion::delete_all_without_timestamps(),
                max_past_epochs,
            ),
        )
        .await
    }

    /// Shared tail of the two policy setters: one load → operate → save cycle.
    async fn apply_past_epoch_policy(
        &self,
        group_id_bytes: Vec<u8>,
        policy: PastEpochDeletionPolicy,
    ) -> Result<(), String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;
        group
            .set_past_epoch_deletion_policy(&provider, policy)
            .map_err(|e| format!("Failed to set past epoch deletion policy: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await
    }

    /// Shared tail of the four deletions: one load → operate → save cycle.
    async fn apply_past_epoch_deletion(
        &self,
        group_id_bytes: Vec<u8>,
        deletion: PastEpochDeletion,
    ) -> Result<(), String> {
        let provider = self.load_for_group(&group_id_bytes).await?;
        let mut group = load_group(&group_id_bytes, &provider)?;
        group
            .delete_past_epoch_secrets(&provider, deletion)
            .map_err(|e| format!("Failed to delete past epoch secrets: {}", e))?;

        self.commit(provider, Some(&group_id_bytes)).await
    }

    // ═══════════════════════════════════════════════════════════
    // LIFECYCLE
    // ═══════════════════════════════════════════════════════════

    /// The version of the database's format. Useful for diagnostics.
    ///
    /// 1 on native. On the web it is 2, in which every value is encrypted for
    /// the entry it is stored under. `create` upgrades a database that openmls
    /// 5.0.0 or an earlier release made. If that does not succeed, it changes
    /// nothing, the engine works in the old format and this returns 1. The next
    /// `create` tries again.
    #[flutter_rust_bridge::frb(sync)]
    pub fn schema_version(&self) -> u32 {
        #[cfg(target_arch = "wasm32")]
        return self.db().map_or(crate::web_upgrade::BOUND, |db| db.format());
        #[cfg(not(target_arch = "wasm32"))]
        crate::encrypted_db::LATEST_SCHEMA_VERSION
    }

    /// Close the engine and its database connection, and let go of the
    /// encryption key: SQLCipher wipes its copy, and on the web the `CryptoKey`
    /// is left to the browser. After calling this, all operations will fail with
    /// "MlsEngine is closed". Idempotent — calling close on an already-closed
    /// engine is a no-op.
    pub async fn close(&self) -> Result<(), String> {
        // Wait for any in-flight operation to finish its load → operate → save
        // sequence before tearing the connection down.
        let _op = self.op_lock.lock().await;
        let arc = { self.db.write().take() };
        match arc {
            Some(arc) => match std::sync::Arc::try_unwrap(arc) {
                Ok(db) => db.close().await,
                Err(_) => Ok(()), // In-flight operations hold the last ref; cleanup on drop
            },
            None => Ok(()), // Already closed — idempotent
        }
    }

    /// Check whether this engine has been closed.
    #[flutter_rust_bridge::frb(sync)]
    pub fn is_closed(&self) -> bool {
        self.db.read().is_none()
    }
}

// ═══════════════════════════════════════════════════════════════
// MESSAGE UTILITIES (standalone, no storage needed)
// ═══════════════════════════════════════════════════════════════

/// Extract the group ID from an MLS protocol message.
///
/// Useful for routing incoming messages to the right group before calling
/// `processMessage`. Returns an error if the message is not a protocol
/// message (i.e. it's a Welcome, GroupInfo, or KeyPackage).
#[flutter_rust_bridge::frb(sync)]
pub fn mls_message_extract_group_id(message_bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    let msg_in = MlsMessageIn::tls_deserialize_exact_bytes(&message_bytes)
        .map_err(|e| format!("Failed to deserialize message: {}", e))?;
    let protocol_msg = msg_in
        .try_into_protocol_message()
        .map_err(|e| format!("Not a protocol message: {}", e))?;
    Ok(protocol_msg.group_id().as_slice().to_vec())
}

/// Extract the epoch from an MLS protocol message.
///
/// Returns an error if the message is not a protocol message.
#[flutter_rust_bridge::frb(sync)]
pub fn mls_message_extract_epoch(message_bytes: Vec<u8>) -> Result<u64, String> {
    let msg_in = MlsMessageIn::tls_deserialize_exact_bytes(&message_bytes)
        .map_err(|e| format!("Failed to deserialize message: {}", e))?;
    let protocol_msg = msg_in
        .try_into_protocol_message()
        .map_err(|e| format!("Not a protocol message: {}", e))?;
    Ok(protocol_msg.epoch().as_u64())
}

/// Get the content type of an MLS protocol message as a string.
///
/// Returns one of: "application", "proposal", "commit".
/// Returns an error if the message is not a protocol message.
#[flutter_rust_bridge::frb(sync)]
pub fn mls_message_content_type(message_bytes: Vec<u8>) -> Result<String, String> {
    let msg_in = MlsMessageIn::tls_deserialize_exact_bytes(&message_bytes)
        .map_err(|e| format!("Failed to deserialize message: {}", e))?;
    let protocol_msg = msg_in
        .try_into_protocol_message()
        .map_err(|e| format!("Not a protocol message: {}", e))?;
    let ct = match protocol_msg.content_type() {
        ContentType::Application => "application",
        ContentType::Proposal => "proposal",
        ContentType::Commit => "commit",
    };
    Ok(ct.to_string())
}


// ═══════════════════════════════════════════════════════════════
// KEY PACKAGE UTILITIES (standalone, no storage needed)
// ═══════════════════════════════════════════════════════════════

/// The window during which a key package may be used, as seconds since the
/// Unix epoch.
pub struct KeyPackageLifetime {
    /// Start of the window. A client must not use the key package before this
    /// instant; an instant equal to it is already inside the window.
    pub not_before: u64,
    /// End of the window. A client must not use the key package at or after
    /// this instant.
    pub not_after: u64,
}

/// Whether a validity window admits some instant, and OpenMLS's reason when it
/// does not.
pub struct LifetimeVerdict {
    /// True when the instant falls inside the window.
    pub valid: bool,
    /// Why not, when `valid` is false. Null when it is true.
    pub reason: Option<String>,
}

/// The reference of a key package (RFC 9420 §5.2), as `deleteKeyPackage` takes
/// it: the hash behind its length.
///
/// The key package is not validated, so one that has expired gets its reference
/// too, and so does one that package 4.2.0 or earlier made on an ML-KEM
/// ciphersuite that has a new code point since.
#[flutter_rust_bridge::frb(sync)]
pub fn key_package_ref(key_package_bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    // The ciphersuite follows the two bytes of the protocol version. OpenMLS
    // knows a suite only by the code point it has now.
    let mut readable = key_package_bytes.clone();
    if let Some(former) = readable.get_mut(2..4) {
        if let Some(suite) = suite_of_former_code_point([former[0], former[1]]) {
            former.copy_from_slice(&u16::from(suite).to_be_bytes());
        }
    }
    // Only read to be sure that this is a key package, and all of it.
    KeyPackageIn::tls_deserialize_exact_bytes(&readable)
        .map_err(|e| format!("Failed to deserialize key package: {}", e))?;
    // The hash is the one of its own ciphersuite, over the bytes as they came.
    // OpenMLS keeps the suite to itself until the key package is validated.
    let suite = Ciphersuite::tls_deserialize_bytes(&readable[2..])
        .map_err(|e| format!("Failed to read the key package's ciphersuite: {}", e))?
        .0;
    make_key_package_ref(&key_package_bytes, suite, &crate::hybrid_crypto::HybridCrypto::new())
        .map_err(|e| format!("Failed to hash the key package: {}", e))?
        .tls_serialize_detached()
        .map_err(|e| format!("Failed to serialize key package ref: {}", e))
}

/// Reads the validity window out of a key package.
///
/// Pair this with `checkLifetimeAt` to judge a key package by a clock other
/// than the device's — a timestamp from a server, say — before offering it to
/// `addMembers`.
///
/// ⚠ **The device's own clock still gates this call.** It validates the key
/// package the way `addMembers` does: signatures, protocol version, extensions
/// *and* the lifetime, that last one against this device's clock. So a key
/// package this device believes is expired, or not yet valid, fails here and
/// never yields its bounds: the pair of functions can apply an authority
/// stricter than the local clock, not rescue a package the local clock has
/// already rejected.
#[flutter_rust_bridge::frb(sync)]
pub fn key_package_lifetime(key_package_bytes: Vec<u8>) -> Result<KeyPackageLifetime, String> {
    let kp_in = KeyPackageIn::tls_deserialize_exact_bytes(&key_package_bytes)
        .map_err(|e| format!("Failed to deserialize key package: {}", e))?;
    let crypto = crate::hybrid_crypto::HybridCrypto::new();
    let kp = kp_in
        .validate(&crypto, ProtocolVersion::Mls10)
        .map_err(|e| format!("Failed to validate key package: {}", e))?;
    let lifetime = kp.life_time();
    Ok(KeyPackageLifetime {
        not_before: lifetime.not_before(),
        not_after: lifetime.not_after(),
    })
}

/// The largest instant `checkLifetimeAt` accepts: 9999-12-31T23:59:59Z.
///
/// A cap is needed because the platforms disagree about what a `SystemTime`
/// can hold, and without one the same call would answer differently depending
/// on where it ran. `web_time::SystemTime` on wasm32 is a bare `Duration`
/// since the epoch — its `checked_add` is `Duration::checked_add` — so it
/// accepts every `u64` of seconds; native `std::time::SystemTime` does not,
/// and `u64::MAX` is an error there. Measured on both: the same argument was
/// a verdict on one target and an error on the other.
///
/// The cap sits where no calendar can mean a larger value rather than at any
/// platform's limit, which is what keeps it correct without a survey of the
/// platforms: rejecting past the end of year 9999 costs no caller anything,
/// and below it every target this crate builds for answers a given argument
/// the same way.
const MAX_UNIX_SECONDS: u64 = 253_402_300_799;

/// Turns a count of seconds since the Unix epoch into an instant, refusing
/// anything no calendar can mean.
///
/// Shared by every function here that takes a wall-clock instant from Dart, so
/// that they agree on the bound and on what happens past it — `checkLifetimeAt`
/// and `deletePastEpochSecrets` would otherwise each pick their own.
fn unix_seconds_to_system_time(unix_seconds: u64) -> Result<SystemTime, String> {
    if unix_seconds > MAX_UNIX_SECONDS {
        return Err(format!(
            "Not a representable instant: {} seconds after the Unix epoch is past \
             9999-12-31T23:59:59Z",
            unix_seconds
        ));
    }
    // Nothing under the cap overflows on any target this crate is built for,
    // so this arm is unreachable today. It stays because `checked_add` returns
    // an `Option` either way, and because a narrower platform added later
    // should produce an error here rather than depend on the survey above
    // still being complete.
    UNIX_EPOCH
        .checked_add(Duration::from_secs(unix_seconds))
        .ok_or_else(|| {
            format!(
                "Not a representable instant: {} seconds after the Unix epoch",
                unix_seconds
            )
        })
}

/// Checks a validity window against a supplied instant instead of this
/// device's clock.
///
/// Takes the two bounds rather than key package bytes, so that this half of
/// the check has no dependency on the local clock at all: `keyPackageLifetime`
/// is the only way to read bounds *out of* a key package and it does consult
/// the local clock, but a caller that already holds bounds — from its own
/// directory, from an earlier reading, from a server that publishes them — can
/// apply this on its own.
///
/// The comparison is OpenMLS's (`Lifetime::validate_with_time`), not a
/// re-implementation, so the boundaries match what a peer will decide about
/// the same package: `notAfter` is exclusive — an instant equal to it counts
/// as expired — while `notBefore` is inclusive.
///
/// Returns an error only when `nowUnixSeconds` names no instant a calendar
/// could mean — anything past 9999-12-31T23:59:59Z. An instant outside the
/// window is a verdict, not an error, and below that cap every platform this
/// package ships for answers a given argument the same way.
///
/// That cap also catches the likeliest way to call this wrongly. Dart has no
/// `secondsSinceEpoch`, so a caller reaching for `DateTime` meets
/// `millisecondsSinceEpoch` first, and a present-day millisecond count is
/// roughly a thousand times too large — comfortably past the cap, so it fails
/// loudly here instead of returning a confident verdict about a date tens of
/// thousands of years out.
#[flutter_rust_bridge::frb(sync)]
pub fn check_lifetime_at(
    not_before: u64,
    not_after: u64,
    now_unix_seconds: u64,
) -> Result<LifetimeVerdict, String> {
    let now = unix_seconds_to_system_time(now_unix_seconds)?;
    Ok(
        match Lifetime::init(not_before, not_after).validate_with_time(now) {
            Ok(()) => LifetimeVerdict { valid: true, reason: None },
            Err(e) => LifetimeVerdict { valid: false, reason: Some(e.to_string()) },
        },
    )
}

// ═══════════════════════════════════════════════════════════════
// TESTS
// ═══════════════════════════════════════════════════════════════

/// Past epoch policy conversions, run on the host *and* in the browser.
///
/// The two are not the same measurement: `usize` is 64 bits on the host and 32
/// on wasm32, and OpenMLS's encoding of the keep-all policy is written in
/// terms of `usize::MAX`. Everything here that mentions a pointer width is
/// therefore a different assertion on each target, and the browser run is the
/// only one that sees the branch the Web actually takes.
#[cfg(test)]
mod past_epoch_policy_tests {
    use super::*;

    #[cfg(target_arch = "wasm32")]
    use wasm_bindgen_test::{wasm_bindgen_test, wasm_bindgen_test_configure};

    #[cfg(target_arch = "wasm32")]
    wasm_bindgen_test_configure!(run_in_browser);

    #[cfg_attr(not(target_arch = "wasm32"), test)]
    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test)]
    fn keep_all_is_reported_however_openmls_stored_it() {
        assert!(native_to_past_epoch_policy(&PastEpochDeletionPolicy::KeepAll).keep_all);

        // The shape a 32-bit target reads back — see the test below. On the
        // host this arm is unreachable through storage, which is exactly why
        // it is asserted directly rather than left to the round trip.
        assert!(
            native_to_past_epoch_policy(&PastEpochDeletionPolicy::MaxEpochs(usize::MAX)).keep_all,
            "MaxEpochs(usize::MAX) is OpenMLS's own encoding of keep-all"
        );
    }

    #[cfg_attr(not(target_arch = "wasm32"), test)]
    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test)]
    fn the_storage_codec_preserves_keep_all_only_where_usize_is_64_bits() {
        // serde_json is the codec `SnapshotStorageProvider` writes values with,
        // so this is the round trip a stored join config really takes.
        let json = serde_json::to_string(&PastEpochDeletionPolicy::KeepAll).unwrap();
        let back: PastEpochDeletionPolicy = serde_json::from_str(&json).unwrap();

        // OpenMLS serializes KeepAll as `usize::MAX` and deserializes only
        // `u64::MAX` back into it, so the value survives on a 64-bit target and
        // lands on MaxEpochs everywhere else.
        #[cfg(target_pointer_width = "64")]
        assert_eq!(back, PastEpochDeletionPolicy::KeepAll);
        #[cfg(target_pointer_width = "32")]
        assert_eq!(back, PastEpochDeletionPolicy::MaxEpochs(usize::MAX));

        // Either way this is what Dart is told, which is the point of the
        // normalization: the surface does not change shape with the target.
        assert!(native_to_past_epoch_policy(&back).keep_all);
    }

    #[cfg_attr(not(target_arch = "wasm32"), test)]
    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test)]
    fn every_number_reported_is_one_the_setter_would_take_back() {
        // A store written by another OpenMLS application can hold a number
        // larger than anything this crate writes. Reporting it verbatim would
        // hand Dart a value its own setter refuses, so it reads as keep-all.
        assert!(native_to_past_epoch_policy(&PastEpochDeletionPolicy::MaxEpochs(
            u32::MAX as usize
        ))
        .keep_all);

        let ordinary =
            native_to_past_epoch_policy(&PastEpochDeletionPolicy::MaxEpochs(u32::MAX as usize - 1));
        assert!(!ordinary.keep_all);
        assert_eq!(ordinary.max_epochs, u32::MAX - 1);
        assert!(max_epochs_to_native(ordinary.max_epochs).is_ok());
    }

    #[cfg_attr(not(target_arch = "wasm32"), test)]
    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test)]
    fn the_one_ambiguous_number_is_refused() {
        // u32::MAX is `usize::MAX` where usize is 32 bits, so storing it would
        // be storing keep-all under another name on those targets only.
        assert!(max_epochs_to_native(u32::MAX).is_err());
        assert!(max_epochs_to_native(u32::MAX - 1).is_ok());
        assert!(max_epochs_to_native(0).is_ok());
    }
}

/// `inspect_message` on a proposal from an external sender — a party the
/// group's `ExternalSenders` extension admits without making it a member.
/// The Dart API cannot sign one, so the proposal is built with OpenMLS here.
#[cfg(all(test, not(target_arch = "wasm32")))]
mod external_sender_tests {
    use super::*;
    use crate::api::keys::{serialize_signer, MlsSignatureKeyPair};
    use futures::executor::block_on;

    const SUITE: MlsCiphersuite = MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519;

    /// An engine on its own database in the temp directory, removed on drop.
    struct TempEngine {
        engine: MlsEngine,
        path: std::path::PathBuf,
    }

    impl TempEngine {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "openmls_frb_external_sender_{name}_{}.db",
                std::process::id()
            ));
            let _ = std::fs::remove_file(&path);
            let engine = block_on(MlsEngine::create(
                path.to_str().expect("temp path is valid UTF-8").to_string(),
                vec![0x5a; 32],
            ))
            .expect("engine opens");
            Self { engine, path }
        }
    }

    impl Drop for TempEngine {
        fn drop(&mut self) {
            for suffix in ["", "-journal", ".lock"] {
                let _ = std::fs::remove_file(format!("{}{suffix}", self.path.display()));
            }
        }
    }

    /// A fresh key pair, as the serialized signer the engine takes and the
    /// public key.
    fn identity() -> (Vec<u8>, Vec<u8>) {
        let keys = MlsSignatureKeyPair::generate(SUITE).expect("signature key pair");
        let signer = serialize_signer(SUITE, keys.private_key(), keys.public_key())
            .expect("serialized signer");
        (signer, keys.public_key())
    }

    #[test]
    fn a_proposal_from_an_external_sender_names_it_and_whom_it_removes() {
        let alice = TempEngine::new("alice");
        let bob = TempEngine::new("bob");
        let (alice_signer, alice_key) = identity();
        let (bob_signer, bob_key) = identity();
        let (ds_signer, ds_key) = identity();

        let group_id = block_on(alice.engine.create_group(
            MlsGroupConfig::default_config(SUITE),
            alice_signer.clone(),
            b"alice".to_vec(),
            alice_key,
            None,
            None,
        ))
        .expect("group is created")
        .group_id;
        let key_package = block_on(bob.engine.create_key_package(
            SUITE,
            bob_signer,
            b"bob".to_vec(),
            bob_key,
            None,
        ))
        .expect("key package")
        .key_package_bytes;
        block_on(alice.engine.add_members(group_id.clone(), alice_signer.clone(), vec![key_package]))
            .expect("bob is added");

        // The group admits the delivery service as external sender 0.
        let external_senders = Extension::ExternalSenders(vec![ExternalSender::new(
            SignaturePublicKey::from(ds_key.clone()),
            BasicCredential::new(b"delivery-service".to_vec()).into(),
        )]);
        block_on(alice.engine.update_group_context_extensions(
            group_id.clone(),
            alice_signer,
            vec![extension_to_mls(&external_senders).expect("extension encodes")],
        ))
        .expect("external sender is admitted");

        let epoch = block_on(alice.engine.group_epoch(group_id.clone())).expect("epoch");
        let proposal = ExternalProposal::new_remove::<SnapshotOpenMlsProvider>(
            LeafNodeIndex::new(1),
            GroupId::from_slice(&group_id),
            GroupEpoch::from(epoch),
            &signer_from_bytes(ds_signer).expect("delivery service signer"),
            SenderExtensionIndex::new(0),
        )
        .expect("external proposal")
        .tls_serialize_detached()
        .expect("proposal encodes");

        let inspected = block_on(alice.engine.inspect_message(group_id, proposal))
            .expect("external proposal inspects");
        let sender = inspected.sender.expect("sender is reported");
        assert!(matches!(sender.kind, MlsSenderKind::External));
        assert_eq!(sender.index, Some(0));
        assert_eq!(inspected.sender_index, None, "not a member");

        let info = inspected.proposal_info.expect("proposal is described");
        assert!(matches!(info.proposal_type, MlsProposalType::Remove));
        assert!(matches!(info.sender.kind, MlsSenderKind::External));
        let removed = info.affected_member.expect("removed member is named");
        assert_eq!(removed.index, 1);
        let credential = Credential::tls_deserialize_exact_bytes(&removed.credential)
            .expect("credential decodes");
        assert_eq!(
            BasicCredential::try_from(credential).expect("basic credential").identity(),
            b"bob"
        );
    }

    #[test]
    fn external_senders_read_back_as_they_were_written() {
        let (_, ds_key) = identity();
        let credential: Credential = BasicCredential::new(b"delivery-service".to_vec()).into();
        let extension = Extension::ExternalSenders(vec![ExternalSender::new(
            SignaturePublicKey::from(ds_key.clone()),
            credential.clone(),
        )]);

        let wire = extension_to_mls(&extension).expect("extension encodes");
        assert_eq!(wire.extension_type, 0x0005);
        let senders = crate::api::types::decode_external_senders(wire.data).expect("decodes");
        assert_eq!(senders.len(), 1);
        assert_eq!(senders[0].signature_key, ds_key);
        assert_eq!(senders[0].credential, credential.tls_serialize_detached().unwrap());
    }
}

/// No call here attaches AAD to a proposal, but a sender on another MLS
/// implementation can, so the proposal is made with OpenMLS itself.
#[cfg(all(test, not(target_arch = "wasm32")))]
mod received_aad_tests {
    use super::group_scope_tests::Party;
    use super::*;
    use futures::executor::block_on;

    #[test]
    fn a_proposal_comes_with_the_aad_its_sender_attached() {
        let alice = block_on(Party::new("alice"));
        let bob = block_on(Party::new("bob"));
        let group = block_on(alice.create_group(None)).expect("group is created");
        block_on(bob.join(&block_on(alice.invite(&group, &bob)))).expect("bob joins");

        let proposal = block_on(async {
            let provider = bob.engine.load_for_group(&group).await.expect("bob's group loads");
            let mut bobs = load_group(&group, &provider).expect("bob's group loads");
            let signer = signer_from_bytes(bob.signer.clone()).expect("bob's signer");
            bobs.set_aad(b"from elsewhere".to_vec());
            let (message, _) = bobs
                .propose_remove_member(&provider, &signer, LeafNodeIndex::new(0))
                .expect("proposes");
            message.tls_serialize_detached().expect("message encodes")
        });

        let aad = Some(b"from elsewhere".to_vec());
        let inspected = block_on(alice.engine.inspect_message(group.clone(), proposal.clone()));
        assert_eq!(inspected.expect("alice inspects it").aad, aad);
        let processed = block_on(alice.engine.process_message(group, proposal));
        assert_eq!(processed.expect("alice processes it").aad, aad);
    }
}

/// A commit from outside that takes a member's name and removes that member. No
/// call here makes one, but another client can, so OpenMLS itself makes it.
#[cfg(all(test, not(target_arch = "wasm32")))]
mod external_commit_tests {
    use super::group_scope_tests::Party;
    use super::*;
    use futures::executor::block_on;

    #[test]
    fn a_joiner_that_takes_a_members_name_shows_by_its_signature_key() {
        let alice = block_on(Party::new("alice"));
        let bob = block_on(Party::new("bob"));
        let carol = block_on(Party::new("carol"));
        let group = block_on(alice.create_group(None)).expect("group is created");
        // Carol leaves an empty leaf before Bob's. OpenMLS picks the joiner's
        // leaf before it sees the Remove added below, so it has to be another
        // one than Bob's.
        block_on(alice.invite(&group, &carol));
        block_on(alice.invite(&group, &bob));
        block_on(alice.engine.remove_members(group.clone(), alice.signer.clone(), vec![1]))
            .expect("carol is removed");
        let group_info =
            block_on(alice.engine.export_group_info(group.clone(), alice.signer.clone()))
                .expect("group info");

        let namesake = block_on(Party::new("bob"));
        let commit = block_on(async {
            let message =
                MlsMessageIn::tls_deserialize_exact_bytes(&group_info).expect("it decodes");
            let MlsMessageBodyIn::GroupInfo(info) = message.extract() else {
                panic!("not a GroupInfo");
            };
            let provider = namesake
                .engine
                .load_for_external_join(&info, false)
                .await
                .expect("no such group is stored");
            let signer = signer_from_bytes(namesake.signer.clone()).expect("the signer");
            let credential = build_credential_with_key(b"bob", &namesake.public_key, None)
                .expect("the credential");
            let remove_bob = RemoveProposal::tls_deserialize_exact_bytes(&2u32.to_be_bytes())
                .expect("the proposal");
            let (_, bundle) = MlsGroup::external_commit_builder()
                .build_group(&provider, info, credential)
                .expect("the group is built")
                .add_proposal(Proposal::Remove(Box::new(remove_bob)))
                .load_psks(provider.storage())
                .expect("there are none")
                .build(provider.rand(), provider.crypto(), &signer, |_| true)
                .expect("the commit is built")
                .finalize(&provider)
                .expect("and finalized");
            bundle.into_commit().tls_serialize_detached().expect("it encodes")
        });

        let seen = block_on(alice.engine.inspect_message(group, commit))
            .expect("the commit is valid")
            .staged_commit_info
            .expect("it is a commit");
        let removed = seen
            .proposals
            .iter()
            .find(|p| matches!(p.proposal_type, MlsProposalType::Remove))
            .and_then(|p| p.affected_member.as_ref())
            .expect("it removes a member");
        assert_eq!(removed.signature_key, bob.public_key);
        assert_eq!(seen.committer_credential.as_ref(), Some(&removed.credential));
        assert_eq!(seen.committer_signature_key, Some(namesake.public_key));
    }
}

/// The policy against the real Web storage path.
///
/// The Dart suite covers this on native SQLCipher, where `usize` is 64 bits
/// and the keep-all encoding round-trips by itself. Only here does the
/// normalization above carry the result, and only execution can show it: a
/// wasm32 body is a different implementation of the same function.
#[cfg(all(test, target_arch = "wasm32"))]
mod past_epoch_web_tests {
    use super::*;
    use wasm_bindgen_test::{wasm_bindgen_test, wasm_bindgen_test_configure};

    wasm_bindgen_test_configure!(run_in_browser);

    #[wasm_bindgen_test]
    async fn keep_all_round_trips_through_indexeddb() {
        let name = format!("openmls_frb_policy_test_{}", js_sys::Date::now() as u64);
        let engine = MlsEngine::create(name, vec![7u8; 32])
            .await
            .expect("engine opens");

        let keys = crate::api::keys::MlsSignatureKeyPair::generate(
            MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519,
        )
        .expect("signature key pair");
        let signer = crate::api::keys::serialize_signer(
            MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519,
            keys.private_key(),
            keys.public_key(),
        )
        .expect("serialized signer");

        let group = engine
            .create_group(
                MlsGroupConfig::default_config(
                    MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519,
                ),
                signer,
                b"alice".to_vec(),
                keys.public_key(),
                None,
                None,
            )
            .await
            .expect("group is created");

        // A fresh group keeps nothing, as on native.
        let before = engine
            .past_epoch_deletion_policy(group.group_id.clone())
            .await
            .expect("policy reads back");
        assert!(!before.keep_all);
        assert_eq!(before.max_epochs, 0);

        engine
            .set_past_epoch_deletion_policy_keep_all(group.group_id.clone())
            .await
            .expect("policy is set");

        // Read back from IndexedDB, not from memory: every call reloads the
        // group. Without the normalization this is `MaxEpochs(4294967295)`.
        let after = engine
            .past_epoch_deletion_policy(group.group_id)
            .await
            .expect("policy reads back");
        assert!(
            after.keep_all,
            "keep-all must survive the Web storage round trip"
        );
    }
}

/// Every group an engine stores shares one database with the others, so two
/// operations can trip over another group's rows: creating or joining a group
/// under an ID that is already stored, and deleting one group out of several.
///
/// Each test runs on the host *and* in the browser, because the two scope a
/// group's rows differently: SQLite by a `group_id` column the engine fills
/// in, IndexedDB by nothing but the storage keys themselves.
#[cfg(test)]
mod group_scope_tests {
    use super::*;
    use crate::api::keys::{serialize_signer, MlsSignatureKeyPair};

    #[cfg(target_arch = "wasm32")]
    use wasm_bindgen_test::{wasm_bindgen_test, wasm_bindgen_test_configure};

    #[cfg(target_arch = "wasm32")]
    wasm_bindgen_test_configure!(run_in_browser);

    pub(super) const SUITE: MlsCiphersuite =
        MlsCiphersuite::Mls128DhkemX25519Aes128gcmSha256Ed25519;

    /// Runs each async body as a host test and as a browser test.
    macro_rules! on_both_targets {
        ($($name:ident => $body:ident;)*) => {$(
            #[cfg(not(target_arch = "wasm32"))]
            #[test]
            fn $name() {
                futures::executor::block_on($body());
            }

            #[cfg(target_arch = "wasm32")]
            #[wasm_bindgen_test]
            async fn $name() {
                $body().await;
            }
        )*};
    }

    on_both_targets! {
        a_welcome_into_a_stored_group_id_is_refused => welcome_into_a_stored_group_id;
        creating_a_group_under_a_stored_id_is_refused => creating_under_a_stored_id;
        deleting_a_group_leaves_every_other_group => deleting_leaves_the_other_groups;
        an_external_join_replaces_a_stored_group_only_when_told_and_whole => external_join_into_a_stored_group_id;
        an_external_join_replaces_a_stored_group_that_does_not_load => external_join_into_a_group_that_does_not_load;
        group_ids_lists_exactly_the_stored_groups => group_ids_lists_the_stored_groups;
        an_update_proposals_private_key_goes_when_the_proposal_does => update_keys_go_with_their_proposal;
        a_group_on_a_former_code_point_makes_nothing_for_others => group_on_a_former_code_point;
        no_call_stores_the_signer_it_is_given => signers_are_not_stored;
        a_group_that_does_not_load_can_be_deleted => a_broken_group_can_be_deleted;
        a_leaf_that_does_not_read_costs_no_other_key => an_unreadable_own_leaf;
        a_group_in_the_place_of_another_is_refused => entries_under_another_group_id;
        a_key_package_is_deleted_by_its_reference => key_package_references;
        a_key_package_with_a_former_code_point_has_its_reference => key_packages_with_a_former_code_point;
        a_signer_for_another_algorithm_is_refused => signer_for_another_algorithm;
        an_update_proposal_cannot_take_another_members_key => update_to_another_members_signature_key;
    }

    /// The Web build finds a group's rows by their keys alone; the host
    /// stores, beside each row, which group wrote it. On the host the two
    /// can be read side by side, so every row a varied run of operations
    /// leaves behind has to be claimed by the key test for exactly the group
    /// its column names — and a global row by none.
    #[cfg(not(target_arch = "wasm32"))]
    #[test]
    fn the_web_key_test_agrees_with_the_host_group_column() {
        use crate::encrypted_db::is_global_key;
        use crate::snapshot_storage::key_belongs_to_group;

        futures::executor::block_on(async {
            let alice = Party::new("alice").await;
            let bob = Party::new("bob").await;
            let carol = Party::new("carol").await;
            let short: &[u8] = b"group";
            let long: &[u8] = b"group-2";

            alice.create_group(Some(short)).await.expect("short ID");
            alice.create_group(Some(long)).await.expect("long ID");
            let other = alice.create_group(None).await.expect("random ID");
            alice.invite(long, &bob).await;
            let key_package = carol.key_package().await;
            alice
                .engine
                .propose_add(long.to_vec(), alice.signer.clone(), key_package)
                .await
                .expect("stored proposal");
            alice
                .engine
                .propose_self_update(short.to_vec(), alice.signer.clone(), None, None)
                .await
                .expect("own leaf node");
            alice
                .engine
                .create_message(other.clone(), alice.signer.clone(), b"hello".to_vec(), None)
                .await
                .expect("message");

            let rows = alice.engine.db().expect("engine is open").rows_with_group_column();
            // The key shapes that are not label + ID alone have to be among
            // what is checked.
            for label in ["QueuedProposal", "ProposalQueueRefs", "EpochKeyPairs", "OwnLeafNodes"] {
                assert!(
                    rows.iter().any(|(key, _)| key.starts_with(label.as_bytes())),
                    "no {label} row to check"
                );
            }

            let groups = [short, long, other.as_slice()];
            for (key, column) in &rows {
                let claimed: Vec<&[u8]> =
                    groups.iter().copied().filter(|id| key_belongs_to_group(key, id)).collect();
                let shown = String::from_utf8_lossy(key);
                match column {
                    None => assert!(
                        claimed.is_empty() && is_global_key(key),
                        "a global row claimed by a group, or a group row with no column: {shown}"
                    ),
                    Some(id) => assert_eq!(claimed, [id.as_slice()], "{shown}"),
                }
            }
        });
    }

    /// One client: its own engine on its own ephemeral database, and its
    /// signing identity.
    pub(super) struct Party {
        pub(super) engine: MlsEngine,
        pub(super) name: &'static str,
        pub(super) signer: Vec<u8>,
        pub(super) public_key: Vec<u8>,
    }

    impl Party {
        pub(super) async fn new(name: &'static str) -> Self {
            let engine = MlsEngine::create(":memory:".to_string(), vec![0x5a; 32])
                .await
                .expect("engine opens");
            let keys = MlsSignatureKeyPair::generate(SUITE).expect("signature key pair");
            let signer = serialize_signer(SUITE, keys.private_key(), keys.public_key())
                .expect("serialized signer");
            Self { engine, name, signer, public_key: keys.public_key() }
        }

        pub(super) async fn create_group(
            &self,
            group_id: Option<&[u8]>,
        ) -> Result<Vec<u8>, String> {
            self.engine
                .create_group(
                    MlsGroupConfig::default_config(SUITE),
                    self.signer.clone(),
                    self.name.as_bytes().to_vec(),
                    self.public_key.clone(),
                    group_id.map(<[u8]>::to_vec),
                    None,
                )
                .await
                .map(|created| created.group_id)
        }

        async fn create_group_with_builder(&self, group_id: &[u8]) -> Result<Vec<u8>, String> {
            self.engine
                .create_group_with_builder(
                    MlsGroupConfig::default_config(SUITE),
                    self.signer.clone(),
                    self.name.as_bytes().to_vec(),
                    self.public_key.clone(),
                    Some(group_id.to_vec()),
                    None,
                    None,
                    None,
                    None,
                    None,
                )
                .await
                .map(|created| created.group_id)
        }

        pub(super) async fn key_package(&self) -> Vec<u8> {
            self.engine
                .create_key_package(
                    SUITE,
                    self.signer.clone(),
                    self.name.as_bytes().to_vec(),
                    self.public_key.clone(),
                    None,
                )
                .await
                .expect("key package")
                .key_package_bytes
        }

        /// Adds `invitee` to `group_id` and returns the Welcome.
        pub(super) async fn invite(&self, group_id: &[u8], invitee: &Party) -> Vec<u8> {
            let key_package = invitee.key_package().await;
            self.engine
                .add_members(group_id.to_vec(), self.signer.clone(), vec![key_package])
                .await
                .expect("member is added")
                .welcome
        }

        pub(super) async fn join(&self, welcome: &[u8]) -> Result<Vec<u8>, String> {
            self.engine
                .join_group_from_welcome(
                    MlsGroupConfig::default_config(SUITE),
                    welcome.to_vec(),
                    None,
                )
                .await
                .map(|joined| joined.group_id)
        }

        async fn join_with_options(&self, welcome: &[u8]) -> Result<Vec<u8>, String> {
            self.engine
                .join_group_from_welcome_with_options(
                    MlsGroupConfig::default_config(SUITE),
                    welcome.to_vec(),
                    None,
                    false,
                )
                .await
                .map(|joined| joined.group_id)
        }

        /// The members of `group_id` as this client's engine has it stored.
        async fn members(&self, group_id: &[u8]) -> Vec<String> {
            self.engine
                .group_members(group_id.to_vec())
                .await
                .expect("group loads")
                .into_iter()
                .map(|member| {
                    let credential = Credential::tls_deserialize_exact_bytes(&member.credential)
                        .expect("credential decodes");
                    let basic = BasicCredential::try_from(credential).expect("basic credential");
                    String::from_utf8_lossy(basic.identity()).into_owned()
                })
                .collect()
        }

        async fn epoch(&self, group_id: &[u8]) -> Result<u64, String> {
            self.engine.group_epoch(group_id.to_vec()).await
        }

        /// Joins the group of `group_info` by an external commit, through
        /// the first API or the second.
        async fn join_externally(
            &self,
            v2: bool,
            group_info: &[u8],
            tree: &[u8],
            replace: Option<bool>,
        ) -> Result<ExternalJoinResult, String> {
            let config = MlsGroupConfig::default_config(SUITE);
            let identity = self.name.as_bytes().to_vec();
            if v2 {
                self.engine
                    .join_group_external_commit_v2(
                        config,
                        group_info.to_vec(),
                        Some(tree.to_vec()),
                        self.signer.clone(),
                        identity,
                        self.public_key.clone(),
                        None,
                        false,
                        None,
                        replace,
                        None,
                    )
                    .await
            } else {
                self.engine
                    .join_group_external_commit(
                        config,
                        group_info.to_vec(),
                        Some(tree.to_vec()),
                        self.signer.clone(),
                        identity,
                        self.public_key.clone(),
                        None,
                        replace,
                        None,
                    )
                    .await
            }
        }

        async fn pending_proposals(&self, group_id: &[u8]) -> usize {
            self.engine
                .group_pending_proposals(group_id.to_vec())
                .await
                .expect("group loads")
                .len()
        }
    }

    /// The key of `group_id`'s entry under `label`, as this provider writes a
    /// plain group key: the label, the ID as serde_json writes it, `rest`,
    /// and the storage version.
    fn group_key(label: &[u8], group_id: &[u8], rest: &[u8]) -> Vec<u8> {
        let id = serde_json::to_vec(&GroupId::from_slice(group_id)).expect("group ID");
        [label, &id, rest, &openmls_traits::storage::CURRENT_VERSION.to_be_bytes()].concat()
    }

    /// Stores `rows` as the engine stores `group_id`'s: on the host, filed
    /// under that group's column.
    async fn store_rows(party: &Party, group_id: &[u8], rows: Vec<(Vec<u8>, Vec<u8>)>) {
        party
            .engine
            .db()
            .expect("engine is open")
            .save_updates(
                crate::encrypted_db::StorageUpdates { upserts: rows, deletes: Vec::new() },
                Some(group_id),
            )
            .await
            .expect("rows are stored");
    }

    /// Stores rows of `group_id` that OpenMLS's own `delete` does not know
    /// of, shaped as a group's leftovers are: the epoch key pairs of an epoch
    /// long gone, and a queued proposal no queue refers to. Returns their
    /// keys.
    async fn plant_leftovers(party: &Party, group_id: &[u8]) -> Vec<Vec<u8>> {
        let id = GroupId::from_slice(group_id);
        let in_pair = serde_json::to_vec(&serde_json::to_value(&id).expect("group ID"))
            .expect("group ID");
        let version = openmls_traits::storage::CURRENT_VERSION.to_be_bytes();
        let mut queued = b"QueuedProposal[".to_vec();
        queued.extend(&in_pair);
        queued.extend(b",\"leftover\"]");
        queued.extend(version);
        let keys = vec![group_key(b"EpochKeyPairs", group_id, b"[7,3]"), queued];
        store_rows(party, group_id, keys.iter().map(|key| (key.clone(), b"leftover".to_vec())).collect())
            .await;
        keys
    }

    /// Every key `party` stores, whatever group it is filed under: on the
    /// host the whole table, read past the group column; on the Web every
    /// row, which is what any load reads there.
    async fn all_keys(party: &Party) -> Vec<Vec<u8>> {
        let db = party.engine.db().expect("engine is open");
        #[cfg(not(target_arch = "wasm32"))]
        let rows: Vec<Vec<u8>> = db.rows_with_group_column().into_iter().map(|(key, _)| key).collect();
        #[cfg(target_arch = "wasm32")]
        let rows: Vec<Vec<u8>> = db
            .load_for_group(b"")
            .await
            .expect("rows load")
            .into_iter()
            .map(|(key, _)| key)
            .collect();
        rows
    }

    /// How many epoch key pair entries `party` stores for `group_id`, told
    /// apart by their keys, as the Web build tells them apart.
    async fn epoch_key_pair_rows(party: &Party, group_id: &[u8]) -> usize {
        all_keys(party)
            .await
            .iter()
            .filter(|key| {
                key.starts_with(b"EpochKeyPairs")
                    && crate::snapshot_storage::key_belongs_to_group(key, group_id)
            })
            .count()
    }

    /// How many private keys of proposed leaves `party` stores: global rows,
    /// which nothing ties to a group.
    async fn update_key_rows(party: &Party) -> usize {
        all_keys(party).await.iter().filter(|key| key.starts_with(b"EncryptionKeyPair")).count()
    }

    /// The refusal a stored group ID has to produce.
    fn assert_refused(result: Result<Vec<u8>, String>, operation: &str) {
        match result {
            Ok(_) => panic!("{operation} went through over the stored group"),
            Err(error) => assert!(
                error.contains("already exists") && error.contains("deleteGroup"),
                "{operation} failed, but not with the refusal: {error}"
            ),
        }
    }

    /// RFC 9420 §12.4.3.1: a joiner must "verify that the group_id is unique
    /// among the groups that the client is currently participating in", and
    /// OpenMLS checks it against storage. Anyone who can hand Bob a Welcome —
    /// a delivery service, anyone holding one of his key packages — could
    /// otherwise put a group of their own under the ID of one he is in.
    async fn welcome_into_a_stored_group_id() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let mallory = Party::new("mallory").await;
        let group_id: &[u8] = b"team-chat";

        alice.create_group(Some(group_id)).await.expect("alice's group");
        let welcome = alice.invite(group_id, &bob).await;
        bob.join(&welcome).await.expect("bob joins alice's group");

        mallory.create_group(Some(group_id)).await.expect("mallory's group under the same ID");
        let impostor = mallory.invite(group_id, &bob).await;

        let joined = bob.join(&impostor).await;
        if joined.is_ok() {
            panic!(
                "joinGroupFromWelcome replaced the stored group; its members are now {:?}",
                bob.members(group_id).await
            );
        }
        assert_refused(joined, "joinGroupFromWelcome");
        assert_refused(bob.join_with_options(&impostor).await, "joinGroupFromWelcomeWithOptions");
        assert_eq!(bob.members(group_id).await, ["alice", "bob"]);

        // The refusals wrote nothing — the key package the Welcome is
        // addressed to included — so once Bob gives up his copy of the
        // group, the same Welcome goes through.
        bob.engine.delete_group(group_id.to_vec()).await.expect("group is deleted");
        bob.join(&impostor).await.expect("the Welcome is accepted once the ID is free");
        assert_eq!(bob.members(group_id).await, ["mallory", "bob"]);
    }

    /// The creating side of the same check: OpenMLS refuses to build a group
    /// under an ID it already stores.
    async fn creating_under_a_stored_id() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let group_id: &[u8] = b"team-chat";

        alice.create_group(Some(group_id)).await.expect("first group");
        alice.invite(group_id, &bob).await;

        let created = alice.create_group(Some(group_id)).await;
        if created.is_ok() {
            panic!(
                "createGroup replaced the stored group; its members are now {:?}",
                alice.members(group_id).await
            );
        }
        assert_refused(created, "createGroup");
        assert_refused(alice.create_group_with_builder(group_id).await, "createGroupWithBuilder");
        assert_eq!(alice.members(group_id).await, ["alice", "bob"]);
        assert_eq!(alice.epoch(group_id).await, Ok(1));

        alice.engine.delete_group(group_id.to_vec()).await.expect("group is deleted");
        alice.create_group(Some(group_id)).await.expect("the ID is free again");
        assert_eq!(alice.members(group_id).await, ["alice"]);
    }

    /// `deleteGroup` removes one group. What OpenMLS leaves behind for the
    /// purge is found by the group's ID, and every other group keeps all of
    /// its rows — including a group whose ID merely starts with the deleted
    /// one's, and the other way round.
    async fn deleting_leaves_the_other_groups() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let carol = Party::new("carol").await;
        let short: &[u8] = b"group";
        let long: &[u8] = b"group-2";

        alice.create_group(Some(short)).await.expect("short ID");
        alice.create_group(Some(long)).await.expect("long ID");
        let other = alice.create_group(None).await.expect("random ID");

        // More than a fresh group's rows: a second epoch and member, and a
        // stored proposal, whose key is the group ID *and* the proposal ref.
        alice.invite(long, &bob).await;
        let key_package = carol.key_package().await;
        alice
            .engine
            .propose_add(long.to_vec(), alice.signer.clone(), key_package)
            .await
            .expect("proposal is stored");
        // And rows OpenMLS's own delete does not know of, for the group that
        // is deleted and for the one whose ID extends it: only the purge
        // removes the first, and it has to keep the second.
        plant_leftovers(&alice, short).await;
        let long_leftovers = plant_leftovers(&alice, long).await;

        alice.engine.delete_group(short.to_vec()).await.expect("short ID is deleted");
        let keys = all_keys(&alice).await;
        assert!(
            !keys.iter().any(|key| crate::snapshot_storage::key_belongs_to_group(key, short)),
            "a row of the deleted group was left"
        );
        for key in &long_leftovers {
            assert!(keys.contains(key), "a row of the group whose ID extends it went");
        }
        assert!(alice.epoch(short).await.is_err(), "the deleted group is gone");
        assert_eq!(alice.epoch(long).await, Ok(1), "a group whose ID extends the deleted one's");
        assert_eq!(alice.members(long).await, ["alice", "bob"]);
        let pending = alice
            .engine
            .group_pending_proposals(long.to_vec())
            .await
            .expect("proposals load");
        assert_eq!(pending.len(), 1, "the stored proposal survives");
        assert_eq!(alice.epoch(&other).await, Ok(0), "an unrelated group");

        alice.create_group(Some(short)).await.expect("short ID again");
        alice.engine.delete_group(long.to_vec()).await.expect("long ID is deleted");
        assert!(alice.epoch(long).await.is_err(), "the deleted group is gone");
        assert_eq!(alice.members(short).await, ["alice"], "a group whose ID the deleted one's extends");
        assert_eq!(alice.epoch(&other).await, Ok(0), "an unrelated group");
    }

    /// An external join is how a client rejoins a group whose state it lost
    /// track of, and OpenMLS does not check its group ID against storage. So
    /// a group stored under that ID is refused, with nothing written, unless
    /// the caller asks for it to be replaced, and then it is replaced whole.
    /// On the global scope alone the join kept the old group's queued
    /// proposal and epoch key pairs under the new group's ID, and the
    /// rejoined client's next commit carried a proposal the group had already
    /// applied ("Duplicate signature key in proposals and group").
    async fn external_join_into_a_stored_group_id() {
        for v2 in [false, true] {
            let alice = Party::new("alice").await;
            let bob = Party::new("bob").await;
            let carol = Party::new("carol").await;
            let group = alice.create_group(None).await.expect("alice's group");
            let welcome = alice.invite(&group, &bob).await;
            alice.engine.merge_pending_commit(group.clone()).await.expect("alice merges");
            bob.join(&welcome).await.expect("bob joins");

            // Bob stores a proposal and misses the commit that applies it.
            let proposal = alice
                .engine
                .propose_add(group.clone(), alice.signer.clone(), carol.key_package().await)
                .await
                .expect("alice proposes carol")
                .proposal_message;
            bob.engine
                .process_message(group.clone(), proposal)
                .await
                .expect("bob stores the proposal");
            alice
                .engine
                .commit_to_pending_proposals(group.clone(), alice.signer.clone())
                .await
                .expect("alice commits it");
            alice.engine.merge_pending_commit(group.clone()).await.expect("alice merges");
            let group_info = alice
                .engine
                .export_group_info(group.clone(), alice.signer.clone())
                .await
                .expect("group info");
            let tree = alice.engine.export_ratchet_tree(group.clone()).await.expect("tree");

            for replace in [None, Some(false)] {
                match bob.join_externally(v2, &group_info, &tree, replace).await {
                    Ok(_) => panic!("v2={v2}: the join replaced the stored group untold"),
                    Err(error) => assert!(
                        error.contains("already exists")
                            && error.contains("replaceStoredGroup")
                            && error.contains(&hex(&group)),
                        "v2={v2}: refused, but not with the refusal: {error}"
                    ),
                }
            }
            // A replacing join that fails keeps the stored group too: here on
            // a GroupInfo whose signature, its last byte, no longer verifies,
            // after the group ID has been read from it.
            let mut forged = group_info.clone();
            *forged.last_mut().expect("group info") ^= 0x01;
            match bob.join_externally(v2, &forged, &tree, Some(true)).await {
                Ok(_) => panic!("v2={v2}: a join on a forged GroupInfo"),
                Err(error) => assert!(
                    !error.contains("deserialize"),
                    "v2={v2}: failed before the stored group was read: {error}"
                ),
            }
            assert_eq!(bob.epoch(&group).await, Ok(1), "v2={v2}: nothing was written");
            assert_eq!(bob.members(&group).await, ["alice", "bob"]);
            assert_eq!(bob.pending_proposals(&group).await, 1);

            let joined = bob
                .join_externally(v2, &group_info, &tree, Some(true))
                .await
                .expect("bob rejoins, replacing what he stored");
            assert_eq!(joined.group_id, group);
            if !v2 {
                bob.engine.merge_pending_commit(group.clone()).await.expect("bob merges");
            }
            alice
                .engine
                .process_message(group.clone(), joined.commit)
                .await
                .expect("alice takes bob's commit");
            assert_eq!(alice.epoch(&group).await, bob.epoch(&group).await, "v2={v2}");
            assert_eq!(bob.pending_proposals(&group).await, 0, "v2={v2}: the old proposal went");
            assert_eq!(
                epoch_key_pair_rows(&bob, &group).await,
                1,
                "v2={v2}: only the new epoch's key pairs are left"
            );
            bob.engine
                .self_update(group.clone(), bob.signer.clone())
                .await
                .expect("bob commits again");

            // Entries under the ID that no group loads from are no stored
            // group: a join goes ahead without being told, and they go.
            let dave = Party::new("dave").await;
            let planted = plant_leftovers(&dave, &group).await;
            assert!(dave.epoch(&group).await.is_err(), "v2={v2}: no group loads");
            let group_info = alice
                .engine
                .export_group_info(group.clone(), alice.signer.clone())
                .await
                .expect("group info");
            let tree = alice.engine.export_ratchet_tree(group.clone()).await.expect("tree");
            dave.join_externally(v2, &group_info, &tree, None)
                .await
                .expect("dave joins, untold");
            let keys = all_keys(&dave).await;
            for key in &planted {
                assert!(!keys.contains(key), "v2={v2}: a leftover stayed");
            }
        }
    }

    /// A stored group that no longer loads cannot be checked, so an external
    /// join refuses it untold, saying so and naming `replaceStoredGroup`, and
    /// told, replaces it without loading it.
    async fn external_join_into_a_group_that_does_not_load() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let group = alice.create_group(None).await.expect("alice's group");
        let welcome = alice.invite(&group, &bob).await;
        alice.engine.merge_pending_commit(group.clone()).await.expect("alice merges");
        bob.join(&welcome).await.expect("bob joins");

        // Bob's copy of the group context no longer reads.
        let context = group_key(b"GroupContext", &group, b"");
        assert!(all_keys(&bob).await.contains(&context), "the group context's key");
        store_rows(&bob, &group, vec![(context, b"not a group context".to_vec())]).await;
        assert!(bob.epoch(&group).await.is_err(), "the group no longer loads");

        let group_info = alice
            .engine
            .export_group_info(group.clone(), alice.signer.clone())
            .await
            .expect("group info");
        let tree = alice.engine.export_ratchet_tree(group.clone()).await.expect("tree");
        match bob.join_externally(false, &group_info, &tree, None).await {
            Ok(_) => panic!("the join replaced a group it could not check"),
            Err(error) => assert!(
                error.contains("does not load")
                    && error.contains("replaceStoredGroup")
                    && error.contains(&hex(&group)),
                "refused, but not for that reason: {error}"
            ),
        }
        let joined = bob
            .join_externally(false, &group_info, &tree, Some(true))
            .await
            .expect("bob replaces it");
        bob.engine.merge_pending_commit(group.clone()).await.expect("bob merges");
        alice
            .engine
            .process_message(group.clone(), joined.commit)
            .await
            .expect("alice takes bob's commit");
        assert_eq!(bob.epoch(&group).await, alice.epoch(&group).await, "the group loads again");
    }

    /// An update proposal stores the private key of the leaf it proposes, and
    /// it must not outlive the proposal, whichever way that ends. Up to
    /// openmls 0.9 only a commit that took the proposal up deleted the key;
    /// every other ending here left it in the database for good, where no
    /// `deleteGroup` could reach it.
    async fn update_keys_go_with_their_proposal() {
        for ending in [
            "taken up by a commit",
            "left out of a commit",
            "cleared",
            "withdrawn",
            "the group is deleted",
            "the group is replaced",
            "the member is removed",
        ] {
            let alice = Party::new("alice").await;
            let bob = Party::new("bob").await;
            let group = alice.create_group(None).await.expect("alice's group");
            bob.join(&alice.invite(&group, &bob).await).await.expect("bob joins");
            assert_eq!(update_key_rows(&bob).await, 0, "{ending}: nothing proposed yet");

            let update = bob
                .engine
                .propose_self_update(group.clone(), bob.signer.clone(), None, None)
                .await
                .expect("bob proposes");
            assert_eq!(update_key_rows(&bob).await, 1, "{ending}: a pending update needs its key");

            let commit = match ending {
                "taken up by a commit" => {
                    alice
                        .engine
                        .process_message(group.clone(), update.proposal_message)
                        .await
                        .expect("alice stores the proposal");
                    let committed = alice
                        .engine
                        .commit_to_pending_proposals(group.clone(), alice.signer.clone())
                        .await;
                    Some(committed.expect("alice commits it").commit)
                }
                "left out of a commit" => {
                    let committed =
                        alice.engine.self_update(group.clone(), alice.signer.clone()).await;
                    Some(committed.expect("alice commits").commit)
                }
                "the member is removed" => {
                    let committed = alice
                        .engine
                        .remove_members(group.clone(), alice.signer.clone(), vec![1])
                        .await;
                    Some(committed.expect("alice removes bob").commit)
                }
                "cleared" => {
                    bob.engine.clear_pending_proposals(group.clone()).await.expect("bob clears it");
                    None
                }
                "withdrawn" => {
                    bob.engine
                        .remove_pending_proposal(group.clone(), update.proposal_ref)
                        .await
                        .expect("bob withdraws it");
                    None
                }
                "the group is deleted" => {
                    bob.engine.delete_group(group.clone()).await.expect("bob deletes the group");
                    None
                }
                "the group is replaced" => {
                    let group_info = alice
                        .engine
                        .export_group_info(group.clone(), alice.signer.clone())
                        .await
                        .expect("group info");
                    let tree =
                        alice.engine.export_ratchet_tree(group.clone()).await.expect("tree");
                    bob.join_externally(false, &group_info, &tree, Some(true))
                        .await
                        .expect("bob rejoins");
                    None
                }
                other => unreachable!("{other}"),
            };
            if let Some(commit) = commit {
                bob.engine
                    .process_message(group.clone(), commit)
                    .await
                    .expect("bob applies alice's commit");
            }
            assert_eq!(update_key_rows(&bob).await, 0, "{ending}: the key was left");
            if ending == "the member is removed" {
                assert_eq!(
                    epoch_key_pair_rows(&bob, &group).await,
                    0,
                    "a removed member has no use for the last epoch's keys"
                );
            }
        }
    }

    /// Deleting is the way out of a group whose state no longer reads, so it
    /// must not need that state. The key of its pending update goes as well,
    /// which only the group's own entries lead to.
    async fn a_broken_group_can_be_deleted() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let group: &[u8] = b"group";
        let long: &[u8] = b"group-2";
        alice.create_group(Some(group)).await.expect("alice's group");
        bob.join(&alice.invite(group, &bob).await).await.expect("bob joins");
        bob.create_group(Some(long)).await.expect("bob's own group");
        bob.engine
            .propose_self_update(group.to_vec(), bob.signer.clone(), None, None)
            .await
            .expect("bob proposes");
        assert_eq!(update_key_rows(&bob).await, 1, "a pending update needs its key");

        let context = group_key(b"GroupContext", group, b"");
        store_rows(&bob, group, vec![(context, b"not a group context".to_vec())]).await;
        assert!(bob.epoch(group).await.is_err(), "the group no longer loads");

        bob.engine.delete_group(group.to_vec()).await.expect("it is deleted all the same");
        assert!(
            !all_keys(&bob)
                .await
                .iter()
                .any(|key| crate::snapshot_storage::key_belongs_to_group(key, group)),
            "a row of the deleted group was left"
        );
        assert_eq!(update_key_rows(&bob).await, 0, "the key of its update was left");
        assert_eq!(bob.engine.group_ids().await, Ok(vec![long.to_vec()]));
        assert_eq!(bob.epoch(long).await, Ok(0), "the other group");

        // Nothing is left to delete, and the ID is free again.
        let again = bob.engine.delete_group(group.to_vec()).await;
        assert_eq!(again, Err("No group found in storage".to_string()));
        bob.create_group(Some(group)).await.expect("the ID is free");
    }

    /// The keys of a group's update proposals are found through its own leaf
    /// nodes, which are one entry. One of them that does not read must not keep
    /// the others' keys in the database, and an entry that does not read at all
    /// must not keep the group.
    async fn an_unreadable_own_leaf() {
        for (damage, left) in [("one leaf", 0), ("the entry", 1)] {
            let bob = Party::new("bob").await;
            let group: &[u8] = b"group";
            bob.create_group(Some(group)).await.expect("bob's group");
            bob.engine
                .propose_self_update(group.to_vec(), bob.signer.clone(), None, None)
                .await
                .expect("bob proposes");
            assert_eq!(update_key_rows(&bob).await, 1, "a pending update needs its key");

            let key = group_key(b"OwnLeafNodes", group, b"");
            let rows = bob.engine.db().expect("open").load_for_group(group).await.expect("rows");
            let (_, stored) = rows.into_iter().find(|(k, _)| *k == key).expect("own leaf nodes");
            let value = if damage == "one leaf" {
                let mut leaves: Vec<Vec<u8>> = serde_json::from_slice(&stored).expect("a list");
                assert_eq!(leaves.len(), 1);
                leaves.insert(0, b"not a leaf node".to_vec());
                serde_json::to_vec(&leaves).expect("a list as JSON")
            } else {
                b"not a list".to_vec()
            };
            store_rows(&bob, group, vec![(key, value)]).await;
            assert!(bob.epoch(group).await.is_err(), "{damage}: the group no longer loads");

            bob.engine.delete_group(group.to_vec()).await.expect("it is deleted all the same");
            assert_eq!(bob.engine.group_ids().await, Ok(vec![]), "{damage}");
            assert_eq!(update_key_rows(&bob).await, left, "{damage}: keys left");
        }
    }

    /// One group's entries under another's ID, as whoever can write to the
    /// browser's database could leave them: each value is authenticated there,
    /// and its place is not.
    async fn entries_under_another_group_id() {
        let alice = Party::new("alice").await;
        let (one, two): (&[u8], &[u8]) = (b"one", b"two");
        alice.create_group(Some(one)).await.expect("one");
        alice.create_group(Some(two)).await.expect("two");
        alice.invite(one, &Party::new("bob").await).await;
        alice.engine.merge_pending_commit(one.to_vec()).await.expect("merge");

        let as_json = |id: &[u8]| serde_json::to_vec(id).expect("bytes as JSON");
        let (from, to) = (as_json(one), as_json(two));
        let rows = alice.engine.db().expect("open").load_for_group(one).await.expect("rows");
        let moved: Vec<(Vec<u8>, Vec<u8>)> = rows
            .into_iter()
            .filter(|(key, _)| crate::snapshot_storage::key_belongs_to_group(key, one))
            .map(|(key, value)| {
                let at = key.windows(from.len()).position(|part| part == from).expect("the ID");
                ([&key[..at], &to, &key[at + from.len()..]].concat(), value)
            })
            .collect();
        assert!(moved.len() > 5, "a group is more than a few rows");
        store_rows(&alice, two, moved).await;

        for error in [
            alice.epoch(two).await.map(drop).expect_err("groupEpoch"),
            alice
                .engine
                .create_message(two.to_vec(), alice.signer.clone(), b"for two".to_vec(), None)
                .await
                .map(drop)
                .expect_err("createMessage"),
        ] {
            assert!(error.contains(&hex(one)), "refused, but not for that reason: {error}");
        }
        assert_eq!(alice.epoch(one).await, Ok(1), "the group itself");
        alice.engine.delete_group(two.to_vec()).await.expect("it can be deleted");
        assert_eq!(alice.engine.group_ids().await, Ok(vec![one.to_vec()]));
        assert_eq!(alice.members(one).await, ["alice", "bob"], "the group itself");
    }

    /// `keyPackageRef` names the entry `deleteKeyPackage` deletes, for an
    /// expired key package too, and what that returns says whether one was there.
    async fn key_package_references() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let stored = || async {
            all_keys(&bob).await.iter().filter(|key| key.starts_with(b"KeyPackage")).count()
        };
        let options = KeyPackageOptions {
            lifetime_seconds: Some(0),
            last_resort: false,
            capabilities: None,
            leaf_node_extensions: None,
            key_package_extensions: None,
        };
        let expired = bob
            .engine
            .create_key_package_with_options(
                SUITE,
                bob.signer.clone(),
                b"bob".to_vec(),
                bob.public_key.clone(),
                options,
                None,
            )
            .await
            .expect("key package")
            .key_package_bytes;
        assert!(key_package_lifetime(expired.clone()).is_err(), "it has expired");
        let kept = bob.key_package().await;
        assert_eq!(stored().await, 2);

        let reference = key_package_ref(expired.clone()).expect("reference");
        assert_eq!(bob.engine.delete_key_package(reference.clone()).await, Ok(true));
        assert_eq!(stored().await, 1);
        assert_eq!(bob.engine.delete_key_package(reference).await, Ok(false), "already gone");
        assert_eq!(stored().await, 1);

        // The other one still joins, and that uses it up.
        let group = alice.create_group(None).await.expect("alice's group");
        let welcome = alice
            .engine
            .add_members(group, alice.signer.clone(), vec![kept.clone()])
            .await
            .expect("bob is added")
            .welcome;
        bob.join(&welcome).await.expect("bob joins");
        let reference = key_package_ref(kept).expect("reference");
        assert_eq!(bob.engine.delete_key_package(reference).await, Ok(false), "used");

        // One cut short is a panic of tls_codec's in a debug build; the Dart
        // tests, which run on a release build, have that case.
        assert!(key_package_ref([&expired[..], b"\0"].concat()).is_err(), "something behind it");
        assert!(key_package_ref(vec![]).is_err(), "empty");
    }

    /// One that 4.2.0 or earlier made on a suite with another code point since is
    /// stored under the hash of the bytes it had, and names its suite by the
    /// former number.
    async fn key_packages_with_a_former_code_point() {
        type Suite = fn() -> MlsCiphersuite;
        let suites: [(Suite, u16, u16); 8] = [
            (|| MlsCiphersuite::Mls128Mlkem768x25519Aes128gcmSha256Ed25519, 0x0010, 0x004F),
            (|| MlsCiphersuite::Mls128Mlkem768x25519Aes256gcmSha384Ed25519, 0x0011, 0x004E),
            (|| MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384Ed25519, 0x0015, 0xF042),
            (|| MlsCiphersuite::Mls128Mlkem768Aes256gcmSha384P256, 0x0016, 0x0050),
            (|| MlsCiphersuite::Mls192Mlkem1024Aes256gcmSha384P384, 0x0017, 0x0042),
            (|| MlsCiphersuite::Mls128Mlkem768x25519Chacha20poly1305Sha384Mldsa44, 0x0020, 0x0052),
            (|| MlsCiphersuite::Mls192Mlkem768Aes256gcmSha384Mldsa65, 0x0021, 0x0051),
            (|| MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha384Mldsa87, 0x0022, 0x0907),
        ];
        let alice = Party::new("alice").await;
        for (suite, now, before) in suites {
            let keys = MlsSignatureKeyPair::generate(suite()).expect("keys");
            let signer =
                serialize_signer(suite(), keys.private_key(), keys.public_key()).expect("signer");
            let bytes = alice
                .engine
                .create_key_package(suite(), signer, b"alice".to_vec(), keys.public_key(), None)
                .await
                .expect("key package")
                .key_package_bytes;
            // The version, then the suite.
            assert_eq!(bytes[..4], [&[0, 1], &now.to_be_bytes()[..]].concat());
            let mut former = bytes.clone();
            former[2..4].copy_from_slice(&before.to_be_bytes());

            let reference = key_package_ref(former.clone()).expect("reference");
            let hashed = make_key_package_ref(
                &former,
                ciphersuite_to_native(&suite()),
                &crate::hybrid_crypto::HybridCrypto::new(),
            )
            .expect("hashed");
            assert_eq!(reference, hashed.tls_serialize_detached().expect("encodes"), "{before:#06x}");
            assert_ne!(reference, key_package_ref(bytes).expect("reference"));

            former[2..4].copy_from_slice(&[0x00, 0x43]);
            assert!(key_package_ref(former).is_err(), "no suite ever had that one");
        }
    }

    /// A signer for another signature algorithm than the group's was taken: a
    /// group was made that nobody could join, or a commit nobody accepted.
    async fn signer_for_another_algorithm() {
        let alice = Party::new("alice").await;
        let p256 = || MlsCiphersuite::Mls128DhkemP256Aes128gcmSha256P256;
        let config = || MlsGroupConfig::default_config(p256());
        let host = Party::new("host").await;
        let keys = MlsSignatureKeyPair::generate(p256()).expect("keys");
        let signer =
            serialize_signer(p256(), keys.private_key(), keys.public_key()).expect("signer");
        let group = host
            .engine
            .create_group(
                config(),
                signer.clone(),
                b"host".to_vec(),
                keys.public_key(),
                None,
                None,
            )
            .await
            .expect("the right algorithm")
            .group_id;
        let info = host.engine.export_group_info(group, signer).await.expect("GroupInfo");

        let (own, key) = (|| alice.signer.clone(), || alice.public_key.clone());
        let name = || b"alice".to_vec();
        let refused = [
            alice
                .engine
                .create_group(config(), own(), name(), key(), None, None)
                .await
                .map(drop),
            alice
                .engine
                .create_group_with_builder(
                    config(),
                    own(),
                    name(),
                    key(),
                    None,
                    None,
                    None,
                    None,
                    None,
                    None,
                )
                .await
                .map(drop),
            alice
                .engine
                .join_group_external_commit(
                    config(),
                    info.clone(),
                    None,
                    own(),
                    name(),
                    key(),
                    None,
                    None,
                    None,
                )
                .await
                .map(drop),
            alice
                .engine
                .join_group_external_commit_v2(
                    config(),
                    info,
                    None,
                    own(),
                    name(),
                    key(),
                    None,
                    false,
                    None,
                    None,
                    None,
                )
                .await
                .map(drop),
        ];
        for result in refused {
            let error = result.expect_err("an Ed25519 signer in a P-256 group");
            assert!(error.contains("ED25519") && error.contains("ECDSA_SECP256R1"), "{error}");
        }
        assert_eq!(alice.engine.group_ids().await, Ok(vec![]), "nothing was stored");
    }

    /// Two leaves with one signature key make a group nobody can join. OpenMLS
    /// refuses that in a commit of the member's own, and not in a proposal.
    async fn update_to_another_members_signature_key() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let next = Party::new("bob's next keys").await;
        let group = alice.create_group(None).await.expect("group");
        let welcome = alice.invite(&group, &bob).await;
        bob.join(&welcome).await.expect("bob joins");
        let propose = |signer: &Party| {
            bob.engine.propose_self_update_with_new_signer(
                group.clone(),
                bob.signer.clone(),
                signer.signer.clone(),
                b"bob".to_vec(),
                signer.public_key.clone(),
                None,
                None,
                None,
            )
        };
        let error = propose(&alice).await.map(drop).expect_err("alice's own key");
        assert!(error.contains("Another member has this signature key"), "{error}");
        assert_eq!(bob.engine.group_has_pending_proposals(group.clone()).await, Ok(false));
        propose(&next).await.expect("a key nobody has");
        propose(&bob).await.expect("or the one bob has, for a new credential");
    }

    /// Every call that creates or joins a group or changes the signer stored a
    /// copy of it up to 2.6.1. Nothing read one, so nothing is stored now, and a
    /// signer changed on the way signs all the same.
    async fn signers_are_not_stored() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        let carol = Party::new("carol").await;
        let dave = Party::new("dave").await;
        let group: &[u8] = b"group";

        alice.create_group(Some(group)).await.expect("createGroup");
        carol.create_group_with_builder(b"other").await.expect("createGroupWithBuilder");
        let welcome = alice.invite(group, &bob).await;
        alice.engine.merge_pending_commit(group.to_vec()).await.expect("alice merges");
        bob.join(&welcome).await.expect("joinGroupFromWelcome");
        let welcome = alice.invite(group, &dave).await;
        alice.engine.merge_pending_commit(group.to_vec()).await.expect("alice merges");
        dave.join_with_options(&welcome).await.expect("joinGroupFromWelcomeWithOptions");

        for v2 in [false, true] {
            let info = alice.engine.export_group_info(group.to_vec(), alice.signer.clone()).await;
            let tree = alice.engine.export_ratchet_tree(group.to_vec()).await.expect("tree");
            let joined = carol
                .join_externally(v2, &info.expect("group info"), &tree, Some(true))
                .await
                .expect("carol joins by an external commit");
            alice
                .engine
                .process_message(group.to_vec(), joined.commit)
                .await
                .expect("alice takes the commit");
        }

        let changed = |name: &str| {
            let keys = MlsSignatureKeyPair::generate(SUITE).expect("signature key pair");
            let signer = serialize_signer(SUITE, keys.private_key(), keys.public_key())
                .expect("serialized signer");
            (signer, name.as_bytes().to_vec(), keys.public_key())
        };
        let (signer, identity, public_key) = changed("alice-2");
        alice
            .engine
            .self_update_with_new_signer(
                group.to_vec(),
                alice.signer.clone(),
                signer.clone(),
                identity,
                public_key,
                None,
            )
            .await
            .expect("selfUpdateWithNewSigner");
        alice.engine.self_update(group.to_vec(), signer.clone()).await.expect("the new one signs");
        let (next, identity, public_key) = changed("alice-3");
        alice
            .engine
            .propose_self_update_with_new_signer(
                group.to_vec(),
                signer,
                next,
                identity,
                public_key,
                None,
                None,
                None,
            )
            .await
            .expect("proposeSelfUpdateWithNewSigner");

        for party in [&alice, &bob, &carol, &dave] {
            let keys = all_keys(party).await;
            assert!(!keys.is_empty(), "{} stored a group", party.name);
            assert!(
                !keys.iter().any(|key| key.starts_with(b"SignatureKeyPair")),
                "a signer of {}'s is stored",
                party.name
            );
        }
    }

    /// A group from before openmls 0.10 renumbered its suite: no other member
    /// can take what this one makes in it, so every such call says so. Reading
    /// goes on, and so does deleting.
    ///
    /// The group here is a new one. Its stored leaves then get the suite's
    /// former number, which is what tells an old group apart.
    async fn group_on_a_former_code_point() {
        let alice = Party::new("alice").await;
        let engine = &alice.engine;
        let group = engine
            .create_group(
                MlsGroupConfig::default_config(
                    MlsCiphersuite::Mls128Mlkem768x25519Aes128gcmSha256Ed25519,
                ),
                alice.signer.clone(),
                b"alice".to_vec(),
                alice.public_key.clone(),
                None,
                None,
            )
            .await
            .expect("group is created")
            .group_id;
        let (id, signer) = (|| group.clone(), || alice.signer.clone());
        engine
            .create_message(id(), signer(), b"hello".to_vec(), None)
            .await
            .expect("a member of a new group sends");

        let tree_key = group_key(b"Tree", &group, b"");
        let rows = engine.db().expect("engine is open").load_for_group(&group).await;
        let (_, tree) = rows
            .expect("rows load")
            .into_iter()
            .find(|(key, _)| *key == tree_key)
            .expect("the group's tree is stored");
        let tree = String::from_utf8(tree).expect("the tree is JSON");
        let former = tree.replace("\"ciphersuites\":[16]", "\"ciphersuites\":[79]");
        assert_ne!(former, tree, "the leaf lists 0x0010");
        store_rows(&alice, &group, vec![(tree_key, former.into_bytes())]).await;

        let flexible = FlexibleCommitOptions {
            add_key_packages: vec![],
            remove_indices: vec![],
            force_self_update: true,
            consume_pending_proposals: true,
            group_context_extensions: None,
            aad: None,
            create_group_info: false,
            use_ratchet_tree_extension: false,
            keep_pending: false,
            group_info_extensions: None,
        };
        let message = engine.create_message(id(), signer(), b"hello".to_vec(), None).await;
        for (call, result) in [
            ("createMessage", message.map(drop)),
            ("selfUpdate", engine.self_update(id(), signer()).await.map(drop)),
            ("flexibleCommit", engine.flexible_commit(id(), signer(), flexible).await.map(drop)),
            (
                "proposeSelfUpdate",
                engine.propose_self_update(id(), signer(), None, None).await.map(drop),
            ),
            ("leaveGroup", engine.leave_group(id(), signer()).await.map(drop)),
            ("exportGroupInfo", engine.export_group_info(id(), signer()).await.map(drop)),
        ] {
            let error = result.expect_err(call);
            assert!(error.contains("deleteGroup"), "{call} failed for another reason: {error}");
        }

        assert_eq!(engine.group_epoch(id()).await, Ok(0), "nothing moved the group");
        assert_eq!(engine.group_members(id()).await.expect("members read").len(), 1);
        engine.delete_group(id()).await.expect("the group is deleted");
        assert_eq!(engine.group_ids().await, Ok(vec![]));
    }

    /// `groupIds` lists what the engine stores, no more and no less, and
    /// agrees with the check `createGroup` and `joinGroupFromWelcome` make:
    /// every ID it lists loads and is refused as already in use, a group
    /// stays listed while inactive, and an ID drops out exactly when
    /// `deleteGroup` frees it.
    async fn group_ids_lists_the_stored_groups() {
        let alice = Party::new("alice").await;
        let bob = Party::new("bob").await;
        assert_eq!(alice.engine.group_ids().await, Ok(vec![]), "a fresh engine");

        let short: &[u8] = b"group";
        let long: &[u8] = b"group-2";
        alice.create_group(Some(short)).await.expect("short ID");
        alice.create_group(Some(long)).await.expect("long ID");
        let other = alice.create_group(None).await.expect("random ID");
        // Stored as well, and not a group.
        alice.key_package().await;

        let mut stored = vec![short.to_vec(), long.to_vec(), other.clone()];
        stored.sort();
        assert_eq!(alice.engine.group_ids().await, Ok(stored.clone()));
        for id in &stored {
            assert!(alice.epoch(id).await.is_ok(), "a listed group loads");
            assert_refused(alice.create_group(Some(id)).await, "createGroup");
        }

        // The joiner lists a group it joined from a Welcome, and keeps it
        // listed once it has been removed — inactive, until deleted.
        let welcome = alice.invite(long, &bob).await;
        bob.join(&welcome).await.expect("bob joins");
        assert_eq!(bob.engine.group_ids().await, Ok(vec![long.to_vec()]));
        let removal = alice
            .engine
            .remove_members(long.to_vec(), alice.signer.clone(), vec![1])
            .await
            .expect("bob is removed")
            .commit;
        bob.engine
            .process_message(long.to_vec(), removal)
            .await
            .expect("bob processes his removal");
        assert_eq!(bob.engine.group_is_active(long.to_vec()).await, Ok(false));
        assert_eq!(bob.engine.group_ids().await, Ok(vec![long.to_vec()]), "an inactive group");
        let again = alice.invite(long, &bob).await;
        assert_refused(bob.join(&again).await, "joinGroupFromWelcome");

        bob.engine.delete_group(long.to_vec()).await.expect("bob deletes it");
        assert_eq!(bob.engine.group_ids().await, Ok(vec![]), "a deleted group");
        bob.join(&again).await.expect("the ID is free again");
        assert_eq!(bob.engine.group_ids().await, Ok(vec![long.to_vec()]));

        alice.engine.delete_group(short.to_vec()).await.expect("alice deletes one");
        stored.retain(|id| id != short);
        assert_eq!(alice.engine.group_ids().await, Ok(stored), "only the deleted one drops out");
    }
}

/// What the leaves this crate builds advertise, read back from the leaf
/// itself: from this client's tree, from the key package's bytes, and from the
/// update another member receives.
#[cfg(all(test, not(target_arch = "wasm32")))]
mod leaf_capabilities_tests {
    use super::group_scope_tests::{Party, SUITE};
    use super::*;
    use futures::executor::block_on;

    /// An extension and a proposal type of an application's own.
    const APP_EXTENSION: u16 = 0xff01;
    const APP_PROPOSAL: u16 = 0xff02;

    /// Every list empty: each stands for what the leaf uses itself.
    fn nothing_given() -> MlsCapabilities {
        MlsCapabilities {
            versions: vec![],
            ciphersuites: vec![],
            extensions: vec![],
            proposals: vec![],
            credentials: vec![],
        }
    }

    /// The five lists in one value, so that an assertion shows them all. Their
    /// order means nothing, so each is sorted.
    #[derive(Debug, PartialEq)]
    struct Lists {
        versions: Vec<u16>,
        ciphersuites: Vec<u16>,
        extensions: Vec<u16>,
        proposals: Vec<u16>,
        credentials: Vec<u16>,
    }

    impl From<MlsCapabilities> for Lists {
        fn from(caps: MlsCapabilities) -> Self {
            let sorted = |mut list: Vec<u16>| {
                list.sort_unstable();
                list
            };
            Self {
                versions: sorted(caps.versions),
                ciphersuites: sorted(caps.ciphersuites),
                extensions: sorted(caps.extensions),
                proposals: sorted(caps.proposals),
                credentials: sorted(caps.credentials),
            }
        }
    }

    /// The least a leaf on [`SUITE`] with a basic credential can advertise.
    fn least() -> Lists {
        Lists {
            versions: vec![1],
            ciphersuites: vec![0x0001],
            extensions: vec![],
            proposals: vec![],
            credentials: vec![1],
        }
    }

    fn extension(extension_type: u16) -> MlsExtension {
        MlsExtension { extension_type, data: b"data".to_vec() }
    }

    fn options() -> KeyPackageOptions {
        KeyPackageOptions {
            lifetime_seconds: None,
            last_resort: false,
            capabilities: None,
            leaf_node_extensions: None,
            key_package_extensions: None,
        }
    }

    /// Builds a key package and reads its leaf's lists from the bytes, after
    /// the validation any peer runs on them.
    fn key_package_lists(party: &Party, options: KeyPackageOptions) -> Result<Lists, String> {
        let bytes = block_on(party.engine.create_key_package_with_options(
            SUITE,
            party.signer.clone(),
            party.name.as_bytes().to_vec(),
            party.public_key.clone(),
            options,
            None,
        ))?
        .key_package_bytes;
        Ok(lists_in(&bytes))
    }

    fn lists_in(key_package: &[u8]) -> Lists {
        let key_package = KeyPackageIn::tls_deserialize_exact_bytes(key_package)
            .expect("key package decodes")
            .validate(&crate::hybrid_crypto::HybridCrypto::new(), ProtocolVersion::Mls10)
            .expect("a peer accepts the key package");
        leaf_node_info(key_package.leaf_node(), false).expect("leaf reads").capabilities.into()
    }

    fn create_group(
        party: &Party,
        group_context_extensions: Option<Vec<MlsExtension>>,
        leaf_node_extensions: Option<Vec<MlsExtension>>,
        capabilities: Option<MlsCapabilities>,
    ) -> Result<Vec<u8>, String> {
        block_on(party.engine.create_group_with_builder(
            MlsGroupConfig::default_config(SUITE),
            party.signer.clone(),
            party.name.as_bytes().to_vec(),
            party.public_key.clone(),
            None,
            None,
            group_context_extensions,
            leaf_node_extensions,
            capabilities,
            None,
        ))
        .map(|created| created.group_id)
    }

    fn own_lists(party: &Party, group_id: &[u8]) -> Lists {
        block_on(party.engine.group_own_leaf_node(group_id.to_vec()))
            .expect("own leaf reads")
            .capabilities
            .into()
    }

    /// Up to openmls 0.9 the default was a fixed list: every ciphersuite, Basic
    /// credentials, no extension. A leaf with an extension or an X.509
    /// credential did not list what it used, and nobody could add it.
    #[test]
    fn by_default_a_leaf_advertises_what_it_uses_and_no_more() {
        let alice = block_on(Party::new("alice"));

        assert_eq!(lists_in(&block_on(alice.key_package())), least());
        assert_eq!(
            key_package_lists(
                &alice,
                KeyPackageOptions { capabilities: Some(nothing_given()), ..options() }
            ),
            Ok(least()),
            "empty lists are the same as none given"
        );

        let group = block_on(alice.create_group(None)).expect("group is created");
        assert_eq!(own_lists(&alice, &group), least());
        let group = create_group(&alice, None, None, Some(nothing_given())).expect("group");
        assert_eq!(own_lists(&alice, &group), least());

        // Extensions count wherever the caller puts them.
        assert_eq!(
            key_package_lists(
                &alice,
                KeyPackageOptions {
                    leaf_node_extensions: Some(vec![extension(APP_EXTENSION)]),
                    key_package_extensions: Some(vec![extension(APP_EXTENSION + 0x10)]),
                    ..options()
                }
            ),
            Ok(Lists { extensions: vec![APP_EXTENSION, APP_EXTENSION + 0x10], ..least() })
        );
        let group = create_group(&alice, None, Some(vec![extension(APP_EXTENSION)]), None)
            .expect("group is created");
        assert_eq!(own_lists(&alice, &group), Lists { extensions: vec![APP_EXTENSION], ..least() });
    }

    /// A credential of the other type, with bytes standing in for a chain.
    fn x509(name: &str) -> Vec<u8> {
        crate::api::credential::MlsCredential::x509(vec![name.as_bytes().to_vec()])
            .and_then(|credential| credential.serialize())
            .expect("X.509 credential")
    }

    /// `joiner` joins `host`'s group by an external commit, through the first
    /// API or the second. Returns the commit.
    fn join_externally(
        v2: bool,
        host: &Party,
        group: &[u8],
        joiner: &Party,
        credential: Option<Vec<u8>>,
        capabilities: Option<MlsCapabilities>,
    ) -> Result<Vec<u8>, String> {
        let config = MlsGroupConfig::default_config(SUITE);
        let info =
            block_on(host.engine.export_group_info(group.to_vec(), host.signer.clone()))?;
        let tree = Some(block_on(host.engine.export_ratchet_tree(group.to_vec()))?);
        let (signer, public_key) = (joiner.signer.clone(), joiner.public_key.clone());
        let identity = joiner.name.as_bytes().to_vec();
        let joined = if v2 {
            block_on(joiner.engine.join_group_external_commit_v2(
                config,
                info,
                tree,
                signer,
                identity,
                public_key,
                None,
                false,
                credential,
                None,
                capabilities,
            ))
        } else {
            block_on(joiner.engine.join_group_external_commit(
                config,
                info,
                tree,
                signer,
                identity,
                public_key,
                credential,
                None,
                capabilities,
            ))
        };
        joined.map(|joined| joined.commit)
    }

    /// A joiner's leaf has to list what the group asks of every member. By
    /// default it lists what it uses itself, so in a group that asks for more
    /// the joiner has to say what else it supports.
    #[test]
    fn an_external_joiner_can_list_what_the_group_asks_for() {
        let both = || MlsCapabilities { credentials: vec![1, 2], ..nothing_given() };
        let required = || MlsCapabilities {
            extensions: vec![APP_EXTENSION],
            proposals: vec![APP_PROPOSAL],
            ..nothing_given()
        };
        let asks_for_more = Extension::RequiredCapabilities(RequiredCapabilitiesExtension::new(
            &[ExtensionType::Unknown(APP_EXTENSION)],
            &[ProposalType::Custom(APP_PROPOSAL)],
            &[],
        ));

        for v2 in [false, true] {
            // Members with both types of credentials.
            let alice = block_on(Party::new("alice"));
            let bob = block_on(Party::new("bob"));
            let mixed = create_group(&alice, None, None, Some(both())).expect("group");
            let key_package = block_on(bob.engine.create_key_package_with_options(
                SUITE,
                bob.signer.clone(),
                vec![],
                bob.public_key.clone(),
                KeyPackageOptions { capabilities: Some(both()), ..options() },
                Some(x509("bob")),
            ))
            .expect("key package")
            .key_package_bytes;
            block_on(alice.engine.add_members(
                mixed.clone(),
                alice.signer.clone(),
                vec![key_package],
            ))
            .expect("bob is added");
            block_on(alice.engine.merge_pending_commit(mixed.clone())).expect("merge");
            // And a group whose context names what its members need.
            let extensions = Some(vec![
                extension_to_mls(&asks_for_more).expect("RequiredCapabilities"),
                extension(APP_EXTENSION),
            ]);
            let strict =
                create_group(&alice, extensions, None, Some(required())).expect("group");
            // Where everybody uses X.509, so does the joiner, and its empty list
            // of credentials stands for that.
            let chains = block_on(alice.engine.create_group_with_builder(
                MlsGroupConfig::default_config(SUITE),
                alice.signer.clone(),
                vec![],
                alice.public_key.clone(),
                None,
                None,
                Some(vec![extension(APP_EXTENSION)]),
                None,
                Some(required()),
                Some(x509("alice")),
            ))
            .expect("group")
            .group_id;

            // The group, what the joiner lists, its credential and that one's type.
            type Case<'a> = (&'a [u8], &'a dyn Fn() -> MlsCapabilities, Option<Vec<u8>>, u16);
            let cases: [Case; 4] = [
                (&mixed, &both, None, 1),
                (&mixed, &both, Some(x509("carol")), 2),
                (&strict, &required, None, 1),
                (&chains, &required, Some(x509("carol")), 2),
            ];
            for (group, listed, credential, own_type) in cases {
                let carol = block_on(Party::new("carol"));
                let join = |capabilities| {
                    join_externally(v2, &alice, group, &carol, credential.clone(), capabilities)
                };
                // Refused before anything is stored, so each try is a first one.
                let error = join(None).expect_err("a leaf that lists only what it uses");
                assert!(!error.contains("Error creating external commit"), "no reason: {error}");
                join(Some(nothing_given())).expect_err("empty lists stand for the same");
                let elsewhere = MlsCapabilities { ciphersuites: vec![0x0003], ..listed() };
                join(Some(elsewhere)).expect_err("a list without the group's own suite");

                let commit = join(Some(listed())).expect("a leaf that lists what is asked");
                block_on(alice.engine.process_message(group.to_vec(), commit))
                    .expect("a member takes the commit");
                let MlsCapabilities { extensions, proposals, credentials, .. } = listed();
                let credentials =
                    if credentials.is_empty() { vec![own_type] } else { credentials };
                assert_eq!(
                    own_lists(&carol, group),
                    Lists { extensions, proposals, credentials, ..least() }
                );
            }

            // The other way round it is up to the members: a joiner cannot bring
            // a type that one of them does not list.
            let basic = block_on(alice.create_group(None)).expect("group");
            let dave = block_on(Party::new("dave"));
            join_externally(v2, &alice, &basic, &dave, Some(x509("dave")), Some(both()))
                .expect_err("alice's leaf lists Basic alone");
            join_externally(v2, &alice, &basic, &dave, None, None).expect("a Basic one joins");
        }
    }

    /// A member changes to a credential of another type once every leaf lists
    /// it, its own included. Until then the call fails and the group stays.
    #[test]
    fn a_new_credential_type_has_to_be_listed_first() {
        let alice = block_on(Party::new("alice"));
        let next = block_on(Party::new("alice's next keys"));
        let change = |group: &[u8]| {
            block_on(alice.engine.self_update_with_new_signer(
                group.to_vec(),
                alice.signer.clone(),
                next.signer.clone(),
                vec![],
                next.public_key.clone(),
                Some(x509("alice")),
            ))
        };

        let group = block_on(alice.create_group(None)).expect("group");
        assert!(change(&group).is_err(), "nobody lists X.509");
        assert_eq!(block_on(alice.engine.group_epoch(group.clone())), Ok(0));
        block_on(alice.engine.self_update(group, alice.signer.clone())).expect("it goes on");

        let both = MlsCapabilities { credentials: vec![1, 2], ..nothing_given() };
        let group = create_group(&alice, None, None, Some(both)).expect("group");
        change(&group).expect("listed from the start");
        block_on(alice.engine.self_update(group, next.signer.clone())).expect("it goes on");
    }

    /// The credential type counts too: a group of X.509 members works with no
    /// capabilities named anywhere.
    #[test]
    fn a_group_of_x509_members_needs_no_capabilities() {
        let alice = block_on(Party::new("alice"));
        let bob = block_on(Party::new("bob"));

        let group = block_on(alice.engine.create_group_with_builder(
            MlsGroupConfig::default_config(SUITE),
            alice.signer.clone(),
            vec![],
            alice.public_key.clone(),
            None,
            None,
            None,
            None,
            None,
            Some(x509("alice")),
        ))
        .expect("group is created")
        .group_id;
        let key_package = block_on(bob.engine.create_key_package_with_options(
            SUITE,
            bob.signer.clone(),
            vec![],
            bob.public_key.clone(),
            options(),
            Some(x509("bob")),
        ))
        .expect("key package")
        .key_package_bytes;
        let welcome = block_on(alice.engine.add_members(
            group.clone(),
            alice.signer.clone(),
            vec![key_package],
        ))
        .expect("alice adds bob")
        .welcome;
        block_on(bob.join(&welcome)).expect("bob joins");

        for party in [&alice, &bob] {
            assert_eq!(own_lists(party, &group), Lists { credentials: vec![2], ..least() });
        }
    }

    /// Filling one list must leave the others to stand for what the leaf uses.
    /// Handed to OpenMLS as they are, the empty ones say "nothing", and every
    /// call that gives one list alone fails.
    #[test]
    fn each_empty_list_is_filled_on_its_own() {
        let alice = block_on(Party::new("alice"));
        let given = || MlsCapabilities { proposals: vec![APP_PROPOSAL], ..nothing_given() };
        let expected = |extensions: Vec<u16>| Lists {
            extensions,
            proposals: vec![APP_PROPOSAL],
            ..least()
        };

        let group = create_group(&alice, None, Some(vec![extension(APP_EXTENSION)]), Some(given()))
            .expect("group is created");
        assert_eq!(own_lists(&alice, &group), expected(vec![APP_EXTENSION]));

        // A key package's own extensions count as well, and one type on both
        // the leaf and the key package is listed once.
        assert_eq!(
            key_package_lists(
                &alice,
                KeyPackageOptions {
                    capabilities: Some(given()),
                    leaf_node_extensions: Some(vec![extension(APP_EXTENSION)]),
                    key_package_extensions: Some(vec![
                        extension(APP_EXTENSION),
                        extension(APP_EXTENSION + 0x10),
                    ]),
                    ..options()
                }
            ),
            Ok(expected(vec![APP_EXTENSION, APP_EXTENSION + 0x10]))
        );
    }

    /// The last_resort extension is OpenMLS's doing, not something the caller
    /// attached, so its type joins a list the caller gave too.
    #[test]
    fn a_last_resort_key_package_lists_the_extension_that_marks_it() {
        let alice = block_on(Party::new("alice"));
        let last_resort: u16 = ExtensionType::LastResort.into();
        for (capabilities, extensions) in [
            (None, vec![last_resort]),
            (Some(nothing_given()), vec![last_resort]),
            (
                Some(MlsCapabilities { extensions: vec![APP_EXTENSION], ..nothing_given() }),
                vec![last_resort, APP_EXTENSION],
            ),
            (
                Some(MlsCapabilities { extensions: vec![last_resort], ..nothing_given() }),
                vec![last_resort],
            ),
        ] {
            assert_eq!(
                key_package_lists(
                    &alice,
                    KeyPackageOptions { last_resort: true, capabilities, ..options() }
                ),
                Ok(Lists { extensions, ..least() })
            );
        }
    }

    /// A list that leaves out what the leaf uses is a leaf every other member
    /// refuses. It has to fail here, before it is sent.
    #[test]
    fn a_given_list_that_misses_what_the_leaf_uses_is_refused() {
        let alice = block_on(Party::new("alice"));
        for (missing, capabilities) in [
            ("ciphersuite", MlsCapabilities { ciphersuites: vec![0x0003], ..nothing_given() }),
            ("credential type", MlsCapabilities { credentials: vec![2], ..nothing_given() }),
            (
                "leaf extension",
                MlsCapabilities { extensions: vec![APP_EXTENSION + 1], ..nothing_given() },
            ),
        ] {
            let leaf_extensions = || Some(vec![extension(APP_EXTENSION)]);
            let copy = |caps: &MlsCapabilities| MlsCapabilities {
                versions: caps.versions.clone(),
                ciphersuites: caps.ciphersuites.clone(),
                extensions: caps.extensions.clone(),
                proposals: caps.proposals.clone(),
                credentials: caps.credentials.clone(),
            };
            let group = create_group(&alice, None, leaf_extensions(), Some(copy(&capabilities)));
            assert!(group.is_err(), "a group without the {missing}");
            let key_package = key_package_lists(
                &alice,
                KeyPackageOptions {
                    capabilities: Some(capabilities),
                    leaf_node_extensions: leaf_extensions(),
                    ..options()
                },
            );
            assert!(key_package.is_err(), "a key package without the {missing}");
        }
        // So do the extensions of the key package around the leaf. OpenMLS makes
        // that one, and whoever adds it refuses it.
        for last_resort in [false, true] {
            let error = key_package_lists(
                &alice,
                KeyPackageOptions {
                    last_resort,
                    capabilities: Some(MlsCapabilities {
                        extensions: vec![APP_EXTENSION + 1],
                        ..nothing_given()
                    }),
                    key_package_extensions: Some(vec![extension(APP_EXTENSION)]),
                    ..options()
                },
            )
            .expect_err("a key package without the type of its own extension");
            assert!(error.contains(&format!("0x{APP_EXTENSION:04x}")), "{error}");
        }
        assert_eq!(block_on(alice.engine.group_ids()), Ok(vec![]), "nothing was stored");
    }

    /// MLS_256_DHKEMP521_AES256GCM_SHA512_P521: OpenMLS knows it, and this
    /// build does not run it.
    const NOT_RUN: u16 = 0x0005;

    fn listing_one_not_run() -> MlsCapabilities {
        MlsCapabilities { ciphersuites: vec![0x0001, NOT_RUN], ..nothing_given() }
    }

    /// Each call that takes capabilities refuses such a list, naming the suite
    /// and where to find the ones it may hold.
    #[test]
    fn a_given_list_may_name_only_suites_this_build_runs() {
        let alice = block_on(Party::new("alice"));
        let assert_refused = |what: &str, error: Option<String>| {
            let error = error.unwrap_or_else(|| panic!("{what}: 0x{NOT_RUN:04x} was accepted"));
            assert!(
                error.contains("0x0005") && error.contains("supportedCiphersuites()"),
                "{what}: refused, but not for the suite: {error}"
            );
        };

        for last_resort in [false, true] {
            let built = key_package_lists(
                &alice,
                KeyPackageOptions {
                    last_resort,
                    capabilities: Some(listing_one_not_run()),
                    ..options()
                },
            );
            assert_refused("a key package", built.err());
        }
        assert_refused(
            "a group",
            create_group(&alice, None, None, Some(listing_one_not_run())).err(),
        );

        let group = create_group(&alice, None, None, None).expect("group is created");
        let update = block_on(alice.engine.propose_self_update(
            group.clone(),
            alice.signer.clone(),
            Some(listing_one_not_run()),
            None,
        ));
        assert_refused("an update", update.err());

        let next = block_on(Party::new("alice"));
        let update = block_on(alice.engine.propose_self_update_with_new_signer(
            group,
            alice.signer.clone(),
            next.signer.clone(),
            b"alice".to_vec(),
            next.public_key.clone(),
            None,
            Some(listing_one_not_run()),
            None,
        ));
        assert_refused("an update with a new signer", update.err());
    }

    /// A leaf made before that check keeps its list: its group loads, sends and
    /// updates, and the suite stays listed until an update brings another list.
    #[test]
    fn a_leaf_that_already_lists_such_a_suite_keeps_working() {
        let alice = block_on(Party::new("alice"));

        // Through OpenMLS itself, past the check.
        let session = block_on(alice.engine.load_global()).expect("global state");
        let signer = signer_from_bytes(alice.signer.clone()).expect("signer");
        signer.store(session.storage()).expect("signer is stored");
        let credential =
            build_credential_with_key(b"alice", &alice.public_key, None).expect("credential");
        let suite = ciphersuite_to_native(&SUITE);
        let not_run = Ciphersuite::try_from(NOT_RUN).expect("OpenMLS knows it");
        let group = MlsGroup::builder()
            .ciphersuite(suite)
            .with_capabilities(Capabilities::new(
                None,
                Some(&[suite, not_run]),
                None,
                None,
                Some(&[CredentialType::Basic]),
            ))
            .build(&session, &signer, credential)
            .expect("group is built")
            .group_id()
            .as_slice()
            .to_vec();
        block_on(alice.engine.commit(session, Some(&group))).expect("group is stored");
        assert_eq!(own_lists(&alice, &group).ciphersuites, [0x0001, NOT_RUN]);

        block_on(alice.engine.create_message(
            group.clone(),
            alice.signer.clone(),
            b"hello".to_vec(),
            None,
        ))
        .expect("sends");
        block_on(alice.engine.self_update(group.clone(), alice.signer.clone())).expect("updates");
        assert_eq!(own_lists(&alice, &group).ciphersuites, [0x0001, NOT_RUN], "kept");
        block_on(alice.engine.propose_self_update(
            group,
            alice.signer.clone(),
            Some(nothing_given()),
            None,
        ))
        .expect("an update that names another list");
    }

    /// An extension of the group itself is not something the creator's leaf
    /// carries, so no default covers it: OpenMLS refuses the group at once,
    /// where 0.9 let it be made and then refused every commit of its creator.
    #[test]
    fn a_group_context_extension_has_to_be_among_the_creators_own() {
        let alice = block_on(Party::new("alice"));
        let extensions = || Some(vec![extension(APP_EXTENSION)]);

        assert!(create_group(&alice, extensions(), None, None).is_err());
        assert!(create_group(&alice, extensions(), None, Some(nothing_given())).is_err());

        let listed = MlsCapabilities { extensions: vec![APP_EXTENSION], ..nothing_given() };
        let group = create_group(&alice, extensions(), None, Some(listed)).expect("group");
        block_on(alice.engine.self_update(group, alice.signer.clone())).expect("commits");
    }

    /// Given lists, an update fills the empty ones with what its new leaf uses,
    /// the extensions it takes over from the old leaf included. Given none, it
    /// keeps the old leaf's lists.
    #[test]
    fn an_update_fills_empty_lists_with_what_its_new_leaf_uses() {
        let alice = block_on(Party::new("alice"));
        let bob = block_on(Party::new("bob"));
        let group = create_group(&alice, None, Some(vec![extension(APP_EXTENSION)]), None)
            .expect("group is created");
        block_on(bob.join(&block_on(alice.invite(&group, &bob)))).expect("bob joins");

        let received = |capabilities: Option<MlsCapabilities>| -> Lists {
            let proposal = block_on(alice.engine.propose_self_update(
                group.clone(),
                alice.signer.clone(),
                capabilities,
                None,
            ))
            .expect("update is proposed")
            .proposal_message;
            block_on(bob.engine.inspect_message(group.clone(), proposal))
                .expect("bob accepts the proposal")
                .proposal_info
                .expect("proposal is described")
                .leaf
                .expect("an update brings a leaf")
                .capabilities
                .into()
        };

        let kept = Lists { extensions: vec![APP_EXTENSION], ..least() };
        assert_eq!(received(None), kept);
        assert_eq!(
            received(Some(MlsCapabilities { proposals: vec![APP_PROPOSAL], ..nothing_given() })),
            Lists { proposals: vec![APP_PROPOSAL], ..kept }
        );

        // A list the old leaf had and the update does not name is not kept.
        let wide = create_group(
            &alice,
            None,
            None,
            Some(MlsCapabilities { ciphersuites: vec![0x0001, 0x0003], ..nothing_given() }),
        )
        .expect("group is created");
        assert_eq!(own_lists(&alice, &wide).ciphersuites, [0x0001, 0x0003]);
        block_on(alice.engine.self_update(wide.clone(), alice.signer.clone())).expect("commits");
        assert_eq!(own_lists(&alice, &wide).ciphersuites, [0x0001, 0x0003]);
        block_on(bob.join(&block_on(alice.invite(&wide, &bob)))).expect("bob joins");
        let update = block_on(alice.engine.propose_self_update(
            wide.clone(),
            alice.signer.clone(),
            Some(nothing_given()),
            None,
        ))
        .expect("update is proposed")
        .proposal_message;
        block_on(bob.engine.process_message(wide.clone(), update)).expect("bob accepts it");
        let commit =
            block_on(bob.engine.commit_to_pending_proposals(wide.clone(), bob.signer.clone()))
                .expect("bob commits")
                .commit;
        block_on(alice.engine.process_message(wide.clone(), commit)).expect("alice applies it");
        assert_eq!(own_lists(&alice, &wide), least());
    }
}

/// External pre-shared keys: what the members need the key for, and what
/// happens to one that does not have it.
#[cfg(all(test, not(target_arch = "wasm32")))]
mod external_psk_tests {
    use super::group_scope_tests::{Party, SUITE};
    use super::*;
    use futures::executor::block_on;
    use openmls::schedule::psk::ResumptionPskUsage;

    const ID: &[u8] = b"psk-1";

    fn store(party: &Party, key: &[u8]) {
        block_on(party.engine.store_external_psk(ID.to_vec(), key.to_vec())).expect("stored");
    }

    fn propose(party: &Party, group: &[u8]) -> Result<Vec<u8>, String> {
        block_on(party.engine.propose_external_psk(
            group.to_vec(),
            party.signer.clone(),
            ID.to_vec(),
        ))
        .map(|proposed| proposed.proposal_message)
    }

    /// Proposals of `party` for the keys `ids` names in its loaded group, made
    /// with OpenMLS itself: the engine makes none like them, a client that is not
    /// built on this package may.
    fn propose_others(
        party: &Party,
        group: &[u8],
        ids: impl Fn(&MlsGroup) -> Vec<PreSharedKeyId>,
    ) -> Vec<Vec<u8>> {
        block_on(async {
            let provider = party.engine.load_for_group(group).await.expect("group loads");
            let mut loaded = load_group(group, &provider).expect("group loads");
            let signer = signer_from_bytes(party.signer.clone()).expect("signer");
            let mut messages = Vec::new();
            for id in ids(&loaded) {
                let (message, _) =
                    loaded.propose_pre_shared_key(&provider, &signer, id).expect("proposed");
                messages.push(message.tls_serialize_detached().expect("message encodes"));
            }
            party.engine.commit(provider, Some(group)).await.expect("saved");
            messages
        })
    }

    /// A commit by `party` that adds `newcomer` and takes no pending proposal up.
    fn commit_without_the_pending(
        party: &Party,
        group: &[u8],
        newcomer: &Party,
        keep_pending: bool,
    ) -> Result<CommitResult, String> {
        let options = FlexibleCommitOptions {
            add_key_packages: vec![block_on(newcomer.key_package())],
            remove_indices: vec![],
            force_self_update: true,
            consume_pending_proposals: false,
            group_context_extensions: None,
            aad: None,
            create_group_info: false,
            use_ratchet_tree_extension: true,
            keep_pending,
            group_info_extensions: None,
        };
        block_on(party.engine.flexible_commit(group.to_vec(), party.signer.clone(), options))
    }

    fn pending(party: &Party, group: &[u8]) -> Vec<MlsPendingProposalInfo> {
        block_on(party.engine.group_pending_proposals(group.to_vec())).expect("group loads")
    }

    fn commit(party: &Party, group: &[u8]) -> Result<CommitResult, String> {
        block_on(party.engine.commit_to_pending_proposals(group.to_vec(), party.signer.clone()))
    }

    fn process(party: &Party, group: &[u8], message: &[u8]) -> Result<(), String> {
        block_on(party.engine.process_message(group.to_vec(), message.to_vec())).map(drop)
    }

    fn epoch(party: &Party, group: &[u8]) -> u64 {
        block_on(party.engine.group_epoch(group.to_vec())).expect("group loads")
    }

    /// A secret both can only make if they are in the same epoch.
    fn shared(party: &Party, group: &[u8]) -> Vec<u8> {
        block_on(party.engine.export_secret(group.to_vec(), "psk test".to_string(), vec![], 32))
            .expect("exported")
    }

    /// Alice's group with each of `others` in it.
    fn group_of(alice: &Party, others: &[&Party]) -> Vec<u8> {
        let group = block_on(alice.create_group(None)).expect("group");
        for (at, other) in others.iter().enumerate() {
            let added = {
                let key_package = block_on(other.key_package());
                block_on(alice.engine.add_members(
                    group.clone(),
                    alice.signer.clone(),
                    vec![key_package],
                ))
                .expect("added")
            };
            block_on(alice.engine.merge_pending_commit(group.clone())).expect("merged");
            for earlier in &others[..at] {
                process(earlier, &group, &added.commit).expect("an earlier member follows");
            }
            block_on(other.join(&added.welcome)).expect("joined");
        }
        group
    }

    /// The members that have the key move on together. One that has another key
    /// under the same ID does not, which is what the key is for.
    #[test]
    fn a_commit_with_the_key_is_for_those_who_have_it() {
        let [alice, bob, carol] = ["alice", "bob", "carol"].map(|name| block_on(Party::new(name)));
        let group = group_of(&alice, &[&bob, &carol]);
        store(&alice, &[7; 32]);
        store(&bob, &[7; 32]);
        store(&carol, &[8; 32]);

        let proposal = propose(&alice, &group).expect("proposed");
        let inspected =
            block_on(bob.engine.inspect_message(group.clone(), proposal.clone())).expect("read");
        let info = inspected.proposal_info.expect("a proposal");
        assert!(matches!(info.proposal_type, MlsProposalType::PreSharedKey));
        assert_eq!(info.external_psk_id.as_deref(), Some(ID));

        process(&bob, &group, &proposal).expect("bob takes the proposal");
        process(&carol, &group, &proposal).expect("so does carol");
        assert_eq!(pending(&bob, &group)[0].external_psk_id.as_deref(), Some(ID));
        let before = epoch(&alice, &group);
        let made = commit(&alice, &group).expect("alice commits it").commit;
        process(&bob, &group, &made).expect("bob follows");
        assert_eq!((epoch(&alice, &group), epoch(&bob, &group)), (before + 1, before + 1));
        assert_eq!(shared(&alice, &group), shared(&bob, &group));

        process(&carol, &group, &made).expect_err("carol's key is another one");
        assert_eq!(epoch(&carol, &group), before);
        // The right key puts that straight: nothing of the attempt was kept.
        store(&carol, &[7; 32]);
        process(&carol, &group, &made).expect("carol follows with the right key");
        assert_eq!(shared(&alice, &group), shared(&carol, &group));
    }

    /// Without the key a member cannot propose it. One that is sent such a
    /// proposal cannot commit or follow until it stores the key.
    #[test]
    fn without_the_key_a_member_waits_for_it() {
        let [alice, bob] = ["alice", "bob"].map(|name| block_on(Party::new(name)));
        let group = group_of(&alice, &[&bob]);
        let error = propose(&alice, &group).expect_err("no key is stored");
        assert!(error.contains("storeExternalPsk"), "{error}");
        let pending = block_on(alice.engine.group_has_pending_proposals(group.clone()));
        assert_eq!(pending, Ok(false), "nothing was queued");

        store(&alice, &[7; 32]);
        let proposal = propose(&alice, &group).expect("proposed");
        process(&bob, &group, &proposal).expect("bob takes the proposal");
        let before = epoch(&bob, &group);
        let own = |party: &Party| {
            block_on(party.engine.self_update(group.clone(), party.signer.clone())).map(drop)
        };
        own(&bob).expect_err("no commit of bob's");
        let made = commit(&alice, &group).expect("alice commits it").commit;
        process(&bob, &group, &made).expect_err("bob cannot follow");
        assert_eq!(epoch(&bob, &group), before);

        store(&bob, &[7; 32]);
        process(&bob, &group, &made).expect("now he can, with the same message");
        assert_eq!(shared(&alice, &group), shared(&bob, &group));
        own(&bob).expect("and commit");
    }

    /// Whoever is added in such a commit needs the key to join, and a try
    /// without it does not use the key package up.
    #[test]
    fn a_welcome_of_such_a_commit_needs_the_key() {
        let [alice, bob] = ["alice", "bob"].map(|name| block_on(Party::new(name)));
        let group = group_of(&alice, &[]);
        store(&alice, &[7; 32]);
        propose(&alice, &group).expect("proposed");
        let key_package = block_on(bob.key_package());
        block_on(alice.engine.propose_add(group.clone(), alice.signer.clone(), key_package))
            .expect("proposed");
        let welcome = commit(&alice, &group).expect("both are committed").welcome;
        let welcome = welcome.expect("a Welcome for bob");
        let inspect = || {
            let config = MlsGroupConfig::default_config(SUITE);
            block_on(bob.engine.inspect_welcome(config, welcome.clone()))
        };

        inspect().map(drop).expect_err("bob has no key");
        block_on(bob.join(&welcome)).expect_err("nor can he join");
        store(&bob, &[7; 32]);
        assert_eq!(inspect().expect("with the key").psk_count, 1);
        block_on(bob.join(&welcome)).expect("the same Welcome, with the key");
        assert_eq!(shared(&alice, &group), shared(&bob, &group));
    }

    /// The nonce is as long as the hash of the group's ciphersuite, or no commit
    /// could take the proposal up.
    #[test]
    fn the_nonce_fits_the_hash_of_every_length() {
        let alice = block_on(Party::new("alice"));
        store(&alice, &[7; 32]);
        for suite in [
            || SUITE,
            || MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha384Mldsa87,
            || MlsCiphersuite::Mls256Mlkem1024Aes256gcmSha512Mldsa87,
        ] {
            let keys = crate::api::keys::MlsSignatureKeyPair::generate(suite()).expect("keys");
            let signer = crate::api::keys::serialize_signer(
                suite(),
                keys.private_key(),
                keys.public_key(),
            )
            .expect("signer");
            let group = block_on(alice.engine.create_group(
                MlsGroupConfig::default_config(suite()),
                signer.clone(),
                b"alice".to_vec(),
                keys.public_key(),
                None,
                None,
            ))
            .expect("group")
            .group_id;
            block_on(alice.engine.propose_external_psk(
                group.clone(),
                signer.clone(),
                ID.to_vec(),
            ))
            .expect("proposed");
            block_on(alice.engine.commit_to_pending_proposals(group, signer)).expect("it fits");
        }
    }

    /// Every other member follows such a commit, whether the one that makes it
    /// has the key or not.
    #[test]
    fn a_commit_that_leaves_the_proposal_out_needs_no_key() {
        for (has_key, keep_pending) in [(false, false), (false, true), (true, false), (true, true)]
        {
            let [alice, bob, carol, dave] =
                ["alice", "bob", "carol", "dave"].map(|name| block_on(Party::new(name)));
            let group = group_of(&alice, &[&bob, &carol]);
            store(&bob, &[7; 32]);
            if has_key {
                store(&alice, &[7; 32]);
            }
            let proposal = propose(&bob, &group).expect("proposed");
            process(&alice, &group, &proposal).expect("alice takes it, and carol never sees it");

            let made = commit_without_the_pending(&alice, &group, &dave, keep_pending)
                .expect("alice commits without it");
            if keep_pending {
                assert_eq!(pending(&alice, &group).len(), 1, "this commit may still lose");
                block_on(alice.engine.merge_pending_commit(group.clone())).expect("merged");
            }
            assert!(pending(&alice, &group).is_empty(), "the new epoch has none");
            process(&bob, &group, &made.commit).expect("bob follows");
            process(&carol, &group, &made.commit).expect("so does carol");
            block_on(dave.join(&made.welcome.expect("a Welcome"))).expect("dave needs no key");
            for other in [&bob, &carol, &dave] {
                assert_eq!(shared(&alice, &group), shared(other, &group), "{}", other.name);
            }
        }
    }

    /// Kept pending, such a commit can lose to one that takes the proposal up, so
    /// the proposal has to stay stored.
    #[test]
    fn a_pending_commit_without_the_proposal_keeps_it_stored() {
        let [alice, bob, dave] = ["alice", "bob", "dave"].map(|name| block_on(Party::new(name)));
        let group = group_of(&alice, &[&bob]);
        store(&alice, &[7; 32]);
        store(&bob, &[7; 32]);
        let proposal = propose(&bob, &group).expect("proposed");
        process(&alice, &group, &proposal).expect("alice takes it");
        commit_without_the_pending(&alice, &group, &dave, true).expect("alice's own commit");

        let bobs = commit(&bob, &group).expect("bob commits his proposal").commit;
        process(&alice, &group, &bobs).expect("alice follows that one instead");
        assert_eq!(shared(&alice, &group), shared(&bob, &group));
    }

    /// What a member of another client can send: a nonce no commit can take up,
    /// and a key this member does not have because MLS derives it. Neither stops
    /// the commit that leaves the pending proposals out.
    #[test]
    fn a_proposal_no_commit_can_take_up_can_be_left_out() {
        for unusable in [
            |_: &MlsGroup| vec![PreSharedKeyId::external(ID.to_vec(), vec![1; 12])],
            |loaded: &MlsGroup| {
                vec![PreSharedKeyId::resumption(
                    ResumptionPskUsage::Branch,
                    loaded.group_id().clone(),
                    loaded.epoch(),
                    vec![1; 32],
                )]
            },
        ] {
            let [alice, bob, dave] =
                ["alice", "bob", "dave"].map(|name| block_on(Party::new(name)));
            let group = group_of(&alice, &[&bob]);
            store(&alice, &[7; 32]);
            for message in propose_others(&bob, &group, unusable) {
                process(&alice, &group, &message).expect("alice takes the proposal");
            }
            commit(&alice, &group).map(drop).expect_err("it cannot be committed");
            block_on(alice.engine.self_update(group.clone(), alice.signer.clone()))
                .map(drop)
                .expect_err("nor anything beside it");

            let made = commit_without_the_pending(&alice, &group, &dave, false).expect("commits");
            process(&bob, &group, &made.commit).expect("bob follows");
            block_on(dave.join(&made.welcome.expect("a Welcome"))).expect("dave joins");
            assert_eq!(shared(&alice, &group), shared(&bob, &group));
            assert_eq!(shared(&alice, &group), shared(&dave, &group));
        }
    }

    /// The calls that commit whatever is pending, each on `party`'s group. Carol
    /// is at leaf 2, and `newcomer` joins where the call adds somebody.
    type Commit = fn(&Party, &[u8], &Party) -> Result<Vec<u8>, String>;
    const COMMITS: [(&str, Commit); 9] = [
        ("commitToPendingProposals", |party, group, _| commit(party, group).map(|made| made.commit)),
        ("selfUpdate", |party, group, _| {
            block_on(party.engine.self_update(group.to_vec(), party.signer.clone()))
                .map(|made| made.commit)
        }),
        ("selfUpdateWithNewSigner", |party, group, newcomer| {
            block_on(party.engine.self_update_with_new_signer(
                group.to_vec(),
                party.signer.clone(),
                newcomer.signer.clone(),
                party.name.as_bytes().to_vec(),
                newcomer.public_key.clone(),
                None,
            ))
            .map(|made| made.commit)
        }),
        ("addMembers", |party, group, newcomer| {
            let added = vec![block_on(newcomer.key_package())];
            block_on(party.engine.add_members(group.to_vec(), party.signer.clone(), added))
                .map(|made| made.commit)
        }),
        ("addMembersWithoutUpdate", |party, group, newcomer| {
            let added = vec![block_on(newcomer.key_package())];
            block_on(party.engine.add_members_without_update(
                group.to_vec(),
                party.signer.clone(),
                added,
            ))
            .map(|made| made.commit)
        }),
        ("removeMembers", |party, group, _| {
            block_on(party.engine.remove_members(group.to_vec(), party.signer.clone(), vec![2]))
                .map(|made| made.commit)
        }),
        ("swapMembers", |party, group, newcomer| {
            let added = vec![block_on(newcomer.key_package())];
            block_on(party.engine.swap_members(
                group.to_vec(),
                party.signer.clone(),
                vec![2],
                added,
            ))
            .map(|made| made.commit)
        }),
        ("updateGroupContextExtensions", |party, group, _| {
            block_on(party.engine.update_group_context_extensions(
                group.to_vec(),
                party.signer.clone(),
                vec![],
            ))
            .map(|made| made.commit)
        }),
        ("flexibleCommit", |party, group, _| {
            let options = FlexibleCommitOptions {
                add_key_packages: vec![],
                remove_indices: vec![],
                force_self_update: false,
                consume_pending_proposals: true,
                group_context_extensions: None,
                aad: None,
                create_group_info: false,
                use_ratchet_tree_extension: false,
                keep_pending: false,
                group_info_extensions: None,
            };
            block_on(party.engine.flexible_commit(group.to_vec(), party.signer.clone(), options))
                .map(|made| made.commit)
        }),
    ];

    /// Its sender can send the same proposal again, and a delivery service can
    /// deliver an unencrypted one again. It is one proposal, under one reference.
    #[test]
    fn a_proposal_that_comes_twice_is_taken_up_once() {
        for (call, make) in COMMITS {
            let [alice, bob, carol, dave] =
                ["alice", "bob", "carol", "dave"].map(|name| block_on(Party::new(name)));
            let group = group_of(&alice, &[&bob, &carol]);
            store(&alice, &[7; 32]);
            store(&bob, &[7; 32]);
            let twice = propose_others(&bob, &group, |_| {
                vec![PreSharedKeyId::external(ID.to_vec(), vec![1; 32]); 2]
            });
            assert_ne!(twice[0], twice[1], "two messages, each encrypted for itself");
            for message in &twice {
                process(&alice, &group, message).expect("alice takes both");
            }
            assert_eq!(pending(&alice, &group).len(), 1, "{call}");
            assert_eq!(pending(&bob, &group).len(), 1, "{call}: at its sender too");

            let made = make(&alice, &group, &dave).expect(call);
            process(&bob, &group, &made)
                .unwrap_or_else(|e| panic!("{call}: bob cannot follow: {e}"));
            assert_eq!(shared(&alice, &group), shared(&bob, &group), "{call}");
        }
    }

    /// A database can hold one twice already, written by an earlier release.
    #[test]
    fn a_proposal_listed_twice_by_an_earlier_release_is_taken_up_once() {
        let [alice, bob] = ["alice", "bob"].map(|name| block_on(Party::new(name)));
        let group = group_of(&alice, &[&bob]);
        store(&alice, &[7; 32]);
        store(&bob, &[7; 32]);
        let list_twice = |party: &Party| {
            block_on(async {
                let provider = party.engine.load_for_group(&group).await.expect("group loads");
                provider.storage().list_proposals_twice(&GroupId::from_slice(&group));
                party.engine.commit(provider, Some(&group)).await.expect("saved");
            })
        };

        // Withdrawn, no copy of it may stay.
        let own = block_on(alice.engine.propose_external_psk(
            group.clone(),
            alice.signer.clone(),
            ID.to_vec(),
        ))
        .expect("proposed");
        list_twice(&alice);
        block_on(alice.engine.remove_pending_proposal(group.clone(), own.proposal_ref))
            .expect("withdrawn");
        assert!(pending(&alice, &group).is_empty());

        let proposal = propose(&bob, &group).expect("proposed");
        process(&alice, &group, &proposal).expect("alice takes it");
        list_twice(&alice);
        assert_eq!(pending(&alice, &group).len(), 1);
        let made = commit(&alice, &group).expect("alice commits it").commit;
        process(&bob, &group, &made).expect("bob follows");
        assert_eq!(shared(&alice, &group), shared(&bob, &group));
    }

    /// The same with a key every member has without storing one: MLS derives it.
    #[test]
    fn a_resumption_key_proposed_twice_is_taken_up_once() {
        let [alice, bob] = ["alice", "bob"].map(|name| block_on(Party::new(name)));
        let group = block_on(alice.create_group(None)).expect("group");
        let welcome = block_on(alice.invite(&group, &bob));
        let mut config = MlsGroupConfig::default_config(SUITE);
        config.number_of_resumption_psks = 1;
        block_on(bob.engine.join_group_from_welcome(config, welcome, None))
            .expect("bob joins, and keeps the key");
        let twice = propose_others(&bob, &group, |loaded| {
            let id = PreSharedKeyId::resumption(
                ResumptionPskUsage::Application,
                loaded.group_id().clone(),
                loaded.epoch(),
                vec![1; 32],
            );
            vec![id; 2]
        });
        for message in &twice {
            process(&alice, &group, message).expect("alice takes both");
        }
        assert_eq!(pending(&alice, &group).len(), 1);
        assert_eq!(pending(&alice, &group)[0].external_psk_id, None, "it is no external key");
        let made = commit(&alice, &group).expect("alice commits it").commit;
        process(&bob, &group, &made).expect("bob follows");
        assert_eq!(shared(&alice, &group), shared(&bob, &group));
    }

    /// One entry for each ID, for all groups of the engine, until it is deleted.
    #[test]
    fn a_key_is_replaced_and_deleted_by_its_id() {
        let alice = block_on(Party::new("alice"));
        let stored = || {
            let rows = block_on(alice.engine.db().expect("open").load_global()).expect("rows");
            rows.iter().filter(|(key, _)| key.starts_with(b"Psk")).count()
        };
        let delete = |id: &[u8]| block_on(alice.engine.delete_external_psk(id.to_vec()));

        let empty = block_on(alice.engine.store_external_psk(ID.to_vec(), vec![]));
        assert_eq!(empty, Err("An external pre-shared key must not be empty".to_string()));
        assert_eq!(delete(ID), Ok(false), "nothing is stored yet");

        store(&alice, &[7; 32]);
        store(&alice, &[8; 32]);
        assert_eq!(stored(), 1, "the second one took the first one's place");
        block_on(alice.engine.store_external_psk(b"psk-2".to_vec(), vec![9; 32])).expect("stored");
        assert_eq!(stored(), 2);

        let group = group_of(&alice, &[]);
        block_on(alice.engine.delete_group(group)).expect("deleted");
        assert_eq!(stored(), 2, "they are no group's");

        assert_eq!(delete(ID), Ok(true));
        assert_eq!(delete(ID), Ok(false));
        assert_eq!(stored(), 1, "the other one stays");
        let group = group_of(&alice, &[]);
        propose(&alice, &group).expect_err("the key is gone");
    }
}

/// A ReInit another member sends must not end the group through a commit made
/// here: this crate has no call that makes the successor.
#[cfg(all(test, not(target_arch = "wasm32")))]
mod reinit_tests {
    use super::group_scope_tests::{Party, SUITE};
    use super::*;
    use futures::executor::block_on;

    /// Alice and Bob in one group, with Bob's ReInit proposal pending with
    /// both.
    fn group_with_pending_reinit() -> (Party, Party, Vec<u8>) {
        let alice = block_on(Party::new("alice"));
        let bob = block_on(Party::new("bob"));
        let group = block_on(alice.create_group(None)).expect("group is created");
        block_on(bob.join(&block_on(alice.invite(&group, &bob)))).expect("bob joins");

        // No call of the engine proposes one, so it is made with OpenMLS
        // itself, on Bob's own state.
        let reinit = block_on(async {
            let provider = bob.engine.load_for_group(&group).await.expect("bob's group loads");
            let mut bobs = load_group(&group, &provider).expect("bob's group loads");
            let successor = ReInitProposal::new(
                GroupId::from_slice(b"successor"),
                ProtocolVersion::Mls10,
                ciphersuite_to_native(&SUITE),
                Extensions::empty(),
            );
            let signer = signer_from_bytes(bob.signer.clone()).expect("bob's signer");
            let (message, _) =
                bobs.propose_reinit(&provider, successor, &signer).expect("ReInit is proposed");
            bob.engine.commit(provider, Some(&group)).await.expect("bob's state is saved");
            message.tls_serialize_detached().expect("message encodes")
        });

        let received = block_on(alice.engine.process_message(group.clone(), reinit))
            .expect("alice accepts the proposal");
        assert!(matches!(received.proposal_type, Some(MlsProposalType::Reinit)));
        (alice, bob, group)
    }

    fn is_active(party: &Party, group: &[u8]) -> bool {
        block_on(party.engine.group_is_active(group.to_vec())).expect("group loads")
    }

    /// Bob applies `commit` and both are still in an open group, one epoch on.
    fn assert_the_group_goes_on(alice: &Party, bob: &Party, group: &[u8], commit: Vec<u8>) {
        block_on(bob.engine.process_message(group.to_vec(), commit)).expect("bob applies it");
        for party in [alice, bob] {
            assert!(is_active(party, group), "{}'s group is closed", party.name);
            assert_eq!(block_on(party.engine.group_epoch(group.to_vec())), Ok(2));
        }
        let message = block_on(alice.engine.create_message(
            group.to_vec(),
            alice.signer.clone(),
            b"still here".to_vec(),
            None,
        ))
        .expect("alice still sends")
        .ciphertext;
        let received = block_on(bob.engine.process_message(group.to_vec(), message))
            .expect("bob still receives");
        assert_eq!(received.application_message.as_deref(), Some(&b"still here"[..]));
    }

    #[test]
    fn a_self_update_leaves_a_pending_reinit_out() {
        let (alice, bob, group) = group_with_pending_reinit();
        let commit = block_on(alice.engine.self_update(group.clone(), alice.signer.clone()))
            .expect("commits")
            .commit;
        assert_the_group_goes_on(&alice, &bob, &group, commit);
    }

    /// Beside another proposal a ReInit would fail the commit instead.
    #[test]
    fn a_commit_to_everything_pending_takes_all_but_the_reinit() {
        let (alice, bob, group) = group_with_pending_reinit();
        let carol = block_on(Party::new("carol"));
        let add = block_on(bob.engine.propose_add(
            group.clone(),
            bob.signer.clone(),
            block_on(carol.key_package()),
        ))
        .expect("add is proposed")
        .proposal_message;
        block_on(alice.engine.process_message(group.clone(), add)).expect("alice accepts the add");

        let committed = block_on(
            alice.engine.commit_to_pending_proposals(group.clone(), alice.signer.clone()),
        )
        .expect("commits");
        block_on(carol.join(&committed.welcome.expect("the add has a Welcome")))
            .expect("carol joins");
        assert_the_group_goes_on(&alice, &bob, &group, committed.commit);
    }

    /// A commit that stays pending may lose to another member's that carries
    /// the ReInit by reference, so here the proposal has to stay stored.
    #[test]
    fn a_pending_commit_keeps_the_reinit_stored_and_another_members_closes_the_group() {
        let (alice, bob, group) = group_with_pending_reinit();
        block_on(alice.engine.flexible_commit(
            group.clone(),
            alice.signer.clone(),
            FlexibleCommitOptions {
                add_key_packages: vec![],
                remove_indices: vec![],
                force_self_update: true,
                consume_pending_proposals: true,
                group_context_extensions: None,
                aad: None,
                create_group_info: false,
                use_ratchet_tree_extension: false,
                keep_pending: true,
                group_info_extensions: None,
            },
        ))
        .expect("commits beside the ReInit");
        block_on(alice.engine.clear_pending_commit(group.clone())).expect("alice's lost");

        // Bob's commit takes the ReInit up. The engine never makes one, so
        // this is OpenMLS's own.
        let commit = block_on(async {
            let provider = bob.engine.load_for_group(&group).await.expect("bob's group loads");
            let mut bobs = load_group(&group, &provider).expect("bob's group loads");
            let signer = signer_from_bytes(bob.signer.clone()).expect("bob's signer");
            let (commit, ..) =
                bobs.commit_to_pending_proposals(&provider, &signer).expect("bob commits");
            commit.tls_serialize_detached().expect("commit encodes")
        });

        assert!(is_active(&alice, &group));
        block_on(alice.engine.process_message(group.clone(), commit))
            .expect("alice still knows the proposal");
        assert!(!is_active(&alice, &group), "RFC 9420 closes the group here");
    }
}
