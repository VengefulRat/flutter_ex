import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'room_story_cipher.dart';
import 'room_history_cache.dart';
import 'rp_story_export.dart';
import 'auth_service.dart';
import 'secure_room_media.dart';
import 'staged_account_service.dart';
import 'staged_notification_service.dart';
import 'staged_room_key_service.dart';

class StagedOocMessage {
  const StagedOocMessage({
    required this.id,
    required this.authorCode,
    required this.authorName,
    required this.content,
    required this.createdAt,
    this.imageId,
  });

  final String id;
  final String authorCode;
  final String authorName;
  final String content;
  final DateTime createdAt;
  final String? imageId;
}

/// Encrypted OOC chat for the isolated migration demo.
class StagedRoomOocService {
  StagedRoomOocService({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    required StagedAccount account,
    required SimpleKeyPair identity,
    required String sessionId,
  }) : _auth = auth,
       _firestore = firestore,
       _account = account,
       _identity = identity,
       _sessionId = sessionId,
       _production = false,
       _accounts = StagedAccountService(auth: auth, firestore: firestore),
       _keys = StagedRoomKeyService(auth: auth, firestore: firestore) {
    if (!auth.app.options.projectId.startsWith('demo-') ||
        auth.app.options.projectId != firestore.app.options.projectId ||
        auth.app.name != firestore.app.name) {
      throw StateError('Staged OOC chat requires one demo Firebase project.');
    }
    if (!_idPattern.hasMatch(sessionId)) {
      throw ArgumentError.value(sessionId, 'sessionId', 'Invalid room ID.');
    }
  }

  StagedRoomOocService.production({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    required Account account,
    required SimpleKeyPair identity,
    required String sessionId,
  }) : _auth = auth,
       _firestore = firestore,
       _account = account,
       _identity = identity,
       _sessionId = sessionId,
       _production = true,
       _accounts = AccountService(auth: auth, firestore: firestore),
       _keys = StagedRoomKeyService.production(
         auth: auth,
         firestore: firestore,
       ) {
    if (!_idPattern.hasMatch(sessionId)) {
      throw ArgumentError.value(sessionId, 'sessionId', 'Invalid room ID.');
    }
  }

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;
  final Account _account;
  final SimpleKeyPair _identity;
  final String _sessionId;
  final bool _production;
  final AccountService _accounts;
  final StagedRoomKeyService _keys;
  final RoomStoryCipher _cipher = RoomStoryCipher();
  static const _server = GetOptions(source: Source.server);
  static final _idPattern = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static final _codePattern = RegExp(
    r'^LR-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$',
  );
  static const _attachmentPrefix = 'lore-ooc-content-v1:';

  SecureRoomMedia get _media {
    if (!_production) {
      throw StateError('Room media requires the production app.');
    }
    return SecureRoomMedia(
      auth: _auth,
      keys: _keys,
      identity: _identity,
      accountUid: _account.uid,
      sessionId: _sessionId,
    );
  }

