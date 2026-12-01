// ignore_for_file: subtype_of_sealed_class

import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lore/services/auth_service.dart';
import 'package:lore/services/crypto_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SignedOutAuth extends Fake implements FirebaseAuth {
  int anonymousSignIns = 0;

  @override
  User? get currentUser => null;

  @override
  Future<UserCredential> signInAnonymously() async {
    anonymousSignIns++;
    throw StateError('A saved code must not create a new Firebase session.');
  }
}

class _User extends Fake implements User {
  @override
  String get uid => 'firebase-uid';
}

class _SignedInAuth extends Fake implements FirebaseAuth {
  @override
  User? get currentUser => _User();
}

class _Snapshot<T> extends Fake implements DocumentSnapshot<T> {
  _Snapshot(this.value);
  final T? value;

  @override
  bool get exists => value != null;

  @override
  T? data() => value;
}

class _Document extends Fake
    implements DocumentReference<Map<String, dynamic>> {
  _Document(this.store, this.path);
  final _Firestore store;
  @override
  final String path;

  @override
  Future<DocumentSnapshot<Map<String, dynamic>>> get([
    GetOptions? options,
  ]) async => _Snapshot(store.documents[path]);

  @override
  Future<void> update(Map<Object, Object?> data) async {
    if (store.failWrites) {
      throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable');
    }
    store.writes++;
    store.documents[path]!.addAll(Map<String, dynamic>.from(data));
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
}

class _Transaction extends Fake implements Transaction {
  _Transaction(this.store);
  final _Firestore store;

  @override
  Future<DocumentSnapshot<T>> get<T extends Object?>(
    DocumentReference<T> reference,
  ) async => _Snapshot(store.documents[reference.path] as T?);

  @override
  Transaction set<T>(
    DocumentReference<T> reference,
    T data, [
    SetOptions? options,
  ]) {
    store.writes++;
    store.documents[reference.path] = Map<String, dynamic>.from(data as Map);
    return this;
  }

  @override
  Transaction update(DocumentReference reference, Map<String, dynamic> data) {
    store.writes++;
    store.documents[reference.path]!.addAll(data);
    return this;
  }
}

class _Firestore extends Fake implements FirebaseFirestore {
  final documents = <String, Map<String, dynamic>>{};
  int writes = 0;
  bool failWrites = false;
  bool failTransaction = false;

  @override
  CollectionReference<Map<String, dynamic>> collection(String path) =>
      _Collection(this, path);

  @override
  Future<T> runTransaction<T>(
    TransactionHandler<T> transactionHandler, {
    Duration timeout = const Duration(seconds: 30),
    int maxAttempts = 5,
  }) {
    if (failTransaction) {
      throw FirebaseException(plugin: 'cloud_firestore', code: 'unavailable');
    }
    return transactionHandler(_Transaction(this));
  }
}

class _Crypto extends Fake implements CryptoService {
  bool canUnlock = true;
  int calls = 0;
  int lockCalls = 0;

  @override
  Future<bool> unlockPrivateKey({
    required String userCode,
    required String pin,
  }) async {
    calls++;
    return canUnlock;
  }

  @override
  void lock() => lockCalls++;
}

void main() {
  test(
    'saved account details cannot restore a signed-out Firebase session',
    () async {
      SharedPreferences.setMockInitialValues({
        'lore_user_code': 'LR-TEST-CODE',
        'lore_user_name': 'Writer',
      });
      final firebaseAuth = _SignedOutAuth();
      final auth = AuthService.forTesting(
        auth: firebaseAuth,
        firestore: _Firestore(),
      );

      expect(await auth.restoreSession(), isFalse);
      expect(firebaseAuth.anonymousSignIns, 0);
      expect(auth.currentCode, isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('lore_user_code'), isNull);
      expect(prefs.getString('lore_user_name'), isNull);
    },
  );

  test(
    'saved account details cannot restore under a different Firebase user',
    () async {
      SharedPreferences.setMockInitialValues({
        'lore_user_code': 'LR-TEST-CODE',
        'lore_user_name': 'Writer',
        'lore_firebase_uid': 'previous-uid',
      });
      final auth = AuthService.forTesting(
        auth: _SignedInAuth(),
        firestore: _Firestore(),
      );

      expect(await auth.restoreSession(), isFalse);
      expect(auth.currentCode, isNull);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('lore_user_code'), isNull);
      expect(prefs.getString('lore_firebase_uid'), isNull);
    },
  );

  test(
    'a PIN cached for another account does not unlock this account',
    () async {
      SharedPreferences.setMockInitialValues({
        'lore_user_code': 'LR-TEST',
        'lore_user_name': 'Writer',
        'lore_firebase_uid': 'firebase-uid',
        'lore_pin_owner': 'LR-OTHER',
        'lore_pin_hash': sha256.convert(utf8.encode('123456')).toString(),
        'lore_pin_version': 'sha256',
      });
      final auth = AuthService.forTesting(
        auth: _SignedInAuth(),
        firestore: _Firestore(),
      );

      expect(await auth.restoreSession(), isTrue);
      expect(await auth.verifyPin('123456'), isFalse);
    },
  );

  test(
    'account code alone does not create a session or change ownership',
    () async {
      SharedPreferences.setMockInitialValues({});
      final firestore = _Firestore()
        ..documents['users/LR-TEST'] = {'displayNameOriginal': 'Writer'}
        ..documents['user_secrets/LR-TEST'] = {'uid': 'original-owner'};
      final auth = AuthService.forTesting(
        auth: _SignedInAuth(),
        firestore: firestore,
      );

      final result = await auth.login(' lr-test ');

      expect(result.pinRequired, isTrue);
      expect((await auth.loginWeb('lr-test')).pinRequired, isTrue);
      expect(auth.currentCode, isNull);
      expect(firestore.writes, 0);
      expect(
        firestore.documents['user_secrets/LR-TEST']!['uid'],
        'original-owner',
      );
    },
  );

  test(
    'PIN must be verified and unlock the key before creating a session',
    () async {
      SharedPreferences.setMockInitialValues({});
      final firestore = _Firestore()
        ..documents['users/LR-TEST'] = {'displayNameOriginal': 'Writer'}
        ..documents['user_secrets/LR-TEST'] = {
          'uid': 'original-owner',
          'pinHash': sha256.convert(utf8.encode('12345678')).toString(),
        };
      final crypto = _Crypto();
      final auth = AuthService.forTesting(
        auth: _SignedInAuth(),
        firestore: firestore,
        crypto: crypto,
      );

      final wrongPin = await auth.completeLoginWithPin(
        code: 'LR-TEST',
        pin: '111111',
      );
      expect(wrongPin.success, isFalse);
      expect(crypto.calls, 0);
      expect(auth.currentCode, isNull);
      expect(
        firestore.documents['user_secrets/LR-TEST']!['uid'],
        'original-owner',
      );

      crypto.canUnlock = false;
      final failedUnlock = await auth.completeLoginWithPin(
        code: 'LR-TEST',
        pin: '12345678',
      );
      expect(failedUnlock.success, isFalse);
      expect(auth.currentCode, isNull);
      expect(await auth.pinLength(), AuthService.pinMinLength);
      expect(
        firestore.documents['user_secrets/LR-TEST']!['uid'],
        'original-owner',
      );

      crypto.canUnlock = true;
      final success = await auth.completeLoginWithPin(
        code: 'LR-TEST',
        pin: '12345678',
      );
      expect(success.success, isTrue);
      expect(auth.currentCode, 'LR-TEST');
      expect(await auth.pinLength(), 8);
      expect(await auth.verifyPin('12345678'), isTrue);
      expect(await auth.verifyPin('87654321'), isFalse);
      expect(
        firestore.documents['user_secrets/LR-TEST']!['uid'],
        'firebase-uid',
      );
    },
  );

  test('legacy PIN data is migrated only after successful unlock', () async {
    SharedPreferences.setMockInitialValues({});
    final firestore = _Firestore()
      ..documents['users/LR-TEST'] = {
        'displayNameOriginal': 'Writer',
        'pinHash': sha256.convert(utf8.encode('123456')).toString(),
        'encryptedPrivateKey': 'existing-key',
      };
    final crypto = _Crypto();
    final auth = AuthService.forTesting(
      auth: _SignedInAuth(),
      firestore: firestore,
      crypto: crypto,
    );

    final wrongPin = await auth.completeLoginWithPin(
      code: 'LR-TEST',
      pin: '111111',
    );
    expect(wrongPin.success, isFalse);
    expect(firestore.documents.containsKey('user_secrets/LR-TEST'), isFalse);

    final success = await auth.completeLoginWithPin(
      code: 'LR-TEST',
      pin: '123456',
    );
    expect(success.success, isTrue);
    expect(
      firestore.documents['user_secrets/LR-TEST']!['encryptedPrivateKey'],
      'existing-key',
    );
  });

  test('a PIN verification write failure does not create a session', () async {
    SharedPreferences.setMockInitialValues({});
    final firestore = _Firestore()
      ..documents['users/LR-TEST'] = {'displayNameOriginal': 'Writer'}
      ..documents['user_secrets/LR-TEST'] = {
        'uid': 'original-owner',
        'pinHash': sha256.convert(utf8.encode('123456')).toString(),
      }
      ..failWrites = true;
    final crypto = _Crypto();
    final auth = AuthService.forTesting(
      auth: _SignedInAuth(),
      firestore: firestore,
      crypto: crypto,
    );

    final result = await auth.completeLoginWithPin(
      code: 'LR-TEST',
      pin: '123456',
    );
    expect(result.success, isFalse);
    expect(result.errorMessage, contains('unavailable'));
    expect(auth.currentCode, isNull);
    expect(crypto.calls, 0);
  });

  test('a failed session write clears the unlocked identity', () async {
    SharedPreferences.setMockInitialValues({});
    final firestore = _Firestore()
      ..documents['users/LR-TEST'] = {'displayNameOriginal': 'Writer'}
      ..documents['user_secrets/LR-TEST'] = {
        'pinHash': sha256.convert(utf8.encode('123456')).toString(),
      }
      ..failTransaction = true;
    final crypto = _Crypto();
    final auth = AuthService.forTesting(
      auth: _SignedInAuth(),
      firestore: firestore,
      crypto: crypto,
    );

    final result = await auth.completeLoginWithPin(
      code: 'LR-TEST',
      pin: '123456',
    );
    expect(result.success, isFalse);
    expect(auth.currentCode, isNull);
    expect(crypto.lockCalls, 1);
  });
}
