import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:prysm/crypto/constants.dart';
import 'package:prysm/crypto/pq_ops.dart';

/// v2 is Ed25519 + X25519. v3 is ML-DSA-87 + ML-KEM-1024.
class IdentityKeyPair {
  IdentityKeyPair({
    required SimpleKeyPair signKeyPair,
    required SimpleKeyPair agreeKeyPair,
  }) : version = 2,
       legacy = null,
       dsaPublic = null,
       dsaSecret = null,
       kemPublic = null,
       kemSecret = null,
       _signKeyPair = signKeyPair,
       _agreeKeyPair = agreeKeyPair;

  IdentityKeyPair.v3({
    required Uint8List dsaPublic,
    required Uint8List dsaSecret,
    required Uint8List kemPublic,
    required Uint8List kemSecret,
    this.legacy,
  }) : version = 3,
       dsaPublic = dsaPublic,
       dsaSecret = dsaSecret,
       kemPublic = kemPublic,
       kemSecret = kemSecret,
       _signKeyPair = null,
       _agreeKeyPair = null;

  final int version;

  /// v2 identity retained after an in-place upgrade. Null on a fresh v3 key.
  IdentityKeyPair? legacy;

  final Uint8List? dsaPublic;
  final Uint8List? dsaSecret;
  final Uint8List? kemPublic;
  final Uint8List? kemSecret;

  final SimpleKeyPair? _signKeyPair;
  final SimpleKeyPair? _agreeKeyPair;

  static final Ed25519 _ed25519 = Ed25519();
  static final X25519 _x25519 = X25519();

  SimpleKeyPair get signKeyPair {
    final key = _signKeyPair;
    if (key == null) {
      throw StateError('v3 identity has no Ed25519 key');
    }
    return key;
  }

  SimpleKeyPair get agreeKeyPair {
    final key = _agreeKeyPair;
    if (key == null) {
      throw StateError('v3 identity has no X25519 key');
    }
    return key;
  }

  /// Fresh ML-DSA-87 + ML-KEM-1024 identity. No legacy v2 key.
  static Future<IdentityKeyPair> generate() async {
    final dsa = await PqOps.generateDsa();
    final kem = await PqOps.generateKem();
    return IdentityKeyPair.v3(
      dsaPublic: dsa.publicKey,
      dsaSecret: dsa.secretKey,
      kemPublic: kem.publicKey,
      kemSecret: kem.secretKey,
    );
  }

  /// Ed25519 + X25519 identity. Used to build a pre-upgrade keystore.
  static Future<IdentityKeyPair> generateV2() async {
    final signKeyPair = await _ed25519.newKeyPair();
    final agreeKeyPair = await _x25519.newKeyPair();
    return IdentityKeyPair(
      signKeyPair: signKeyPair,
      agreeKeyPair: agreeKeyPair,
    );
  }

  Future<SimplePublicKey> get signPublicKey async {
    if (version != 2) {
      throw StateError('v3 identity has no Ed25519 sign public');
    }
    return _signKeyPair!.extractPublicKey();
  }

  Future<SimplePublicKey> get agreePublicKey async {
    if (version != 2) {
      throw StateError('v3 identity has no X25519 agree public');
    }
    return _agreeKeyPair!.extractPublicKey();
  }

  Future<Uint8List> signPublicKeyBytes() async {
    if (version == 3) return Uint8List.fromList(dsaPublic!);
    final pub = await signPublicKey;
    return Uint8List.fromList(pub.bytes);
  }

  Future<Uint8List> agreePublicKeyBytes() async {
    if (version == 3) return Uint8List.fromList(kemPublic!);
    final pub = await agreePublicKey;
    return Uint8List.fromList(pub.bytes);
  }

  Future<Map<String, dynamic>> toPublicJson() async {
    if (version == 3) {
      final signBytes = dsaPublic!;
      final kemBytes = kemPublic!;
      return {
        'crypto': CryptoConstants.cryptoVersionV3,
        'signPublic': base64Encode(signBytes),
        'kemPublic': base64Encode(kemBytes),
        'fingerprint': fingerprintV3(signBytes, kemBytes),
      };
    }
    final signBytes = await signPublicKeyBytes();
    final agreeBytes = await agreePublicKeyBytes();
    return {
      'crypto': CryptoConstants.cryptoVersion,
      'signPublic': base64Encode(signBytes),
      'agreePublic': base64Encode(agreeBytes),
      'fingerprint': fingerprintFromPublicKeys(signBytes, agreeBytes),
    };
  }

  static String fingerprintFromPublicKeys(
    Uint8List signPublic,
    Uint8List agreePublic,
  ) {
    final digest = dart_crypto.sha256.convert([...signPublic, ...agreePublic]);
    return digest.toString();
  }

  static String fingerprintV3(Uint8List signPublic, Uint8List kemPublic) {
    final digest = dart_crypto.sha384.convert([...signPublic, ...kemPublic]);
    return digest.toString();
  }