  void _requireUser() {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous || user.uid != _account.uid) {
      throw StateError('The signed-in account changed.');
    }
  }

  Future<Account> _currentAccount() async {
    _requireUser();
    final account = await _accounts.currentAccount();
    _requireUser();
    if (account.uid != _account.uid || account.code != _account.code) {
      throw StateError('The signed-in account changed.');
    }
    return account;
  }

  Stream<List<StagedOocMessage>> messages({bool reloadAll = false}) async* {
    final account = await _currentAccount();
    final participants = await _participants();
    if (!participants.contains(account.code)) {
      throw StateError('The signed-in account is not a room participant.');
    }
    final roomKey = await _keys.getOrCreate(
      sessionId: _sessionId,
      identity: _identity,
    );
    _requireUser();
    final collection = _firestore
        .collection('sessions_v2')
        .doc(_sessionId)
        .collection('ooc');
    final Query<Map<String, dynamic>> query = !_production
        ? collection.orderBy('createdAt')
        : reloadAll
            ? collection.orderBy('createdAt')
            : collection
                .orderBy('createdAt', descending: true)
                .limit(20);
    void requireHistoryAccount() {
      _requireUser();
      if (AuthService().secureAccount?.uid != _account.uid ||
          AuthService().secureIdentity != _identity) {
        throw StateError('The signed-in account changed.');
      }
    }
    yield* query
        .snapshots(includeMetadataChanges: _production)
        .where((snapshot) =>
            !_production ||
            (!snapshot.metadata.isFromCache && !snapshot.metadata.hasPendingWrites))
        .asyncMap((snapshot) async {
          var records = [
            for (final doc in snapshot.docs) StoryPost(doc.id, doc.data()),
          ];
          if (_production) {
            records = await RoomHistoryCache(
              projectId: _firestore.app.options.projectId,
              accountUid: account.uid,
              roomId: _sessionId,
              kind: 'ooc',
              key: roomKey,
              requireAccount: requireHistoryAccount,
            ).merge(fetched: records, recentLimit: 20, replaceAll: reloadAll);
          }
          final pending = {
            for (final doc in snapshot.docs) doc.id: doc.metadata.hasPendingWrites,
          };
          final result = <StagedOocMessage>[];
          for (final document in records) {
            final data = document.data;
            final authorCode = data['authorCode'];
            final authorName = data['authorName'];
            final content = data['content'];
            final contentIv = data['contentIv'];
            final encrypted = data['encrypted'];
            final createdAt = data['createdAt'];
            if (!_idPattern.hasMatch(document.id) ||
                data.length != 6 ||
                authorCode is! String ||
                !_codePattern.hasMatch(authorCode) ||
                !participants.contains(authorCode) ||
                authorName is! String ||
                authorName.isEmpty ||
                content is! String ||
                contentIv is! String ||
                encrypted != true ||
                (createdAt is! Timestamp &&
                    !(createdAt == null &&
                        pending[document.id] == true))) {
              throw const FormatException(
                'An OOC message contains invalid data.',
              );
            }
            var text = await _cipher.decrypt(content, contentIv, roomKey);
            String? imageId;
            if (text.startsWith(_attachmentPrefix)) {
              final decoded = jsonDecode(
                text.substring(_attachmentPrefix.length),
              );
              if (decoded is! Map ||
                  decoded.length != 1 ||
                  (decoded['text'] is! String &&
                      (decoded['image'] is! String ||
                          !_idPattern.hasMatch(decoded['image'] as String)))) {
                throw const FormatException('Invalid OOC message content.');
              }
              imageId = decoded['image'] as String?;
              text = decoded['text'] as String? ?? '';
            }
            result.add(
              StagedOocMessage(
                id: document.id,
                authorCode: authorCode,
                authorName: authorName,
                content: text,
                imageId: imageId,
                createdAt: createdAt is Timestamp
                    ? createdAt.toDate()
                    : DateTime.now(),
              ),
            );
          }
          if (_production) {
            requireHistoryAccount();
          } else {
            _requireUser();
          }
          return List.unmodifiable(result);
        });
  }

  Future<Set<String>> _participants() async {
    _requireUser();
    final room = await _firestore
        .collection('sessions_v2')
        .doc(_sessionId)
        .get(_server);
    if (room.metadata.isFromCache || room.metadata.hasPendingWrites) {
      throw StateError('Room membership is still syncing.');
    }
    final rawParticipants = room.data()?['participants'];
    if (rawParticipants is! List ||
        rawParticipants.length != 2 ||
        rawParticipants.any(
          (code) => code is! String || !_codePattern.hasMatch(code),
        )) {
      throw StateError('The room has invalid participants.');
    }
    final participants = rawParticipants.cast<String>().toSet();
    if (participants.length != 2 || !participants.contains(_account.code)) {
      throw StateError('The signed-in account is not a room participant.');
    }
    _requireUser();
    return participants;
  }

  Future<String> sendMessage(String content) async {
    final text = content.trim();
    if (text.isEmpty) throw ArgumentError.value(content, 'content');
    final payload = text.startsWith(_attachmentPrefix)
        ? '$_attachmentPrefix${jsonEncode({'text': text})}'
        : text;
    return _send(payload);
  }

  Future<String> uploadImage(Uint8List bytes) => _media.upload(bytes);

  Future<Uint8List> loadImage(String id) => _media.load(id);

  Future<String> sendImage(String id) {
    if (!_idPattern.hasMatch(id)) throw ArgumentError.value(id, 'id');
    return _send('$_attachmentPrefix${jsonEncode({'image': id})}');
  }

  Future<String> _send(String text) async {
    final account = await _currentAccount();
    final participants = await _participants();
    final recipientCode = participants.firstWhere(
      (code) => code != account.code,
    );
    final roomKey = await _keys.getOrCreate(
      sessionId: _sessionId,
      identity: _identity,
    );
    final encrypted = await _cipher.encrypt(text, roomKey);
    _requireUser();

    final room = _firestore.collection('sessions_v2').doc(_sessionId);
    final message = room.collection('ooc').doc();
    final notification = _firestore
        .collection('notifications_v2')
        .doc(message.id);
    final batch = _firestore.batch()
      ..set(message, {
        'authorCode': account.code,
        'authorName': account.name,
        'content': encrypted['cipher']!,
        'contentIv': encrypted['iv']!,
        'encrypted': true,
        'createdAt': FieldValue.serverTimestamp(),
      })
      ..set(notification, {
        'toCode': recipientCode,
        'requestId': message.id,
        'sessionId': _sessionId,
        'type': 'ooc_message',
        'title': stagedOocMessageNotificationTitle,
        'subtitle': stagedOocMessageNotificationSubtitle,
        'read': false,
        'createdAt': FieldValue.serverTimestamp(),
      });
    await batch.commit();
    _requireUser();
    return message.id;
  }
}
