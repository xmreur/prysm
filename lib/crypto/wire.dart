import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:prysm/crypto/aead.dart';
import 'package:prysm/crypto/constants.dart';
import 'package:prysm/crypto/envelope.dart';
import 'package:prysm/crypto/identity.dart';
import 'package:prysm/crypto/kdf.dart';
import 'package:prysm/crypto/pq_ops.dart';

/// Wire-format encrypt/decrypt for 1:1 and wrapped payloads.
class CryptoWire {
  CryptoWire._();

  static final X25519 _x25519 = X25519();
  static final Ed25519 _ed25519 = Ed25519();

  static String _dmSignPayload({
    required String ephemeralPub,
    required String nonce,
    required String ciphertext,
  }) =>
      '$ephemeralPub|$nonce|$ciphertext';

  static String _dmSignPayloadV2({
    required String crypto,
    required String scheme,
    required String alg,
    required String ephemeralPub,
    required String nonce,
    required String ciphertext,
  }) =>
      '$crypto|$scheme|$alg|$ephemeralPub|$nonce|$ciphertext';

  static String _ephemeralField(Map<String, dynamic> envelope) =>
      envelope['kemCt'] as String? ?? envelope['ephemeralPub'] as String;

  static List<int> _signPayloadBytes(Map<String, dynamic> envelope) {
    final ephemeralPubB64 = _ephemeralField(envelope);
    final nonceB64 = envelope['nonce'] as String;
    final ciphertextB64 = envelope['ciphertext'] as String;
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (scheme == CryptoConstants.schemeDmSigned1) {
      return utf8.encode(
        _dmSignPayload(
          ephemeralPub: ephemeralPubB64,
          nonce: nonceB64,
          ciphertext: ciphertextB64,
        ),
      );
    }
    return utf8.encode(
      _dmSignPayloadV2(
        crypto: envelope['crypto'] as String? ?? CryptoConstants.cryptoVersion,
        scheme: scheme,
        alg: envelope['alg'] as String? ?? 'aes-gcm',
        ephemeralPub: ephemeralPubB64,
        nonce: nonceB64,
        ciphertext: ciphertextB64,
      ),
    );
  }

  static String _ctxForScheme(String scheme) {
    switch (scheme) {
      case CryptoConstants.schemeFileSigned2:
        return PqOps.ctxFile;
      case CryptoConstants.schemeControlWrap3:
        return PqOps.ctxControl;
      default:
        return PqOps.ctxDm;
    }
  }

  static bool _isV3Scheme(String scheme) =>
      scheme == CryptoConstants.schemeDhAead3 ||
      scheme == CryptoConstants.schemeDmSigned3 ||
      scheme == CryptoConstants.schemeControlWrap3 ||
      scheme == CryptoConstants.schemeFileAead2 ||
      scheme == CryptoConstants.schemeFileSigned2;

  static IdentityKeyPair _v2Identity(IdentityKeyPair identity) {
    if (identity.version == 2) return identity;
    final legacy = identity.legacy;
    if (legacy == null) {
      throw const FormatException('Missing legacy identity for v2 ciphertext');
    }
    return legacy;
  }

  static IdentityKeyPair _v3Identity(IdentityKeyPair identity) {
    if (identity.version != 3) {
      throw const FormatException('v3 ciphertext requires a v3 identity');
    }
    return identity;
  }

  static Map<String, dynamic> _wrapMapFromEnvelope(
    Map<String, dynamic> parsed,
  ) {
    final scheme = parsed['scheme'] as String?;
    final kem = scheme != null && _isV3Scheme(scheme);
    return {
      'crypto': parsed['crypto'],
      'scheme': parsed['scheme'],
      'alg': parsed['alg'] ?? 'aes-gcm',
      if (kem) 'kemCt': parsed['kemCt'],
      if (!kem) 'ephemeralPub': parsed['ephemeralPub'],
      'nonce': parsed['nonce'],
      'ciphertext': parsed['ciphertext'],
    };
  }