  static String fingerprintFromPublicJson(Map<String, dynamic> json) {
    if (json['crypto'] == CryptoConstants.cryptoVersionV3) {
      final sign = base64Decode(json['signPublic'] as String);
      final kem = base64Decode(json['kemPublic'] as String);
      return fingerprintV3(Uint8List.fromList(sign), Uint8List.fromList(kem));
    }
    final sign = base64Decode(json['signPublic'] as String);
    final agree = base64Decode(json['agreePublic'] as String);
    return fingerprintFromPublicKeys(
      Uint8List.fromList(sign),
      Uint8List.fromList(agree),
    );
  }

  static IdentityPublicKeys parsePublicJson(Map<String, dynamic> json) {
    final crypto = json['crypto'];
    if (crypto == CryptoConstants.cryptoVersionV3) {
      final signBytes = base64Decode(json['signPublic'] as String);
      final kemBytes = base64Decode(json['kemPublic'] as String);
      if (signBytes.length != PqOps.dsaPublicBytes ||
          kemBytes.length != PqOps.kemPublicBytes) {
        throw const FormatException('Unsupported identity crypto version');
      }
      final sign = Uint8List.fromList(signBytes);
      final kem = Uint8List.fromList(kemBytes);
      final computed = fingerprintV3(sign, kem);
      final wireFingerprint = json['fingerprint'] as String?;
      if (wireFingerprint != null && wireFingerprint != computed) {
        throw const FormatException(
          'Identity fingerprint does not match public keys',
        );
      }
      return IdentityPublicKeys.v3(
        dsaPublic: sign,
        kemPublic: kem,
        fingerprint: computed,
      );
    }
    if (crypto != CryptoConstants.cryptoVersion) {
      throw const FormatException('Unsupported identity crypto version');
    }
    final signBytes = base64Decode(json['signPublic'] as String);
    final agreeBytes = base64Decode(json['agreePublic'] as String);
    final computed = fingerprintFromPublicKeys(
      Uint8List.fromList(signBytes),
      Uint8List.fromList(agreeBytes),
    );
    final wireFingerprint = json['fingerprint'] as String?;
    if (wireFingerprint != null && wireFingerprint != computed) {
      throw const FormatException(
        'Identity fingerprint does not match public keys',
      );
    }
    return IdentityPublicKeys(
      signPublic: SimplePublicKey(signBytes, type: KeyPairType.ed25519),
      agreePublic: SimplePublicKey(agreeBytes, type: KeyPairType.x25519),
      fingerprint: computed,
    );
  }

