import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

/// Version 1 envelope: identifier, random salt, GCM nonce, ciphertext, tag.
/// The complete header is authenticated as associated data. The plaintext
/// payload is a ZIP, staged privately until tag verification succeeds.
class BackupEncryption {
  static const _magic = [73, 78, 86, 68, 66, 69, 78, 67, 1]; // INVDBENC v1
  static const _saltLength = 16;
  static const _nonceLength = 12;
  static const _tagLength = 16;
  static const _headerLength = 9 + _saltLength + _nonceLength;
  static final _cipher = AesGcm.with256bits();

  static Future<bool> isEncrypted(File file) async {
    final stream = await file.open();
    try {
      final prefix = await stream.read(_magic.length - 1);
      return _startsWith(prefix, _magic.take(_magic.length - 1));
    } finally {
      await stream.close();
    }
  }

  static bool _startsWith(List<int> bytes, Iterable<int> prefix) {
    var index = 0;
    for (final value in prefix) {
      if (index >= bytes.length || bytes[index++] != value) return false;
    }
    return true;
  }

  static Future<SecretKey> _key(String passphrase, List<int> salt) =>
      Pbkdf2.hmacSha256(iterations: 600000, bits: 256)
          .deriveKeyFromPassword(password: passphrase, nonce: salt);

  static Future<void> encrypt(File source, File output, String passphrase) {
    if (passphrase.isEmpty) {
      throw ArgumentError('Set a recovery passphrase first.');
    }
    final from = source.path;
    final to = output.path;
    return Isolate.run(() => _encrypt(from, to, passphrase));
  }

  static Future<void> _encrypt(
      String from, String to, String passphrase) async {
    final random = Random.secure();
    final salt = List.generate(_saltLength, (_) => random.nextInt(256));
    final nonce = _cipher.newNonce();
    final header = [..._magic, ...salt, ...nonce];
    final key = await _key(passphrase, salt);
    final sink = File(to).openWrite();
    try {
      sink.add(header);
      late Mac tag;
      await sink.addStream(_cipher.encryptStream(File(from).openRead(),
          secretKey: key,
          nonce: nonce,
          aad: header,
          onMac: (mac) => tag = mac));
      sink.add(tag.bytes);
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  static Future<void> decrypt(File source, File output, String passphrase) {
    final from = source.path;
    final to = output.path;
    return Isolate.run(() => _decrypt(from, to, passphrase));
  }

  static Future<void> _decrypt(
      String from, String to, String passphrase) async {
    final file = File(from);
    final length = await file.length();
    if (length <= _headerLength + _tagLength) {
      throw const FormatException('Incomplete encrypted backup.');
    }
    final reader = await file.open();
    late List<int> header;
    late Mac tag;
    try {
      header = await reader.read(_headerLength);
      if (!_startsWith(header, _magic)) {
        throw const FormatException('Unsupported encrypted backup version.');
      }
      await reader.setPosition(length - _tagLength);
      tag = Mac(await reader.read(_tagLength));
    } finally {
      await reader.close();
    }

    final salt = header.sublist(_magic.length, _magic.length + _saltLength);
    final nonce = header.sublist(_magic.length + _saltLength);
    final key = await _key(passphrase, salt);
    final sink = File(to).openWrite();
    try {
      try {
        await sink.addStream(_cipher.decryptStream(
          file.openRead(_headerLength, length - _tagLength),
          secretKey: key,
          nonce: nonce,
          mac: tag,
          aad: header,
        ));
        await sink.flush();
      } finally {
        await sink.close();
      }
    } on SecretBoxAuthenticationError {
      await File(to).delete();
      throw const FormatException(
          'Incorrect recovery passphrase or damaged backup.');
    }
  }
}
