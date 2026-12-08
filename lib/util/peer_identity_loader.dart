import 'package:prysm/crypto/constants.dart';
import 'package:prysm/crypto/envelope.dart';
import 'package:prysm/crypto/identity.dart';
import 'package:prysm/services/peer_identity_resolver.dart';
import 'package:prysm/util/db_helper.dart';
import 'package:prysm/util/key_manager.dart';

Future<IdentityPublicKeys?> loadPeerIdentityFromDb(
  KeyManager keyManager,
  String peerId,
) async {
  final user = await DBHelper.getUserById(peerId);
  return keyManager.tryImportStoredPeerIdentity(
    identityJson: user?['identityJson'] as String?,
    publicKeyPem: user?['publicKeyPem'] as String?,
  );
}

/// Resolves peer identity for ingress: local DB first, then awaited Tor fetch.
Future<IdentityPublicKeys?> resolvePeerIdentityForIngress(
  KeyManager keyManager,
  String peerId, {
  required Future<ResolvedPeerIdentity?> Function() fetchOverTor,
}) async {
  final cached = await loadPeerIdentityFromDb(keyManager, peerId);
  if (cached != null) return cached;
  final resolved = await fetchOverTor();
  return resolved?.identity;
}

/// Resolves the public keys that signed a group message.
///
/// The local user's own row in `users` carries a placeholder identity, so for
/// [localUserId] the keystore identity — the key that actually produced the
/// signature — is authoritative instead of the peer store.
Future<IdentityPublicKeys?> loadGroupSenderIdentity(
  KeyManager keyManager,
  String senderId, {
  required String localUserId,
}) async {
  if (senderId != localUserId) {
    return loadPeerIdentityFromDb(keyManager, senderId);
  }
  try {
    final identity = keyManager.identity;
    return IdentityKeyPair.parsePublicJson(await identity.toPublicJson());
  } catch (_) {
    return null;
  }
}

Future<IdentityPublicKeys?> loadGroupSenderKeysForWire(
  KeyManager keyManager,
  String senderId, {
  required String localUserId,
  required String wire,
}) async {
  final envelope = CryptoEnvelope.tryParse(wire);
  final scheme = envelope == null ? null : CryptoEnvelope.schemeOf(envelope);
  if (scheme == CryptoConstants.schemeGroupSender1) {
    if (senderId == localUserId) {
      if (!keyManager.isUnlocked) return null;
      final legacy = keyManager.identity.legacy;
      if (legacy == null) return null;
      return IdentityKeyPair.parsePublicJson(await legacy.toPublicJson());
    }
    return loadLegacyPeerIdentityFromDb(keyManager, senderId);
  }
  return loadGroupSenderIdentity(
    keyManager,
    senderId,
    localUserId: localUserId,
  );
}

Future<IdentityPublicKeys?> loadLegacyPeerIdentityFromDb(
  KeyManager keyManager,
  String peerId,
) async {
  final user = await DBHelper.getUserById(peerId);
  return keyManager.tryImportStoredPeerIdentity(
    identityJson: user?['legacyIdentityJson'] as String?,
    publicKeyPem: null,
  );
}
