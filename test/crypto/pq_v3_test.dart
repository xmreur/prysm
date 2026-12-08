import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prysm/crypto/crypto.dart';
import 'package:prysm/models/unlock_type.dart';
import 'package:prysm/util/key_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    CryptoKeyStore.setUseInMemoryStorageOnly(true);
  });

  tearDownAll(() {
    CryptoKeyStore.setUseInMemoryStorageOnly(false);
  });

  setUp(() {
    CryptoKeyStore.resetInMemoryStorageForTest();
  });

  test('ML-KEM-1024 shared secrets match and a flipped ciphertext does not',
      () async {
    final bob = await IdentityKeyPair.generate();
    final encapsulated = await PqOps.encapsulate(bob.kemPublic!);
    final opened = await PqOps.decapsulate(
      bob.kemSecret!,
      encapsulated.ciphertext,
    );
    expect(opened, encapsulated.sharedSecret);

    final aliceKey = await PqOps.aeadKey(
      encapsulated.sharedSecret,
      encapsulated.ciphertext,
      CryptoConstants.hkdfInfoDhAeadV3,
    );
    final bobKey = await PqOps.aeadKey(
      opened,
      encapsulated.ciphertext,
      CryptoConstants.hkdfInfoDhAeadV3,
    );
    expect(await aliceKey.extractBytes(), await bobKey.extractBytes());

    final flipped = Uint8List.fromList(encapsulated.ciphertext);
    flipped[0] ^= 0x01;
    final rejected = await PqOps.decapsulate(bob.kemSecret!, flipped);
    expect(rejected, isNot(encapsulated.sharedSecret));
  });

  test('ML-DSA-87 verifies in context and rejects a flipped byte or other ctx',
      () async {
    final id = await IdentityKeyPair.generate();
    final message = utf8.encode('prysm');
    final signature = await PqOps.sign(
      id.dsaSecret!,
      Uint8List.fromList(message),
      PqOps.ctxDm,
    );
    expect(
      await PqOps.verify(id.dsaPublic!, Uint8List.fromList(message), signature, PqOps.ctxDm),
      isTrue,
    );
    final flipped = Uint8List.fromList(signature);
    flipped[0] ^= 0x01;
    expect(
      await PqOps.verify(id.dsaPublic!, Uint8List.fromList(message), flipped, PqOps.ctxDm),
      isFalse,
    );
    expect(
      await PqOps.verify(
        id.dsaPublic!,
        Uint8List.fromList(message),
        signature,
        PqOps.ctxPeerProof,
      ),
      isFalse,
    );
  });

  test('v3 fingerprint is SHA-384 of the two public keys', () async {
    final id = await IdentityKeyPair.generate();
    final json = await id.toPublicJson();
    final sign = base64Decode(json['signPublic']! as String);
    final kem = base64Decode(json['kemPublic']! as String);
    final digest = sha384.convert([...sign, ...kem]);
    expect(json['fingerprint'], digest.toString());
    expect((json['fingerprint'] as String).length, isNot(64));
  });

  test('PQXDH roots match with and without a one-time prekey', () async {
    final bob = await IdentityKeyPair.generate();
    final bundle = await PrekeyBundle.generate(bob, persist: true);
    final bobPub = IdentityKeyPair.parsePublicJson(await bob.toPublicJson());

    final withOtk = await PrekeyBundle.sharedSecretAsInitiatorV3(
      peer: bobPub,
      peerBundle: bundle,
    );
    final opened = await PrekeyBundle.sharedSecretAsResponderV3(
      local: bob,
      kemCtSpk: base64Decode(withOtk.handshake['kemCtSpk']! as String),
      kemCtIk: base64Decode(withOtk.handshake['kemCtIk']! as String),
      kemCtOtk: base64Decode(withOtk.handshake['kemCtOtk']! as String),
      otkPub: base64Decode(withOtk.handshake['otkPub']! as String),
    );
    expect(opened, isNotNull);
    expect(withOtk.root, opened!.root);
    expect(withOtk.root.length, 32);

    final noOtk = PrekeyBundle.kem(
      signedPreKeyKem: bundle.signedPreKeyKem!,
      signedPreKeySignature: bundle.signedPreKeySignature,
    );
    final initNoOtk = await PrekeyBundle.sharedSecretAsInitiatorV3(
      peer: bobPub,
      peerBundle: noOtk,
    );
    expect(initNoOtk.handshake.containsKey('kemCtOtk'), isFalse);
    final openedNoOtk = await PrekeyBundle.sharedSecretAsResponderV3(
      local: bob,
      kemCtSpk: base64Decode(initNoOtk.handshake['kemCtSpk']! as String),
      kemCtIk: base64Decode(initNoOtk.handshake['kemCtIk']! as String),
    );
    expect(openedNoOtk, isNotNull);
    expect(initNoOtk.root, openedNoOtk!.root);
    expect(initNoOtk.root.length, 32);
  });

  test('ratchet-4 opens the first message and not the next under that key',
      () async {
    final bob = await IdentityKeyPair.generate();
    final bundle = await PrekeyBundle.generate(bob, persist: true);
    final bobPub = IdentityKeyPair.parsePublicJson(await bob.toPublicJson());
    final shared = await PrekeyBundle.sharedSecretAsInitiatorV3(
      peer: bobPub,
      peerBundle: bundle,
    );
    final init = await RatchetSession.initializeV4AsInitiator(shared.root);
    final resp = await RatchetSession.initializeV4AsResponder(shared.root);

    final first = await init.encryptMessage(
      utf8.encode('one'),
      handshake: shared.handshake,
    );
    final firstEnv = jsonDecode(first.wire) as Map<String, dynamic>;
    firstEnv['handshake'] = shared.handshake;
    final plain = await resp.decryptMessage(jsonEncode(firstEnv));
    expect(utf8.decode(plain), 'one');

    final second = await init.encryptMessage(utf8.encode('two'));
    final secondEnv = jsonDecode(second.wire) as Map<String, dynamic>;
    final rebound = Map<String, dynamic>.from(firstEnv);
    rebound['ciphertext'] = secondEnv['ciphertext'];
    rebound['nonce'] = secondEnv['nonce'];
    final probe = await RatchetSession.initializeV4AsResponder(shared.root);
    expect(
      () => probe.decryptMessage(jsonEncode(rebound)),
      throwsA(anything),
    );
  });

  test('v3 peer proof verifies and a 64-byte signature does not', () async {
    final alice = await IdentityKeyPair.generate();
    final peer = IdentityKeyPair.parsePublicJson(await alice.toPublicJson());
    final now = DateTime.now().millisecondsSinceEpoch;
    final signature = await PeerProof.sign(
      context: PeerProof.syncHintContext,
      senderOnion: 'alice.onion',
      receiverOnion: 'bob.onion',
      timestampMs: now,
      identity: alice,
    );
    expect(
      await PeerProof.verify(
        context: PeerProof.syncHintContext,
        senderOnion: 'alice.onion',
        receiverOnion: 'bob.onion',
        timestampMs: now,
        signature: signature,
        peer: peer,
      ),
      isTrue,
    );
    expect(
      await PeerProof.verify(
        context: PeerProof.syncHintContext,
        senderOnion: 'alice.onion',
        receiverOnion: 'bob.onion',
        timestampMs: now,
        signature: base64Encode(List.filled(64, 7)),
        peer: peer,
      ),
      isFalse,
    );
  });

  test('unlock upgrades a v2 identity and keeps the old envelope', () async {
    final v2 = await IdentityKeyPair.generateV2();
    final sender = await IdentityKeyPair.generateV2();
    final localPub = IdentityKeyPair.parsePublicJson(await v2.toPublicJson());
    final senderPub = IdentityKeyPair.parsePublicJson(
      await sender.toPublicJson(),
    );
    final stored = await CryptoWire.encryptSignedTextForPeer(
      'before',
      sender,
      localPub,
    );
    const passphrase = 'correct horse battery staple';
    await CryptoKeyStore.persistIdentity(passphrase: passphrase, identity: v2);

    final km = KeyManager();
    final ok = await km.unlockWithPassphrase(
      passphrase,
      type: UnlockType.passphrase,
    );
    expect(ok, isTrue);
    expect(km.identity.version, 3);
    expect(km.identity.legacy, isNotNull);

    final plain = await CryptoWire.decryptSignedTextFromPeer(
      stored,
      km.identity,
      senderPub,
    );
    expect(plain, 'before');

    final peer = await IdentityKeyPair.generate();
    final peerPub = IdentityKeyPair.parsePublicJson(await peer.toPublicJson());
    final outbound = await CryptoWire.encryptSignedTextForPeer(
      'after',
      km.identity,
      peerPub,
    );
    final envelope = jsonDecode(outbound) as Map<String, dynamic>;
    expect(envelope['crypto'], CryptoConstants.cryptoVersionV3);
    expect(envelope['scheme'], CryptoConstants.schemeDmSigned3);
  });
}
