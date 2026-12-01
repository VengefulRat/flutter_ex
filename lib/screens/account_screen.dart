import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/account_service.dart';
import '../services/auth_service.dart';
import '../services/identity_service.dart';
import '../services/staged_device_unlock.dart';
import '../settings.dart';
import '../theme.dart';
import 'home_screen.dart';

enum _AccountPage {
  loading,
  signIn,
  register,
  verifyEmail,
  finish,
  setup,
  recoveryKey,
  unlock,
  recover,
  replaceRecovery,
}

class AccountScreen extends StatefulWidget {
  const AccountScreen({super.key, this.startOnLogin = true});

  final bool startOnLogin;

  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  final _auth = FirebaseAuth.instance;
  final _firestore = FirebaseFirestore.instance;
  late final _accounts = AccountService(auth: _auth, firestore: _firestore);
  late final _identities = IdentityService(auth: _auth, firestore: _firestore);
  late final _device = StagedDeviceUnlock.production(
    auth: _auth,
    firestore: _firestore,
  );
  StreamSubscription<User?>? _authSubscription;
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _name = TextEditingController();
  final _pin = TextEditingController();
  final _confirmPin = TextEditingController();
  final _recovery = TextEditingController();
  _AccountPage _page = _AccountPage.loading;
  Account? _account;
  String? _recoveryKey;
  String? _error;
  String? _notice;
  bool _busy = false;
  bool _acceptedTerms = false;
  bool _useDevicePin = false;
  bool _refreshAfterAuthChange = false;

  @override
  void initState() {
    super.initState();
    _authSubscription = _auth.authStateChanges().listen((user) {
      if (user == null || user.isAnonymous || !mounted) return;
      if (_page == _AccountPage.signIn ||
          _page == _AccountPage.register ||
          (_page == _AccountPage.loading && _busy)) {
        if (_busy) {
          _refreshAfterAuthChange = true;
        } else {
          _run(_refresh);
        }
      }
    });
    _run(_refresh);
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    _email.dispose();
    _password.dispose();
    _name.dispose();
    _pin.dispose();
    _confirmPin.dispose();
    _recovery.dispose();
    _recoveryKey = null;
    super.dispose();
  }

