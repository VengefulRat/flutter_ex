import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../services/staged_account_service.dart';
import '../services/staged_notification_service.dart';
import '../services/staged_room_invites.dart';
import 'staged_published_story_demo.dart';
import 'staged_story_import_demo.dart';
import 'staged_story_review_demo.dart';

class StagedRoomInvitesDemo extends StatefulWidget {
  const StagedRoomInvitesDemo({
    super.key,
    required this.auth,
    required this.firestore,
    required this.account,
    this.functions,
    this.storage,
    this.onLock,
    this.onSignOut,
    this.onReturnToAccount,
  }) : assert(
         (onLock == null && onSignOut == null && onReturnToAccount == null) ||
             (onLock != null && onSignOut != null && onReturnToAccount != null),
       );

  final FirebaseAuth auth;
  final FirebaseFirestore firestore;
  final StagedAccount account;
  final FirebaseFunctions? functions;
  final FlutterSecureStorage? storage;
  final VoidCallback? onLock;
  final Future<void> Function()? onSignOut;
  final Future<void> Function()? onReturnToAccount;

  @override
  State<StagedRoomInvitesDemo> createState() => _StagedRoomInvitesDemoState();
}

class _StagedRoomInvitesDemoState extends State<StagedRoomInvitesDemo> {
  late final StagedRoomInvites _service;
  late final StagedNotificationService _notificationsService;
  late final StreamSubscription<User?> _authChanges;
  final _partner = TextEditingController();
  List<StagedRoomInvite> _invitations = [];
  List<StagedRoom> _rooms = [];
  List<StagedNotification> _notifications = [];
  String? _error;
  String? _notice;
  bool _busy = false;
  bool _invalidated = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _service = StagedRoomInvites(
      auth: widget.auth,
      firestore: widget.firestore,
      accountUid: widget.account.uid,
    );
    _notificationsService = StagedNotificationService(
      auth: widget.auth,
      firestore: widget.firestore,
      accountUid: widget.account.uid,
    );
    _authChanges = widget.auth.authStateChanges().listen(
      (user) {
        if (user?.uid != widget.account.uid || user?.isAnonymous == true) {
          _invalidate(
            'The signed-in account changed. Return and sign in again.',
          );
        }
      },
      onError: (Object error) {
        _invalidate('Could not monitor the signed-in account: $error');
      },
    );
    _run(_refresh);
  }

  void _invalidate(String message) {
    if (!mounted) return;
    setState(() {
      _invalidated = true;
      _invitations = [];
      _rooms = [];
      _notifications = [];
      _loaded = false;
      _partner.clear();
      _notice = null;
      _error = message;
    });
  }

  bool _hasCurrentAccount() {
    final user = widget.auth.currentUser;
    return user != null && !user.isAnonymous && user.uid == widget.account.uid;
  }

  void _lockHome() {
    if (!_hasCurrentAccount()) {
      _invalidate('The signed-in account changed. Return and sign in again.');
      return;
    }
    widget.onLock!();
  }

  Future<void> _signOutHome() async {
    if (!_hasCurrentAccount()) {
      _invalidate('The signed-in account changed. Return and sign in again.');
      return;
    }
    await widget.onSignOut!();
  }

  @override
  void dispose() {
    _authChanges.cancel();
    _partner.dispose();
    super.dispose();
  }

  Future<void> _run(
    Future<void> Function() action, {
    bool allowInvalidated = false,
  }) async {
    if (_busy || (_invalidated && !allowInvalidated)) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await action();
    } on FirebaseException catch (error) {
      if (mounted && (!_invalidated || allowInvalidated)) {
        setState(() => _error = error.message ?? error.code);
      }
    } on StateError catch (error) {
      if (mounted && (!_invalidated || allowInvalidated)) {
        setState(() => _error = error.message);
      }
    } on ArgumentError catch (error) {
      if (mounted && (!_invalidated || allowInvalidated)) {
        setState(() => _error = error.message.toString());
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _refresh() async {
    final invites = await _service.invitations();
    final rooms = await _service.rooms();
    final notifications = await _notificationsService.notifications();
    if (!mounted || _invalidated) return;
    setState(() {
      _invitations = invites;
      _rooms = rooms;
      _notifications = notifications;
      _loaded = true;
    });
  }

  Future<void> _markNotificationRead(StagedNotification notification) async {
    await _notificationsService.markRead(notification.id);
    if (!mounted || _invalidated) return;
    await _refresh();
  }

  Future<void> _markAllNotificationsRead() async {
    await _notificationsService.markAllRead(
      _notifications
          .where((notification) => !notification.isRead)
          .map((notification) => notification.id),
    );
    if (!mounted || _invalidated) return;
    await _refresh();
  }

  Future<void> _deleteNotification(StagedNotification notification) async {
    await _notificationsService.delete(notification.id);
    if (!mounted || _invalidated) return;
    await _refresh();
  }

  bool _canOpenNotificationRoom(StagedNotification notification) =>
      (notification.type == 'rp_post' ||
          notification.type == 'ooc_message' ||
          notification.type == 'accepted') &&
      notification.sessionId != null &&
      widget.functions != null;

  Future<void> _openNotificationRoom(StagedNotification notification) async {
    final sessionId = notification.sessionId;
    if (!_canOpenNotificationRoom(notification) || sessionId == null) {
      throw StateError('This notification has no openable room.');
    }
    await _notificationsService.markRead(notification.id);
    if (!mounted || _invalidated) return;
    await _refresh();
    if (!mounted || _invalidated) return;
    StagedRoom? room;
    for (final candidate in _rooms) {
      if (candidate.id == sessionId) {
        room = candidate;
        break;
      }
    }
    if (room == null) {
      throw StateError('The notification room is no longer available.');
    }
    await _openRoom(room, openOocChat: notification.type == 'ooc_message');
  }

  Future<void> _openRoom(StagedRoom room, {bool openOocChat = false}) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => StagedPublishedStoryDemo(
            auth: widget.auth,
            firestore: widget.firestore,
            functions: widget.functions!,
            account: widget.account,
            room: room,
            storage: widget.storage,
            openOocChatOnLoad: openOocChat,
          ),
        ),
      );

  Future<void> _send() async {
    await _service.send(_partner.text);
    if (!mounted || _invalidated) return;
    _partner.clear();
    setState(() => _notice = 'Invitation sent.');
    await _refresh();
  }

  Future<void> _respond(StagedRoomInvite invitation, bool accept) async {
    await _service.respond(invitation.id, accept: accept);
    if (!mounted || _invalidated) return;
    setState(() => _notice = accept ? 'Room created.' : 'Invitation declined.');
    await _refresh();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        widget.onLock == null ? 'Demo room invitations' : 'Demo home',
      ),
    ),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              const Text('LOCAL EMULATOR DEMO — no live accounts or data'),
              const SizedBox(height: 12),
              if (widget.onLock != null && !_invalidated)
                Text('Demo account unlocked: ${widget.account.name}'),
              if (!_invalidated)
                SelectableText('Your account code: ${widget.account.code}'),
              if (widget.onLock != null)
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: _invalidated ? null : _lockHome,
                      child: const Text('Lock'),
                    ),
                    OutlinedButton(
                      onPressed: _busy || _invalidated
                          ? null
                          : () => _run(_signOutHome),
                      child: const Text('Sign out'),
                    ),
                  ],
                ),
              if (_invalidated && widget.onReturnToAccount != null)
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _run(
                          widget.onReturnToAccount!,
                          allowInvalidated: true,
                        ),
                  child: const Text('Return to account'),
                ),
              const Text(
                'Share your code with your partner and verify their code before sending an invitation.',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _partner,
                enabled: !_busy && !_invalidated,
                decoration: const InputDecoration(
                  labelText: 'Partner account code',
                  border: OutlineInputBorder(),
                ),
              ),
              FilledButton(
                onPressed: _busy || _invalidated ? null : () => _run(_send),
                child: const Text('Send invitation'),
              ),
              const Text(
                'If a request fails, refresh before retrying: it may already have been sent or accepted.',
              ),
              TextButton(
                onPressed: _busy || _invalidated ? null : () => _run(_refresh),
                child: const Text('Refresh invitations and rooms'),
              ),
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (_notice != null) Text(_notice!),
              const SizedBox(height: 16),
              Text(
                'Invitations',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              if (_loaded && _invitations.isEmpty)
                const Text('No invitations loaded.'),
              for (final invite in _invitations)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(
                          '${invite.fromCode} → ${invite.toCode}: ${invite.status}',
                        ),
                        if (invite.sessionId != null)
                          SelectableText('Room: ${invite.sessionId}'),
                        if (invite.toCode == widget.account.code &&
                            invite.status == 'pending')
                          Wrap(
                            spacing: 8,
                            children: [
                              FilledButton(
                                onPressed: _busy
                                    ? null
                                    : () => _run(() => _respond(invite, true)),
                                child: const Text('Accept'),
                              ),
                              OutlinedButton(
                                onPressed: _busy
                                    ? null
                                    : () => _run(() => _respond(invite, false)),
                                child: const Text('Decline'),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Text(
                'Notifications',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              if (_loaded && _notifications.isEmpty)
                const Text('No notifications yet.'),
              if (_notifications.any((notification) => !notification.isRead))
                TextButton(
                  onPressed: _busy || _invalidated
                      ? null
                      : () => _run(_markAllNotificationsRead),
                  child: const Text('Mark all read'),
                ),
              for (final notification in _notifications)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(notification.title),
                        Text(notification.subtitle),
                        Text(notification.isRead ? 'Read' : 'Unread'),
                        Wrap(
                          spacing: 8,
                          children: [
                            if (!notification.isRead)
                              TextButton(
                                onPressed: _busy || _invalidated
                                    ? null
                                    : () => _run(
                                        () =>
                                            _markNotificationRead(notification),
                                      ),
                                child: const Text('Mark read'),
                              ),
                            if (_canOpenNotificationRoom(notification))
                              TextButton(
                                onPressed: _busy || _invalidated
                                    ? null
                                    : () => _run(
                                        () =>
                                            _openNotificationRoom(notification),
                                      ),
                                child: const Text('Open room'),
                              ),
                            TextButton(
                              onPressed: _busy || _invalidated
                                  ? null
                                  : () => _run(
                                      () => _deleteNotification(notification),
                                    ),
                              child: const Text('Delete notification'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Text('Rooms', style: Theme.of(context).textTheme.titleLarge),
              if (_loaded && _rooms.isEmpty) const Text('No rooms loaded.'),
              for (final room in _rooms)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText('Room: ${room.id}'),
                        SelectableText(
                          'Participants: ${room.participants.join(', ')}',
                        ),
                        if (widget.functions != null)
                          TextButton(
                            onPressed: _busy || _invalidated
                                ? null
                                : () => Navigator.of(context).push(
                                    MaterialPageRoute<void>(
                                      builder: (_) => StagedStoryImportDemo(
                                        auth: widget.auth,
                                        firestore: widget.firestore,
                                        functions: widget.functions!,
                                        account: widget.account,
                                        room: room,
                                        storage: widget.storage,
                                      ),
                                    ),
                                  ),
                            child: const Text('Import a demo story'),
                          ),
                        if (widget.functions != null)
                          TextButton(
                            onPressed: _busy || _invalidated
                                ? null
                                : () => Navigator.of(context).push(
                                    MaterialPageRoute<void>(
                                      builder: (_) => StagedStoryReviewDemo(
                                        auth: widget.auth,
                                        firestore: widget.firestore,
                                        functions: widget.functions!,
                                        account: widget.account,
                                        room: room,
                                        storage: widget.storage,
                                      ),
                                    ),
                                  ),
                            child: const Text('Review a demo story'),
                          ),
                        if (widget.functions != null)
                          TextButton(
                            onPressed: _busy || _invalidated
                                ? null
                                : () => _openRoom(room),
                            child: const Text('Open demo room'),
                          ),
                      ],
                    ),
                  ),
                ),
              const Text(
                'The importer can verify and publish an approved demo story from the import screen.',
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
