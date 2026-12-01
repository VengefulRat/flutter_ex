import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lore/services/crypto_service.dart';
import 'package:lore/services/room_story_cipher.dart';

void main() {
  test(
    'existing room ciphertext remains compatible with the shared cipher',
    () async {
      final service = CryptoService();
      final cipher = AesGcm.with256bits();
      final key = SecretKey(List.generate(32, (index) => index));
      const text = 'A story with punctuation and a newline.\nNext paragraph.';
      final legacy = await cipher.encrypt(
        utf8.encode(text),
        secretKey: key,
        nonce: List.generate(12, (index) => index),
      );
      expect(
        await service.decryptContent(
          cipherB64: base64.encode(legacy.cipherText + legacy.mac.bytes),
          ivB64: base64.encode(legacy.nonce),
          sessionKey: key,
        ),
        text,
      );

      final current = await service.encryptContent(text, key);
      expect(
        await RoomStoryCipher().decrypt(
          current['cipher']!,
          current['iv']!,
          key,
        ),
        text,
      );
    },
  );

  test('room decryption rejects tampered and malformed ciphertext', () async {
    final service = CryptoService();
    final key = await AesGcm.with256bits().newSecretKey();
    final encrypted = await service.encryptContent('private story', key);
    final altered = base64.decode(encrypted['cipher']!)..[0] ^= 1;
    expect(
      await service.decryptContent(
        cipherB64: base64.encode(altered),
        ivB64: encrypted['iv']!,
        sessionKey: key,
      ),
      isNull,
    );
    expect(
      await service.decryptContent(
        cipherB64: encrypted['cipher']!,
        ivB64: base64.encode([1, 2]),
        sessionKey: key,
      ),
      isNull,
    );
  });
}
