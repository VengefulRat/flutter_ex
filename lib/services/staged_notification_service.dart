import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'staged_account_service.dart';

const stagedInviteNotificationTitle = 'New room invitation';
const stagedInviteNotificationSubtitle = 'You have received a room invitation.';
const stagedInviteAcceptedNotificationTitle = 'Invitation accepted';
const stagedInviteAcceptedNotificationSubtitle =
    'Your room invitation was accepted.';
const stagedRoomPostNotificationTitle = 'New room post';
const stagedRoomPostNotificationSubtitle = 'A participant shared a new post.';
const stagedOocMessageNotificationTitle = 'New OOC message';
const stagedOocMessageNotificationSubtitle =
    'A participant sent an OOC message.';
const stagedSecurityWarningTitle = 'Repeated device PIN failures';
const stagedSecurityWarningSubtitle =
    'Several incorrect PIN attempts were made on this device.';

class StagedNotification {
  const StagedNotification({
    required this.id,
    required this.requestId,
    required this.sessionId,
    required this.type,
    required this.title,
    required this.subtitle,
    required this.isRead,
    required this.createdAt,
  });

  final String id;
  final String requestId;
  final String? sessionId;
  final String type;
  final String title;
  final String subtitle;
  final bool isRead;
  final DateTime createdAt;
}

/// Read and manage the signed-in account's isolated demo notifications.
class StagedNotificationService {
  StagedNotificationService({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    required String accountUid,
  }) : _auth = auth,
       _firestore = firestore,
       _accountUid = accountUid,
       _accounts = StagedAccountService(auth: auth, firestore: firestore) {
    if (!auth.app.options.projectId.startsWith('demo-') ||
        auth.app.options.projectId != firestore.app.options.projectId ||
        auth.app.name != firestore.app.name) {
      throw StateError(
        'Staged notifications require one demo Firebase project.',
      );
    }
  }

  StagedNotificationService.production({
    required FirebaseAuth auth,
    required FirebaseFirestore firestore,
    required String accountUid,
  }) : _auth = auth,
       _firestore = firestore,
       _accountUid = accountUid,
       _accounts = AccountService(auth: auth, firestore: firestore);

  final FirebaseAuth _auth;
  final FirebaseFirestore _firestore;
  final String _accountUid;
  final AccountService _accounts;
  static const _server = GetOptions(source: Source.server);
  static final _idPattern = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');