  static Map<String, dynamic> _envelopeFromWrap(Map<String, dynamic> wrapped) {
    final scheme = wrapped['scheme'] as String? ??
        (wrapped['sig'] != null
            ? CryptoConstants.schemeDmSigned1
            : CryptoConstants.schemeDhAead1);
    final kem = _isV3Scheme(scheme);
    final envelope = <String, dynamic>{
      'crypto': wrapped['crypto'] as String? ??
          (kem
              ? CryptoConstants.cryptoVersionV3
              : CryptoConstants.cryptoVersion),
      'scheme': scheme,
      'alg': wrapped['alg'] as String? ?? 'aes-gcm',
      if (kem) 'kemCt': wrapped['kemCt'],
      if (!kem) 'ephemeralPub': wrapped['ephemeralPub'],
      'nonce': wrapped['nonce'],
      'ciphertext': wrapped['ciphertext'],
    };
    final sig = wrapped['sig'];
    if (sig != null) {
      envelope['sig'] = sig;
    }
    return envelope;
  }

  static Future<String> _encryptForPeerV2(
    Uint8List plaintext,
    IdentityKeyPair sender,
    SimplePublicKey peerAgreePublic,
  ) async {
    final ephemeral = await _x25519.newKeyPair();
    final ephemeralPublic = await ephemeral.extractPublicKey();
    final shared = await _x25519.sharedSecretKey(
      keyPair: ephemeral,
      remotePublicKey: peerAgreePublic,
    );
    final sharedBytes = await shared.extractBytes();
    final aeadKey = await CryptoKdf.hkdf(
      sharedSecret: sharedBytes,
      info: utf8.encode(CryptoConstants.hkdfInfoDhAead),
      salt: ephemeralPublic.bytes,
    );
    const scheme = CryptoConstants.schemeDhAead2;
    const alg = 'aes-gcm';
    final aad = CryptoEnvelope.headerAad(scheme: scheme, alg: alg);
    final enc = await CryptoAead.encryptAesGcm(
      plaintext,
      key: aeadKey,
      associatedData: aad,
    );
    final envelope = CryptoEnvelope.dhAead2(
      ephemeralPublic: Uint8List.fromList(ephemeralPublic.bytes),
      ciphertext: enc.ciphertext,
      nonce: enc.nonce,
    );
    return CryptoEnvelope.encode(envelope);
  }

  static Future<String> _encryptSignedForPeerV2(
    Uint8List plaintext,
    IdentityKeyPair sender,
    SimplePublicKey peerAgreePublic,
  ) async {
    final ephemeral = await _x25519.newKeyPair();
    final ephemeralPublic = await ephemeral.extractPublicKey();
    final shared = await _x25519.sharedSecretKey(
      keyPair: ephemeral,
      remotePublicKey: peerAgreePublic,
    );
    final sharedBytes = await shared.extractBytes();
    final aeadKey = await CryptoKdf.hkdf(
      sharedSecret: sharedBytes,
      info: utf8.encode(CryptoConstants.hkdfInfoDhAead),
      salt: ephemeralPublic.bytes,
    );
    const scheme = CryptoConstants.schemeDmSigned2;
    const alg = 'aes-gcm';
    final aad = CryptoEnvelope.headerAad(scheme: scheme, alg: alg);
    final enc = await CryptoAead.encryptAesGcm(
      plaintext,
      key: aeadKey,
      associatedData: aad,
    );
    final ephemeralPubB64 = base64Encode(ephemeralPublic.bytes);
    final nonceB64 = base64Encode(enc.nonce);
    final ciphertextB64 = base64Encode(enc.ciphertext);
    final signPayload = utf8.encode(
      _dmSignPayloadV2(
        crypto: CryptoConstants.cryptoVersion,
        scheme: scheme,
        alg: alg,
        ephemeralPub: ephemeralPubB64,
        nonce: nonceB64,
        ciphertext: ciphertextB64,
      ),
    );
    final signature = await _ed25519.sign(
      signPayload,
      keyPair: sender.signKeyPair,
    );
    final envelope = CryptoEnvelope.dmSigned2(
      ephemeralPublic: Uint8List.fromList(ephemeralPublic.bytes),
      ciphertext: enc.ciphertext,
      nonce: enc.nonce,
      signature: signature.bytes,
    );
    return CryptoEnvelope.encode(envelope);
  }

  static Future<({Uint8List kemCt, SecretKey key})> _encapsulateAead(
    Uint8List peerKemPublic,
    String infoLabel,
  ) async {
    final encap = await PqOps.encapsulate(peerKemPublic);
    final key = await PqOps.aeadKey(
      encap.sharedSecret,
      encap.ciphertext,
      infoLabel,
    );
    return (kemCt: encap.ciphertext, key: key);
  }

