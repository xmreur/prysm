import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:prysm/crypto/aead.dart';
import 'package:prysm/crypto/constants.dart';
import 'package:prysm/crypto/envelope.dart';
import 'package:prysm/crypto/identity.dart';
import 'package:prysm/crypto/kdf.dart';
import 'package:prysm/crypto/pq_ops.dart';
import 'package:prysm/crypto/wire.dart';

/// Group chat cryptography (AES-GCM with shared group keys).
class GroupCryptoV2 {
  GroupCryptoV2._();

  static final List<int> _senderKeySalt =
      utf8.encode('prysm/group-sender-salt');

  static Uint8List generateGroupKey() =>
      CryptoKdf.randomBytes(CryptoConstants.aeadKeyLength);

  static Future<String> encryptText(Uint8List groupKey, String plaintext) async {
    final aeadKey = await CryptoAead.secretKeyFromBytes(groupKey);
    final enc = await CryptoAead.encryptAesGcm(utf8.encode(plaintext), key: aeadKey);
    return CryptoEnvelope.encode(CryptoEnvelope.groupAead1(
      iv: enc.nonce,
      ciphertext: enc.ciphertext,
    ));
  }

  static Future<String> decryptText(Uint8List groupKey, String wire) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null ||
        envelope['scheme'] != CryptoConstants.schemeGroupAead1) {
      throw ArgumentError('Invalid group message envelope');
    }
    final iv = base64Decode(envelope['iv'] as String);
    final ct = base64Decode(envelope['ct'] as String);
    final aeadKey = await CryptoAead.secretKeyFromBytes(groupKey);
    final plain = await CryptoAead.decryptAesGcm(
      ciphertextWithTag: ct,
      key: aeadKey,
      nonce: iv,
    );
    return utf8.decode(plain);
  }

  static Future<String> encryptControlPayload(
    String plaintextJson,
    IdentityKeyPair sender,
    IdentityPublicKeys peer,
  ) async {
    final sessionKey = generateGroupKey();
    final aeadKey = await CryptoAead.secretKeyFromBytes(sessionKey);
    final enc = await CryptoAead.encryptAesGcm(
      utf8.encode(plaintextJson),
      key: aeadKey,
    );
    final wrapped = await CryptoWire.wrapKeyForPeerSigned(
      sessionKey,
      sender,
      peer,
      ctx: PqOps.ctxControl,
    );
    if (sender.version != 3) {
      return CryptoEnvelope.encode(CryptoEnvelope.controlWrap2(
        wrappedKey: wrapped,
        iv: enc.nonce,
        ciphertext: enc.ciphertext,
      ));
    }
    return CryptoEnvelope.encode(CryptoEnvelope.controlWrap3(
      wrappedKey: wrapped,
      iv: enc.nonce,
      ciphertext: enc.ciphertext,
    ));
  }

  static Future<String> decryptControlPayload(
    String wire,
    IdentityKeyPair recipient,
    IdentityPublicKeys sender,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null) {
      throw ArgumentError('Invalid control envelope');
    }
    final scheme = CryptoEnvelope.schemeOf(envelope);
    if (scheme == CryptoConstants.schemeControlWrap1) {
      throw const FormatException('Unsigned group control message rejected');
    }
    if (scheme == CryptoConstants.schemeControlWrap2) {
      if (recipient.version != 2) {
        throw const FormatException('Invalid control envelope');
      }
    } else if (scheme != CryptoConstants.schemeControlWrap3) {
      throw ArgumentError('Invalid control envelope');
    } else if (recipient.version != 3) {
      throw const FormatException('v3 ciphertext requires a v3 identity');
    }
    final wrapped = envelope['wrappedKey'] as Map<String, dynamic>;
    final iv = base64Decode(envelope['iv'] as String);
    final ct = base64Decode(envelope['ct'] as String);
    final sessionKey = await CryptoWire.unwrapSignedKeyFromPeer(
      wrapped,
      recipient,
      sender,
    );
    final aeadKey = await CryptoAead.secretKeyFromBytes(sessionKey);
    final plain = await CryptoAead.decryptAesGcm(
      ciphertextWithTag: ct,
      key: aeadKey,
      nonce: iv,
    );
    return utf8.decode(plain);
  }

  static Future<String> encryptGroupFile(
    Uint8List groupKey,
    Uint8List bytes,
  ) async {
    final fileKey = generateGroupKey();
    final fileAeadKey = await CryptoAead.secretKeyFromBytes(fileKey);
    final enc = await CryptoAead.encryptAesGcm(bytes, key: fileAeadKey);
    final groupAeadKey = await CryptoAead.secretKeyFromBytes(groupKey);
    final wrappedEnc = await CryptoAead.encryptAesGcm(fileKey, key: groupAeadKey);
    final wrapped = {
      'iv': base64Encode(wrappedEnc.nonce),
      'ct': base64Encode(wrappedEnc.ciphertext),
    };
    return CryptoEnvelope.encode(CryptoEnvelope.fileAead1(
      wrappedKey: wrapped,
      nonce: enc.nonce,
      ciphertext: enc.ciphertext,
    ));
  }

  static Future<Uint8List> decryptGroupFile(
    Uint8List groupKey,
    String wire,
  ) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null ||
        envelope['scheme'] != CryptoConstants.schemeFileAead1) {
      throw ArgumentError('Invalid group file envelope');
    }
    final wrapped = envelope['wrappedKey'] as Map<String, dynamic>;
    final ivWrapped = base64Decode(wrapped['iv'] as String);
    final ctWrapped = base64Decode(wrapped['ct'] as String);
    final groupAeadKey = await CryptoAead.secretKeyFromBytes(groupKey);
    final fileKey = await CryptoAead.decryptAesGcm(
      ciphertextWithTag: ctWrapped,
      key: groupAeadKey,
      nonce: ivWrapped,
    );
    final nonce = base64Decode(envelope['nonce'] as String);
    final ciphertext = base64Decode(envelope['ciphertext'] as String);
    final fileAeadKey = await CryptoAead.secretKeyFromBytes(fileKey);
    return CryptoAead.decryptAesGcm(
      ciphertextWithTag: ciphertext,
      key: fileAeadKey,
      nonce: nonce,
    );
  }

  static Future<String> encryptGroupKeyForStorage(
    Uint8List groupKey,
    IdentityKeyPair identity, {
    IdentityPublicKeys? peer,
  }) async {
    final target = peer ??
        (identity.version == 3
            ? IdentityPublicKeys.v3(
                dsaPublic: identity.dsaPublic!,
                kemPublic: identity.kemPublic!,
                fingerprint: 'self',
              )
            : IdentityPublicKeys(
                signPublic: await identity.signPublicKey,
                agreePublic: await identity.agreePublicKey,
                fingerprint: 'self',
              ));
    final wrapped = await CryptoWire.wrapKeyForPeer(groupKey, identity, target);
    return CryptoEnvelope.encode({
      'crypto': identity.version == 3
          ? CryptoConstants.cryptoVersionV3
          : CryptoConstants.cryptoVersion,
      'wrappedKey': wrapped,
    });
  }

  static Future<Uint8List> decryptGroupKey(
    String wire,
    IdentityKeyPair identity,
  ) async {
    final parsed = jsonDecode(wire) as Map<String, dynamic>;
    final crypto = parsed['crypto'];
    if (crypto != CryptoConstants.cryptoVersion &&
        crypto != CryptoConstants.cryptoVersionV3) {
      throw ArgumentError('Invalid group key envelope');
    }
    final wrapped = parsed['wrappedKey'] as Map<String, dynamic>;
    return CryptoWire.unwrapKeyFromPeer(wrapped, identity);
  }

  /// Returns true when [wire] is a group-sender-key envelope.
  static bool isSenderKeyEnvelope(String wire) {
    final envelope = CryptoEnvelope.tryParse(wire);
    if (envelope == null) return false;
    final scheme = CryptoEnvelope.schemeOf(envelope);
    return scheme == CryptoConstants.schemeGroupSender1 ||
        scheme == CryptoConstants.schemeGroupSender2;
  }

  /// Sender-key message encryption (epoch key + sender id + index).
  static Future<String> encryptWithSenderKey({
    required Uint8List epochKey,
    required String groupId,
    required String senderId,
    required int messageIndex,
    required String plaintext,
    required IdentityKeyPair sender,
  }) async {
    final msgKey = await CryptoKdf.hkdf(
      sharedSecret: epochKey,
      info: utf8.encode(
        'prysm/group-sender/$senderId/$messageIndex',
      ),
      salt: _senderKeySalt,
      sha384: true,
    );
    final enc = await CryptoAead.encryptAesGcm(
      utf8.encode(plaintext),
      key: msgKey,
    );
    final iv = base64Encode(enc.nonce);
    final ct = base64Encode(enc.ciphertext);
    final signPayload = utf8.encode('$groupId|$senderId|$messageIndex|$iv|$ct');
    final signature = await sender.sign(
      signPayload,
      ctx: PqOps.ctxGroupSender,
    );
    return CryptoEnvelope.encode({
      'crypto': CryptoConstants.cryptoVersionV3,
      'scheme': CryptoConstants.schemeGroupSender2,
      'senderId': senderId,
      'index': messageIndex,
      'iv': iv,
      'ct': ct,
      'sig': base64Encode(signature),
    });
  }

  static Future<String> decryptWithSenderKey({
    required Uint8List epochKey,
    required String groupId,
    required String wire,
    required String transportSenderId,
    required IdentityPublicKeys senderKeys,
  }) async {
    final envelope = CryptoEnvelope.tryParse(wire);
    final scheme = envelope == null ? null : envelope['scheme'];
    if (envelope == null ||
        (scheme != CryptoConstants.schemeGroupSender1 &&
            scheme != CryptoConstants.schemeGroupSender2)) {
      throw ArgumentError('Invalid group sender envelope');
    }
    final senderId = envelope['senderId'] as String;
    if (senderId != transportSenderId) {
      throw ArgumentError('Sender id mismatch');
    }
    final index = envelope['index'] as int;
    final ivB64 = envelope['iv'] as String;
    final ctB64 = envelope['ct'] as String;
    final sigRaw = envelope['sig'] as String?;
    if (sigRaw == null) {
      throw ArgumentError('Missing group sender signature');
    }
    final signPayload =
        utf8.encode('$groupId|$senderId|$index|$ivB64|$ctB64');
    final sigBytes = base64Decode(sigRaw);
    final bool valid;
    if (scheme == CryptoConstants.schemeGroupSender2) {
      final dsa = senderKeys.dsaPublic;
      if (dsa == null) {
        throw ArgumentError('Invalid group sender signature');
      }
      valid = await PqOps.verify(
        dsa,
        signPayload,
        Uint8List.fromList(sigBytes),
        PqOps.ctxGroupSender,
      );
    } else {
      if (senderKeys.isV3) {
        throw const FormatException('v2 signature requires a v2 identity');
      }
      valid = await Ed25519().verify(
        signPayload,
        signature: Signature(sigBytes, publicKey: senderKeys.signPublic),
      );
    }
    if (!valid) {
      throw ArgumentError('Invalid group sender signature');
    }
    final iv = base64Decode(ivB64);
    final ct = base64Decode(ctB64);
    final msgKey = await CryptoKdf.hkdf(
      sharedSecret: epochKey,
      info: utf8.encode('prysm/group-sender/$senderId/$index'),
      salt: _senderKeySalt,
      sha384: scheme == CryptoConstants.schemeGroupSender2,
    );
    final plain = await CryptoAead.decryptAesGcm(
      ciphertextWithTag: ct,
      key: msgKey,
      nonce: iv,
    );
    return utf8.decode(plain);
  }
}
