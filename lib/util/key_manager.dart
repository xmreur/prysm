import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:prysm/crypto/crypto.dart';
import 'package:prysm/models/unlock_type.dart';

/// Manages Prysm v2 identity keys and message encryption.
class KeyManager {
  IdentityKeyPair? _identity;
  IdentityPublicKeys? _cachedPublic;

  /// One Tor refresh when a cached peer is still on crypto v2.
  /// Installed by [PeerIdentityResolver]'s library. Tests leave it null.
  static Future<IdentityPublicKeys?> Function(KeyManager km, String peerId)?
      refreshPeerIdentity;

  bool isCorrupted = false;

  Future<String?> safeRead(String key) => CryptoKeyStore.read(key);

  Future<bool> unlockWithPassphrase(
    String passphrase, {
    required UnlockType type,
  }) async {
    if (!CryptoKeyStore.isValidUnlockSecret(passphrase, type)) return false;

    final encPrivate = await safeRead(CryptoKeyStore.encryptedIdentityKey);
    final publicJson = await safeRead(CryptoKeyStore.publicIdentityKey);
    final saltB64 = await safeRead(CryptoKeyStore.passphraseSaltKey);

    if (encPrivate != null && publicJson != null && saltB64 != null) {
      var identity = await CryptoKeyStore.decryptIdentity(
        passphrase: passphrase,
        encrypted: encPrivate,
        saltB64: saltB64,
      );
      if (identity == null) return false;
      if (identity.version == 2) {
        final upgraded = await IdentityKeyPair.generate();
        upgraded.legacy = identity;
        await CryptoKeyStore.persistIdentity(
          passphrase: passphrase,
          identity: upgraded,
        );
        await PrekeyBundle.discardLegacyAndGenerate(upgraded);
        identity = upgraded;
      } else {
        final stored = IdentityKeyPair.parsePublicJson(
          jsonDecode(publicJson) as Map<String, dynamic>,
        );
        final actual = IdentityKeyPair.fingerprintFromPublicJson(
          await identity.toPublicJson(),
        );
        if (stored.fingerprint != actual) {
          isCorrupted = true;
          return false;
        }
        await PrekeyBundle.loadStored(identity);
      }
      _identity = identity;
      _cachedPublic = IdentityKeyPair.parsePublicJson(
        await identity.toPublicJson(),
      );
      return true;
    }

    if (publicJson != null || encPrivate != null || saltB64 != null) {
      isCorrupted = true;
      return false;
    }

    // First setup: generate new identity.
    final identity = await IdentityKeyPair.generate();
    await CryptoKeyStore.persistIdentity(
      passphrase: passphrase,
      identity: identity,
    );
    _identity = identity;
    _cachedPublic = IdentityKeyPair.parsePublicJson(
      await identity.toPublicJson(),
    );
    await PrekeyBundle.loadStored(identity);
    return true;
  }

  /// Backward-compatible alias during UI migration.
  Future<bool> unlockWithPin(String pin, {required UnlockType type}) =>
      unlockWithPassphrase(pin, type: type);

  Future<bool> isPassphraseSet() => CryptoKeyStore.isPassphraseSet();

  Future<bool> isPinSet() => isPassphraseSet();

  Future<bool> passphraseUnlocksStoredKeys(String passphrase) async {
    final encPrivate = await safeRead(CryptoKeyStore.encryptedIdentityKey);
    final saltB64 = await safeRead(CryptoKeyStore.passphraseSaltKey);
    if (encPrivate == null || saltB64 == null) return false;
    final identity = await CryptoKeyStore.decryptIdentity(
      passphrase: passphrase,
      encrypted: encPrivate,
      saltB64: saltB64,
    );
    return identity != null;
  }

  Future<bool> pinUnlocksStoredKeys(String pin) =>
      passphraseUnlocksStoredKeys(pin);

  Future<bool> changePassphrase({
    required String currentPassphrase,
    required String newPassphrase,
    required UnlockType type,
  }) async {
    if (!CryptoKeyStore.isValidUnlockSecret(newPassphrase, type)) return false;

    final encPrivate = await safeRead(CryptoKeyStore.encryptedIdentityKey);
    final saltB64 = await safeRead(CryptoKeyStore.passphraseSaltKey);
    if (encPrivate == null || saltB64 == null) return false;

    IdentityKeyPair identity;
    if (_identity != null) {
      if (!await passphraseUnlocksStoredKeys(currentPassphrase)) return false;
      identity = _identity!;
    } else {
      final unlocked = await CryptoKeyStore.decryptIdentity(
        passphrase: currentPassphrase,
        encrypted: encPrivate,
        saltB64: saltB64,
      );
      if (unlocked == null) return false;
      identity = unlocked;
    }

    await CryptoKeyStore.persistIdentity(
      passphrase: newPassphrase,
      identity: identity,
    );
    _identity = identity;
    _cachedPublic = IdentityKeyPair.parsePublicJson(
      await identity.toPublicJson(),
    );
    return true;
  }

  Future<bool> changePin({
    required String currentPin,
    required String newPin,
  }) =>
      changePassphrase(
        currentPassphrase: currentPin,
        newPassphrase: newPin,
        type: UnlockType.pin,
      );

  Future<void> loadEphemeralKeys() async {
    _identity = await IdentityKeyPair.generate();
    _cachedPublic = IdentityKeyPair.parsePublicJson(
      await _identity!.toPublicJson(),
    ).withFingerprint('ephemeral');
  }

  void lock() {
    _identity = null;
    _cachedPublic = null;
  }

  Future<void> wipeSecureStorage() async {
    await CryptoKeyStore.deleteAll();
    lock();
  }

