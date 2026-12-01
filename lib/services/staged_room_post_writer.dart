import 'dart:ui' show Color;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'room_post_writer.dart';
import 'room_story_cipher.dart';
import 'staged_account_service.dart';
import 'staged_notification_service.dart';
import 'staged_room_key_service.dart';

class StagedPostVersion {
  const StagedPostVersion({
    required this.revision,
    required this.createdAt,
    required this.contentIv,
  });

  final int revision;
  final Timestamp createdAt;
  final String contentIv;
}

class StagedPostConflictException implements Exception {
  const StagedPostConflictException();
}

/// Encrypted room writes for the isolated migration project.
class StagedRoomPostWriter implements RoomPostWriter {
  StagedRoomPostWriter({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    required StagedAccount account,
    required SimpleKeyPair identity,
  }) : _auth = auth,
       _firestore = firestore,
       _account = account,
       _identity = identity,
       _accounts = StagedAccountService(auth: auth, firestore: firestore),
       _keys = StagedRoomKeyService(auth: auth, firestore: firestore);

  StagedRoomPostWriter.production({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    required Account account,
    required SimpleKeyPair identity,
  }) : _auth = auth,
       _firestore = firestore,
       _account = account,
       _identity = identity,
       _accounts = AccountService(auth: auth, firestore: firestore),
       _keys = StagedRoomKeyService.production(auth: auth, firestore: firestore);

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;
  final Account _account;
  final SimpleKeyPair _identity;
  final AccountService _accounts;
  final StagedRoomKeyService _keys;
  final _cipher = RoomStoryCipher();
  static final _idPattern = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static final _codePattern = RegExp(
    r'^LR-[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$',
  );
  static final _chapterNamePattern = RegExp(
    r'^[A-Za-z0-9](?:[A-Za-z0-9 ._-]{0,78}[A-Za-z0-9._-])?$',
  );

  static String validateChapterName(String name) {
    if (name != name.trim() || !_chapterNamePattern.hasMatch(name)) {
      throw ArgumentError.value(
        name,
        'name',
        'Chapter names must be 1-80 letters, numbers, spaces, dots, _ or -.',
      );
    }
    return name;
  }

