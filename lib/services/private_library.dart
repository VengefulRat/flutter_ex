import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'auth_service.dart';
import 'account_service.dart';
import 'encrypted_media_cache.dart';
import 'room_story_cipher.dart';
import 'staged_room_key_service.dart';

class PrivateLibrary {
  PrivateLibrary(this.collection)
    : roomId = null,
      _account = AuthService().secureAccount,
      _identity = AuthService().secureIdentity {
    if (!{'diary', 'worlds', 'characters', 'drafts'}.contains(collection) ||
        _account == null ||
        _identity == null) {
      throw StateError('Unlock your account to access private data.');
    }
  }

  PrivateLibrary.sharedRoom(this.collection, this.roomId)
    : _account = AuthService().secureAccount,
      _identity = AuthService().secureIdentity {
    if (!{'log', 'notes', 'worlds', 'characters', 'stats'}.contains(collection) ||
        roomId == null ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(roomId!) ||
        _account == null ||
        _identity == null) {
      throw StateError('Unlock your account to access room data.');
    }
  }

  final String collection;
  final String? roomId;
  final Account? _account;
  final SimpleKeyPair? _identity;
  final _cipher = RoomStoryCipher();
  final _db = FirebaseFirestore.instance;
  final _versions = <String, int>{};
  List<Map<String, dynamic>> _pending = [];
  static final _tails = <String, Future<void>>{};
  SecretKey? _key;
  bool _loaded = false;
  String? _conflictedId;
  bool get hasConflict => _conflictedId != null;
  bool get isAccessible {
    final auth = AuthService();
    return auth.secureAccount?.uid == _account!.uid &&
        auth.firebaseUser?.uid == _account.uid &&
        auth.secureIdentity == _identity;
  }

  void _requireAccount() {
    if (!isAccessible) {
      throw StateError('The signed-in account changed. Unlock it again.');
    }
  }