  static Future<String> _encryptKem({
    required Uint8List plaintext,
    required Uint8List peerKemPublic,
    required String scheme,
    required String infoLabel,
    IdentityKeyPair? signer,
    String? ctx,
  }) async {
    const alg = 'aes-gcm';
    final aead = await _encapsulateAead(peerKemPublic, infoLabel);
    final aad = CryptoEnvelope.headerAad(
      scheme: scheme,
      alg: alg,
      crypto: CryptoConstants.cryptoVersionV3,
    );
    final enc = await CryptoAead.encryptAesGcm(
      plaintext,
      key: aead.key,
      associatedData: aad,
    );
    final kemCtB64 = base64Encode(aead.kemCt);
    final nonceB64 = base64Encode(enc.nonce);
    final ciphertextB64 = base64Encode(enc.ciphertext);
    if (signer == null) {
      return CryptoEnvelope.encode({
        'crypto': CryptoConstants.cryptoVersionV3,
        'scheme': scheme,
        'alg': alg,
        'kemCt': kemCtB64,
        'nonce': nonceB64,
        'ciphertext': ciphertextB64,
      });
    }
    final signPayload = utf8.encode(
      _dmSignPayloadV2(
        crypto: CryptoConstants.cryptoVersionV3,
        scheme: scheme,
        alg: alg,
        ephemeralPub: kemCtB64,
        nonce: nonceB64,
        ciphertext: ciphertextB64,
      ),
    );
    final signature = await signer.sign(signPayload, ctx: ctx ?? PqOps.ctxDm);
    return CryptoEnvelope.encode({
      'crypto': CryptoConstants.cryptoVersionV3,
      'scheme': scheme,
      'alg': alg,
      'kemCt': kemCtB64,
      'nonce': nonceB64,
      'ciphertext': ciphertextB64,
      'sig': base64Encode(signature),
    });
  }

  static Uint8List _requireKem(IdentityPublicKeys peer) {
    final kem = peer.kemPublic;
    if (kem == null) {
      throw const FormatException('Peer has not upgraded to crypto v3');
    }
    return kem;
  }

  /// Ephemeral agreement + HKDF + AES-GCM for 1:1 text/binary (unsigned).
  static Future<String> encryptForPeer(
    Uint8List plaintext,
    IdentityKeyPair sender,
    IdentityPublicKeys peer,
  ) {
    if (sender.version != 3) {
      return _encryptForPeerV2(plaintext, sender, peer.agreePublic);
    }
    return _encryptKem(
      plaintext: plaintext,
      peerKemPublic: _requireKem(peer),
      scheme: CryptoConstants.schemeDhAead3,
      infoLabel: CryptoConstants.hkdfInfoDhAeadV3,
    );
  }

  static Future<String> encryptTextForPeer(
    String plaintext,
    IdentityKeyPair sender,
    IdentityPublicKeys peer,
  ) =>
      encryptForPeer(utf8.encode(plaintext), sender, peer);

  /// Signed 1:1 DM. v3 emits `dm-signed-3`; a v2 sender still emits `dm-signed-2`.
  static Future<String> encryptSignedForPeer(
    Uint8List plaintext,
    IdentityKeyPair sender,
    IdentityPublicKeys peer,
  ) {
    if (sender.version != 3) {
      return _encryptSignedForPeerV2(plaintext, sender, peer.agreePublic);
    }
    return _encryptKem(
      plaintext: plaintext,
      peerKemPublic: _requireKem(peer),
      scheme: CryptoConstants.schemeDmSigned3,
      infoLabel: CryptoConstants.hkdfInfoDhAeadV3,
      signer: sender,
      ctx: PqOps.ctxDm,
    );
  }

  static Future<String> encryptSignedTextForPeer(
    String plaintext,
    IdentityKeyPair sender,
    IdentityPublicKeys peer,
  ) =>
      encryptSignedForPeer(utf8.encode(plaintext), sender, peer);

