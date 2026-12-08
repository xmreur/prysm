import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:pqcrypto/pqcrypto.dart';

/// ML-KEM-1024 and ML-DSA-87. The only file that imports `package:pqcrypto`.
class PqOps {
  PqOps._();

  static const int kemPublicBytes = 1568;
  static const int kemSecretBytes = 3168;
  static const int kemCiphertextBytes = 1568;
  static const int kemSharedBytes = 32;
  static const int dsaPublicBytes = 2592;
  static const int dsaSecretBytes = 4896;
  static const int dsaSignatureBytes = 4627;

  static const String ctxPeerProof = 'prysm-peer-proof-v3';
  static const String ctxDm = 'prysm-dm-v3';
  static const String ctxPrekey = 'prysm-prekey-v3';
  static const String ctxControl = 'prysm-control-v3';
  static const String ctxFile = 'prysm-file-v3';
  static const String ctxGroupSender = 'prysm-group-sender-v3';
  static const String rootInfo = 'prysm/pqxdh-1';

  static Future<({Uint8List publicKey, Uint8List secretKey})> generateKem() async {
    final parts = await compute(_generateKem, 0);
    return (publicKey: parts[0], secretKey: parts[1]);
  }

  static Future<({Uint8List publicKey, Uint8List secretKey})> generateDsa() async {
    final parts = await compute(_generateDsa, 0);
    return (publicKey: parts[0], secretKey: parts[1]);
  }

  static Future<({Uint8List ciphertext, Uint8List sharedSecret})> encapsulate(
    Uint8List publicKey,
  ) async {
    if (publicKey.length != kemPublicBytes) {
      throw FormatException(
        'Invalid ML-KEM public key length: ${publicKey.length}',
      );
    }
    final parts = await compute(_encapsulate, publicKey);
    return (ciphertext: parts[0], sharedSecret: parts[1]);
  }

  static Future<Uint8List> decapsulate(
    Uint8List secretKey,
    Uint8List ciphertext,
  ) async {
    if (secretKey.length != kemSecretBytes) {
      throw FormatException(
        'Invalid ML-KEM secret key length: ${secretKey.length}',
      );
    }
    if (ciphertext.length != kemCiphertextBytes) {
      throw FormatException(
        'Invalid ML-KEM ciphertext length: ${ciphertext.length}',
      );
    }
    try {
      return await compute(
        _decapsulate,
        <Uint8List>[secretKey, ciphertext],
      );
    } on ArgumentError {
      throw const FormatException('Invalid ML-KEM ciphertext');
    }
  }

  static Future<Uint8List> sign(
    Uint8List secretKey,
    List<int> message,
    String ctx,
  ) {
    if (secretKey.length != dsaSecretBytes) {
      throw FormatException(
        'Invalid ML-DSA secret key length: ${secretKey.length}',
      );
    }
    return compute(
      _sign,
      <Object>[secretKey, Uint8List.fromList(message), ctx],
    );
  }

  /// Wrong lengths, malformed keys, and a library rejection all return false.
  static Future<bool> verify(
    Uint8List publicKey,
    List<int> message,
    Uint8List signature,
    String ctx,
  ) async {
    if (publicKey.length != dsaPublicBytes ||
        signature.length != dsaSignatureBytes) {
      return false;
    }
    try {
      return await compute(
        _verify,
        <Object>[
          publicKey,
          Uint8List.fromList(message),
          signature,
          ctx,
        ],
      );
    } catch (_) {
      return false;
    }
  }

  static Future<SecretKey> aeadKey(
    Uint8List sharedSecret,
    Uint8List ciphertext,
    String infoLabel,
  ) {
    final hkdf = Hkdf(hmac: Hmac.sha384(), outputLength: 32);
    return hkdf.deriveKey(
      secretKey: SecretKey(sharedSecret),
      info: utf8.encode(infoLabel),
      nonce: ciphertext,
    );
  }

  static Future<Uint8List> rootKey(
    List<Uint8List> sharedSecrets,
    List<Uint8List> ciphertexts,
  ) async {
    final ikm = BytesBuilder(copy: false);
    for (final secret in sharedSecrets) {
      ikm.add(secret);
    }
    final salt = BytesBuilder(copy: false);
    for (final ciphertext in ciphertexts) {
      salt.add(ciphertext);
    }
    final hkdf = Hkdf(hmac: Hmac.sha384(), outputLength: 32);
    final key = await hkdf.deriveKey(
      secretKey: SecretKey(ikm.takeBytes()),
      info: utf8.encode(rootInfo),
      nonce: salt.takeBytes(),
    );
    return Uint8List.fromList(await key.extractBytes());
  }

  /// Secret-key encodings embed a commitment to the public key.
  static bool publicMatchesSecrets({
    required Uint8List dsaPublic,
    required Uint8List dsaSecret,
    required Uint8List kemPublic,
    required Uint8List kemSecret,
  }) {
    if (dsaPublic.length != dsaPublicBytes ||
        dsaSecret.length != dsaSecretBytes ||
        kemPublic.length != kemPublicBytes ||
        kemSecret.length != kemSecretBytes) {
      return false;
    }
    final tr = dsaSecret.sublist(64, 128);
    final hash = Shake256.shake(dsaPublic, 64);
    if (!_bytesEqual(tr, hash)) return false;
    const kemPublicOffset = 1536;
    final embedded = kemSecret.sublist(
      kemPublicOffset,
      kemPublicOffset + kemPublicBytes,
    );
    return _bytesEqual(embedded, kemPublic);
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

List<Uint8List> _generateKem(int _) {
  final (publicKey, secretKey) = PqcKem.kyber1024.generateKeyPair();
  return <Uint8List>[publicKey, secretKey];
}

List<Uint8List> _generateDsa(int _) {
  final (publicKey, secretKey) = MlDsa.generateKeyPair(DilithiumParams.mlDsa87);
  return <Uint8List>[publicKey, secretKey];
}

List<Uint8List> _encapsulate(Uint8List publicKey) {
  final (ciphertext, sharedSecret) =
      PqcKem.kyber1024.encapsulate(publicKey);
  return <Uint8List>[ciphertext, sharedSecret];
}

Uint8List _decapsulate(List<Uint8List> args) {
  return PqcKem.kyber1024.decapsulate(args[0], args[1]);
}

Uint8List _sign(List<Object> args) {
  return MlDsa.sign(
    args[0] as Uint8List,
    args[1] as Uint8List,
    DilithiumParams.mlDsa87,
    ctx: utf8.encode(args[2] as String),
  );
}

bool _verify(List<Object> args) {
  try {
    return MlDsa.verify(
      args[0] as Uint8List,
      args[1] as Uint8List,
      args[2] as Uint8List,
      DilithiumParams.mlDsa87,
      ctx: utf8.encode(args[3] as String),
    );
  } catch (_) {
    return false;
  }
}