  void _requireUser() {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous || user.uid != _account.uid) {
      throw StateError('The signed-in account changed.');
    }
  }

  Future<SecretKey> _key(String sessionId, {required bool create}) async {
    _requireUser();
    final account = await _accounts.currentAccount();
    if (account.uid != _account.uid ||
        account.code != _account.code ||
        account.name != _account.name) {
      throw StateError('The signed-in account changed.');
    }
    final key = create
        ? await _keys.getOrCreate(sessionId: sessionId, identity: _identity)
        : await _keys.load(sessionId: sessionId, identity: _identity);
    _requireUser();
    return key;
  }

  DocumentReference<Map<String, dynamic>> _post(
    String sessionId,
    String postId,
  ) {
    if (!_idPattern.hasMatch(sessionId) || !_idPattern.hasMatch(postId)) {
      throw ArgumentError('Invalid room or post ID.');
    }
    return _firestore
        .collection('sessions_v2')
        .doc(sessionId)
        .collection('posts')
        .doc(postId);
  }

  Future<({String name, bool created})> addChapter({
    required String sessionId,
    required String name,
  }) async {
    if (!_idPattern.hasMatch(sessionId)) {
      throw ArgumentError.value(sessionId, 'sessionId', 'Invalid room ID.');
    }
    validateChapterName(name);
    await _key(sessionId, create: false);
    final room = _firestore.collection('sessions_v2').doc(sessionId);
    final state = room.collection('restore').doc('state');
    final chapter = room.collection('room_chapters').doc(name.toLowerCase());
    final result = await _firestore
        .runTransaction<({String? error, String? name, bool created})>((
          transaction,
        ) async {
          final restore = await transaction.get(state);
          if (restore.exists &&
              ![
                'completed',
                'rejected',
                'cancelled',
              ].contains(restore.data()?['status'])) {
            return (
              error: 'The room is locked for a story restore.',
              name: null,
              created: false,
            );
          }
          final existing = await transaction.get(chapter);
          if (existing.exists) {
            final savedName = existing.data()?['name'];
            if (savedName is! String ||
                savedName.toLowerCase() != name.toLowerCase()) {
              return (
                error: 'The room chapter metadata is invalid.',
                name: null,
                created: false,
              );
            }
            return (error: null, name: savedName, created: false);
          }
          transaction.set(chapter, {'name': name});
          return (error: null, name: name, created: true);
        });
    if (result.error != null) throw StateError(result.error!);
    final savedName = result.name;
    if (savedName == null) {
      throw StateError('The room chapter could not be saved.');
    }
    _requireUser();
    return (name: savedName, created: result.created);
  }

  @override
  Future<String> addPost({
    required String sessionId,
    required String content,
    String? chapter,
    String? quotedPostId,
    String? quotedContent,
    String? contentRuns,
    String? quotedAuthor,
    String? characterName,
    String? locationName,
    Color? textColor,
  }) async {
    final key = await _key(sessionId, create: true);
    final encrypted = await _cipher.encrypt(content, key);
    final quote = quotedContent == null
        ? null
        : await _cipher.encrypt(quotedContent, key);
    final runs = contentRuns == null || contentRuns.isEmpty
        ? null
        : await _cipher.encrypt(contentRuns, key);
    _requireUser();
    final post = _firestore
        .collection('sessions_v2')
        .doc(sessionId)
        .collection('posts')
        .doc();
    final data = {
      'authorCode': _account.code,
      'authorName': _account.name,
      'characterName': characterName,
      'locationName': locationName,
      'textColor': textColor?.toARGB32(),
      'content': encrypted['cipher']!,
      'contentIv': encrypted['iv']!,
      'contentRuns': runs?['cipher'],
      'contentRunsIv': runs?['iv'],
      'quotedPostId': quotedPostId,
      'quotedContent': quote?['cipher'],
      'quotedContentIv': quote?['iv'],
      'quotedAuthor': quotedAuthor,
      'encrypted': true,
      'chapter': chapter ?? 'Chapter 1',
      'createdAt': FieldValue.serverTimestamp(),
      'edited': false,
      'revision': 0,
    };
    final room = post.parent.parent!;
    final state = room.collection('restore').doc('state');
    final guard = room.collection('write_guards').doc('posts');
    final notification = _firestore.collection('notifications_v2').doc();
    final error = await _firestore.runTransaction<StateError?>((
      transaction,
    ) async {
      final roomSnapshot = await transaction.get(room);
      final rawParticipants = roomSnapshot.data()?['participants'];
      if (!roomSnapshot.exists ||
          rawParticipants is! List ||
          rawParticipants.length != 2 ||
          rawParticipants.any(
            (value) => value is! String || !_codePattern.hasMatch(value),
          )) {
        return StateError('The room has invalid participants.');
      }
      final participants = rawParticipants.cast<String>().toSet();
      if (participants.length != 2 || !participants.contains(_account.code)) {
        return StateError('The signed-in account is not a room participant.');
      }
      final recipientCode = participants.firstWhere(
        (code) => code != _account.code,
      );
      final restore = await transaction.get(state);
      final guardSnapshot = await transaction.get(guard);
      if (restore.exists &&
          ![
            'completed',
            'rejected',
            'cancelled',
          ].contains(restore.data()?['status'])) {
        return StateError('The room is locked for a story restore.');
      }
      final revision = guardSnapshot.data()?['revision'];
      if (guardSnapshot.exists &&
          (revision is! int || revision < 1 || revision >= 9007199254740991)) {
        return StateError('The room write guard is invalid.');
      }
      transaction.set(guard, {
        'revision': guardSnapshot.exists ? (revision as int) + 1 : 1,
      });
      transaction.set(post, data);
      transaction.set(notification, {
        'toCode': recipientCode,
        'requestId': post.id,
        'sessionId': sessionId,
        'type': 'rp_post',
        'title': stagedRoomPostNotificationTitle,
        'subtitle': stagedRoomPostNotificationSubtitle,
        'read': false,
        'createdAt': FieldValue.serverTimestamp(),
      });
      return null;
    });
    if (error != null) throw error;
    _requireUser();
    return post.id;
  }

  @override
  Future<void> editPost({
    required String sessionId,
    required String postId,
    String? contentRuns,
    required String newContent,
    Color? textColor,
  }) => throw UnsupportedError('A post version is required for demo edits.');

  Future<void> editPostIfUnchanged({
    required String sessionId,
    required String postId,
    required StagedPostVersion version,
    String? contentRuns,
    required String newContent,
    Color? textColor,
  }) async {
    if (version.revision >= 9007199254740991) {
      throw StateError('The post edit revision is exhausted.');
    }
    final post = _post(sessionId, postId);
    final key = await _key(sessionId, create: false);
    final encrypted = await _cipher.encrypt(newContent, key);
    final runs = contentRuns == null || contentRuns.isEmpty
        ? null
        : await _cipher.encrypt(contentRuns, key);
    _requireUser();
    await _mutatePostIfUnchanged(
      post: post,
      version: version,
      mutate: (transaction) => transaction.update(post, {
        'content': encrypted['cipher']!,
        'contentIv': encrypted['iv']!,
        'textColor': textColor?.toARGB32(),
        'edited': true,
        'editedAt': FieldValue.serverTimestamp(),
        'revision': version.revision + 1,
        if (contentRuns != null) ...{
          'contentRuns': runs?['cipher'],
          'contentRunsIv': runs?['iv'],
        },
      }),
    );
  }

  Future<void> deletePostIfUnchanged({
    required String sessionId,
    required String postId,
    required StagedPostVersion version,
  }) async {
    final post = _post(sessionId, postId);
    await _key(sessionId, create: false);
    _requireUser();
    await _mutatePostIfUnchanged(
      post: post,
      version: version,
      mutate: (transaction) => transaction.delete(post),
    );
  }

  Future<void> _mutatePostIfUnchanged({
    required DocumentReference<Map<String, dynamic>> post,
    required StagedPostVersion version,
    required void Function(Transaction) mutate,
  }) async {
    bool matches(Map<String, dynamic>? data) =>
        data != null &&
        (data['revision'] ?? 0) == version.revision &&
        data['createdAt'] == version.createdAt &&
        data['contentIv'] == version.contentIv;

    final bool conflict;
    try {
      conflict = await _firestore.runTransaction<bool>((transaction) async {
        final snapshot = await transaction.get(post);
        if (!matches(snapshot.data())) return true;
        mutate(transaction);
        return false;
      });
    } on FirebaseException catch (error) {
      if (error.code != 'permission-denied' && error.code != 'aborted') rethrow;
      _requireUser();
      final current = await post.get(const GetOptions(source: Source.server));
      if (current.metadata.isFromCache || current.metadata.hasPendingWrites) {
        throw StateError('The post version is still syncing.');
      }
      _requireUser();
      if (!matches(current.data())) throw const StagedPostConflictException();
      rethrow;
    }
    if (conflict) throw const StagedPostConflictException();
    _requireUser();
  }

  @override
  Future<void> deletePost({
    required String sessionId,
    required String postId,
  }) async {
    final post = _post(sessionId, postId);
    await _key(sessionId, create: false);
    _requireUser();
    await post.delete();
    _requireUser();
  }
}