  static Future<void> _verifyDmSignedEnvelope(
    Map<String, dynamic> envelope,
    IdentityPublicKeys sender,
  ) async {
    final sigRaw = envelope['sig'] as String?;
    if (sigRaw == null) {
      throw const FormatException('Missing DM signature');
    }
    final scheme = CryptoEnvelope.schemeOf(envelope);
    final signPayload = _signPayloadBytes(envelope);
    final sigBytes = base64Decode(sigRaw);
    if (scheme == CryptoConstants.schemeDmSigned3 ||
        scheme == CryptoConstants.schemeControlWrap3 ||
        scheme == CryptoConstants.schemeFileSigned2) {
      final dsa = sender.dsaPublic;
      if (dsa == null) {
        throw const FormatException('v2 signature requires a v2 identity');
      }
      final valid = await PqOps.verify(
        dsa,
        signPayload,
        Uint8List.fromList(sigBytes),
        _ctxForScheme(scheme),
      );
      if (!valid) {
        throw const FormatException('Invalid DM signature');
      }
      return;
    }
    if (sender.isV3) {
      throw const FormatException('v2 signature requires a v2 identity');
    }
    final valid = await _ed25519.verify(
      signPayload,
      signature: Signature(sigBytes, publicKey: sender.signPublic),
    );
    if (!valid) {
      throw const FormatException('Invalid DM signature');
    }
  }

  static Future<Uint8List> _decryptDhAeadEnvelope(
    Map<String, dynamic> envelope,
    IdentityKeyPair recipient,
  ) async {
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (_isV3Scheme(scheme)) {
      return _decryptKemEnvelope(envelope, _v3Identity(recipient));
    }
    final v2 = _v2Identity(recipient);
    final ephemeralBytes = base64Decode(envelope['ephemeralPub'] as String);
    final nonce = base64Decode(envelope['nonce'] as String);
    final ciphertext = base64Decode(envelope['ciphertext'] as String);
    final ephemeralPublic = SimplePublicKey(
      ephemeralBytes,
      type: KeyPairType.x25519,
    );
    final shared = await _x25519.sharedSecretKey(
      keyPair: v2.agreeKeyPair,
      remotePublicKey: ephemeralPublic,
    );
    final sharedBytes = await shared.extractBytes();
    final aeadKey = await CryptoKdf.hkdf(
      sharedSecret: sharedBytes,
      info: utf8.encode(CryptoConstants.hkdfInfoDhAead),
      salt: ephemeralBytes,
    );
    return CryptoAead.decryptAesGcm(
      ciphertextWithTag: ciphertext,
      key: aeadKey,
      nonce: nonce,
      associatedData: CryptoEnvelope.dhAeadAssociatedData(envelope),
    );
  }

  static Future<Uint8List> _decryptKemEnvelope(
    Map<String, dynamic> envelope,
    IdentityKeyPair recipient,
  ) async {
    final kemCt = base64Decode(envelope['kemCt'] as String);
    final nonce = base64Decode(envelope['nonce'] as String);
    final ciphertext = base64Decode(envelope['ciphertext'] as String);
    final shared = await PqOps.decapsulate(recipient.kemSecret!, kemCt);
    final aeadKey = await PqOps.aeadKey(
      shared,
      Uint8List.fromList(kemCt),
      CryptoConstants.hkdfInfoDhAeadV3,
    );
    return CryptoAead.decryptAesGcm(
      ciphertextWithTag: ciphertext,
      key: aeadKey,
      nonce: nonce,
      associatedData: CryptoEnvelope.dhAeadAssociatedData(envelope),
    );
  }

