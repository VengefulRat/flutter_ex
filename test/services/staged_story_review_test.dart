// The Firebase SDK is faked here; Firestore rules are tested in the emulator.
// ignore_for_file: subtype_of_sealed_class

import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lore/screens/rp_room.dart';
import 'package:lore/services/rp_story_export.dart';
import 'package:lore/services/rp_story_import.dart';
import 'package:lore/services/staged_account_service.dart';
import 'package:lore/services/staged_restore_service.dart';
import 'package:lore/services/staged_room_post_writer.dart';
import 'package:lore/services/staged_story_publish.dart';
import 'package:lore/services/staged_story_review.dart';
import 'package:lore/services/staged_story_upload.dart';

class _App extends Fake implements FirebaseApp {
  _App(String projectId)
    : options = FirebaseOptions(
        apiKey: 'demo',
        appId: 'demo',
        messagingSenderId: 'demo',
        projectId: projectId,
      );

  @override
  final FirebaseOptions options;

  @override
  String get name => 'review-test';
}

class _User extends Fake implements User {
  _User(this.uid);

  @override
  final String uid;
  @override
  bool get isAnonymous => false;
}

class _Auth extends Fake implements FirebaseAuth {
  _Auth(this.app, this.user);

  @override
  final FirebaseApp app;
  User? user;

  @override
  User? get currentUser => user;
}

class _Functions extends Fake implements FirebaseFunctions {
  _Functions(this.store);
  final _Firestore store;
  bool fail = false;

  @override
  FirebaseApp get app => store.app;

  @override
  HttpsCallable httpsCallable(String name, {HttpsCallableOptions? options}) {
    if (name == 'startStagedRestore') return _StartCallable(this);
    if (name != 'finalizeStagedRestore') {
      throw StateError('Unexpected function.');
    }
    return _Callable(this);
  }
}

class _StartCallable extends Fake implements HttpsCallable {
  _StartCallable(this.functions);
  final _Functions functions;

  @override
  Future<HttpsCallableResult<T>> call<T>([dynamic parameters]) async {
    final store = functions.store;
    final room = 'sessions_v2/${parameters['sessionId']}';
    final livePath = '$room/posts';
    final version = await store.runTransaction<int>((transaction) async {
      final ref = store
          .collection('sessions_v2')
          .doc(parameters['sessionId'] as String)
          .collection('restore')
          .doc('state');
      final current = (await transaction.get(ref)).data();
      store.beforeQuery?.call(livePath);
      if (store.documents.keys.any((path) => path.startsWith('$livePath/'))) {
        throw FirebaseFunctionsException(
          code: 'failed-precondition',
          message: 'The room already has posts. Use an empty room.',
        );
      }
      if (current != null &&
          (current['importerCode'] != parameters['importerCode'] ||
              current['reviewerCode'] != parameters['reviewerCode'] ||
              ![
                'uploading',
                'verifying',
                'rejected',
                'cancelled',
              ].contains(current['status']))) {
        throw FirebaseFunctionsException(
          code: 'failed-precondition',
          message: 'The existing restore cannot be restarted.',
        );
      }
      final version = current == null
          ? 0
          : (current['reviewVersion'] as int) + 1;
      transaction.set(ref, {
        'status': 'uploading',
        'importerCode': parameters['importerCode'],
        'reviewerCode': parameters['reviewerCode'],
        'postCount': parameters['postCount'],
        'metadataCount': parameters['metadataCount'],
        'reviewVersion': version,
        'decisionVersion': current?['decisionVersion'] ?? 0,
      });
      return version;
    });
    return _Result<T>({'reviewVersion': version} as T);
  }
}

class _Callable extends Fake implements HttpsCallable {
  _Callable(this.functions);
  final _Functions functions;

  @override
  Future<HttpsCallableResult<T>> call<T>([dynamic parameters]) async {
    if (functions.fail) throw StateError('Finalization failed.');
    final path = 'sessions_v2/${parameters['sessionId']}/restore/state';
    final state = functions.store.documents[path]!;
    if (state['status'] != 'approved' ||
        state['reviewVersion'] != parameters['reviewVersion']) {
      throw StateError('The restore changed.');
    }
    state['status'] = 'completed';
    return _Result<T>({'status': 'completed'} as T);
  }
}

class _Result<T> extends Fake implements HttpsCallableResult<T> {
  _Result(this.data);
  @override
  final T data;
}

class _Metadata extends Fake implements SnapshotMetadata {
  _Metadata(this.pending, this.cached);

  final bool pending;
  final bool cached;

  @override
  bool get hasPendingWrites => pending;

  @override
  bool get isFromCache => cached;
}

class _DocumentSnapshot<T> extends Fake implements DocumentSnapshot<T> {
  _DocumentSnapshot(this.value, this.metadata);

  final T? value;
  @override
  final SnapshotMetadata metadata;

  @override
  T? data() => value;

  @override
  bool get exists => value != null;
}

class _QueryDocument extends Fake
    implements QueryDocumentSnapshot<Map<String, dynamic>> {
  _QueryDocument(this.id, this.value, this.reference);

  @override
  final String id;
  final Map<String, dynamic> value;
  @override
  final DocumentReference<Map<String, dynamic>> reference;

  @override
  Map<String, dynamic> data() => Map.of(value);
}

