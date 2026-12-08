import 'dart:isolate';
import 'dart:typed_data';

import 'package:prysm/crypto/identity.dart';
import 'package:prysm/crypto/wire.dart';

/// Encrypts a file payload off the UI isolate.
Future<Map<String, String>> encryptFileInBackground({
  required Uint8List bytes,
  required Map<String, dynamic> identityPrivateJson,
  required Uint8List peerKemPublic,
  required Uint8List peerDsaPublic,
  required String peerFingerprint,
}) {
  return Isolate.run(
    () => _encryptFileIsolate(
      bytes: bytes,
      identityPrivateJson: identityPrivateJson,
      peerKemPublic: peerKemPublic,
      peerDsaPublic: peerDsaPublic,
      peerFingerprint: peerFingerprint,
    ),
  );
}

Future<Map<String, String>> _encryptFileIsolate({
  required Uint8List bytes,
  required Map<String, dynamic> identityPrivateJson,
  required Uint8List peerKemPublic,
  required Uint8List peerDsaPublic,
  required String peerFingerprint,
}) async {
  final identity = await IdentityKeyPair.fromPrivateJson(identityPrivateJson);
  final peer = IdentityPublicKeys.v3(
    dsaPublic: peerDsaPublic,
    kemPublic: peerKemPublic,
    fingerprint: peerFingerprint,
  );
  final result = await CryptoWire.encryptFile(bytes, identity, peer);
  return {
    'peerPayload': result.peerPayload,
    'selfPayload': result.selfPayload,
  };
}

Future<Map<String, dynamic>> identityPrivateJsonForIsolate(
  IdentityKeyPair identity,
) =>
    identity.toPrivateJson();
