import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'rp_story_export.dart';
import 'rp_story_import.dart';
import 'room_story_cipher.dart';
import 'staged_account_service.dart';
import 'staged_room_key_service.dart';
import 'staged_room_post_writer.dart';
import 'staged_story_publish.dart';
import 'staged_story_review.dart';
import 'staged_story_upload.dart';

class StagedRoomContent {
  const StagedRoomContent({required this.posts, this.session});

  final List<Map<String, dynamic>> posts;
  final Map<String, dynamic>? session;
}

/// Coordinates the demo-only restore services using the shared room key.
class StagedRestoreService {
  StagedRestoreService({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    required FirebaseFunctions functions,
  }) : _auth = auth,
       _firestore = firestore,
       _accounts = StagedAccountService(auth: auth, firestore: firestore),
       _keys = StagedRoomKeyService(auth: auth, firestore: firestore),
       _upload = StagedStoryUploadService(firestore, functions: functions),
       _review = StagedStoryReviewService(firestore),
       _publish = StagedStoryPublishService(firestore, functions: functions);

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;
  final StagedAccountService _accounts;
  final StagedRoomKeyService _keys;
  final StagedStoryUploadService _upload;
  final StagedStoryReviewService _review;
  final StagedStoryPublishService _publish;
  final _cipher = RoomStoryCipher();
  static final _roomChapterNamePattern = RegExp(
    r'^[A-Za-z0-9](?:[A-Za-z0-9 ._-]{0,78}[A-Za-z0-9._-])?$',
  );

  Future<void> stage({
    required String sessionId,
    required String reviewerCode,
    required SimpleKeyPair identity,
    required RpStoryBackup backup,
    required Map<String, String> authorCodes,
  }) async {
    final account = await _accounts.currentAccount();
    final key = await _keys.getOrCreate(
      sessionId: sessionId,
      identity: identity,
    );
    await _upload.stage(
      sessionId: sessionId,
      importerCode: account.code,
      reviewerCode: reviewerCode,
      backup: backup,
      authorCodes: authorCodes,
      encrypt: (text) => _cipher.encrypt(text, key),
    );
  }

  Future<void> cancelUpload({required String sessionId}) async {
    final account = await _accounts.currentAccount();
    await _upload.cancel(sessionId: sessionId, importerCode: account.code);
  }

  Future<StagedStoryReview> loadReview({
    required String sessionId,
    required SimpleKeyPair identity,
  }) async {
    final account = await _accounts.currentAccount();
    final key = await _keys.load(sessionId: sessionId, identity: identity);
    return _review.load(
      sessionId: sessionId,
      reviewerCode: account.code,
      decrypt: (cipher, iv) => _cipher.decrypt(cipher, iv, key),
    );
  }

  Future<void> decide(StagedStoryReview review, {required bool approve}) async {
    final account = await _accounts.currentAccount();
    if (account.code != review.reviewerCode) {
      throw StateError('The signed-in account is not the review recipient.');
    }
    await _review.decide(review, approve: approve);
  }

  Future<void> publish({
    required String sessionId,
    required SimpleKeyPair identity,
    required RpStoryBackup backup,
    required Map<String, String> authorCodes,
  }) async {
    final account = await _accounts.currentAccount();
    final key = await _keys.load(sessionId: sessionId, identity: identity);
    await _publish.publish(
      sessionId: sessionId,
      importerCode: account.code,
      backup: backup,
      authorCodes: authorCodes,
      decrypt: (cipher, iv) => _cipher.decrypt(cipher, iv, key),
    );
  }

  /// Loads a completed restore as decrypted maps for the existing room view.
  Future<List<Map<String, dynamic>>> loadPublishedPosts({
    required String sessionId,
    required SimpleKeyPair identity,
  }) async => (await _loadRoomContent(
    sessionId: sessionId,
    identity: identity,
    allowNew: false,
    includeSessionMetadata: false,
  )).posts;

  /// Loads a new room or a completed, rejected or cancelled restore.
  Future<List<Map<String, dynamic>>> loadRoomPosts({
    required String sessionId,
    required SimpleKeyPair identity,
    bool includeEditVersions = false,
  }) async => (await _loadRoomContent(
    sessionId: sessionId,
    identity: identity,
    allowNew: true,
    includeSessionMetadata: false,
    includeEditVersions: includeEditVersions,
  )).posts;

  /// Loads a room's decrypted posts and, after restore, its published metadata.
  Future<StagedRoomContent> loadRoomContent({
    required String sessionId,
    required SimpleKeyPair identity,
    bool includeEditVersions = false,
  }) => _loadRoomContent(
    sessionId: sessionId,
    identity: identity,
    allowNew: true,
    includeSessionMetadata: true,
    includeEditVersions: includeEditVersions,
  );