class _QuerySnapshot extends Fake
    implements QuerySnapshot<Map<String, dynamic>> {
  _QuerySnapshot(this.docs, this.metadata);

  @override
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> docs;
  @override
  final SnapshotMetadata metadata;
}

class _Document extends Fake
    implements DocumentReference<Map<String, dynamic>> {
  _Document(this.store, this.path);

  final _Firestore store;
  @override
  final String path;

  @override
  CollectionReference<Map<String, dynamic>> collection(String path) =>
      _Collection(store, '${this.path}/$path');

  @override
  Future<DocumentSnapshot<Map<String, dynamic>>> get([
    GetOptions? options,
  ]) async {
    if (options?.source != Source.server) {
      throw StateError('Expected server read.');
    }
    return _DocumentSnapshot(
      store.documents[path] == null ? null : Map.of(store.documents[path]!),
      _Metadata(store.pending, store.cached),
    );
  }
}

class _Collection extends Fake
    implements CollectionReference<Map<String, dynamic>> {
  _Collection(this.store, this.path);

  final _Firestore store;
  @override
  final String path;

  @override
  DocumentReference<Map<String, dynamic>> doc([String? path]) =>
      _Document(store, '${this.path}/$path');

  @override
  Query<Map<String, dynamic>> limit(int limit) => _LimitedQuery(this, limit);

  @override
  Future<QuerySnapshot<Map<String, dynamic>>> get([GetOptions? options]) async {
    if (options?.source != Source.server) {
      throw StateError('Expected server read.');
    }
    store.beforeQuery?.call(path);
    final prefix = '$path/';
    return _QuerySnapshot([
      for (final entry in store.documents.entries)
        if (entry.key.startsWith(prefix) &&
            !entry.key.substring(prefix.length).contains('/'))
          _QueryDocument(
            entry.key.substring(prefix.length),
            entry.value,
            _Document(store, entry.key),
          ),
    ], _Metadata(store.pending, store.cached));
  }
}

class _LimitedQuery extends Fake implements Query<Map<String, dynamic>> {
  _LimitedQuery(this.collection, this.maxDocs);

  final _Collection collection;
  final int maxDocs;

  @override
  Future<QuerySnapshot<Map<String, dynamic>>> get([GetOptions? options]) async {
    final result = await collection.get(options);
    return _QuerySnapshot(result.docs.take(maxDocs).toList(), result.metadata);
  }
}

class _Transaction extends Fake implements Transaction {
  _Transaction(this.store);

  final _Firestore store;
  final updates = <String, Map<String, dynamic>>{};
  final sets = <String, Map<String, dynamic>>{};

  @override
  Future<DocumentSnapshot<T>> get<T extends Object?>(
    DocumentReference<T> reference,
  ) async => _DocumentSnapshot(
    store.documents[reference.path] as T?,
    _Metadata(false, false),
  );

  @override
  Transaction update(DocumentReference reference, Map<String, dynamic> data) {
    updates[reference.path] = data;
    return this;
  }

  @override
  Transaction set<T>(
    DocumentReference<T> reference,
    T data, [
    SetOptions? options,
  ]) {
    sets[reference.path] = Map<String, dynamic>.from(
      data as Map<String, dynamic>,
    );
    return this;
  }
}

class _Batch extends Fake implements WriteBatch {
  _Batch(this.store);

  final _Firestore store;
  final writes = <String, Map<String, dynamic>?>{};

  @override
  void delete(DocumentReference document) => writes[document.path] = null;

  @override
  void set<T>(DocumentReference<T> document, T data, [SetOptions? options]) {
    writes[document.path] = Map<String, dynamic>.from(
      data as Map<String, dynamic>,
    );
  }

  @override
  Future<void> commit() async {
    store.batchCount++;
    if (store.batchCount == store.failBatchAt) {
      throw StateError('Simulated batch failure.');
    }
    for (final entry in writes.entries) {
      if (entry.value == null) {
        store.documents.remove(entry.key);
      } else {
        store.documents[entry.key] = entry.value!;
      }
    }
  }
}

class _Firestore extends Fake implements FirebaseFirestore {
  _Firestore([String projectId = 'demo-review']) : app = _App(projectId);

  @override
  final FirebaseApp app;
  final documents = <String, Map<String, dynamic>>{};
  bool pending = false;
  bool cached = false;
  int batchCount = 0;
  int? failBatchAt;
  int transactionCount = 0;
  int completedTransactions = 0;
  void Function(int)? beforeTransaction;
  void Function(String)? beforeQuery;

  @override
  WriteBatch batch() => _Batch(this);

  @override
  CollectionReference<Map<String, dynamic>> collection(String path) =>
      _Collection(this, path);

  @override
  Future<T> runTransaction<T>(
    TransactionHandler<T> transactionHandler, {
    Duration timeout = const Duration(seconds: 30),
    int maxAttempts = 5,
  }) async {
    transactionCount++;
    beforeTransaction?.call(transactionCount);
    final transaction = _Transaction(this);
    final result = await transactionHandler(transaction);
    completedTransactions++;
    documents.addAll(transaction.sets);
    for (final entry in transaction.updates.entries) {
      documents[entry.key]!.addAll(entry.value);
    }
    return result;
  }
}