  void _requireUser() {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous || user.uid != _accountUid) {
      throw StateError('The signed-in account changed. Sign in again.');
    }
  }

  Future<StagedAccount> _account() async {
    _requireUser();
    final account = await _accounts.currentAccount();
    _requireUser();
    if (account.uid != _accountUid) {
      throw StateError('The signed-in account changed. Sign in again.');
    }
    return account;
  }

  void _requireServer(SnapshotMetadata metadata) {
    if (metadata.isFromCache || metadata.hasPendingWrites) {
      throw StateError('Notification changes are still syncing.');
    }
  }

  StagedNotification _decode(
    String id,
    Map<String, dynamic> data,
    String recipientCode,
  ) {
    final title = data['title'];
    final subtitle = data['subtitle'];
    final type = data['type'];
    final requestId = data['requestId'];
    final sessionId = data['sessionId'];
    final isRead = data['read'];
    final createdAt = data['createdAt'];
    final isInvite =
        type == 'interest' &&
        requestId == id &&
        sessionId == null &&
        title == stagedInviteNotificationTitle &&
        subtitle == stagedInviteNotificationSubtitle;
    final isAccepted =
        type == 'accepted' &&
        requestId is String &&
        _idPattern.hasMatch(requestId) &&
        requestId != id &&
        sessionId is String &&
        _idPattern.hasMatch(sessionId) &&
        title == stagedInviteAcceptedNotificationTitle &&
        subtitle == stagedInviteAcceptedNotificationSubtitle;
    final isRoomPost =
        type == 'rp_post' &&
        requestId is String &&
        _idPattern.hasMatch(requestId) &&
        sessionId is String &&
        _idPattern.hasMatch(sessionId) &&
        title == stagedRoomPostNotificationTitle &&
        subtitle == stagedRoomPostNotificationSubtitle;
    final isOocMessage =
        type == 'ooc_message' &&
        requestId is String &&
        _idPattern.hasMatch(requestId) &&
        id == requestId &&
        sessionId is String &&
        _idPattern.hasMatch(sessionId) &&
        title == stagedOocMessageNotificationTitle &&
        subtitle == stagedOocMessageNotificationSubtitle;
    final isSecurityWarning =
        type == 'security_warning' &&
        requestId == id &&
        sessionId == null &&
        title == stagedSecurityWarningTitle &&
        subtitle == stagedSecurityWarningSubtitle;
    if (!_idPattern.hasMatch(id) ||
        data.length != 8 ||
        data['toCode'] != recipientCode ||
        (!isInvite &&
            !isAccepted &&
            !isRoomPost &&
            !isOocMessage &&
            !isSecurityWarning) ||
        isRead is! bool ||
        createdAt is! Timestamp) {
      throw StateError('A demo notification contains invalid data.');
    }
    return StagedNotification(
      id: id,
      requestId: requestId as String,
      sessionId: sessionId as String?,
      type: type as String,
      title: title as String,
      subtitle: subtitle as String,
      isRead: isRead,
      createdAt: createdAt.toDate(),
    );
  }

  Future<List<StagedNotification>> notifications() async {
    final account = await _account();
    final snapshot = await _firestore
        .collection('notifications_v2')
        .where('toCode', isEqualTo: account.code)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .get(_server);
    _requireServer(snapshot.metadata);
    _requireUser();
    return List.unmodifiable([
      for (final doc in snapshot.docs)
        _decode(doc.id, doc.data(), account.code),
    ]);
  }

  Future<void> addSecurityWarning() async {
    final account = await _account();
    final notification = _firestore.collection('notifications_v2').doc();
    await notification.set({
      'toCode': account.code,
      'requestId': notification.id,
      'sessionId': null,
      'type': 'security_warning',
      'title': stagedSecurityWarningTitle,
      'subtitle': stagedSecurityWarningSubtitle,
      'read': false,
      'createdAt': FieldValue.serverTimestamp(),
    });
    _requireUser();
  }

  Future<void> markRead(String notificationId) async {
    if (!_idPattern.hasMatch(notificationId)) {
      throw ArgumentError.value(
        notificationId,
        'notificationId',
        'Invalid notification ID.',
      );
    }
    await _account();
    await _firestore.collection('notifications_v2').doc(notificationId).update({
      'read': true,
    });
    _requireUser();
  }

  Future<void> markAllRead(Iterable<String> notificationIds) async {
    final ids = notificationIds.toSet().toList();
    if (ids.length > 500) {
      throw ArgumentError.value(
        ids.length,
        'notificationIds',
        'At most 500 notifications can be updated at once.',
      );
    }
    if (ids.any((id) => !_idPattern.hasMatch(id))) {
      throw ArgumentError.value(
        notificationIds,
        'notificationIds',
        'Invalid notification ID.',
      );
    }
    if (ids.isEmpty) return;
    await _account();
    final batch = _firestore.batch();
    for (final id in ids) {
      batch.update(_firestore.collection('notifications_v2').doc(id), {
        'read': true,
      });
    }
    await batch.commit();
    _requireUser();
  }

  Future<void> delete(String notificationId) async {
    if (!_idPattern.hasMatch(notificationId)) {
      throw ArgumentError.value(
        notificationId,
        'notificationId',
        'Invalid notification ID.',
      );
    }
    await _account();
    await _firestore
        .collection('notifications_v2')
        .doc(notificationId)
        .delete();
    _requireUser();
  }
}
