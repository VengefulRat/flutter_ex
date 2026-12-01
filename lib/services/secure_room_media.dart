import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:uuid/uuid.dart';

import 'auth_service.dart';
import 'encrypted_media_cache.dart';
import 'staged_room_key_service.dart';

class SecureRoomMedia {
  SecureRoomMedia({
    required FirebaseAuth auth,
    required StagedRoomKeyService keys,
    required SimpleKeyPair identity,
    required String accountUid,
    required String sessionId,
  }) : _auth = auth,
       _keys = keys,
       _identity = identity,
       _accountUid = accountUid,
       _sessionId = sessionId {
    if (!_idPattern.hasMatch(sessionId)) {
      throw ArgumentError.value(sessionId, 'sessionId', 'Invalid room ID.');
    }
  }

  static const prefix = 'lore-room-media-v1:';
  static const _maxBytes = 20 * 1024 * 1024;
  static final _idPattern = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  final FirebaseAuth _auth;
  final StagedRoomKeyService _keys;
  final SimpleKeyPair _identity;
  final String _accountUid;
  final String _sessionId;

  void _requireUser() {
    final user = _auth.currentUser;
    if (user == null ||
        user.isAnonymous ||
        user.uid != _accountUid ||
        AuthService().secureAccount?.uid != _accountUid ||
        AuthService().secureIdentity != _identity) {
      throw StateError('The signed-in account changed.');
    }
  }

  Reference _reference(String id) {
    if (!_idPattern.hasMatch(id)) {
      throw const FormatException('Invalid room media reference.');
    }
    return FirebaseStorage.instance.ref('sessions_v2/$_sessionId/media/$id');
  }

  Future<String> upload(Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > _maxBytes) {
      throw ArgumentError('Images must be nonempty and at most 20 MB.');
    }
    _requireUser();
    final key = await _keys.getOrCreate(
      sessionId: _sessionId,
      identity: _identity,
    );
    final box = await AesGcm.with256bits().encrypt(bytes, secretKey: key);
    final id = const Uuid().v4();
    _requireUser();
    await _reference(id).putData(
      Uint8List.fromList(box.nonce + box.mac.bytes + box.cipherText),
      SettableMetadata(contentType: 'application/octet-stream'),
    );
    _requireUser();
    return id;
  }

  Future<Uint8List> load(String id) async {
    _requireUser();
    final key = await _keys.load(sessionId: _sessionId, identity: _identity);
    final ref = _reference(id);
    return EncryptedMediaCache.load(
      accountUid: _accountUid,
      reference: ref,
      key: key,
      maxBytes: _maxBytes,
      requireAccount: _requireUser,
    );
  }
}