  Future<SecretKey> _secret() async {
    _requireAccount();
    final existing = _key;
    if (existing != null) return existing;
    if (roomId != null) {
      final key = await StagedRoomKeyService.production(
        auth: FirebaseAuth.instance,
        firestore: _db,
      ).getOrCreate(sessionId: roomId!, identity: _identity!);
      _requireAccount();
      return _key = key;
    }
    final bytes = await _identity!.extractPrivateKeyBytes();
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(bytes),
      nonce: utf8.encode(_account!.uid),
      info: utf8.encode('lore-private-library-v1:$collection'),
    );
    _requireAccount();
    return _key = key;
  }

  CollectionReference<Map<String, dynamic>> get _collection => roomId == null
      ? _db.collection('private_v2').doc(_account!.uid).collection('${collection}_secure_v2')
      : _db.collection('sessions_v2').doc(roomId!).collection('shared_items')
          .doc(collection).collection('entries');

  String get _pendingKey => roomId == null
      ? 'private_v2_pending_${_account!.uid}_$collection'
      : 'room_v2_pending_${_account!.uid}_${roomId!}_$collection';

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = Completer<T>();
    _tails[_pendingKey] = (_tails[_pendingKey] ?? Future.value()).then((
      _,
    ) async {
      try {
        result.complete(await action());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<void> _savePending() async {
    final prefs = await SharedPreferences.getInstance();
    _requireAccount();
    if (_pending.isEmpty) {
      if (!await prefs.remove(_pendingKey)) {
        throw StateError('Could not clear the local sync queue.');
      }
      return;
    }
    final encrypted = await _cipher.encrypt(
      jsonEncode(_pending),
      await _secret(),
    );
    if (!await prefs.setString(_pendingKey, jsonEncode(encrypted))) {
      throw StateError('Could not save the local sync queue.');
    }
  }

  Future<void> _readPending() async {
    final prefs = await SharedPreferences.getInstance();
    _requireAccount();
    final raw = prefs.getString(_pendingKey);
    if (raw == null) {
      _pending = [];
      return;
    }
    final envelope = jsonDecode(raw) as Map<String, dynamic>;
    final decoded =
        jsonDecode(
              await _cipher.decrypt(
                envelope['cipher'] as String,
                envelope['iv'] as String,
                await _secret(),
              ),
            )
            as List;
    _pending = decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  Future<void> _flush() async {
    while (_pending.isNotEmpty) {
      _requireAccount();
      final operation = _pending.first;
      final id = operation['id'] as String;
      final expected = operation['expected'] as int;
      final opId = operation['opId'] as String;
      final deleted = operation['deleted'] as bool;
      final encrypted = deleted
          ? null
          : await _cipher.encrypt(operation['data'] as String, await _secret());
      final ref = _collection.doc(id);
      Future<Map<String, dynamic>?> readCurrent() async {
        final snapshot = await ref
            .get(const GetOptions(source: Source.server))
            .timeout(const Duration(seconds: 20));
        _requireAccount();
        return snapshot.data();
      }

      int currentRevision(Map<String, dynamic>? current) {
        if (current == null) return 0;
        final revision = current['revision'];
        if (revision is! int || revision < 1) {
          throw FormatException('Invalid private $collection record.');
        }
        return revision;
      }

      var current = await readCurrent();
      var conflict =
          current?['opId'] != opId && currentRevision(current) != expected;
      if (!conflict && current?['opId'] != opId) {
        try {
          await ref
              .set({
                'revision': expected + 1,
                'opId': opId,
                'deleted': deleted,
                ...?encrypted,
              })
              .timeout(const Duration(seconds: 20));
        } on FirebaseException catch (error) {
          if (error.code != 'permission-denied') rethrow;
          current = await readCurrent();
          if (current?['opId'] != opId) {
            if (currentRevision(current) == expected) rethrow;
            conflict = true;
          }
        }
      }
      _requireAccount();
      if (conflict) {
        _conflictedId = id;
        throw StateError(
          'This $collection item changed on another device. Your unsynced '
          'changes remain on this device. Save a copy to keep both versions.',
        );
      }
      _conflictedId = null;
      _versions[id] = expected + 1;
      _pending.removeAt(0);
      await _savePending();
    }
  }

  Future<List<Map<String, dynamic>>> load() => _serial(() async {
    _requireAccount();
    _loaded = false;
    await _readPending();
    await _flush();
    final snapshot = await _collection
        .get(const GetOptions(source: Source.server))
        .timeout(const Duration(seconds: 20));
    _requireAccount();
    final result = <Map<String, dynamic>>[];
    _versions.clear();
    for (final doc in snapshot.docs) {
      final data = doc.data();
      final revision = data['revision'];
      final deleted = data['deleted'];
      if (revision is! int ||
          revision < 1 ||
          deleted is! bool ||
          data['opId'] is! String) {
        throw FormatException('Invalid private $collection record.');
      }
      _versions[doc.id] = revision;
      if (!deleted) {
        final value = jsonDecode(
          await _cipher.decrypt(
            data['cipher'] as String,
            data['iv'] as String,
            await _secret(),
          ),
        );
        if (value is! Map || value['id'] != doc.id) {
          throw FormatException('Invalid private $collection content.');
        }
        result.add(Map<String, dynamic>.from(value));
      }
    }
    _requireAccount();
    _loaded = true;
    return result;
  });

  Future<void> save(Map<String, dynamic> data) {
    final json = jsonEncode(data);
    final id = data['id'];
    if (id is! String || id.isEmpty || id.contains('/')) {
      throw ArgumentError('Invalid private item ID.');
    }
    return _enqueue(id, json);
  }

  Future<void> delete(String id) => _enqueue(id, null);

  Future<void> keepConflictAsCopy() => _serial(() async {
    final oldId = _conflictedId;
    if (oldId == null) throw StateError('There is no conflict to resolve.');
    await _readPending();
    final newId = const Uuid().v4();
    var revision = 0;
    final updated = <Map<String, dynamic>>[];
    for (final operation in _pending) {
      if (operation['id'] != oldId) {
        updated.add(operation);
        continue;
      }
      if (operation['deleted'] == true) continue;
      final data = Map<String, dynamic>.from(
        jsonDecode(operation['data'] as String) as Map,
      );
      data['id'] = newId;
      updated.add({
        ...operation,
        'id': newId,
        'data': jsonEncode(data),
        'expected': revision++,
        'opId': const Uuid().v4(),
      });

    }
    _pending = updated;
    await _savePending();
    _conflictedId = null;
    await _flush();
  });

  Future<void> discardConflict() => _serial(() async {
    final id = _conflictedId;
    if (id == null) throw StateError('There is no conflict to resolve.');
    await _readPending();
    _pending.removeWhere((operation) => operation['id'] == id);
    await _savePending();
    _conflictedId = null;
    await _flush();
  });

  Future<void> _enqueue(String id, String? data) => _serial(() async {
    _requireAccount();
    if (!_loaded) throw StateError('Private data has not finished loading.');
    await _readPending();
    final earlier = _pending.where((operation) => operation['id'] == id);
    final version = _versions[id] ?? 0;
    final expected = earlier.isNotEmpty && earlier.first['expected'] != version
        ? version
        : version + earlier.length;
    _pending.add({
      'id': id,
      'expected': expected,
      'opId': const Uuid().v4(),
      'deleted': data == null,
      'data': ?data,
    });
    await _savePending();
    await _flush();
  });
}

class PrivateLibraryImage {
  static const prefix = 'lore-private-v2:';
  static const _maxBytes = 20 * 1024 * 1024;

  static Future<String> upload(
    String folder,
    String id,
    Uint8List bytes,
  ) async {
    if (!{'diary', 'worlds', 'characters'}.contains(folder) ||
        id.isEmpty ||
        id.contains('/')) {
      throw ArgumentError('Invalid private image path.');
    }
    if (bytes.length > _maxBytes) {
      throw ArgumentError('Images must be at most 20 MB.');
    }
    final library = PrivateLibrary(folder);
    final key = await library._secret();
    final box = await AesGcm.with256bits().encrypt(bytes, secretKey: key);
    library._requireAccount();
    final path =
        'private_v2/${library._account!.uid}/$folder/${const Uuid().v4()}';
    await FirebaseStorage.instance
        .ref(path)
        .putData(
          Uint8List.fromList(box.nonce + box.mac.bytes + box.cipherText),
          SettableMetadata(contentType: 'application/octet-stream'),
        );
    library._requireAccount();
    return '$prefix$folder:${path.split('/').last}';
  }

  static Future<Uint8List> load(String reference) async {
    final parts = reference.substring(prefix.length).split(':');
    if (parts.length != 2 || parts[1].isEmpty || parts[1].contains('/')) {
      throw const FormatException('Invalid private image reference.');
    }
    final library = PrivateLibrary(parts[0]);
    final key = await library._secret();
    final path = 'private_v2/${library._account!.uid}/${parts[0]}/${parts[1]}';
    final ref = FirebaseStorage.instance.ref(path);
    return EncryptedMediaCache.load(
      accountUid: library._account.uid,
      reference: ref,
      key: key,
      maxBytes: _maxBytes,
      requireAccount: library._requireAccount,
    );
  }
}