  IdentityKeyPair get identity {
    if (_identity == null) {
      throw StateError('Keys not initialized. Unlock first.');
    }
    return _identity!;
  }

  bool get isUnlocked => _identity != null;

  Future<IdentityPublicKeys> get publicIdentity async {
    if (_cachedPublic != null) return _cachedPublic!;
    final raw = await safeRead(CryptoKeyStore.publicIdentityKey);
    if (raw == null) throw StateError('Public identity not found');
    return IdentityKeyPair.parsePublicJson(
      jsonDecode(raw) as Map<String, dynamic>,
    );
  }

  String get publicKeyJson {
    if (_cachedPublic != null) return _cachedPublic!.toJsonString();
    throw StateError('Public identity not loaded');
  }

  /// Stored public identity JSON (safe without private key loaded).
  Future<String?> storedPublicIdentityJson() =>
      safeRead(CryptoKeyStore.publicIdentityKey);

  Future<IdentityPublicKeys> _requirePeerV3(
    String peerId,
    IdentityPublicKeys peer,
  ) async {
    if (peer.isV3) return peer;
    final refresh = refreshPeerIdentity;
    final refreshed = refresh == null ? null : await refresh(this, peerId);
    if (refreshed == null || !refreshed.isV3) {
      throw const FormatException('Peer has not upgraded to crypto v3');
    }
    return refreshed;
  }

  Future<String> encryptForPeer(
    String message,
    IdentityPublicKeys peer, {
    required String peerId,
    PrekeyBundle? peerPrekey,
  }) async {
    final target = await _requirePeerV3(peerId, peer);
    try {
      return await RatchetService.instance.encryptText(
        peerId: peerId,
        plaintext: message,
        local: identity,
        peer: target,
        peerBundle: peerPrekey,
      );
    } on StateError {
      return CryptoWire.encryptSignedTextForPeer(message, identity, target);
    }
  }

  Future<String> decryptPeerMessage({
    required String peerId,
    required String wire,
    required IdentityPublicKeys peer,
    bool allowLegacyUnsignedDhAead = false,
  }) async {
    return RatchetService.instance.decryptText(
      peerId: peerId,
      wire: wire,
      local: identity,
      peer: peer,
      allowLegacyUnsignedDhAead: allowLegacyUnsignedDhAead,
    );
  }

  Future<String> encryptForSelf(String message) async {
    return CryptoWire.encryptTextForSelf(message, identity);
  }

  Future<String> decryptMessage(String encrypted) async {
    return CryptoWire.decryptTextForSelf(encrypted, identity);
  }

  String decryptMyMessage(String encryptedMessage) {
    throw UnsupportedError('Use decryptMessage async');
  }

  Future<Uint8List> decryptBytes(String wire) async {
    return CryptoWire.decryptForSelf(wire, identity);
  }

  Future<Uint8List> decryptBytesFromPeer({
    required String wire,
    required IdentityPublicKeys peer,
  }) async {
    return CryptoWire.decryptSignedFromPeer(wire, identity, peer);
  }

  Future<Uint8List> decryptMyMessageBytes(String wire) => decryptBytes(wire);

  Future<String> encryptBytesForPeer(
    Uint8List data,
    IdentityPublicKeys peer, {
    String? peerId,
    PrekeyBundle? peerPrekey,
  }) async {
    if (peerId != null) {
      final target = await _requirePeerV3(peerId, peer);
      try {
        return await RatchetService.instance.encryptBytes(
          peerId: peerId,
          plaintext: data,
          local: identity,
          peer: target,
          peerBundle: peerPrekey,
        );
      } on StateError {
        return CryptoWire.encryptSignedForPeer(data, identity, target);
      }
    }
    final target = peer.isV3
        ? peer
        : throw const FormatException('Peer has not upgraded to crypto v3');
    return CryptoWire.encryptSignedForPeer(data, identity, target);
  }

  Future<String> encryptBytesForSelf(Uint8List data) async {
    return CryptoWire.encryptForSelf(data, identity);
  }

  Future<String> encryptHybridForPeer(
    String plaintext,
    IdentityPublicKeys peer, {
    required String peerId,
    PrekeyBundle? peerPrekey,
  }) =>
      encryptForPeer(
        plaintext,
        peer,
        peerId: peerId,
        peerPrekey: peerPrekey,
      );

  Future<String> decryptHybridEnvelope(String envelopeJson) async {
    return decryptMessage(envelopeJson);
  }

  static bool isHybridEnvelope(String encrypted) =>
      CryptoEnvelope.isV2(encrypted);

  IdentityPublicKeys? tryImportPeerIdentity(String? jsonOrPem) =>
      IdentityKeyPair.tryParsePublicJsonString(jsonOrPem);

  IdentityPublicKeys? tryImportStoredPeerIdentity({
    String? identityJson,
    String? publicKeyPem,
  }) =>
      tryImportPeerIdentity(
        IdentityKeyPair.storedPeerIdentityRaw(identityJson, publicKeyPem),
      );

  IdentityPublicKeys importPeerIdentity(String jsonOrPem) {
    final keys = tryImportPeerIdentity(jsonOrPem);
    if (keys == null) {
      throw FormatException('Expected v2 identity JSON');
    }
    return keys;
  }

  IdentityPublicKeys importStoredPeerIdentity({
    String? identityJson,
    String? publicKeyPem,
  }) {
    final keys = tryImportStoredPeerIdentity(
      identityJson: identityJson,
      publicKeyPem: publicKeyPem,
    );
    if (keys == null) {
      throw FormatException('Expected v2 identity JSON');
    }
    return keys;
  }

  KeyManager();

  factory KeyManager.fromIdentity(IdentityKeyPair identity) {
    final km = KeyManager();
    km._identity = identity;
    return km;
  }
}