  Future<StagedRoomContent> _loadRoomContent({
    required String sessionId,
    required SimpleKeyPair identity,
    required bool allowNew,
    required bool includeSessionMetadata,
    bool includeEditVersions = false,
  }) async {
    final account = await _accounts.currentAccount();
    final room = _firestore.collection('sessions_v2').doc(sessionId);
    final stateRef = room.collection('restore').doc('state');
    const server = GetOptions(source: Source.server);

    Future<(String, int, int?)> readableState() async {
      final snapshot = await stateRef.get(server);
      final data = snapshot.data();
      final version = data?['reviewVersion'];
      if (snapshot.metadata.isFromCache || snapshot.metadata.hasPendingWrites) {
        throw StateError('Restore changes are still syncing.');
      }
      if (!snapshot.exists && allowNew) return ('new', 0, null);
      final status = data?['status'];
      if (allowNew &&
          status == 'cancelled' &&
          version is int &&
          version >= 0 &&
          data?['decisionVersion'] is int &&
          (data!['decisionVersion'] as int) <= version &&
          (data['decisionVersion'] as int) >= 0) {
        return ('cancelled', version, null);
      }
      if ((status != 'completed' && !(allowNew && status == 'rejected')) ||
          version is! int ||
          version < 1 ||
          data?['decisionVersion'] != version) {
        throw StateError('The story restore is not complete.');
      }
      final metadataCount = data?['metadataCount'];
      if (includeSessionMetadata &&
          status == 'completed' &&
          (metadataCount is! int ||
              metadataCount < 1 ||
              metadataCount > 1000000)) {
        throw StateError('The completed story metadata count is invalid.');
      }
      return (
        status as String,
        version,
        includeSessionMetadata && metadataCount is int ? metadataCount : null,
      );
    }

    final state = await readableState();
    final key = allowNew
        ? await _keys.getOrCreate(sessionId: sessionId, identity: identity)
        : await _keys.load(sessionId: sessionId, identity: identity);
    final snapshot = await room.collection('posts').get(server);
    if (snapshot.metadata.isFromCache || snapshot.metadata.hasPendingWrites) {
      throw StateError('Story changes are still syncing.');
    }
    final versions = <String, StagedPostVersion>{};
    if (includeEditVersions) {
      for (final doc in snapshot.docs) {
        final data = doc.data();
        final revision = data['revision'] ?? 0;
        if (revision is! int ||
            revision < 0 ||
            revision > 9007199254740991 ||
            data['createdAt'] is! Timestamp ||
            data['contentIv'] is! String) {
          throw FormatException('Post ${doc.id} has an invalid edit version.');
        }
        versions[doc.id] = StagedPostVersion(
          revision: revision,
          createdAt: data['createdAt'] as Timestamp,
          contentIv: data['contentIv'] as String,
        );
      }
    }
    final posts = await decryptStoryPosts(
      posts: [for (final doc in snapshot.docs) StoryPost(doc.id, doc.data())],
      decrypt: (cipher, iv) => _cipher.decrypt(cipher, iv, key),
    );
    Map<String, dynamic>? session;
    if (includeSessionMetadata && state.$1 == 'completed') {
      final metadataCount = state.$3!;
      final metadataSnapshot = await room
          .collection('story_metadata')
          .get(server);
      if (metadataSnapshot.metadata.isFromCache ||
          metadataSnapshot.metadata.hasPendingWrites) {
        throw StateError('Story metadata changes are still syncing.');
      }
      if (metadataSnapshot.docs.length != metadataCount) {
        throw StateError('The story metadata count does not match.');
      }
      final backup = await decodeStagedStoryMetadata(
        chunks: [
          for (final doc in metadataSnapshot.docs)
            StoryPost(doc.id, doc.data()),
        ],
        expectedCount: metadataCount,
        decrypt: (cipher, iv) => _cipher.decrypt(cipher, iv, key),
      );
      session = Map.of(backup.session);
    }
    if (includeSessionMetadata) {
      final chapterSnapshot = await room.collection('room_chapters').get(server);
      if (chapterSnapshot.metadata.isFromCache ||
          chapterSnapshot.metadata.hasPendingWrites) {
        throw StateError('Room chapter changes are still syncing.');
      }
      final liveChapters = <String>[];
      final seenChapters = <String>{};
      for (final doc in chapterSnapshot.docs) {
        final data = doc.data();
        final name = data['name'];
        if (data.length != 1 ||
            name is! String ||
            name != name.trim() ||
            !_roomChapterNamePattern.hasMatch(name) ||
            doc.id != name.toLowerCase() ||
            !seenChapters.add(name.toLowerCase())) {
          throw FormatException('Room chapter ${doc.id} is invalid.');
        }
        liveChapters.add(name);
      }
      if (liveChapters.isNotEmpty) {
        final importedChapters = session?['chapters'];
        if (importedChapters != null &&
            (importedChapters is! List ||
                importedChapters.any((chapter) => chapter is! String))) {
          throw const FormatException('Story chapter metadata is invalid.');
        }
        final chapters = importedChapters == null
            ? <String>[]
            : importedChapters.cast<String>();
        for (final chapter in liveChapters) {
          if (!chapters.any(
            (existing) => existing.toLowerCase() == chapter.toLowerCase(),
          )) {
            chapters.add(chapter);
          }
        }
        session ??= <String, dynamic>{};
        session['chapters'] = chapters;
      }
    }
    if (await readableState() != state) {
      throw StateError('The restore changed. Load the story again.');
    }
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous || user.uid != account.uid) {
      throw StateError('The signed-in account changed.');
    }
    return StagedRoomContent(
      posts: List.unmodifiable([
        for (final post in posts)
          Map<String, dynamic>.unmodifiable({
            ...post.data,
            'id': post.id,
            if (includeEditVersions) 'editVersion': versions[post.id]!,
          }),
      ]),
      session: session == null ? null : _freezeMap(session),
    );
  }
}

Map<String, dynamic> _freezeMap(Map<String, dynamic> data) =>
    Map.unmodifiable({
      for (final entry in data.entries)
        entry.key: _freezeValue(entry.value),
    });

Object? _freezeValue(Object? value) {
  if (value is List) return List.unmodifiable(value.map(_freezeValue));
  if (value is Map) {
    final map = <String, dynamic>{};
    for (final entry in value.entries) {
      if (entry.key is! String) {
        throw const FormatException('Story metadata has an invalid map key.');
      }
      map[entry.key as String] = _freezeValue(entry.value);
    }
    return Map.unmodifiable(map);
  }
  return value;
}