  /// Decrypts a signed peer DM (`dm-signed-1`, `dm-signed-2`, or `dm-signed-3`).
  static Future<Uint8List> decryptSignedFromPeer(
    String wire,
    IdentityKeyPair recipient,
    IdentityPublicKeys sender,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null) {
      throw const FormatException('Not a v2 crypto envelope');
    }
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (scheme != CryptoConstants.schemeDmSigned1 &&
        scheme != CryptoConstants.schemeDmSigned2 &&
        scheme != CryptoConstants.schemeDmSigned3) {
      throw const FormatException('Unsupported scheme');
    }
    await _verifyDmSignedEnvelope(envelope, sender);
    return _decryptDhAeadEnvelope(envelope, recipient);
  }

  static Future<String> decryptSignedTextFromPeer(
    String wire,
    IdentityKeyPair recipient,
    IdentityPublicKeys sender,
  ) async {
    final bytes = await decryptSignedFromPeer(wire, recipient, sender);
    return utf8.decode(bytes);
  }

  /// Legacy unsigned `dh-aead-1` / `dh-aead-2` decrypt (confidentiality only).
  static Future<Uint8List> decryptLegacyFromPeer(
    String wire,
    IdentityKeyPair recipient,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null) {
      throw const FormatException('Not a v2 crypto envelope');
    }
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (scheme != CryptoConstants.schemeDhAead1 &&
        scheme != CryptoConstants.schemeDhAead2) {
      throw const FormatException('Unsupported scheme');
    }
    return _decryptDhAeadEnvelope(envelope, recipient);
  }

  static Future<String> decryptLegacyTextFromPeer(
    String wire,
    IdentityKeyPair recipient,
  ) async {
    final bytes = await decryptLegacyFromPeer(wire, recipient);
    return utf8.decode(bytes);
  }

  static Future<Uint8List> decryptFromPeer(
    String wire,
    IdentityKeyPair recipient,
    SimplePublicKey senderAgreePublic,
  ) async {
    return decryptLegacyFromPeer(wire, recipient);
  }

  static Future<String> decryptTextFromPeer(
    String wire,
    IdentityKeyPair recipient,
    SimplePublicKey senderAgreePublic,
  ) async {
    return decryptLegacyTextFromPeer(wire, recipient);
  }

  /// Encrypt for self (uses own KEM public key).
  static Future<String> encryptForSelf(
    Uint8List plaintext,
    IdentityKeyPair identity,
  ) async {
    if (identity.version != 3) {
      final pub = await identity.agreePublicKey;
      return _encryptForPeerV2(plaintext, identity, pub);
    }
    return _encryptKem(
      plaintext: plaintext,
      peerKemPublic: identity.kemPublic!,
      scheme: CryptoConstants.schemeDhAead3,
      infoLabel: CryptoConstants.hkdfInfoDhAeadV3,
    );
  }

  static Future<String> encryptTextForSelf(
    String plaintext,
    IdentityKeyPair identity,
  ) =>
      encryptForSelf(utf8.encode(plaintext), identity);

  static Future<Uint8List> decryptForSelf(
    String wire,
    IdentityKeyPair identity,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null) {
      throw const FormatException('Not a v2 crypto envelope');
    }
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (scheme != CryptoConstants.schemeDhAead1 &&
        scheme != CryptoConstants.schemeDhAead2 &&
        scheme != CryptoConstants.schemeDhAead3) {
      throw const FormatException('Unsupported scheme');
    }
    return _decryptDhAeadEnvelope(envelope, identity);
  }

  static Future<String> decryptTextForSelf(
    String wire,
    IdentityKeyPair identity,
  ) async {
    final bytes = await decryptForSelf(wire, identity);
    return utf8.decode(bytes);
  }

  /// Wrap a symmetric key for a peer (group key distribution, files).
  static Future<Map<String, dynamic>> wrapKeyForPeer(
    Uint8List keyBytes,
    IdentityKeyPair sender,
    IdentityPublicKeys peer,
  ) async {
    final wire = await encryptForPeer(keyBytes, sender, peer);
    final parsed = CryptoEnvelope.tryParse(wire)!;
    return _wrapMapFromEnvelope(parsed);
  }

  /// Signed key wrap for authenticated peer file/binary payloads.
  static Future<Map<String, dynamic>> wrapKeyForPeerSigned(
    Uint8List keyBytes,
    IdentityKeyPair sender,
    IdentityPublicKeys peer, {
    String ctx = PqOps.ctxControl,
  }) async {
    if (sender.version != 3) {
      final wire = await _encryptSignedForPeerV2(
        keyBytes,
        sender,
        peer.agreePublic,
      );
      final parsed = CryptoEnvelope.tryParse(wire)!;
      return {
        ..._wrapMapFromEnvelope(parsed),
        'sig': parsed['sig'],
      };
    }
    final scheme = ctx == PqOps.ctxFile
        ? CryptoConstants.schemeFileSigned2
        : CryptoConstants.schemeControlWrap3;
    final wire = await _encryptKem(
      plaintext: keyBytes,
      peerKemPublic: _requireKem(peer),
      scheme: scheme,
      infoLabel: CryptoConstants.hkdfInfoDhAeadV3,
      signer: sender,
      ctx: ctx,
    );
    final parsed = CryptoEnvelope.tryParse(wire)!;
    return {
      ..._wrapMapFromEnvelope(parsed),
      'sig': parsed['sig'],
    };
  }

  static Future<void> _verifySignedWrap(
    Map<String, dynamic> wrapped,
    IdentityPublicKeys sender,
  ) async {
    final sigRaw = wrapped['sig'] as String?;
    if (sigRaw == null) {
      throw const FormatException('Missing signed wrap signature');
    }
    final scheme =
        wrapped['scheme'] as String? ?? CryptoConstants.schemeDmSigned1;
    final kem = _isV3Scheme(scheme);
    final envelope = <String, dynamic>{
      'crypto': wrapped['crypto'] as String? ??
          (kem
              ? CryptoConstants.cryptoVersionV3
              : CryptoConstants.cryptoVersion),
      'scheme': scheme,
      'alg': wrapped['alg'] as String? ?? 'aes-gcm',
      if (kem) 'kemCt': wrapped['kemCt'] ?? wrapped['ephemeralPub'],
      if (!kem) 'ephemeralPub': wrapped['ephemeralPub'],
      'nonce': wrapped['nonce'],
      'ciphertext': wrapped['ciphertext'],
      'sig': sigRaw,
    };
    await _verifyDmSignedEnvelope(envelope, sender);
  }

  static Future<Uint8List> unwrapKeyFromPeer(
    Map<String, dynamic> wrapped,
    IdentityKeyPair recipient,
  ) async {
    final wire = CryptoEnvelope.encode(_envelopeFromWrap(wrapped));
    final scheme = wrapped['scheme'] as String? ?? '';
    if (_isV3Scheme(scheme)) {
      final envelope = CryptoEnvelope.tryParse(wire)!;
      return _decryptKemEnvelope(envelope, _v3Identity(recipient));
    }
    return decryptLegacyFromPeer(wire, recipient);
  }

  static Future<Uint8List> unwrapSignedKeyFromPeer(
    Map<String, dynamic> wrapped,
    IdentityKeyPair recipient,
    IdentityPublicKeys sender,
  ) async {
    await _verifySignedWrap(wrapped, sender);
    return _decryptDhAeadEnvelope(_envelopeFromWrap(wrapped), recipient);
  }

  /// File payload: random AEAD key encrypts body; key wrapped for peer/self.
  static Future<({String peerPayload, String selfPayload})> encryptFile(
    Uint8List bytes,
    IdentityKeyPair identity,
    IdentityPublicKeys peer,
  ) async {
    final fileKey = CryptoKdf.randomBytes(CryptoConstants.aeadKeyLength);
    final aeadKey = await CryptoAead.secretKeyFromBytes(fileKey);
    final enc = await CryptoAead.encryptAesGcm(bytes, key: aeadKey);
    if (identity.version != 3) {
      final selfPub = IdentityPublicKeys(
        signPublic: await identity.signPublicKey,
        agreePublic: await identity.agreePublicKey,
        fingerprint: 'self',
      );
      final peerWrapped = await wrapKeyForPeerSigned(fileKey, identity, peer);
      final selfWrapped = await wrapKeyForPeer(fileKey, identity, selfPub);
      final peerPayload = CryptoEnvelope.encode(
        CryptoEnvelope.fileSigned1(
          wrappedKey: peerWrapped,
          nonce: enc.nonce,
          ciphertext: enc.ciphertext,
        ),
      );
      final selfPayload = CryptoEnvelope.encode(
        CryptoEnvelope.fileAead1(
          wrappedKey: selfWrapped,
          nonce: enc.nonce,
          ciphertext: enc.ciphertext,
        ),
      );
      return (peerPayload: peerPayload, selfPayload: selfPayload);
    }
    final selfPeer = IdentityPublicKeys.v3(
      dsaPublic: identity.dsaPublic!,
      kemPublic: identity.kemPublic!,
      fingerprint: 'self',
    );
    final peerWrapped = await wrapKeyForPeerSigned(
      fileKey,
      identity,
      peer,
      ctx: PqOps.ctxFile,
    );
    final selfWrapped = await wrapKeyForPeer(fileKey, identity, selfPeer);
    final peerPayload = CryptoEnvelope.encode(
      CryptoEnvelope.fileSigned2(
        wrappedKey: peerWrapped,
        nonce: enc.nonce,
        ciphertext: enc.ciphertext,
      ),
    );
    final selfPayload = CryptoEnvelope.encode(
      CryptoEnvelope.fileAead2(
        wrappedKey: selfWrapped,
        nonce: enc.nonce,
        ciphertext: enc.ciphertext,
      ),
    );
    return (peerPayload: peerPayload, selfPayload: selfPayload);
  }

  static Future<Uint8List> _decryptFileEnvelope(
    Map<String, dynamic> envelope,
    IdentityKeyPair recipient, {
    IdentityPublicKeys? sender,
    bool allowLegacyUnsignedFile = false,
  }) async {
    final scheme = CryptoEnvelope.schemeOf(envelope);
    final wrapped = envelope['wrappedKey'] as Map<String, dynamic>;
    final nonce = base64Decode(envelope['nonce'] as String);
    final ciphertext = base64Decode(envelope['ciphertext'] as String);
    final Uint8List fileKey;
    if (scheme == CryptoConstants.schemeFileSigned1 ||
        scheme == CryptoConstants.schemeFileSigned2) {
      if (sender == null) {
        throw const FormatException('Missing sender keys for signed file');
      }
      fileKey = await unwrapSignedKeyFromPeer(wrapped, recipient, sender);
    } else if (scheme == CryptoConstants.schemeFileAead1) {
      if (!allowLegacyUnsignedFile) {
        throw const FormatException('Unsigned peer file rejected');
      }
      fileKey = await unwrapKeyFromPeer(wrapped, recipient);
    } else if (scheme == CryptoConstants.schemeFileAead2) {
      fileKey = await unwrapKeyFromPeer(wrapped, recipient);
    } else {
      throw FormatException('Invalid file envelope scheme: $scheme');
    }
    final aeadKey = await CryptoAead.secretKeyFromBytes(fileKey);
    return CryptoAead.decryptAesGcm(
      ciphertextWithTag: ciphertext,
      key: aeadKey,
      nonce: nonce,
    );
  }

  static Future<Uint8List> decryptFile(
    String wire,
    IdentityKeyPair identity,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null ||
        (envelope['scheme'] != CryptoConstants.schemeFileAead1 &&
            envelope['scheme'] != CryptoConstants.schemeFileAead2)) {
      throw const FormatException('Invalid file envelope');
    }
    return _decryptFileEnvelope(
      envelope,
      identity,
      allowLegacyUnsignedFile: true,
    );
  }

  /// Decrypts a peer-sent file (`file-signed-2`, `file-signed-1`, or legacy
  /// `file-aead-1`).
  static Future<Uint8List> decryptFileFromPeer(
    String wire,
    IdentityKeyPair recipient,
    IdentityPublicKeys sender, {
    bool allowLegacyUnsignedFile = false,
  }) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null) {
      throw const FormatException('Invalid file envelope');
    }
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (scheme != CryptoConstants.schemeFileSigned1 &&
        scheme != CryptoConstants.schemeFileSigned2 &&
        scheme != CryptoConstants.schemeFileAead1 &&
        scheme != CryptoConstants.schemeFileAead2) {
      throw FormatException('Invalid peer file envelope scheme: $scheme');
    }
    return _decryptFileEnvelope(
      envelope,
      recipient,
      sender: sender,
      allowLegacyUnsignedFile: allowLegacyUnsignedFile,
    );
  }

  /// Verifies signed wrap signature without decrypting the file body.
  static Future<void> verifySignedFileWrap(
    String wire,
    IdentityPublicKeys sender,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    final scheme = envelope == null ? null : envelope['scheme'];
    if (envelope == null ||
        (scheme != CryptoConstants.schemeFileSigned1 &&
            scheme != CryptoConstants.schemeFileSigned2)) {
      throw const FormatException('Not a signed file envelope');
    }
    final wrapped = envelope['wrappedKey'] as Map<String, dynamic>;
    await _verifySignedWrap(wrapped, sender);
  }

  /// Verifies a signed DM signature without decrypting plaintext.
  static Future<void> verifyDmSignedWire(
    String wire,
    IdentityPublicKeys sender,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null) {
      throw const FormatException('Not a dm-signed envelope');
    }
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (scheme != CryptoConstants.schemeDmSigned1 &&
        scheme != CryptoConstants.schemeDmSigned2 &&
        scheme != CryptoConstants.schemeDmSigned3) {
      throw const FormatException('Not a dm-signed envelope');
    }
    await _verifyDmSignedEnvelope(envelope, sender);
  }
}
