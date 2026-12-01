import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

class EncryptedMediaCache {
  static const _maxCacheBytes = 200 * 1024 * 1024;
  static Future<void> _tail = Future.value();

  static Future<T> _serial<T>(Future<T> Function() action) {
    final result = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        result.complete(await action());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  static Future<Directory> _directory() async {
    final root = await getApplicationCacheDirectory();
    return Directory('${root.path}${Platform.pathSeparator}encrypted_media')
        .create(recursive: true);
  }

  static String _name(String accountUid, String path) =>
      sha256.convert(utf8.encode(jsonEncode([accountUid, path]))).toString();

  static Future<Uint8List?> _read(String accountUid, String path, int maxSize) =>
      _serial(() async {
        final directory = await _directory();
        final file = File(
          '${directory.path}${Platform.pathSeparator}${_name(accountUid, path)}',
        );
        if (!await file.exists()) return null;
        if (await file.length() > maxSize) {
          await file.delete();
          return null;
        }
        final bytes = await file.readAsBytes();
        await file.setLastModified(DateTime.now());
        return bytes;
      });

  static Future<void> _remove(String accountUid, String path) =>
      _serial(() async {
        final directory = await _directory();
        final file = File(
          '${directory.path}${Platform.pathSeparator}${_name(accountUid, path)}',
        );
        if (await file.exists()) await file.delete();
      });

  static Future<void> _write(
    String accountUid,
    String path,
    Uint8List bytes,
  ) => _serial(() async {
    final directory = await _directory();
    final file = File(
      '${directory.path}${Platform.pathSeparator}${_name(accountUid, path)}',
    );
    final temporary = File(
      '${directory.path}${Platform.pathSeparator}${const Uuid().v4()}.tmp',
    );
    try {
      await temporary.writeAsBytes(bytes, flush: true);
      if (await file.exists()) await file.delete();
      await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }

    final files = <(File, FileStat)>[];
    var total = 0;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !RegExp(r'^[a-f0-9]{64}$').hasMatch(
        entity.uri.pathSegments.last,
      )) {
        continue;
      }
      final stat = await entity.stat();
      total += stat.size;
      files.add((entity, stat));
    }
    files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final entry in files) {
      if (total <= _maxCacheBytes) break;
      await entry.$1.delete();
      total -= entry.$2.size;
    }
  });

  static Future<Uint8List> load({
    required String accountUid,
    required Reference reference,
    required SecretKey key,
    required int maxBytes,
    required void Function() requireAccount,
  }) async {
    final path = '${reference.bucket}/${reference.fullPath}';
    final maxSize = maxBytes + 28;
    Future<Uint8List> decrypt(Uint8List bytes) async {
      if (bytes.length < 28 || bytes.length > maxSize) {
        throw const FormatException('Invalid encrypted image size.');
      }
      final clear = await AesGcm.with256bits().decrypt(
        SecretBox(
          bytes.sublist(28),
          nonce: bytes.sublist(0, 12),
          mac: Mac(bytes.sublist(12, 28)),
        ),
        secretKey: key,
      );
      requireAccount();
      return Uint8List.fromList(clear);
    }

    requireAccount();
    final cached = await _read(accountUid, path, maxSize);
    requireAccount();
    if (cached != null) {
      try {
        return await decrypt(cached);
      } on SecretBoxAuthenticationError {
        await _remove(accountUid, path);
      } on FormatException {
        await _remove(accountUid, path);
      }
    }
    requireAccount();
    final size = (await reference.getMetadata()).size;
    if (size == null || size < 28 || size > maxSize) {
      throw const FormatException('Invalid encrypted image size.');
    }
    requireAccount();
    final bytes = await reference.getData(size);
    requireAccount();
    if (bytes == null || bytes.length != size) {
      throw const FormatException('Incomplete encrypted image.');
    }
    final clear = await decrypt(bytes);
    await _write(accountUid, path, bytes);
    requireAccount();
    return clear;
  }
}