  static IdentityPublicKeys? tryParsePublicJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty || raw == 'NONE') return null;
    final trimmed = raw.trimLeft();
    if (!trimmed.startsWith('{')) return null;
    try {
      final parsed = jsonDecode(raw);
      if (parsed is! Map<String, dynamic>) return null;
      return parsePublicJson(parsed);
    } catch (_) {
      return null;
    }
  }

  /// First non-empty stored identity payload from [identityJson] or legacy
  /// [publicKeyPem] column values.
  static String? storedPeerIdentityRaw(
    String? identityJson,
    String? publicKeyPem,
  ) {
    for (final raw in [identityJson, publicKeyPem]) {
      if (raw == null) continue;
      final trimmed = raw.trim();
      if (trimmed.isEmpty || trimmed == 'NONE') continue;
      return raw;
    }
    return null;
  }

  Future<Map<String, dynamic>> toPrivateJson() async {
    if (version == 3) {
      return {
        'keystore': CryptoConstants.keystoreVersionV3,
        'dsaPublic': base64Encode(dsaPublic!),
        'dsaSecret': base64Encode(dsaSecret!),
        'kemPublic': base64Encode(kemPublic!),
        'kemSecret': base64Encode(kemSecret!),
        if (legacy != null) 'legacyV2': await legacy!.toPrivateJson(),
      };
    }
    final signPrivate = await signKeyPair.extractPrivateKeyBytes();
    final agreePrivate = await agreeKeyPair.extractPrivateKeyBytes();
    final signPub = await signPublicKeyBytes();
    final agreePub = await agreePublicKeyBytes();
    return {
      'keystore': CryptoConstants.keystoreVersion,
      'signPrivate': base64Encode(signPrivate),
      'agreePrivate': base64Encode(agreePrivate),
      'signPublic': base64Encode(signPub),
      'agreePublic': base64Encode(agreePub),
    };
  }

  static Future<IdentityKeyPair> fromPrivateJson(
    Map<String, dynamic> json,
  ) async {
    final keystore = json['keystore'];
    if (keystore == CryptoConstants.keystoreVersionV3) {
      final dsaPublic = Uint8List.fromList(
        base64Decode(json['dsaPublic'] as String),
      );
      final dsaSecret = Uint8List.fromList(
        base64Decode(json['dsaSecret'] as String),
      );
      final kemPublic = Uint8List.fromList(
        base64Decode(json['kemPublic'] as String),
      );
      final kemSecret = Uint8List.fromList(
        base64Decode(json['kemSecret'] as String),
      );
      if (!PqOps.publicMatchesSecrets(
        dsaPublic: dsaPublic,
        dsaSecret: dsaSecret,
        kemPublic: kemPublic,
        kemSecret: kemSecret,
      )) {
        throw const FormatException('Identity key mismatch');
      }
      IdentityKeyPair? legacy;
      final legacyRaw = json['legacyV2'];
      if (legacyRaw is Map<String, dynamic>) {
        legacy = await fromPrivateJson(legacyRaw);
      } else if (legacyRaw is Map) {
        legacy = await fromPrivateJson(Map<String, dynamic>.from(legacyRaw));
      }
      return IdentityKeyPair.v3(
        dsaPublic: dsaPublic,
        dsaSecret: dsaSecret,
        kemPublic: kemPublic,
        kemSecret: kemSecret,
        legacy: legacy,
      );
    }
    if (keystore != CryptoConstants.keystoreVersion) {
      throw const FormatException('Unsupported keystore version');
    }
    final signPrivate = base64Decode(json['signPrivate'] as String);
    final agreePrivate = base64Decode(json['agreePrivate'] as String);
    final signPublic = base64Decode(json['signPublic'] as String);
    final agreePublic = base64Decode(json['agreePublic'] as String);

    final signKeyPair = await _ed25519.newKeyPairFromSeed(signPrivate);
    final agreeKeyPair = await _x25519.newKeyPairFromSeed(agreePrivate);

    final derivedSignPub = await signKeyPair.extractPublicKey();
    final derivedAgreePub = await agreeKeyPair.extractPublicKey();
    if (!_bytesEqual(derivedSignPub.bytes, signPublic) ||
        !_bytesEqual(derivedAgreePub.bytes, agreePublic)) {
      throw const FormatException('Identity key mismatch');
    }

    return IdentityKeyPair(
      signKeyPair: signKeyPair,
      agreeKeyPair: agreeKeyPair,
    );
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// v3 signs with ML-DSA-87 under [ctx]. A v2 key throws.
  Future<Uint8List> sign(List<int> message, {required String ctx}) {
    if (version != 3) {
      throw StateError('v2 identity cannot sign');
    }
    return PqOps.sign(dsaSecret!, message, ctx);
  }

  static Future<bool> verify(List<int> message, Signature signature) {
    return _ed25519.verify(message, signature: signature);
  }
}

class IdentityPublicKeys {
  const IdentityPublicKeys({
    required SimplePublicKey signPublic,
    required SimplePublicKey agreePublic,
    required this.fingerprint,
  }) : crypto = CryptoConstants.cryptoVersion,
       dsaPublic = null,
       kemPublic = null,
       _signPublic = signPublic,
       _agreePublic = agreePublic;

  const IdentityPublicKeys.v3({
    required Uint8List dsaPublic,
    required Uint8List kemPublic,
    required this.fingerprint,
  }) : crypto = CryptoConstants.cryptoVersionV3,
       dsaPublic = dsaPublic,
       kemPublic = kemPublic,
       _signPublic = null,
       _agreePublic = null;

  final String crypto;
  final Uint8List? dsaPublic;
  final Uint8List? kemPublic;
  final String fingerprint;
  final SimplePublicKey? _signPublic;
  final SimplePublicKey? _agreePublic;

  bool get isV3 => crypto == CryptoConstants.cryptoVersionV3;

  SimplePublicKey get signPublic {
    final key = _signPublic;
    if (key == null) {
      throw StateError('v3 identity has no Ed25519 sign public');
    }
    return key;
  }

  SimplePublicKey get agreePublic {
    final key = _agreePublic;
    if (key == null) {
      throw StateError('v3 identity has no X25519 agree public');
    }
    return key;
  }

  IdentityPublicKeys withFingerprint(String fingerprint) {
    if (isV3) {
      return IdentityPublicKeys.v3(
        dsaPublic: dsaPublic!,
        kemPublic: kemPublic!,
        fingerprint: fingerprint,
      );
    }
    return IdentityPublicKeys(
      signPublic: signPublic,
      agreePublic: agreePublic,
      fingerprint: fingerprint,
    );
  }

  Map<String, dynamic> toJson() {
    if (isV3) {
      return {
        'crypto': CryptoConstants.cryptoVersionV3,
        'signPublic': base64Encode(dsaPublic!),
        'kemPublic': base64Encode(kemPublic!),
        'fingerprint': fingerprint,
      };
    }
    return {
      'crypto': CryptoConstants.cryptoVersion,
      'signPublic': base64Encode(signPublic.bytes),
      'agreePublic': base64Encode(agreePublic.bytes),
      'fingerprint': fingerprint,
    };
  }

  String toJsonString() => jsonEncode(toJson());
}