  void _show(_AccountPage page) {
    if (mounted) setState(() => _page = page);
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await action();
    } on SecretBoxAuthenticationError {
      if (mounted) {
        setState(
          () => _error = 'The password, PIN or recovery key is incorrect.',
        );
      }
    } on FirebaseException catch (error) {
      if (mounted) setState(() => _error = error.message ?? error.code);
    } on AccountSetupFailure catch (error) {
      _show(_AccountPage.finish);
      if (mounted) setState(() => _error = error.toString());
    } on NameUnavailable catch (error) {
      _show(_AccountPage.finish);
      if (mounted) setState(() => _error = error.toString());
    } on AccountSetupRequired {
      _show(_AccountPage.finish);
    } on StateError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on ArgumentError catch (error) {
      if (mounted) setState(() => _error = error.message.toString());
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = error.message ?? error.code);
    } on MissingPluginException catch (error) {
      if (mounted) setState(() => _error = error.message ?? error.toString());
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_refreshAfterAuthChange) {
          _refreshAfterAuthChange = false;
          if ((_page == _AccountPage.signIn ||
                  _page == _AccountPage.register) &&
              _auth.currentUser != null) {
            _run(_refresh);
          }
        }
      }
    }
  }

  Future<void> _refresh() async {
    await _auth.authStateChanges().first;
    if (_auth.currentUser?.isAnonymous == true) await _auth.signOut();
    if (_auth.currentUser == null) {
      _account = null;
      _show(widget.startOnLogin ? _AccountPage.signIn : _AccountPage.register);
      return;
    }
    final user = _auth.currentUser!;
    const server = GetOptions(source: Source.server);
    final accountSnapshot = await _firestore
        .collection('accounts_v2')
        .doc(user.uid)
        .get(server);
    if (accountSnapshot.metadata.isFromCache ||
        accountSnapshot.metadata.hasPendingWrites ||
        _auth.currentUser?.uid != user.uid) {
      throw StateError('Account changes are still syncing. Try again.');
    }
    final legacyAccount =
        accountSnapshot.exists &&
        !accountSnapshot.data()!.containsKey('verifiedEmailAtCreation');
    if (!user.emailVerified && !legacyAccount) {
      _account = null;
      _show(_AccountPage.verifyEmail);
      return;
    }
    final pendingName = _name.text.trim().isNotEmpty
        ? _name.text.trim()
        : user.displayName;
    if (!accountSnapshot.exists &&
        pendingName != null &&
        pendingName.isNotEmpty) {
      _name.text = pendingName;
      await _accounts.completeRegistration(
        pendingName,
        requireVerifiedEmail: true,
      );
    }
    final account = await _accounts.currentAccount();
    final profile = await _firestore
        .collection('profiles_v2')
        .doc(account.code)
        .get(server);
    final identity = await _firestore
        .collection('private_v2')
        .doc(account.uid)
        .collection('data')
        .doc('identity')
        .get(server);
    if (profile.metadata.isFromCache ||
        profile.metadata.hasPendingWrites ||
        identity.metadata.isFromCache ||
        identity.metadata.hasPendingWrites ||
        _auth.currentUser?.uid != account.uid) {
      throw StateError('Account changes are still syncing. Try again.');
    }
    _account = account;
    final publicKey = profile.data()?['publicKey'];
    if (publicKey == null && !identity.exists) {
      _show(_AccountPage.setup);
    } else if (publicKey is String &&
        identity.exists &&
        identity.data()?['publicKey'] == publicKey) {
      _useDevicePin = !kIsWeb && await _device.isEnabled();
      if (_auth.currentUser?.uid != account.uid) {
        throw StateError('The signed-in account changed. Sign in again.');
      }
      _show(_AccountPage.unlock);
    } else {
      throw StateError(
        'Identity keys are missing or invalid. Do not create a replacement key.',
      );
    }
  }

  Future<void> _authenticate({required bool register}) async {
    if (_auth.currentUser != null) {
      await _refresh();
      return;
    }
    if (register && !_acceptedTerms) {
      throw StateError(
        'Please confirm your age and accept the terms before registering.',
      );
    }
    try {
      if (register) {
        await _accounts.createCredentials(
          email: _email.text,
          password: _password.text,
          name: _name.text,
        );
        _show(_AccountPage.verifyEmail);
        await _accounts.saveRegistrationName(_name.text);
        await _sendVerificationEmail();
      } else {
        _name.clear();
        await _accounts.signInCredentials(
          email: _email.text,
          password: _password.text,
        );
        await _refresh();
      }
    } finally {
      if (mounted && (register || _page != _AccountPage.unlock)) {
        _password.clear();
      }
      if (_auth.currentUser != null &&
          (_page == _AccountPage.signIn || _page == _AccountPage.register)) {
        _show(_AccountPage.loading);
      }
    }
  }

  Future<void> _sendVerificationEmail() async {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous) {
      throw StateError('Sign in before verifying your email.');
    }
    if (_name.text.trim().isNotEmpty && user.displayName != _name.text.trim()) {
      await _accounts.saveRegistrationName(_name.text);
    }
    await user.sendEmailVerification().timeout(
      const Duration(seconds: 45),
      onTimeout: () => throw StateError(
        'Sending the verification email timed out. Try again.',
      ),
    );
    if (_auth.currentUser?.uid != user.uid) {
      throw StateError('The signed-in account changed. Sign in again.');
    }
    if (mounted) {
      setState(
        () => _notice =
            'Verification email sent. Check your inbox and spam folder.',
      );
    }
  }

  Future<void> _checkEmailVerification() async {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous) {
      throw StateError('Sign in before verifying your email.');
    }
    await user.reload().timeout(
      const Duration(seconds: 45),
      onTimeout: () =>
          throw StateError('Checking email verification timed out. Try again.'),
    );
    final refreshed = _auth.currentUser;
    if (refreshed == null || refreshed.uid != user.uid) {
      throw StateError('The signed-in account changed. Sign in again.');
    }
    if (!refreshed.emailVerified) {
      throw StateError(
        'Your email is not verified yet. Open the link in your email.',
      );
    }
    final token = await refreshed
        .getIdToken(true)
        .timeout(
          const Duration(seconds: 45),
          onTimeout: () =>
              throw StateError('Refreshing your sign-in timed out. Try again.'),
        );
    if (token == null || token.isEmpty) {
      throw StateError('Could not refresh your sign-in. Try again.');
    }
    if (_auth.currentUser?.uid != user.uid) {
      throw StateError('The signed-in account changed. Sign in again.');
    }
    await _refresh();
  }

  Future<void> _setup() async {
    if (_pin.text != _confirmPin.text) {
      throw StateError('The PINs do not match.');
    }
    final key = await _identities.initialize(
      pin: _pin.text,
      password: _password.text,
    );
    if (!mounted) return;
    _password.clear();
    _pin.clear();
    _confirmPin.clear();
    _recoveryKey = key;
    _show(_AccountPage.recoveryKey);
  }

  Future<void> _unlock() async {
    final account = _account;
    if (account == null) {
      throw StateError('Account information is unavailable.');
    }
    final pin = _pin.text;
    final cloudPin = !kIsWeb && !_useDevicePin
        ? await _device.cloudPinFingerprint()
        : null;
    final identity = _useDevicePin
        ? await _device.unlock(pin: pin)
        : await _identities.unlock(pin: pin, password: _password.text);
    if (!kIsWeb && !_useDevicePin) {
      await _device.enable(
        identity: identity,
        pin: pin,
        expectedCloudPin: cloudPin,
      );
    }
    AuthService().activateAccount(account, identity);
    await appSettings.syncFromCloud();
    if (_auth.currentUser?.uid != account.uid) {
      AuthService().clearSecureAccount();
      throw StateError('The signed-in account changed. Sign in again.');
    }
    if (!mounted) {
      AuthService().clearSecureAccount();
      return;
    }
    _pin.clear();
    _password.clear();
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(builder: (_) => const HomeScreen()),
      (_) => false,
    );
  }

  Future<void> _signOut() async {
    if (!kIsWeb &&
        _auth.currentUser != null &&
        _auth.currentUser!.isAnonymous == false) {
      await _device.clear();
    }
    await _auth.signOut();
    if (!mounted) return;
    _account = null;
    _name.clear();
    _password.clear();
    _pin.clear();
    _confirmPin.clear();
    _recovery.clear();
    _recoveryKey = null;
    _show(_AccountPage.signIn);
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool secret = false,
    TextInputType? keyboard,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: controller,
      enabled: !_busy,
      obscureText: secret,
      autocorrect: !secret,
      enableSuggestions: !secret,
      keyboardType: keyboard,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  Widget _button(String label, Future<void> Function() action) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: FilledButton(
      onPressed: _busy ? null : () => _run(action),
      child: Text(label),
    ),
  );

  Widget _link(String label, _AccountPage page) => TextButton(
    onPressed: _busy
        ? null
        : () {
            _password.clear();
            _pin.clear();
            _confirmPin.clear();
            _recovery.clear();
            setState(() {
              _error = null;
              _notice = null;
              _page = page;
            });
          },
    child: Text(label),
  );

  List<Widget> _content() {
    switch (_page) {
      case _AccountPage.loading:
        return [
          const Text('Checking your account...'),
          _button('Retry', _refresh),
          if (_auth.currentUser != null) _button('Sign out', _signOut),
        ];
      case _AccountPage.signIn:
      case _AccountPage.register:
        final register = _page == _AccountPage.register;
        return [
          Text(
            register ? 'Create your account' : 'Sign in',
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          const SizedBox(height: 16),
          if (register) _field(_name, 'Name'),
          _field(_email, 'Email', keyboard: TextInputType.emailAddress),
          _field(_password, 'Account password', secret: true),
          if (register)
            CheckboxListTile(
              value: _acceptedTerms,
              onChanged: _busy
                  ? null
                  : (value) => setState(() => _acceptedTerms = value ?? false),
              title: const Text(
                'I am 18 or older and agree to the Terms of Service and Privacy Policy. I understand this platform is for fictional roleplay.',
              ),
            ),
          _button(
            register ? 'Create account' : 'Sign in',
            () => _authenticate(register: register),
          ),
          _link(
            register ? 'Already have an account? Sign in' : 'Create an account',
            register ? _AccountPage.signIn : _AccountPage.register,
          ),
          if (!register)
            _button('Send password reset email', () async {
              await _accounts.sendPasswordReset(_email.text);
              if (mounted) {
                setState(
                  () => _notice =
                      'Check your email. Encrypted data still requires your recovery key or current password and PIN.',
                );
              }
            }),
        ];
      case _AccountPage.finish:
        return [
          const Text('Finish account setup'),
          _field(_name, 'Name'),
          _button('Finish setup', () async {
            await _accounts.saveRegistrationName(_name.text);
            await _accounts.completeRegistration(
              _name.text,
              requireVerifiedEmail: true,
            );
            await _refresh();
          }),
          _button('Sign out', _signOut),
        ];
      case _AccountPage.verifyEmail:
        return [
          const Text('Verify your email'),
          Text(
            'Open the verification link sent to ${_auth.currentUser?.email ?? 'your email address'}, '
            'then return here.',
          ),
          _button("I've verified", _checkEmailVerification),
          _button('Resend verification email', _sendVerificationEmail),
          _button('Sign out', _signOut),
        ];
      case _AccountPage.setup:
        return [
          const Text('Set up encryption'),
          const Text(
            'Enter your account password and choose a PIN of at least six digits. You will receive a separate recovery key.',
          ),
          const SizedBox(height: 12),
          _field(_password, 'Account password', secret: true),
          _field(_pin, 'New PIN', secret: true, keyboard: TextInputType.number),
          _field(
            _confirmPin,
            'Confirm PIN',
            secret: true,
            keyboard: TextInputType.number,
          ),
          _button('Create encryption keys', _setup),
          _button('Check existing setup', _refresh),
          _button('Sign out', _signOut),
        ];
      case _AccountPage.recoveryKey:
        return [
          const Text('Save your recovery key'),
          const Text(
            'Keep this key safe and separate from your password. Anyone with it can recover your encrypted data.',
          ),
          const SizedBox(height: 12),
          SelectableText(_recoveryKey ?? ''),
          const SizedBox(height: 12),
          _field(_recovery, 'Enter the recovery key to confirm', secret: true),
          _button('Confirm saved key', () async {
            if (_recovery.text.trim() != _recoveryKey) {
              throw StateError('The recovery key does not match.');
            }
            _recovery.clear();
            _recoveryKey = null;
            _show(_AccountPage.unlock);
          }),
        ];
      case _AccountPage.unlock:
        return [
          Text('Unlock ${_account?.name ?? 'account'}'),
          if (!_useDevicePin)
            _field(_password, 'Account password', secret: true),
          _field(_pin, 'PIN', secret: true, keyboard: TextInputType.number),
          _button('Unlock', _unlock),
          if (_useDevicePin)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      _useDevicePin = false;
                      _error = null;
                    }),
              child: const Text('Use account password instead'),
            ),
          _link('Recover with recovery key', _AccountPage.recover),
          _link('Replace a lost recovery key', _AccountPage.replaceRecovery),
          _button('Sign out', _signOut),
        ];
      case _AccountPage.recover:
        return [
          const Text('Recover encrypted data'),
          _field(_recovery, 'Recovery key', secret: true),
          _field(_password, 'Current account password', secret: true),
          _field(_pin, 'New PIN', secret: true, keyboard: TextInputType.number),
          _field(
            _confirmPin,
            'Confirm new PIN',
            secret: true,
            keyboard: TextInputType.number,
          ),
          _button('Recover', () async {
            if (_pin.text != _confirmPin.text) {
              throw StateError('The PINs do not match.');
            }
            await _identities.recover(
              recoveryKey: _recovery.text.trim(),
              newPin: _pin.text,
              password: _password.text,
            );
            if (!kIsWeb) await _device.clear();
            if (!mounted) return;
            _password.clear();
            _pin.clear();
            _confirmPin.clear();
            _recovery.clear();
            _useDevicePin = false;
            _show(_AccountPage.unlock);
            if (mounted) {
              setState(
                () => _notice = 'Recovery complete. Unlock with your new PIN.',
              );
            }
          }),
          _link('Back to unlock', _AccountPage.unlock),
        ];
      case _AccountPage.replaceRecovery:
        return [
          const Text('Replace a lost recovery key'),
          const Text(
            'Your previous recovery key will stop working. Save the new key separately.',
          ),
          _field(_password, 'Account password', secret: true),
          _field(_pin, 'PIN', secret: true, keyboard: TextInputType.number),
          _button('Create replacement recovery key', () async {
            final key = await _identities.replaceRecoveryKey(
              pin: _pin.text,
              password: _password.text,
            );
            if (!mounted) return;
            _password.clear();
            _pin.clear();
            _recoveryKey = key;
            _show(_AccountPage.recoveryKey);
          }),
          _link('Back to unlock', _AccountPage.unlock),
        ];
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy && _page != _AccountPage.recoveryKey,
    child: Scaffold(
      backgroundColor: cVoid,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                const Text(
                  'LORE',
                  style: TextStyle(color: cGold, letterSpacing: 6),
                ),
                const SizedBox(height: 20),
                if (_busy) const LinearProgressIndicator(),
                if (_error != null)
                  Text(_error!, style: const TextStyle(color: cEmber)),
                if (_notice != null)
                  Text(_notice!, style: const TextStyle(color: cIce)),
                ..._content(),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
