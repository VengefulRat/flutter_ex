import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'user_code.dart';

class Account {
  const Account({required this.uid, required this.code, required this.name});

  final String uid;
  final String code;
  final String name;
}

class AccountSetupRequired implements Exception {
  const AccountSetupRequired();

  @override
  String toString() => 'Account setup is incomplete. Choose a name to finish.';
}

class NameUnavailable implements Exception {
  const NameUnavailable();

  @override
  String toString() =>
      'That name is already taken. Choose another to finish setup.';
}

class AccountSetupFailure implements Exception {
  const AccountSetupFailure(this.cause);

  final FirebaseException cause;

  @override
  String toString() =>
      'Account created, but setup failed. Retry setup: ${cause.code}.';
}

/// Email/password account and profile operations for a single Firebase app.
///
/// Live use also requires Firestore rules protecting the v2 collections.
class AccountService {
  AccountService({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
  }) : _auth = auth,
       _firestore = firestore {
    if (auth.app.options.projectId != firestore.app.options.projectId ||
        auth.app.name != firestore.app.name) {
      throw StateError('Accounts require one Firebase app.');
    }
  }

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;

  void _requireSignedOut() {
    if (_auth.currentUser != null) {
      throw StateError('Sign out before switching accounts.');
    }
  }

  User _requireUser() {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous) {
      throw StateError('Sign in with email and password first.');
    }
    return user;
  }

  void _requireSameUser(String uid) {
    if (_requireUser().uid != uid) {
      throw StateError('The signed-in account changed. Sign in again.');
    }
  }

  void _validateCredentials(String email, String password) {
    if (email.trim().isEmpty || password.isEmpty) {
      throw ArgumentError('Enter your email and password.');
    }
  }

  String _validateName(String name) {
    final trimmed = name.trim();
    if (!RegExp(r'^[a-zA-Z0-9_-]{2,24}$').hasMatch(trimmed)) {
      throw ArgumentError('Name must be 2–24 letters, numbers, _ or -.');
    }
    return trimmed;
  }

  Future<void> createCredentials({
    required String email,
    required String password,
    required String name,
  }) async {
    _requireSignedOut();
    _validateName(name);
    _validateCredentials(email, password);
    await _auth.createUserWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );
  }

  Future<void> saveRegistrationName(String name) async {
    final user = _requireUser();
    await user.updateDisplayName(_validateName(name));
    _requireSameUser(user.uid);
  }

  /// If profile setup fails, the new user remains signed in and can retry it.
  Future<Account> register({
    required String email,
    required String password,
    required String name,
  }) async {
    await createCredentials(email: email, password: password, name: name);
    try {
      return await completeRegistration(name);
    } on FirebaseException catch (error) {
      throw AccountSetupFailure(error);
    }
  }

  Future<void> signInCredentials({
    required String email,
    required String password,
  }) async {
    _requireSignedOut();
    _validateCredentials(email, password);
    await _auth.signInWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );
  }

  Future<Account> signIn({
    required String email,
    required String password,
  }) async {
    await signInCredentials(email: email, password: password);
    return currentAccount();
  }

  Future<Account> currentAccount() async {
    final user = _requireUser();
    const server = GetOptions(source: Source.server);
    final account = await _firestore
        .collection('accounts_v2')
        .doc(user.uid)
        .get(server);
    _requireSameUser(user.uid);
    if (!account.exists) throw const AccountSetupRequired();
    final code = account.data()?['code'];
    if (code is! String || code.isEmpty || code.contains('/')) {
      throw StateError('Account has an invalid code.');
    }
    final profile = await _firestore
        .collection('profiles_v2')
        .doc(code)
        .get(server);
    _requireSameUser(user.uid);
    return _readProfile(user.uid, code, profile.data());
  }

  Future<Account> completeRegistration(
    String name, {
    bool requireVerifiedEmail = false,
  }) async {
    final user = _requireUser();
    if (requireVerifiedEmail && !user.emailVerified) {
      throw StateError('Verify your email before finishing setup.');
    }
    final validName = _validateName(name);
    final lowerName = validName.toLowerCase();
    final accountRef = _firestore.collection('accounts_v2').doc(user.uid);
    final nameRef = _firestore.collection('names_v2').doc(lowerName);
    const server = GetOptions(source: Source.server);

    Future<DocumentSnapshot<Map<String, dynamic>>> read(
      DocumentReference<Map<String, dynamic>> reference,
    ) async {
      final snapshot = await reference.get(server);
      _requireSameUser(user.uid);
      if (snapshot.metadata.isFromCache || snapshot.metadata.hasPendingWrites) {
        throw StateError('Account changes are still syncing. Try again.');
      }
      return snapshot;
    }

    for (var attempt = 0; attempt < 10; attempt++) {
      final code = generateUserCode();
      final profileRef = _firestore.collection('profiles_v2').doc(code);
      if ((await read(accountRef)).exists) return currentAccount();
      if ((await read(nameRef)).exists) throw const NameUnavailable();
      if ((await read(profileRef)).exists) continue;

      final batch = _firestore.batch();
      batch.set(accountRef, {
        'code': code,
        if (requireVerifiedEmail) 'verifiedEmailAtCreation': true,
      });
      batch.set(profileRef, {
        'uid': user.uid,
        'code': code,
        'displayName': lowerName,
        'displayNameOriginal': validName,
        'isDiscoverable': true,
      });
      batch.set(nameRef, {'code': code});
      _requireSameUser(user.uid);
      try {
        // The rules make account and name creation immutable and atomic.
        await batch.commit();
      } on FirebaseException catch (error) {
        if (error.code != 'permission-denied') rethrow;
        if ((await read(accountRef)).exists) return currentAccount();
        if ((await read(nameRef)).exists) throw const NameUnavailable();
        if ((await read(profileRef)).exists) continue;
        rethrow;
      }
      _requireSameUser(user.uid);
      return Account(uid: user.uid, code: code, name: validName);
    }
    throw StateError('Could not generate a unique account code.');
  }

  Future<void> sendPasswordReset(String email) =>
      _auth.sendPasswordResetEmail(email: email.trim());

  Account _readProfile(String uid, String code, Map<String, dynamic>? profile) {
    final name = profile?['displayNameOriginal'];
    if (profile == null ||
        profile['uid'] != uid ||
        profile['code'] != code ||
        name is! String) {
      throw StateError('Account profile is missing or invalid.');
    }
    return Account(uid: uid, code: code, name: name);
  }
}
