import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Noise_NNpsk0_25519_AESGCM_SHA256, revision 34.
/// Crypto primitives are supplied by cryptography. State transitions follow
/// https://noiseprotocol.org/noise.html sections 5, 9 and 12.
class NoiseSession {
  NoiseSession._(this.initiator, this._ephemeral);

  final bool initiator;
  SimpleKeyPair? _ephemeral;
  late List<int> _hash;
  late List<int> _chain;
  late _NoiseCipher _handshake;
  _NoiseCipher? _send;
  _NoiseCipher? _receive;
  int _step = 0;

  static Future<NoiseSession> create({
    required bool initiator,
    required List<int> psk,
    required List<int> prologue,
    SimpleKeyPair? ephemeral,
  }) async {
    if (psk.length != 32) throw ArgumentError('PSK must contain 32 bytes');
    final state = NoiseSession._(
      initiator,
      ephemeral ?? await X25519().newKeyPair(),
    );
    final name = utf8.encode('Noise_NNpsk0_25519_AESGCM_SHA256');
    state._hash =
        name.length <= 32
            ? [...name, ...List.filled(32 - name.length, 0)]
            : await _sha(name);
    state._chain = List.of(state._hash);
    await state._mixHash(prologue);
    final keys = await _hkdf(state._chain, psk, 3);
    state._chain = keys[0];
    await state._mixHash(keys[1]);
    state._handshake = _NoiseCipher(keys[2]);
    return state;
  }

  Future<Uint8List> writeHandshake([List<int> plaintext = const []]) async {
    if (plaintext.length > 65487) {
      throw ArgumentError('Noise handshake payload is too large');
    }
    if ((initiator && _step != 0) || (!initiator && _step != 1)) {
      throw StateError('Unexpected Noise handshake write');
    }
    final publicKey = await _ephemeral!.extractPublicKey();
    await _mixHash(publicKey.bytes);
    await _mixKey(publicKey.bytes); // PSK patterns mix every e into ck.
    if (!initiator) await _mixDh();
    final payload = await _handshake.encrypt(plaintext, _hash);
    await _mixHash(payload);
    _step++;
    if (_step == 2) await _split();
    return Uint8List.fromList([...publicKey.bytes, ...payload]);
  }

  List<int>? _remote;

  Future<Uint8List> readHandshake(List<int> message) async {
    if ((initiator && _step != 1) ||
        (!initiator && _step != 0) ||
        message.length < 48 ||
        message.length > 65535) {
      throw const FormatException('Invalid Noise handshake');
    }
    _remote = message.sublist(0, 32);
    await _mixHash(_remote!);
    await _mixKey(_remote!);
    if (initiator) await _mixDh();
    final encrypted = message.sublist(32);
    final payload = await _handshake.decrypt(encrypted, _hash);
    await _mixHash(encrypted);
    _step++;
    if (_step == 2) await _split();
    return Uint8List.fromList(payload);
  }

  Future<void> _mixDh() async {
    final secret = await X25519().sharedSecretKey(
      keyPair: _ephemeral!,
      remotePublicKey: SimplePublicKey(_remote!, type: KeyPairType.x25519),
    );
    final bytes = await secret.extractBytes();
    if (bytes.every((byte) => byte == 0)) {
      throw const FormatException('Invalid X25519 key');
    }
    await _mixKey(bytes);
  }

  Future<void> _mixHash(List<int> data) async =>
      _hash = await _sha([..._hash, ...data]);

  Future<void> _mixKey(List<int> input) async {
    final keys = await _hkdf(_chain, input, 2);
    _chain = keys[0];
    _handshake = _NoiseCipher(keys[1]);
  }

  Future<void> _split() async {
    final keys = await _hkdf(_chain, const [], 2);
    _send = _NoiseCipher(keys[initiator ? 0 : 1]);
    _receive = _NoiseCipher(keys[initiator ? 1 : 0]);
    _ephemeral = null;
    _remote = null;
    _chain = const [];
  }

  Future<Uint8List> encrypt(List<int> plaintext) async {
    if (_step != 2 || plaintext.length > 65519) {
      throw StateError('Invalid Noise transport write');
    }
    return Uint8List.fromList(await _send!.encrypt(plaintext, const []));
  }

  Future<Uint8List> decrypt(List<int> ciphertext) async {
    if (_step != 2 || ciphertext.length < 16 || ciphertext.length > 65535) {
      throw const FormatException('Invalid Noise transport record');
    }
    return Uint8List.fromList(await _receive!.decrypt(ciphertext, const []));
  }
}

Future<List<int>> _sha(List<int> input) async =>
    (await Sha256().hash(input)).bytes;

Future<List<int>> _hmac(List<int> key, List<int> input) async =>
    (await Hmac.sha256().calculateMac(input, secretKey: SecretKey(key))).bytes;

Future<List<List<int>>> _hkdf(
  List<int> chain,
  List<int> input,
  int count,
) async {
  final temporary = await _hmac(chain, input);
  final output = <List<int>>[];
  var previous = <int>[];
  for (var i = 1; i <= count; i++) {
    previous = await _hmac(temporary, [...previous, i]);
    output.add(previous);
  }
  return output;
}

class _NoiseCipher {
  _NoiseCipher(List<int> key) : _key = SecretKey(key);
  final SecretKey _key;
  int _counter = 0;

  List<int> _nonce() {
    // A bounded session never approaches Noise's reserved 2^64-1 nonce.
    if (_counter >= 0xffffffff) throw StateError('Noise session exhausted');
    return (ByteData(12)
      ..setUint64(4, _counter, Endian.big)).buffer.asUint8List();
  }

  Future<List<int>> encrypt(List<int> plaintext, List<int> aad) async {
    final box = await AesGcm.with256bits().encrypt(
      plaintext,
      secretKey: _key,
      nonce: _nonce(),
      aad: aad,
    );
    _counter++;
    return [...box.cipherText, ...box.mac.bytes];
  }

  Future<List<int>> decrypt(List<int> ciphertext, List<int> aad) async {
    if (ciphertext.length < 16) {
      throw const FormatException('Missing authentication tag');
    }
    final plaintext = await AesGcm.with256bits().decrypt(
      SecretBox(
        ciphertext.sublist(0, ciphertext.length - 16),
        nonce: _nonce(),
        mac: Mac(ciphertext.sublist(ciphertext.length - 16)),
      ),
      secretKey: _key,
      aad: aad,
    );
    _counter++;
    return plaintext;
  }
}
