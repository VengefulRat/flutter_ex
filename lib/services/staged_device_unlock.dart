import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'key_recovery.dart';
import 'staged_account_service.dart';
import 'staged_identity_keys.dart';
import 'staged_notification_service.dart';

/// PIN unlock using a device-protected random secret.
class StagedDeviceUnlock {
  StagedDeviceUnlock({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    FlutterSecureStorage? storage,
  }) : _auth = auth,
       _firestore = firestore,
       _accounts = StagedAccountService(auth: auth, firestore: firestore),
       _production = false,
       _storage =
           storage ??
           const FlutterSecureStorage(
             aOptions: AndroidOptions(encryptedSharedPreferences: true),
           );

  StagedDeviceUnlock.production({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    FlutterSecureStorage? storage,
  }) : _auth = auth,
       _firestore = firestore,
       _accounts = AccountService(auth: auth, firestore: firestore),
       _production = true,
       _storage =
           storage ??
           const FlutterSecureStorage(
             aOptions: AndroidOptions(encryptedSharedPreferences: true),
           );

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;
  final AccountService _accounts;
  final FlutterSecureStorage _storage;
  final bool _production;
  static const _failedAttemptWindow = Duration(hours: 1);
  static const _warningAttemptCounts = {3, 5, 10};

  String _currentUid() {
    if (kIsWeb) {
      throw UnsupportedError('Device PIN unlock is not available on the web.');
    }
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous) {
      throw StateError('Sign in before unlocking this device.');
    }
    return user.uid;
  }

  String _storageKey(String uid) => 'lore_v2_device_unlock_$uid';

  String _failedAttemptsStorageKey(String uid) =>
      'lore_v2_device_unlock_attempts_$uid';

  Future<void> _recordFailedAttempt(String uid) async {
    if (_currentUid() != uid) {
      throw StateError('The signed-in account changed.');
    }
    final key = _failedAttemptsStorageKey(uid);
    final stored = await _storage.read(key: key);
    final now = DateTime.now().millisecondsSinceEpoch;
    var attempts = 0;
    if (stored != null) {
      final data = jsonDecode(stored);
      if (data is! Map<String, dynamic> ||
          data.length != 2 ||
          data['attempts'] is! int ||
          data['lastAttemptAt'] is! int ||
          (data['attempts'] as int) < 0 ||
          (data['lastAttemptAt'] as int) < 0) {
        throw const FormatException('Invalid device unlock attempt data.');
      }
      if (now - (data['lastAttemptAt'] as int) <
          _failedAttemptWindow.inMilliseconds) {
        attempts = data['attempts'] as int;
      }
    }
    attempts++;
    await _storage.write(
      key: key,
      value: jsonEncode({'attempts': attempts, 'lastAttemptAt': now}),
    );
    if (_warningAttemptCounts.contains(attempts)) {
      final notifications = _production
          ? StagedNotificationService.production(
              auth: _auth,
              firestore: _firestore,
              accountUid: uid,
            )
          : StagedNotificationService(
              auth: _auth,
              firestore: _firestore,
              accountUid: uid,
            );
      await notifications.addSecurityWarning();
    }
  }

  Future<String> _cloudPinFingerprint(String uid) async {
    final snapshot = await _firestore
        .collection('private_v2')
        .doc(uid)
        .collection('data')
        .doc('identity')
        .get(const GetOptions(source: Source.server));
    if (snapshot.metadata.isFromCache || snapshot.metadata.hasPendingWrites) {
      throw StateError('Identity changes are still syncing.');
    }
    final data = snapshot.data();
    final pin = data?['pinEnvelope'];
    if (pin is! Map<String, dynamic> ||
        data?['publicKey'] is! String ||
        pin['version'] != 2 ||
        pin['salt'] is! String ||
        pin['nonce'] is! String ||
        pin['ciphertext'] is! String) {
      throw StateError('Identity keys are missing or invalid.');
    }
    if (_currentUid() != uid) {
      throw StateError('The signed-in account changed.');
    }
    return crypto.sha256
        .convert(
          utf8.encode(
            jsonEncode([
              data!['publicKey'],
              pin['version'],
              pin['salt'],
              pin['nonce'],
              pin['ciphertext'],
            ]),
          ),
        )
        .toString();
  }

  Future<bool> isEnabled() async =>
      await _storage.read(key: _storageKey(_currentUid())) != null;

  Future<String> cloudPinFingerprint() => _cloudPinFingerprint(_currentUid());

  /// Stores no raw private key, account password or PIN.
  Future<void> enable({
    required SimpleKeyPair identity,
    required String pin,
    String? expectedCloudPin,
  }) async {
    final uid = _currentUid();
    final account = await _accounts.currentAccount();
    if (account.uid != uid) throw StateError('The signed-in account changed.');
    final profile = await _firestore
        .collection('profiles_v2')
        .doc(account.code)
        .get(const GetOptions(source: Source.server));
    if (profile.metadata.isFromCache || profile.metadata.hasPendingWrites) {
      throw StateError('Identity changes are still syncing.');
    }
    final publicKey = await identity.extractPublicKey();
    final publicText = base64.encode(publicKey.bytes);
    if (publicKey.type != KeyPairType.x25519 ||
        profile.data()?['uid'] != uid ||
        profile.data()?['code'] != account.code ||
        profile.data()?['publicKey'] != publicText) {
      throw StateError('The unlocked identity does not match the account.');
    }
    final deviceSecret = await createRecoveryKey();
    final cloudPin = _production ? await _cloudPinFingerprint(uid) : null;
    if (_production &&
        (expectedCloudPin == null || cloudPin != expectedCloudPin)) {
      throw StateError('Your PIN changed while unlocking. Try again.');
    }
    final envelope = await rewrapStagedIdentityCredentials(
      uid: uid,
      identity: identity,
      pin: pin,
      password: deviceSecret,
    );
    if (_currentUid() != uid) {
      throw StateError('The signed-in account changed.');
    }
    await _storage.write(
      key: _storageKey(uid),
      value: jsonEncode({
        'version': _production ? 2 : 1,
        'publicKey': publicText,
        'deviceSecret': deviceSecret,
        'envelope': envelope,
        if (_production) 'cloudPin': cloudPin,
      }),
    );
  }

  /// Requires the PIN even when a cached device secret exists.
  Future<SimpleKeyPair> unlock({required String pin}) async {
    final uid = _currentUid();
    final stored = await _storage.read(key: _storageKey(uid));
    if (stored == null) throw StateError('Device unlock has not been enabled.');
    final data = jsonDecode(stored);
    if (data is! Map<String, dynamic> ||
        data.length != (_production ? 5 : 4) ||
        data['version'] is! int ||
        data['version'] != (_production ? 2 : 1) ||
        data['publicKey'] is! String ||
        data['deviceSecret'] is! String ||
        data['envelope'] is! Map<String, dynamic> ||
        (_production && data['cloudPin'] is! String)) {
      throw const FormatException('Invalid device unlock data.');
    }
    if (_production && data['cloudPin'] != await _cloudPinFingerprint(uid)) {
      throw StateError(
        'Your PIN was changed. Use your account password and current PIN to unlock.',
      );
    }
    final SimpleKeyPair identity;
    try {
      identity = await unlockStagedIdentityWithCredentials(
        uid: uid,
        publicKey: data['publicKey'] as String,
        pin: pin,
        password: data['deviceSecret'] as String,
        envelope: data['envelope'] as Map<String, dynamic>,
      );
    } on SecretBoxAuthenticationError {
      await _recordFailedAttempt(uid);
      rethrow;
    }
    if (_currentUid() != uid) {
      throw StateError('The signed-in account changed.');
    }
    await _storage.delete(key: _failedAttemptsStorageKey(uid));
    return identity;
  }

  /// Call before signing out or removing this device.
  Future<void> clear() => _storage.delete(key: _storageKey(_currentUid()));

  /// Removes device unlock before an intentional sign-out.
  Future<void> clearAndSignOut() async {
    final uid = _currentUid();
    await clear();
    if (_currentUid() != uid) {
      throw StateError('The signed-in account changed.');
    }
    await _auth.signOut();
  }
}