void main() {
  testWidgets('read-only room post renders restored formatting', (
    tester,
  ) async {
    final post = RPPost.fromData({
      'id': 'post',
      'authorCode': 'bob',
      'authorName': 'Bob',
      'content': 'Story',
      'contentRuns': '[{"text":"Story","bold":true}]',
      'createdAt': Timestamp(1, 0),
    }, 'bob');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ReadOnlyRPPost(post: post)),
      ),
    );
    final richText = tester.widget<RichText>(
      find.text('Story', findRichText: true),
    );
    final span = richText.text as TextSpan;
    expect(span.children!.single.style!.fontWeight, FontWeight.bold);
  });

  const statePath = 'sessions_v2/room/restore/state';
  const postsPath = '$statePath/posts';
  const metadataPath = '$statePath/metadata';
  const metadataJson =
      '{"format":"lore-rp-story","version":1,'
      '"exportedAt":"2026-01-01T00:00:00.000Z","sessionId":"old-room",'
      '"session":{"chapters":["Chapter 1"],"postChapters":{"earlier":"Chapter 1"}},'
      '"postCount":0,"posts":[]}';
  late _Firestore firestore;
  late StagedStoryReviewService service;
  late _Functions functions;

  Map<String, dynamic> post(int time, String content) => {
    'authorCode': 'author',
    'authorName': 'Earlier name',
    'createdAt': Timestamp(time, 0),
    'content': content,
    'contentIv': 'nonce',
    'quotedContent': 'quote',
    'quotedContentIv': 'nonce',
    'encrypted': true,
  };
  Future<String?> decrypt(String cipher, String iv) async =>
      cipher == 'metadata' ? metadataJson : 'plain:$cipher';
  Future<StagedStoryReview> load() => service.load(
    sessionId: 'room',
    reviewerCode: 'reviewer',
    decrypt: decrypt,
  );

  setUp(() {
    firestore = _Firestore();
    service = StagedStoryReviewService(firestore);
    functions = _Functions(firestore);
    firestore.documents[statePath] = {
      'status': 'review',
      'importerCode': 'importer',
      'reviewerCode': 'reviewer',
      'postCount': 2,
      'metadataCount': 1,
      'reviewVersion': 1,
      'decisionVersion': 0,
    };
    firestore.documents['$postsPath/later'] = post(2, 'second');
    firestore.documents['$postsPath/earlier'] = post(1, 'first');
    firestore.documents['$metadataPath/000000'] = {
      'cipher': 'metadata',
      'iv': 'nonce',
    };
  });

  test(
    'loads and decrypts the complete server snapshot before approval',
    () async {
      final review = await load();
      expect(review.posts.map((post) => post.id), ['earlier', 'later']);
      expect(review.posts.first.data['content'], 'plain:first');
      expect(review.posts.first.data['quotedContent'], 'plain:quote');
      expect(review.posts.first.data['authorName'], 'Earlier name');
      expect(review.session['chapters'], ['Chapter 1']);
      expect(review.sourceSessionId, 'old-room');
      expect(
        () => (review.session['chapters'] as List).clear(),
        throwsUnsupportedError,
      );
      expect(review.posts.first.data.containsKey('contentIv'), isFalse);
      expect(() => review.posts.clear(), throwsUnsupportedError);
      expect(
        () => review.posts.first.data['content'] = 'changed',
        throwsUnsupportedError,
      );
      await service.decide(review, approve: true);
      expect(firestore.documents[statePath]!['status'], 'approved');
      expect(firestore.documents[statePath]!['decisionVersion'], 1);
    },
  );

  test(
    'rejects incomplete, cached, pending or undecryptable snapshots',
    () async {
      firestore.documents.remove('$postsPath/later');
      await expectLater(load(), throwsStateError);
      firestore.documents['$postsPath/later'] = post(2, 'second');
      final metadata = firestore.documents.remove('$metadataPath/000000')!;
      await expectLater(load(), throwsFormatException);
      firestore.documents['$metadataPath/000000'] = metadata;
      firestore.cached = true;
      await expectLater(load(), throwsStateError);
      firestore.cached = false;
      firestore.pending = true;
      await expectLater(load(), throwsStateError);
      firestore.pending = false;
      await expectLater(
        service.load(
          sessionId: 'room',
          reviewerCode: 'reviewer',
          decrypt: (_, _) async => null,
        ),
        throwsStateError,
      );
      expect(firestore.documents[statePath]!['status'], 'review');
    },
  );

  test(
    'cannot decide on an outdated review and can reject a fresh one',
    () async {
      final oldReview = await load();
      firestore.documents[statePath]!['reviewVersion'] = 2;
      await expectLater(
        service.decide(oldReview, approve: true),
        throwsStateError,
      );
      await expectLater(
        service.decide(oldReview, approve: false),
        throwsStateError,
      );
      final newReview = await load();
      await service.decide(newReview, approve: false);
      expect(firestore.documents[statePath]!['status'], 'rejected');
      expect(firestore.documents[statePath]!['decisionVersion'], 2);
    },
  );

  test(
    'detects changes while decrypting and refuses non-demo projects',
    () async {
      await expectLater(
        service.load(
          sessionId: 'room',
          reviewerCode: 'reviewer',
          decrypt: (cipher, iv) async {
            firestore.documents[statePath]!['reviewVersion'] = 2;
            return cipher == 'metadata' ? metadataJson : 'plain:$cipher';
          },
        ),
        throwsStateError,
      );
      expect(
        () => StagedStoryReviewService(_Firestore('production')),
        throwsStateError,
      );
    },
  );

  test('publishing rejects a different functions project', () {
    expect(
      () => StagedStoryPublishService(
        firestore,
        functions: _Functions(_Firestore('demo-other')),
      ),
      throwsStateError,
    );
  });

  test('upload rejects a different functions project', () {
    expect(
      () => StagedStoryUploadService(
        firestore,
        functions: _Functions(_Firestore('demo-other')),
      ),
      throwsStateError,
    );
  });

  test('stages the backup and loads the frozen posts for review', () async {
    firestore.documents.clear();
    firestore.documents['sessions_v2/room'] = {
      'participants': ['importer', 'reviewer'],
    };
    final aes = AesGcm.with256bits();
    final key = await aes.newSecretKey();
    final summary = String.fromCharCode(0x1f680) * 20000;
    final backup = RpStoryBackup(
      sessionId: 'old-room',
      exportedAt: DateTime.utc(2026),
      session: {
        'chapters': ['Chapter 1'],
        'postChapters': {'post': 'Chapter 1'},
        'participantNames': {'old': 'Earlier name'},
        'summary': summary,
      },
      posts: [
        StoryPost('post', {
          'authorCode': 'old',
          'authorName': 'Earlier name',
          'content': 'Story',
          'createdAt': Timestamp(1, 1000),
        }),
      ],
    );
    await StagedStoryUploadService(firestore, functions: functions).stage(
      sessionId: 'room',
      importerCode: 'importer',
      reviewerCode: 'reviewer',
      backup: backup,
      authorCodes: {'old': 'reviewer'},
      encrypt: (plain) async {
        final box = await aes.encrypt(utf8.encode(plain), secretKey: key);
        return {
          'cipher': base64.encode(box.cipherText + box.mac.bytes),
          'iv': base64.encode(box.nonce),
        };
      },
    );
    expect(firestore.documents[statePath]!['status'], 'review');
    Future<String?> decryptRoom(String cipher, String iv) async {
      final bytes = base64.decode(cipher);
      return utf8.decode(
        await aes.decrypt(
          SecretBox(
            bytes.sublist(0, bytes.length - 16),
            nonce: base64.decode(iv),
            mac: Mac(bytes.sublist(bytes.length - 16)),
          ),
          secretKey: key,
        ),
      );
    }

    final review = await service.load(
      sessionId: 'room',
      reviewerCode: 'reviewer',
      decrypt: decryptRoom,
    );
    expect(review.posts.single.data['content'], 'Story');
    expect(review.posts.single.data['authorCode'], 'reviewer');
    expect(review.session['chapters'], ['Chapter 1']);
    expect(review.session['postChapters'], {'post': 'Chapter 1'});
    expect(review.session['participantNames'], {'old': 'Earlier name'});
    expect(review.session['summary'], summary);
    expect(firestore.documents[statePath]!['metadataCount'], greaterThan(1));
    await service.decide(review, approve: true);
    expect(firestore.documents[statePath]!['decisionVersion'], 1);
    Future<void> publish() =>
        StagedStoryPublishService(firestore, functions: functions).publish(
          sessionId: 'room',
          importerCode: 'importer',
          backup: backup,
          authorCodes: {'old': 'reviewer'},
          decrypt: decryptRoom,
        );
    backup.session['chapters'] = ['Changed'];
    await expectLater(publish(), throwsFormatException);
    expect(firestore.documents['sessions_v2/room/posts/post'], isNull);
    backup.session['chapters'] = ['Chapter 1'];
    firestore.documents['sessions_v2/room/posts/unexpected'] = {
      'content': 'existing',
    };
    await expectLater(publish(), throwsFormatException);
    expect(firestore.documents['sessions_v2/room/posts/unexpected'], isNotNull);
    firestore.documents.remove('sessions_v2/room/posts/unexpected');
    functions.fail = true;
    await expectLater(publish(), throwsStateError);
    expect(firestore.documents[statePath]!['status'], 'approved');
    functions.fail = false;
    await publish();
    expect(firestore.documents[statePath]!['status'], 'completed');
    functions.fail = true;
    await publish();
    backup.posts.single.data['content'] = 'Different backup';
    await expectLater(publish(), throwsFormatException);
    backup.posts.single.data['content'] = 'Story';
    functions.fail = false;
    expect(
      firestore.documents['sessions_v2/room/posts/post'],
      firestore.documents['$postsPath/post'],
    );
    expect(
      firestore.documents['sessions_v2/room/story_metadata/000000'],
      firestore.documents['$metadataPath/000000'],
    );
  });

  test('retries a partially uploaded multi-batch story', () async {
    firestore.documents.clear();
    firestore.documents['sessions_v2/room'] = {
      'participants': ['importer', 'reviewer'],
    };
    final backup = RpStoryBackup(
      sessionId: 'old-room',
      exportedAt: DateTime.utc(2026),
      session: {},
      posts: [
        for (var i = 0; i < 401; i++)
          StoryPost('post-$i', {
            'authorCode': 'old',
            'authorName': 'Writer',
            'content': 'Story $i',
            'createdAt': Timestamp(i, 0),
          }),
      ],
    );
    Future<void> stage() =>
        StagedStoryUploadService(firestore, functions: functions).stage(
          sessionId: 'room',
          importerCode: 'importer',
          reviewerCode: 'reviewer',
          backup: backup,
          authorCodes: {'old': 'importer'},
          encrypt: (_) async => {
            'cipher': base64.encode(List.filled(16, 0)),
            'iv': base64.encode(List.filled(12, 0)),
          },
        );
    firestore.failBatchAt = 2;
    await expectLater(stage(), throwsStateError);
    expect(firestore.documents[statePath]!['status'], 'uploading');
    expect(
      firestore.documents.keys
          .where((key) => key.startsWith('$postsPath/'))
          .length,
      400,
    );
    firestore.failBatchAt = null;
    await stage();
    expect(firestore.documents[statePath]!['status'], 'review');
    expect(
      firestore.documents.keys
          .where((key) => key.startsWith('$postsPath/'))
          .length,
      401,
    );
  });

  test(
    'resumes publishing approved posts without overwriting existing data',
    () async {
      firestore.documents.clear();
      firestore.documents['sessions_v2/room'] = {
        'participants': ['importer', 'reviewer'],
      };
      final aes = AesGcm.with256bits();
      final key = await aes.newSecretKey();
      final backup = RpStoryBackup(
        sessionId: 'old-room',
        exportedAt: DateTime.utc(2026),
        session: {
          'chapters': ['Chapter 1'],
        },
        posts: [
          for (var i = 0; i < 12; i++)
            StoryPost('post-$i', {
              'authorCode': 'old',
              'authorName': 'Writer',
              'content': 'Story $i',
              'createdAt': Timestamp(i, 0),
            }),
        ],
      );
      Future<Map<String, String>> encryptRoom(String text) async {
        final box = await aes.encrypt(utf8.encode(text), secretKey: key);
        return {
          'cipher': base64.encode(box.cipherText + box.mac.bytes),
          'iv': base64.encode(box.nonce),
        };
      }

      Future<String?> decryptRoom(String cipher, String iv) async {
        final bytes = base64.decode(cipher);
        return utf8.decode(
          await aes.decrypt(
            SecretBox(
              bytes.sublist(0, bytes.length - 16),
              nonce: base64.decode(iv),
              mac: Mac(bytes.sublist(bytes.length - 16)),
            ),
            secretKey: key,
          ),
        );
      }

      await StagedStoryUploadService(firestore, functions: functions).stage(
        sessionId: 'room',
        importerCode: 'importer',
        reviewerCode: 'reviewer',
        backup: backup,
        authorCodes: {'old': 'importer'},
        encrypt: encryptRoom,
      );
      final review = await service.load(
        sessionId: 'room',
        reviewerCode: 'reviewer',
        decrypt: decryptRoom,
      );
      await service.decide(review, approve: true);
      Future<void> publish() =>
          StagedStoryPublishService(firestore, functions: functions).publish(
            sessionId: 'room',
            importerCode: 'importer',
            backup: backup,
            authorCodes: {'old': 'importer'},
            decrypt: decryptRoom,
          );
      backup.posts.first.data['content'] = 'Wrong backup';
      await expectLater(publish(), throwsFormatException);
      backup.posts.first.data['content'] = 'Story 0';
      firestore.failBatchAt = firestore.batchCount + 2;
      await expectLater(publish(), throwsStateError);
      expect(firestore.documents[statePath]!['status'], 'approved');
      expect(
        firestore.documents.keys
            .where((key) => key.startsWith('sessions_v2/room/posts/'))
            .length,
        10,
      );
      firestore.failBatchAt = null;
      await publish();
      expect(firestore.documents[statePath]!['status'], 'completed');
      expect(
        firestore.documents.keys
            .where((key) => key.startsWith('sessions_v2/room/posts/'))
            .length,
        12,
      );
    },
  );

  test(
    'does not publish an outdated verification or lose timestamps',
    () async {
      firestore.documents.clear();
      firestore.documents['sessions_v2/room'] = {
        'participants': ['importer', 'reviewer'],
      };
      final backup = RpStoryBackup(
        sessionId: 'old-room',
        exportedAt: DateTime.utc(2026),
        session: {},
        posts: [
          StoryPost('post', {
            'authorCode': 'old',
            'authorName': 'Writer',
            'content': 'Story',
            'createdAt': Timestamp(1, 123),
          }),
        ],
      );
      Future<void> stage() =>
          StagedStoryUploadService(firestore, functions: functions).stage(
            sessionId: 'room',
            importerCode: 'importer',
            reviewerCode: 'reviewer',
            backup: backup,
            authorCodes: {'old': 'importer'},
            encrypt: (_) async => {
              'cipher': base64.encode(List.filled(16, 0)),
              'iv': base64.encode(List.filled(12, 0)),
            },
          );
      await expectLater(stage(), throwsFormatException);
      expect(firestore.documents.containsKey(statePath), isFalse);
      backup.posts.single.data['createdAt'] = Timestamp(1, 0);
      firestore.beforeTransaction = (number) {
        if (number == 3) {
          firestore.documents[statePath]!['reviewVersion'] = 2;
        }
      };
      await expectLater(stage(), throwsStateError);
      expect(firestore.documents[statePath]!['status'], 'verifying');
      firestore.beforeTransaction = null;
      await stage();
      expect(firestore.documents[statePath]!['reviewVersion'], 4);
      expect(firestore.documents[statePath]!['status'], 'review');
    },
  );

  test(
    'leaves a mismatched frozen set retryable and never requests review',
    () async {
      firestore.documents.clear();
      firestore.documents['sessions_v2/room'] = {
        'participants': ['importer', 'reviewer'],
      };
      final backup = RpStoryBackup(
        sessionId: 'old-room',
        exportedAt: DateTime.utc(2026),
        session: {},
        posts: [
          StoryPost('post', {
            'authorCode': 'old',
            'authorName': 'Writer',
            'content': 'Story',
            'createdAt': Timestamp(1, 0),
          }),
        ],
      );
      Future<void> stage() =>
          StagedStoryUploadService(firestore, functions: functions).stage(
            sessionId: 'room',
            importerCode: 'importer',
            reviewerCode: 'reviewer',
            backup: backup,
            authorCodes: {'old': 'importer'},
            encrypt: (_) async => {
              'cipher': base64.encode(List.filled(16, 0)),
              'iv': base64.encode(List.filled(12, 0)),
            },
          );
      firestore.beforeQuery = (path) {
        if (path == postsPath &&
            firestore.documents[statePath]?['status'] == 'verifying') {
          firestore.documents['$postsPath/post']!['authorName'] = 'Changed';
        }
      };
      await expectLater(stage(), throwsFormatException);
      expect(firestore.documents[statePath]!['status'], 'verifying');
      firestore.beforeQuery = null;
      await stage();
      expect(firestore.documents[statePath]!['status'], 'review');
      expect(firestore.documents['$postsPath/post']!['authorName'], 'Writer');
    },
  );

  test(
    'populated rooms are not frozen and can retry after posts are removed',
    () async {
      firestore.documents.clear();
      firestore.documents['sessions_v2/room'] = {
        'participants': ['importer', 'reviewer'],
      };
      const livePath = 'sessions_v2/room/posts/existing';
      final existing = {'content': 'existing'};
      firestore.documents[livePath] = existing;
      final backup = RpStoryBackup(
        sessionId: 'old-room',
        exportedAt: DateTime.utc(2026),
        session: {},
        posts: [],
      );
      final uploader = StagedStoryUploadService(
        firestore,
        functions: functions,
      );
      Future<void> stage() => uploader.stage(
        sessionId: 'room',
        importerCode: 'importer',
        reviewerCode: 'reviewer',
        backup: backup,
        authorCodes: {},
        encrypt: (_) async => {
          'cipher': base64.encode(List.filled(16, 0)),
          'iv': base64.encode(List.filled(12, 0)),
        },
      );
      await expectLater(stage(), throwsA(isA<FirebaseFunctionsException>()));
      expect(firestore.documents[statePath], isNull);
      expect(firestore.documents[livePath], existing);
      expect(
        firestore.documents.keys.where(
          (path) => path.startsWith('$postsPath/'),
        ),
        isEmpty,
      );
      firestore.documents.remove(livePath);
      firestore.beforeQuery = (path) {
        if (path == 'sessions_v2/room/posts') {
          firestore.documents[livePath] = existing;
        }
      };
      await expectLater(stage(), throwsA(isA<FirebaseFunctionsException>()));
      expect(firestore.documents[statePath], isNull);
      expect(firestore.documents[livePath], existing);
      firestore.beforeQuery = null;
      firestore.documents.remove(livePath);
      await stage();
      expect(firestore.documents[statePath]!['status'], 'review');
      await expectLater(
        uploader.cancel(sessionId: 'room', importerCode: 'importer'),
        throwsStateError,
      );
    },
  );

  test(
    'a superseded uploader cannot advance the new upload to review',
    () async {
      firestore.documents.clear();
      firestore.documents['sessions_v2/room'] = {
        'participants': ['importer', 'reviewer'],
      };
      final uploader = StagedStoryUploadService(
        firestore,
        functions: functions,
      );
      final backup = RpStoryBackup(
        sessionId: 'old-room',
        exportedAt: DateTime.utc(2026),
        session: {},
        posts: [],
      );
      firestore.beforeQuery = (path) {
        if (path == postsPath) {
          firestore.documents[statePath]!['reviewVersion'] = 1;
        }
      };
      await expectLater(
        uploader.stage(
          sessionId: 'room',
          importerCode: 'importer',
          reviewerCode: 'reviewer',
          backup: backup,
          authorCodes: {},
          encrypt: (_) async => {
            'cipher': base64.encode(List.filled(16, 0)),
            'iv': base64.encode(List.filled(12, 0)),
          },
        ),
        throwsStateError,
      );
      expect(firestore.documents[statePath]!['status'], 'uploading');
      firestore.beforeQuery = null;
      await expectLater(
        uploader.cancel(
          sessionId: 'room',
          importerCode: 'importer',
          expectedVersion: 0,
        ),
        throwsStateError,
      );
      expect(firestore.documents[statePath]!['status'], 'uploading');
      await uploader.cancel(sessionId: 'room', importerCode: 'importer');
      expect(firestore.documents[statePath]!['status'], 'cancelled');
    },
  );

  test('two accounts share a key and restore a complete story', () async {
    firestore.documents.clear();
    final alice = await X25519().newKeyPair();
    final bob = await X25519().newKeyPair();
    firestore.documents['accounts_v2/alice-uid'] = {'code': 'alice'};
    firestore.documents['accounts_v2/bob-uid'] = {'code': 'bob'};
    firestore.documents['profiles_v2/alice'] = {
      'uid': 'alice-uid',
      'code': 'alice',
      'displayNameOriginal': 'Alice',
      'publicKey': base64.encode((await alice.extractPublicKey()).bytes),
    };
    firestore.documents['profiles_v2/bob'] = {
      'uid': 'bob-uid',
      'code': 'bob',
      'displayNameOriginal': 'Bob',
      'publicKey': base64.encode((await bob.extractPublicKey()).bytes),
    };
    firestore.documents['sessions_v2/room'] = {
      'participants': ['alice', 'bob'],
    };
    final auth = _Auth(firestore.app, _User('alice-uid'));
    final restore = StagedRestoreService(
      auth: auth,
      firestore: firestore,
      functions: functions,
    );
    expect(
      await restore.loadRoomPosts(sessionId: 'room', identity: alice),
      isEmpty,
    );
    expect(firestore.documents['sessions_v2/room/keys/alice'], isNotNull);
    expect(firestore.documents['sessions_v2/room/keys/bob'], isNotNull);
    await expectLater(
      restore.loadPublishedPosts(sessionId: 'room', identity: alice),
      throwsStateError,
    );
    final completedTransactions = firestore.completedTransactions;
    final bobPublic = firestore.documents['profiles_v2/bob']!['publicKey'];
    firestore.beforeTransaction = (_) {
      firestore.documents['profiles_v2/bob']!['publicKey'] = 'changed';
    };
    await expectLater(
      restore.loadRoomPosts(sessionId: 'room', identity: alice),
      throwsStateError,
    );
    expect(firestore.completedTransactions, completedTransactions + 1);
    firestore.beforeTransaction = null;
    firestore.documents['profiles_v2/bob']!['publicKey'] = bobPublic;
    firestore.beforeQuery = (path) {
      if (path == 'sessions_v2/room/posts') {
        firestore.documents[statePath] = {'status': 'uploading'};
      }
    };
    await expectLater(
      restore.loadRoomPosts(sessionId: 'room', identity: alice),
      throwsStateError,
    );
    firestore.beforeQuery = null;
    firestore.documents.remove(statePath);
    final backup = RpStoryBackup(
      sessionId: 'old-room',
      exportedAt: DateTime.utc(2026),
      session: {
        'title': 'Imported story',
        'summary': 'A restored story.',
        'genre': 'Fantasy',
        'chapters': ['Chapter 1'],
        'postChapters': {'post': 'Chapter 1'},
      },
      posts: [
        StoryPost('post', {
          'authorCode': 'old-bob',
          'authorName': 'Bob before migration',
          'content': 'Story',
          'contentRuns': '[{"text":"Story","bold":true}]',
          'createdAt': Timestamp(1, 0),
        }),
      ],
    );
    await restore.stage(
      sessionId: 'room',
      reviewerCode: 'bob',
      identity: alice,
      backup: backup,
      authorCodes: {'old-bob': 'bob'},
    );
    expect(firestore.documents[statePath]!['status'], 'review');
    expect(firestore.documents['$postsPath/post']!['content'], isNot('Story'));
    await expectLater(
      restore.loadPublishedPosts(sessionId: 'room', identity: alice),
      throwsStateError,
    );
    await expectLater(
      restore.loadRoomPosts(sessionId: 'room', identity: alice),
      throwsStateError,
    );
    auth.user = _User('bob-uid');
    final review = await restore.loadReview(sessionId: 'room', identity: bob);
    expect(review.posts.single.data['content'], 'Story');
    expect(
      review.posts.single.data['contentRuns'],
      '[{"text":"Story","bold":true}]',
    );
    expect(review.session['chapters'], ['Chapter 1']);
    await restore.decide(review, approve: true);
    auth.user = _User('alice-uid');
    await restore.publish(
      sessionId: 'room',
      identity: alice,
      backup: backup,
      authorCodes: {'old-bob': 'bob'},
    );
    expect(firestore.documents[statePath]!['status'], 'completed');
    expect(
      firestore.documents['sessions_v2/room/posts/post'],
      firestore.documents['$postsPath/post'],
    );
    final alicePosts = await restore.loadPublishedPosts(
      sessionId: 'room',
      identity: alice,
    );
    expect(alicePosts.single['id'], 'post');
    expect(alicePosts.single['authorCode'], 'bob');
    expect(alicePosts.single['content'], 'Story');
    expect(alicePosts.single['contentRuns'], '[{"text":"Story","bold":true}]');
    expect(alicePosts.single['createdAt'], Timestamp(1, 0));
    expect(alicePosts.single.containsKey('contentIv'), isFalse);
    final visiblePost = RPPost.fromData(alicePosts.single, 'bob');
    expect(visiblePost.content, 'Story');
    expect(visiblePost.isUser, isTrue);
    expect(visiblePost.runs.single, {'text': 'Story', 'bold': true});
    expect(visiblePost.timestamp, Timestamp(1, 0).toDate());
    auth.user = _User('bob-uid');
    final bobPosts = await restore.loadPublishedPosts(
      sessionId: 'room',
      identity: bob,
    );
    expect(bobPosts, alicePosts);
    expect(
      await restore.loadRoomPosts(sessionId: 'room', identity: bob),
      bobPosts,
    );
    final roomContent = await restore.loadRoomContent(
      sessionId: 'room',
      identity: bob,
    );
    expect(roomContent.posts, bobPosts);
    expect(roomContent.session?['title'], 'Imported story');
    expect(roomContent.session?['chapters'], ['Chapter 1']);
    expect(roomContent.session?['postChapters'], {'post': 'Chapter 1'});
    expect(
      () => roomContent.session!['chapters'] = <String>[],
      throwsUnsupportedError,
    );
    expect(
      () => (roomContent.session!['chapters'] as List).clear(),
      throwsUnsupportedError,
    );

    final metadataPath = 'sessions_v2/room/story_metadata/000000';
    final savedMetadata = firestore.documents.remove(metadataPath)!;
    expect(
      await restore.loadRoomPosts(sessionId: 'room', identity: bob),
      bobPosts,
    );
    await expectLater(
      restore.loadRoomContent(sessionId: 'room', identity: bob),
      throwsStateError,
    );
    firestore.documents[metadataPath] = savedMetadata;
    firestore.beforeQuery = (path) {
      if (path == 'sessions_v2/room/story_metadata') {
        firestore.documents[statePath]!['reviewVersion'] = 2;
        firestore.documents[statePath]!['decisionVersion'] = 2;
      }
    };
    await expectLater(
      restore.loadRoomContent(sessionId: 'room', identity: bob),
      throwsStateError,
    );
    firestore.beforeQuery = null;
    firestore.documents[statePath]!['reviewVersion'] = 1;
    firestore.documents[statePath]!['decisionVersion'] = 1;
    final chapterWriter = StagedRoomPostWriter(
      auth: auth,
      firestore: firestore,
      account: const StagedAccount(uid: 'bob-uid', code: 'bob', name: 'Bob'),
      identity: bob,
    );
    expect(
      await chapterWriter.addChapter(sessionId: 'room', name: 'Chapter 2'),
      (name: 'Chapter 2', created: true),
    );
    expect(
      await chapterWriter.addChapter(sessionId: 'room', name: 'chapter 2'),
      (name: 'Chapter 2', created: false),
    );
    await expectLater(
      chapterWriter.addChapter(sessionId: 'room', name: 'Bad/name'),
      throwsArgumentError,
    );
    final roomWithNewChapter = await restore.loadRoomContent(
      sessionId: 'room',
      identity: bob,
    );
    expect(roomWithNewChapter.session?['chapters'], ['Chapter 1', 'Chapter 2']);
    firestore.documents[statePath]!['status'] = 'review';
    await expectLater(
      chapterWriter.addChapter(sessionId: 'room', name: 'Locked'),
      throwsStateError,
    );
    expect(
      firestore.documents['sessions_v2/room/room_chapters/locked'],
      isNull,
    );
    firestore.documents[statePath]!['status'] = 'completed';

    firestore.documents[statePath]!['status'] = 'rejected';
    expect(
      await restore.loadRoomPosts(sessionId: 'room', identity: bob),
      bobPosts,
    );
    await expectLater(
      restore.loadPublishedPosts(sessionId: 'room', identity: bob),
      throwsStateError,
    );
    firestore.documents[statePath]!['status'] = 'completed';
    await expectLater(
      restore.loadPublishedPosts(sessionId: 'room', identity: alice),
      throwsStateError,
    );
    final savedContent =
        firestore.documents['sessions_v2/room/posts/post']!['content'];
    firestore.documents['sessions_v2/room/posts/post']!['content'] = 'bad';
    await expectLater(
      restore.loadPublishedPosts(sessionId: 'room', identity: bob),
      throwsFormatException,
    );
    firestore.documents['sessions_v2/room/posts/post']!['content'] =
        savedContent;
    firestore.beforeQuery = (path) {
      if (path == 'sessions_v2/room/posts') auth.user = null;
    };
    await expectLater(
      restore.loadPublishedPosts(sessionId: 'room', identity: bob),
      throwsStateError,
    );
    firestore.beforeQuery = null;
  });
}
