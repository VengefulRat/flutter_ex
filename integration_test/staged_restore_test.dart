import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:lore/main.dart' as app_main;
import 'package:lore/services/rp_story_export.dart';
import 'package:lore/services/rp_story_import.dart';
import 'package:lore/services/staged_account_service.dart';
import 'package:lore/services/staged_device_unlock.dart';
import 'package:lore/services/staged_identity_service.dart';
import 'package:lore/services/staged_notification_service.dart';
import 'package:lore/services/staged_restore_service.dart';
import 'package:lore/services/staged_room_invites.dart';
import 'package:lore/services/staged_room_ooc_service.dart';
import 'package:lore/services/staged_room_post_writer.dart';
import 'package:lore/screens/staged_account_demo.dart';
import 'package:lore/screens/login_screen.dart';
import 'package:lore/screens/rp_room.dart';
import 'package:lore/screens/staged_published_story_demo.dart';
import 'package:lore/screens/staged_room_invites_demo.dart';
import 'package:lore/screens/staged_story_import_demo.dart';
import 'package:lore/screens/staged_story_review_demo.dart';
import 'package:lore/widgets/super_editor_box.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late FirebaseApp app;
  late FirebaseAuth auth;
  late FirebaseFirestore firestore;
  late FirebaseFunctions functions;
  setUpAll(() async {
    app = await Firebase.initializeApp(
      name: 'migration-integration',
      options: const FirebaseOptions(
        apiKey: 'AIzaAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        appId: '1:123:android:0123456789abcdef',
        messagingSenderId: '123',
        projectId: 'demo-lore-migration',
      ),
    );
    auth = FirebaseAuth.instanceFor(app: app);
    firestore = FirebaseFirestore.instanceFor(app: app);
    functions = FirebaseFunctions.instanceFor(app: app);
    await auth.useAuthEmulator('10.0.2.2', 18765);
    firestore.useFirestoreEmulator('10.0.2.2', 18764);
    functions.useFunctionsEmulator('10.0.2.2', 18766);
    await auth.signOut();
  });
  setUp(() async {
    await auth.signOut();
  });
  tearDownAll(() async {
    await auth.signOut();
    await app.delete();
  });

  testWidgets('identity setup conflict preserves Android recovery', (
    tester,
  ) async {
    final name = 'Identity${DateTime.now().microsecondsSinceEpoch}';
    final accounts = StagedAccountService(auth: auth, firestore: firestore);
    final identities = StagedIdentityService(auth: auth, firestore: firestore);
    await accounts.register(
      email: '$name@example.invalid',
      password: 'emulator-password',
      name: name,
    );
    final initialAuthTime =
        (await auth.currentUser!.getIdTokenResult()).authTime;
    expect(initialAuthTime, isNotNull);
    await Future<void>.delayed(const Duration(seconds: 2));
    final recoveryKey = await identities.initialize(
      pin: '123456',
      password: 'emulator-password',
    );
    final setupAuthTime = (await auth.currentUser!.getIdTokenResult()).authTime;
    expect(setupAuthTime, isNotNull);
    expect(setupAuthTime!.isAfter(initialAuthTime!), isTrue);
    await expectLater(
      identities.initialize(pin: '123456', password: 'emulator-password'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'Identity keys already exist or the account changed.',
        ),
      ),
    );
    final recovered = await identities.recover(
      recoveryKey: recoveryKey,
      newPin: '654321',
      password: 'emulator-password',
    );
    final unlocked = await identities.unlock(
      pin: '654321',
      password: 'emulator-password',
    );
    expect(
      (await recovered.extractPublicKey()).bytes,
      (await unlocked.extractPublicKey()).bytes,
    );
    await identities.rewrapWithIdentity(
      identity: unlocked,
      pin: '111111',
      password: 'emulator-password',
    );
    final replacement = await identities.replaceRecoveryKey(
      pin: '111111',
      password: 'emulator-password',
    );
    final recoveredAgain = await identities.recover(
      recoveryKey: replacement,
      newPin: '222222',
      password: 'emulator-password',
    );
    expect(
      (await recoveredAgain.extractPublicKey()).bytes,
      (await unlocked.extractPublicKey()).bytes,
    );
  });

  testWidgets('two accounts restore an approved story through the emulators', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Future<void> waitFor(String text) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 300; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          if (find.text(text).evaluate().isNotEmpty) return;
        }
      });
      expect(find.text(text), findsOneWidget);
    }

    Future<void> waitForInviteRefresh() async {
      final refreshButton = find.widgetWithText(
        TextButton,
        'Refresh invitations and rooms',
      );
      await tester.runAsync(() async {
        for (var i = 0; i < 300; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          if (refreshButton.evaluate().isNotEmpty &&
              tester.widget<TextButton>(refreshButton).onPressed != null) {
            return;
          }
        }
      });
      expect(
        tester.widget<TextButton>(refreshButton).onPressed,
        isNotNull,
        reason:
            'Current page text: ${tester.widgetList<Text>(find.byType(Text)).map((text) => text.data).whereType<String>().join(' | ')}',
      );
    }

    Future<void> openRoomPostActions(String postId) async {
      final refresh = find.byKey(const ValueKey('migration-room-refresh'));
      await tester.runAsync(() async {
        for (var i = 0; i < 300; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          if (tester.widget<IconButton>(refresh).onPressed != null) return;
        }
      });
      expect(tester.widget<IconButton>(refresh).onPressed, isNotNull);
      final header = find.byKey(ValueKey('migration-post-header-$postId'));
      await tester.ensureVisible(header);
      expect(
        header.hitTestable(),
        findsOneWidget,
        reason: 'Header position: ${tester.getCenter(header)}',
      );
      await tester.longPress(header);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.text('Quote this post'),
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((text) => text.data)
            .whereType<String>()
            .join(' | '),
      );
    }

    final accounts = StagedAccountService(auth: auth, firestore: firestore);
    final identities = StagedIdentityService(auth: auth, firestore: firestore);
    final runId = DateTime.now().microsecondsSinceEpoch;
    final aliceEmail = 'android-alice-$runId@example.invalid';
    final bobEmail = 'android-bob-$runId@example.invalid';
    final restore = StagedRestoreService(
      auth: auth,
      firestore: firestore,
      functions: functions,
    );

    final alice = await accounts.register(
      email: aliceEmail,
      password: 'emulator-password',
      name: 'Alice$runId',
    );
    await identities.initialize(pin: '123456', password: 'emulator-password');
    final aliceKey = await identities.unlock(
      pin: '123456',
      password: 'emulator-password',
    );
    final device = StagedDeviceUnlock(auth: auth, firestore: firestore);
    await device.enable(identity: aliceKey, pin: '123456');
    final aliceNotificationService = StagedNotificationService(
      auth: auth,
      firestore: firestore,
      accountUid: alice.uid,
    );
    for (var attempt = 0; attempt < 3; attempt++) {
      await expectLater(
        device.unlock(pin: '000000'),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    }
    final securityWarnings = await aliceNotificationService.notifications();
    expect(securityWarnings, hasLength(1));
    expect(securityWarnings.single.type, 'security_warning');
    expect(securityWarnings.single.title, stagedSecurityWarningTitle);
    await aliceNotificationService.delete(securityWarnings.single.id);
    final deviceKey = await device.unlock(pin: '123456');
    expect(
      (await deviceKey.extractPublicKey()).bytes,
      (await aliceKey.extractPublicKey()).bytes,
    );
    await device.clearAndSignOut();
    final bob = await accounts.register(
      email: bobEmail,
      password: 'emulator-password',
      name: 'Bob$runId',
    );
    await identities.initialize(pin: '654321', password: 'emulator-password');
    final bobKey = await identities.unlock(
      pin: '654321',
      password: 'emulator-password',
    );
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    final aliceInvites = StagedRoomInvites(
      auth: auth,
      firestore: firestore,
      accountUid: alice.uid,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          account: alice,
        ),
      ),
    );
    await tester.runAsync(() async {
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        final button = find.widgetWithText(FilledButton, 'Send invitation');
        if (button.evaluate().isNotEmpty &&
            tester.widget<FilledButton>(button).onPressed != null) {
          return;
        }
      }
    });
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Send invitation'),
          )
          .onPressed,
      isNotNull,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Partner account code'),
      bob.code,
    );
    await tester.tap(find.text('Send invitation'));
    await waitFor('Invitation sent.');
    await tester.pumpWidget(const SizedBox.shrink());
    final outgoing = await aliceInvites.invitations();
    expect(outgoing, hasLength(1));
    expect(
      await StagedNotificationService(
        auth: auth,
        firestore: firestore,
        accountUid: alice.uid,
      ).notifications(),
      isEmpty,
    );
    await expectLater(
      aliceInvites.respond(outgoing.single.id, accept: true),
      throwsStateError,
    );
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    await expectLater(aliceInvites.rooms(), throwsStateError);
    final bobInvites = StagedRoomInvites(
      auth: auth,
      firestore: firestore,
      accountUid: bob.uid,
    );
    final bobNotifications = StagedNotificationService(
      auth: auth,
      firestore: firestore,
      accountUid: bob.uid,
    );
    final incoming = await bobInvites.invitations();
    expect(incoming.single.id, outgoing.single.id);
    final incomingNotifications = await bobNotifications.notifications();
    expect(incomingNotifications, hasLength(1));
    expect(incomingNotifications.single.id, incoming.single.id);
    expect(incomingNotifications.single.isRead, isFalse);
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: bob,
        ),
      ),
    );
    await waitFor('Accept');
    expect(find.text(stagedInviteNotificationTitle), findsOneWidget);
    await tester.ensureVisible(find.text('Mark all read'));
    await tester.tap(find.text('Mark all read'));
    await waitFor('Read');
    expect((await bobNotifications.notifications()).single.isRead, isTrue);
    await tester.ensureVisible(find.text('Delete notification'));
    await tester.tap(find.text('Delete notification'));
    await waitFor('No notifications yet.');
    expect(await bobNotifications.notifications(), isEmpty);
    await tester.ensureVisible(find.text('Accept'));
    await tester.tap(find.text('Accept'));
    await waitFor('Room created.');
    await bobInvites.respond(incoming.single.id, accept: true);
    final rooms = await bobInvites.rooms();
    expect(rooms, hasLength(1));
    expect(rooms.single.participants.toSet(), {alice.code, bob.code});
    final roomId = rooms.single.id;
    await tester.pumpWidget(const SizedBox.shrink());
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    final aliceNotifications = await StagedNotificationService(
      auth: auth,
      firestore: firestore,
      accountUid: alice.uid,
    ).notifications();
    expect(aliceNotifications, hasLength(1));
    expect(aliceNotifications.single.type, 'accepted');
    expect(aliceNotifications.single.requestId, incoming.single.id);
    expect(aliceNotifications.single.sessionId, roomId);
    expect(
      aliceNotifications.single.title,
      stagedInviteAcceptedNotificationTitle,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: alice,
        ),
      ),
    );
    await waitFor(stagedInviteAcceptedNotificationTitle);
    await tester.ensureVisible(find.text('Open room'));
    await tester.tap(find.text('Open room'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<StagedPublishedStoryDemo>(
            find.byType(StagedPublishedStoryDemo),
          )
          .room
          .id,
      roomId,
    );
    expect(
      (await StagedNotificationService(
        auth: auth,
        firestore: firestore,
        accountUid: alice.uid,
      ).notifications()).single.isRead,
      isTrue,
    );
    Navigator.of(tester.element(find.byType(StagedPublishedStoryDemo))).pop();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: bob,
        ),
      ),
    );
    final room = firestore.collection('sessions_v2').doc(roomId);
    await waitForInviteRefresh();
    await tester.scrollUntilVisible(
      find.text('Open demo room'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Open demo room'));
    await waitFor('Open room');
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '654321');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.tap(find.text('Open room'));
    await waitFor('Posts: 0');
    expect(find.text('This room has no posts yet.'), findsOneWidget);
    final freshEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    freshEditor.setText('First new room post');
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.text('Send post'));
    await tester.tap(find.text('Send post'));
    await waitFor('Post sent.');
    await waitFor('Posts: 1');
    final freshDocs = await room.collection('posts').get();
    final freshDemoPost = freshDocs.docs.single;
    expect(freshDemoPost.data()['encrypted'], isTrue);
    expect(freshDemoPost.data()['content'], isNot('First new room post'));
    await tester.pageBack();
    await tester.pumpAndSettle();
    await auth.signOut();
    await waitFor('The signed-in account changed. Return and sign in again.');
    expect(find.textContaining('Your account code:'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    expect((await aliceInvites.rooms()).single.id, roomId);
    final otherParticipantPosts = await restore.loadRoomPosts(
      sessionId: roomId,
      identity: aliceKey,
    );
    expect(otherParticipantPosts.single['content'], 'First new room post');
    await expectLater(
      restore.stage(
        sessionId: roomId,
        reviewerCode: bob.code,
        identity: aliceKey,
        backup: RpStoryBackup(
          sessionId: 'old-empty-room',
          exportedAt: DateTime.utc(2026),
          session: {},
          posts: [],
        ),
        authorCodes: {},
      ),
      throwsA(
        isA<FirebaseFunctionsException>().having(
          (error) => error.message,
          'message',
          'The room already has posts. Use an empty room.',
        ),
      ),
    );
    expect(
      (await room.collection('restore').doc('state').get()).exists,
      isFalse,
    );
    expect(
      (await restore.loadRoomPosts(
        sessionId: roomId,
        identity: aliceKey,
      )).single['content'],
      'First new room post',
    );
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    await StagedRoomPostWriter(
      auth: auth,
      firestore: firestore,
      account: bob,
      identity: bobKey,
    ).deletePost(sessionId: roomId, postId: freshDemoPost.id);
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    final raceWriter = StagedRoomPostWriter(
      auth: auth,
      firestore: firestore,
      account: alice,
      identity: aliceKey,
    );
    String? racePostId;
    Object? postError;
    Object? restoreError;
    var restoreSucceeded = false;
    await Future.wait([
      () async {
        try {
          racePostId = await raceWriter.addPost(
            sessionId: roomId,
            content: 'Concurrent post',
          );
        } on StateError catch (error) {
          postError = error;
        } on FirebaseException catch (error) {
          postError = error;
        }
      }(),
      () async {
        try {
          await restore.stage(
            sessionId: roomId,
            reviewerCode: bob.code,
            identity: aliceKey,
            backup: RpStoryBackup(
              sessionId: 'old-empty-room',
              exportedAt: DateTime.utc(2026),
              session: {},
              posts: [],
            ),
            authorCodes: {},
          );
          restoreSucceeded = true;
        } on StateError catch (error) {
          restoreError = error;
        } on FirebaseException catch (error) {
          restoreError = error;
        }
      }(),
    ]);
    expect(racePostId != null, isNot(restoreSucceeded));
    String resumeMessage;
    if (racePostId != null) {
      expect(postError, isNull);
      expect(
        restoreError,
        isA<FirebaseFunctionsException>().having(
          (error) => error.message,
          'message',
          'The room already has posts. Use an empty room.',
        ),
      );
      expect(
        (await restore.loadRoomPosts(
          sessionId: roomId,
          identity: aliceKey,
        )).single['content'],
        'Concurrent post',
      );
      await raceWriter.deletePost(sessionId: roomId, postId: racePostId!);
      resumeMessage = 'No restore has been started.';
    } else {
      expect(restoreError, isNull);
      expect(postError, isNotNull);
      await auth.signOut();
      await accounts.signIn(email: bobEmail, password: 'emulator-password');
      final review = await restore.loadReview(
        sessionId: roomId,
        identity: bobKey,
      );
      await restore.decide(review, approve: false);
      expect((await room.collection('posts').get()).docs, isEmpty);
      await auth.signOut();
      await accounts.signIn(email: aliceEmail, password: 'emulator-password');
      resumeMessage = 'Restore status: rejected';
    }
    await aliceInvites.send(bob.code);
    final secondInvite = (await aliceInvites.invitations()).singleWhere(
      (invite) => invite.status == 'pending',
    );
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    await bobInvites.respond(secondInvite.id, accept: false);
    await bobInvites.respond(secondInvite.id, accept: false);
    await expectLater(
      bobInvites.respond(secondInvite.id, accept: true),
      throwsStateError,
    );
    expect(
      (await bobInvites.invitations())
          .singleWhere((invite) => invite.id == secondInvite.id)
          .status,
      'declined',
    );
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    final aliceWriter = StagedRoomPostWriter(
      auth: auth,
      firestore: firestore,
      account: alice,
      identity: aliceKey,
    );
    final freshPost = await aliceWriter.addPost(
      sessionId: roomId,
      content: 'First post in a new room',
    );
    expect(
      (await room.collection('keys').doc(alice.code).get()).exists,
      isTrue,
    );
    expect((await room.collection('keys').doc(bob.code).get()).exists, isTrue);
    expect(
      (await room.collection('posts').doc(freshPost).get()).data()?['content'],
      isNot('First post in a new room'),
    );
    await aliceWriter.deletePost(sessionId: roomId, postId: freshPost);
    final backup = RpStoryBackup(
      sessionId: 'old-room',
      exportedAt: DateTime.utc(2026),
      session: {
        'title': 'Imported demo story',
        'summary': 'A restored story for testing.',
        'genre': 'Fantasy',
        'chapters': ['Prelude', 'Chapter 1'],
        'postChapters': {'post-alice': 'Prelude', 'post': 'Chapter 1'},
      },
      posts: [
        StoryPost('post-alice', {
          'authorCode': 'old-alice',
          'authorName': 'Alice before migration',
          'content': 'The beginning',
          'createdAt': Timestamp(0, 0),
        }),
        StoryPost('post', {
          'authorCode': 'old-bob',
          'authorName': 'Bob before migration',
          'content': 'Story',
          'contentRuns': '[{"text":"Story","bold":true}]',
          'createdAt': Timestamp(1, 0),
        }),
      ],
    );
    final authors = {'old-alice': alice.code, 'old-bob': bob.code};
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: alice,
        ),
      ),
    );
    await waitFor('Import a demo story');
    await tester.ensureVisible(find.text('Import a demo story'));
    await tester.tap(find.text('Import a demo story'));
    await waitFor(resumeMessage);
    await tester.pageBack();
    await tester.pumpAndSettle();

    final backupJson = await encodeRpStory(
      sessionId: backup.sessionId,
      session: backup.session,
      posts: backup.posts,
      decrypt: (_, _) async => throw StateError('Unexpected encryption.'),
      exportedAt: backup.exportedAt,
    );
    var fileSelections = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: StagedStoryImportDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: alice,
          room: rooms.single,
          selectFile: () async {
            fileSelections++;
            return XFile.fromData(
              utf8.encode(fileSelections == 1 ? 'invalid JSON' : backupJson),
              name: 'test-story.json',
              mimeType: 'application/json',
            );
          },
        ),
      ),
    );
    await waitFor(resumeMessage);
    await tester.tap(find.text('Choose backup JSON'));
    await waitFor('Unexpected character');
    await tester.tap(find.text('Choose backup JSON'));
    await waitFor('Posts: 2');
    await tester.ensureVisible(find.text('Stage backup for review'));
    await tester.tap(find.text('Stage backup for review'));
    await waitFor('Map each original author to a different participant.');

    Future<void> mapAuthor(String oldCode, String newCode) async {
      final dropdown = find.byWidgetPredicate(
        (widget) =>
            widget is DropdownButtonFormField<String> &&
            widget.key is ValueKey<String> &&
            (widget.key as ValueKey<String>).value.endsWith('-$oldCode'),
      );
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text(newCode).last);
      await tester.pumpAndSettle();
    }

    await mapAuthor('old-alice', alice.code);
    await mapAuthor('old-bob', alice.code);
    await tester.ensureVisible(find.text('Stage backup for review'));
    await tester.tap(find.text('Stage backup for review'));
    await waitFor('Map each original author to a different participant.');
    await mapAuthor('old-bob', bob.code);
    await tester.ensureVisible(find.widgetWithText(TextField, 'PIN'));
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '000000');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.ensureVisible(find.text('Stage backup for review'));
    await tester.tap(find.text('Stage backup for review'));
    await waitFor('The password or PIN is incorrect.');
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '123456');
    await tester.scrollUntilVisible(
      find.widgetWithText(TextField, 'Account password'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.ensureVisible(find.text('Stage backup for review'));
    await tester.tap(find.text('Stage backup for review'));
    await waitFor('Backup staged for partner review.');
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Verify and publish demo story'),
          )
          .onPressed,
      isNull,
    );
    expect(
      (await room.collection('restore').doc('state').get()).data()?['status'],
      'review',
    );
    await expectLater(
      aliceWriter.addPost(sessionId: roomId, content: 'Not during review'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'The room is locked for a story restore.',
        ),
      ),
    );
    await auth.signOut();
    await waitFor('The signed-in account changed. Return and sign in again.');
    expect(find.text('Posts: 2'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    final oldReview = await restore.loadReview(
      sessionId: roomId,
      identity: bobKey,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: bob,
        ),
      ),
    );
    await waitFor('Review a demo story');
    await tester.tap(find.text('Review a demo story'));
    await waitFor('Load story for review');

    Future<void> unlockReview(String pin) async {
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), pin);
      await tester.enterText(
        find.widgetWithText(TextField, 'Account password'),
        'emulator-password',
      );
      await tester.tap(find.text('Load story for review'));
    }

    await unlockReview('000000');
    await waitFor('The password or PIN is incorrect.');
    await unlockReview('654321');
    await waitFor('Posts: 2');
    bool hasSelectable(String text) => tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .any((widget) => widget.data?.contains(text) ?? false);
    expect(hasSelectable('The beginning'), isTrue);
    expect(hasSelectable('Story'), isTrue);
    expect(hasSelectable('Chapter 1'), isTrue);
    expect(hasSelectable('bold'), isTrue);
    final approve = find.widgetWithText(FilledButton, 'Approve review');
    expect(tester.widget<FilledButton>(approve).onPressed, isNull);
    await tester.tap(find.text('Reject review'));
    await waitFor('Review rejected. The importer can retry the staging.');
    expect(
      (await room.collection('restore').doc('state').get()).data()?['status'],
      'rejected',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    await restore.stage(
      sessionId: roomId,
      reviewerCode: bob.code,
      identity: aliceKey,
      backup: backup,
      authorCodes: authors,
    );
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    await expectLater(
      restore.decide(oldReview, approve: true),
      throwsStateError,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: StagedStoryReviewDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: bob,
          room: rooms.single,
        ),
      ),
    );
    await waitFor('Load story for review');
    await unlockReview('654321');
    await waitFor('Posts: 2');
    expect(tester.widget<FilledButton>(approve).onPressed, isNull);
    await tester.tap(find.text('I reviewed all posts and room metadata.'));
    await tester.pump();
    expect(tester.widget<FilledButton>(approve).onPressed, isNotNull);
    await tester.tap(find.text('Approve review'));
    await waitFor(
      'Review approved. The importer can publish after verification.',
    );
    expect(
      (await room.collection('restore').doc('state').get()).data()?['status'],
      'approved',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    final incorrectBackup = await encodeRpStory(
      sessionId: backup.sessionId,
      session: backup.session,
      posts: [
        backup.posts.first,
        StoryPost('post', {
          ...backup.posts.last.data,
          'content': 'Wrong story',
        }),
      ],
      decrypt: (_, _) async => throw StateError('Unexpected encryption.'),
      exportedAt: backup.exportedAt,
    );
    var publishSelections = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: StagedStoryImportDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: alice,
          room: rooms.single,
          selectFile: () async {
            publishSelections++;
            return XFile.fromData(
              utf8.encode(
                publishSelections == 1 ? incorrectBackup : backupJson,
              ),
              name: 'test-story.json',
              mimeType: 'application/json',
            );
          },
        ),
      ),
    );
    await waitFor('Restore status: approved');
    await tester.tap(find.text('Choose backup JSON'));
    await waitFor('Posts: 2');
    await mapAuthor('old-alice', alice.code);
    await mapAuthor('old-bob', bob.code);
    Future<void> publish() async {
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '123456');
      await tester.enterText(
        find.widgetWithText(TextField, 'Account password'),
        'emulator-password',
      );
      await tester.ensureVisible(find.text('Verify and publish demo story'));
      await tester.tap(find.text('Verify and publish demo story'));
    }

    await publish();
    await waitFor('Story post post does not match.');
    expect((await room.collection('posts').get()).docs, isEmpty);
    await tester.ensureVisible(find.text('Refresh restore status'));
    await tester.tap(find.text('Refresh restore status'));
    await waitFor('Restore status: approved');
    await tester.ensureVisible(find.text('Choose backup JSON'));
    await tester.tap(find.text('Choose backup JSON'));
    await waitFor('Posts: 2');
    await mapAuthor('old-alice', bob.code);
    await mapAuthor('old-bob', alice.code);
    await publish();
    await waitFor('Story post post-alice does not match.');
    expect((await room.collection('posts').get()).docs, isEmpty);
    await tester.tap(find.text('Refresh restore status'));
    await waitFor('Restore status: approved');
    await mapAuthor('old-alice', alice.code);
    await mapAuthor('old-bob', bob.code);
    await publish();
    await waitFor('Demo story published and restore completed.');
    expect(
      (await room.collection('restore').doc('state').get()).data()?['status'],
      'completed',
    );
    await publish();
    await waitFor(
      'Restore was already complete; the approved staging matches this backup.',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    final post = await room.collection('posts').doc('post').get();
    expect(post.exists, isTrue);
    expect(post.data()?['content'], isNot('Story'));
    final published = await restore.loadPublishedPosts(
      sessionId: roomId,
      identity: bobKey,
    );
    expect(published.map((post) => post['id']), ['post-alice', 'post']);
    expect(published.last['content'], 'Story');
    expect(published.last['contentRuns'], '[{"text":"Story","bold":true}]');
    expect(published.last['authorCode'], bob.code);
    final bobWriter = StagedRoomPostWriter(
      auth: auth,
      firestore: firestore,
      account: bob,
      identity: bobKey,
    );
    final newPostId = await bobWriter.addPost(
      sessionId: roomId,
      content: 'New encrypted post',
      contentRuns: '[{"text":"New encrypted post","bold":true}]',
      quotedContent: 'The beginning',
      quotedAuthor: 'Alice',
    );
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    final postNotifications = await StagedNotificationService(
      auth: auth,
      firestore: firestore,
      accountUid: alice.uid,
    ).notifications();
    final postNotification = postNotifications.singleWhere(
      (notification) =>
          notification.type == 'rp_post' && notification.requestId == newPostId,
    );
    expect(postNotification.sessionId, roomId);
    expect(postNotification.title, stagedRoomPostNotificationTitle);
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: alice,
        ),
      ),
    );
    await waitForInviteRefresh();
    final openNewPostRoom = find.descendant(
      of: find.ancestor(
        of: find.text(stagedRoomPostNotificationTitle).first,
        matching: find.byType(Card),
      ),
      matching: find.widgetWithText(TextButton, 'Open room'),
    );
    await tester.ensureVisible(openNewPostRoom);
    await tester.tap(openNewPostRoom);
    await tester.pumpAndSettle();
    final openedRoomDemo = tester.widget<StagedPublishedStoryDemo>(
      find.byType(StagedPublishedStoryDemo),
    );
    expect(openedRoomDemo.room.id, roomId);
    expect(
      (await StagedNotificationService(
            auth: auth,
            firestore: firestore,
            accountUid: alice.uid,
          ).notifications())
          .singleWhere(
            (notification) =>
                notification.type == 'rp_post' &&
                notification.requestId == newPostId,
          )
          .isRead,
      isTrue,
    );
    Navigator.of(tester.element(find.byType(StagedPublishedStoryDemo))).pop();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    final bobOoc = StagedRoomOocService(
      auth: auth,
      firestore: firestore,
      account: bob,
      identity: bobKey,
      sessionId: roomId,
    );
    final oocMessageId = await bobOoc.sendMessage('Ready to pause?');
    final encryptedOoc = await room.collection('ooc').doc(oocMessageId).get();
    expect(encryptedOoc.data()?['content'], isNot('Ready to pause?'));
    expect(encryptedOoc.data()?['encrypted'], isTrue);
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    final aliceOoc = StagedRoomOocService(
      auth: auth,
      firestore: firestore,
      account: alice,
      identity: aliceKey,
      sessionId: roomId,
    );
    final oocMessages = await aliceOoc.messages().first;
    expect(
      oocMessages.singleWhere((message) => message.id == oocMessageId).content,
      'Ready to pause?',
    );
    final oocNotification =
        (await StagedNotificationService(
          auth: auth,
          firestore: firestore,
          accountUid: alice.uid,
        ).notifications()).singleWhere(
          (notification) =>
              notification.type == 'ooc_message' &&
              notification.requestId == oocMessageId,
        );
    expect(oocNotification.sessionId, roomId);
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: alice,
        ),
      ),
    );
    await waitForInviteRefresh();
    await tester.scrollUntilVisible(
      find.text(stagedOocMessageNotificationTitle),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    final openOocRoom = find.descendant(
      of: find.ancestor(
        of: find.text(stagedOocMessageNotificationTitle),
        matching: find.byType(Card),
      ),
      matching: find.widgetWithText(TextButton, 'Open room'),
    );
    await tester.ensureVisible(openOocRoom);
    await tester.tap(openOocRoom);
    await tester.runAsync(() async {
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        if (find.byType(StagedPublishedStoryDemo).evaluate().isNotEmpty) return;
      }
    });
    expect(find.byType(StagedPublishedStoryDemo), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '123456');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Open room'));
    await waitFor('Ready to pause?');
    expect(
      (await StagedNotificationService(
            auth: auth,
            firestore: firestore,
            accountUid: alice.uid,
          ).notifications())
          .singleWhere((notification) => notification.id == oocNotification.id)
          .isRead,
      isTrue,
    );
    await tester.enterText(
      find.byKey(const ValueKey('staged-ooc-input')),
      'Got it.',
    );
    await tester.tap(find.byKey(const ValueKey('send-staged-ooc')));
    await waitFor('Got it.');
    final oocDocuments = await room.collection('ooc').get();
    expect(
      oocDocuments.docs.any((doc) => doc.data()['content'] == 'Got it.'),
      isFalse,
    );
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    final encryptedPost = await room.collection('posts').doc(newPostId).get();
    expect(encryptedPost.data()?['content'], isNot('New encrypted post'));
    var postsWithNew = await restore.loadPublishedPosts(
      sessionId: roomId,
      identity: bobKey,
    );
    expect(postsWithNew.last['content'], 'New encrypted post');
    expect(postsWithNew.last['quotedContent'], 'The beginning');
    final initialVersion =
        (await restore.loadRoomPosts(
              sessionId: roomId,
              identity: bobKey,
              includeEditVersions: true,
            )).singleWhere((post) => post['id'] == newPostId)['editVersion']
            as StagedPostVersion;
    await bobWriter.editPostIfUnchanged(
      sessionId: roomId,
      postId: newPostId,
      version: initialVersion,
      newContent: 'Edited encrypted post',
      contentRuns: '',
    );
    postsWithNew = await restore.loadPublishedPosts(
      sessionId: roomId,
      identity: bobKey,
    );
    expect(postsWithNew.last['content'], 'Edited encrypted post');
    expect(postsWithNew.last['contentRuns'], isNull);
    expect(postsWithNew.last['quotedContent'], 'The beginning');
    final editedVersion =
        (await restore.loadRoomPosts(
              sessionId: roomId,
              identity: bobKey,
              includeEditVersions: true,
            )).singleWhere((post) => post['id'] == newPostId)['editVersion']
            as StagedPostVersion;
    await expectLater(
      bobWriter.editPostIfUnchanged(
        sessionId: roomId,
        postId: newPostId,
        version: initialVersion,
        newContent: 'Stale content',
      ),
      throwsA(isA<StagedPostConflictException>()),
    );
    await auth.signOut();
    await accounts.signIn(email: aliceEmail, password: 'emulator-password');
    await expectLater(
      aliceWriter.editPostIfUnchanged(
        sessionId: roomId,
        postId: newPostId,
        version: editedVersion,
        newContent: 'Forbidden edit',
      ),
      throwsA(isA<FirebaseException>()),
    );
    await expectLater(
      aliceWriter.deletePost(sessionId: roomId, postId: newPostId),
      throwsA(isA<FirebaseException>()),
    );
    await expectLater(
      bobWriter.deletePost(sessionId: roomId, postId: newPostId),
      throwsStateError,
    );
    await auth.signOut();
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    await bobWriter.deletePost(sessionId: roomId, postId: newPostId);
    await expectLater(
      bobWriter.editPostIfUnchanged(
        sessionId: roomId,
        postId: newPostId,
        version: editedVersion,
        newContent: 'Deleted post',
      ),
      throwsA(isA<StagedPostConflictException>()),
    );
    expect(
      (await room.collection('posts').doc(newPostId).get()).exists,
      isFalse,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: StagedRoomInvitesDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: bob,
        ),
      ),
    );
    await waitForInviteRefresh();
    await tester.scrollUntilVisible(
      find.text('Open demo room'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Open demo room'));
    await tester.pumpAndSettle();
    expect(find.byType(StagedPublishedStoryDemo), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '000000');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.ensureVisible(find.widgetWithText(FilledButton, 'Open room'));
    await tester.tap(find.widgetWithText(FilledButton, 'Open room'));
    await waitFor('The password or PIN is incorrect.');
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '654321');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.ensureVisible(find.widgetWithText(FilledButton, 'Open room'));
    await tester.tap(find.widgetWithText(FilledButton, 'Open room'));
    await waitFor('Posts: 2');
    final openRealRoom = find.byKey(const ValueKey('open-real-migration-room'));
    await tester.ensureVisible(openRealRoom);
    await tester.tap(openRealRoom);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(RPRoomScreen), findsOneWidget);
    expect(find.textContaining('LOCAL EMULATOR TEST:'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('migration-room-ooc')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const ValueKey('staged-ooc-input')), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.widgetWithText(ChoiceChip, 'Prelude'));
    await tester.pump();
    expect(find.text('The beginning'), findsWidgets);
    await openRoomPostActions('post-alice');
    expect(find.text('Edit post'), findsNothing);
    await tester.tap(find.text('Quote this post'));
    await tester.pump();
    final realEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    realEditor.setText('A local real room post');
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('Post').last);
    await tester.runAsync(() async {
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        if (find.text('A local real room post').evaluate().isNotEmpty) return;
      }
    });
    expect(find.text('A local real room post'), findsWidgets);
    final realRoomPost = (await room.collection('posts').get()).docs
        .singleWhere((doc) => doc.id != 'post' && doc.id != 'post-alice');
    expect(realRoomPost.data()['encrypted'], isTrue);
    expect(realRoomPost.data()['content'], isNot('A local real room post'));
    final realRoomDecrypted = (await restore.loadRoomPosts(
      sessionId: roomId,
      identity: bobKey,
    )).singleWhere((post) => post['id'] == realRoomPost.id);
    expect(realRoomDecrypted['content'], 'A local real room post');
    expect(realRoomDecrypted['quotedPostId'], 'post-alice');
    expect(realRoomDecrypted['chapter'], 'Prelude');
    await tester.tap(find.byKey(const ValueKey('migration-open-editor')));
    await tester.pump();
    tester
        .state<SuperEditorBoxState>(find.byType(SuperEditorBox))
        .setText('Keep my draft');
    await tester.pump();
    await openRoomPostActions(realRoomPost.id);
    await tester.tap(find.text('Edit post'));
    await tester.pump();
    final editRealEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    editRealEditor.setText('Edited local real room post');
    await tester.pump();
    final realEditedRuns = jsonDecode(encodeEditorRuns(editRealEditor.runs));
    await tester.tap(find.text('Save').last);
    await tester.runAsync(() async {
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        if (find.text('Edited local real room post').evaluate().isNotEmpty) {
          return;
        }
      }
    });
    expect(find.text('Edited local real room post'), findsWidgets);
    expect(
      tester.state<SuperEditorBoxState>(find.byType(SuperEditorBox)).plainText,
      'Keep my draft',
    );
    final afterRealEdit = (await restore.loadRoomPosts(
      sessionId: roomId,
      identity: bobKey,
      includeEditVersions: true,
    )).singleWhere((post) => post['id'] == realRoomPost.id);
    expect(afterRealEdit['content'], 'Edited local real room post');
    expect(jsonDecode(afterRealEdit['contentRuns'] as String), realEditedRuns);

    await openRoomPostActions(realRoomPost.id);
    await tester.tap(find.text('Edit post'));
    await tester.pump();
    final conflictingEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    conflictingEditor.setText('Unsaved local edit');
    await tester.pump();
    await bobWriter.editPostIfUnchanged(
      sessionId: roomId,
      postId: realRoomPost.id,
      version: afterRealEdit['editVersion'] as StagedPostVersion,
      newContent: 'Remote edit',
    );
    await tester.tap(find.text('Save').last);
    await waitFor(
      'This post changed or was deleted elsewhere. Your edit was not saved. Refresh, then copy it before cancelling and starting again.',
    );
    expect(conflictingEditor.plainText, 'Unsaved local edit');
    await tester.tap(find.byKey(const ValueKey('migration-room-refresh')));
    await waitFor(
      'This post changed or was deleted elsewhere. Your edit was not saved. Copy it before cancelling and starting again.',
    );
    expect(conflictingEditor.plainText, 'Unsaved local edit');
    await tester.tap(find.text('Cancel').last);
    await tester.pump();
    await tester.tap(find.text('Discard'));
    await tester.pump();
    expect(
      tester.state<SuperEditorBoxState>(find.byType(SuperEditorBox)).plainText,
      'Keep my draft',
    );
    final remotePost = (await restore.loadRoomPosts(
      sessionId: roomId,
      identity: bobKey,
      includeEditVersions: true,
    )).singleWhere((post) => post['id'] == realRoomPost.id);
    await bobWriter.editPostIfUnchanged(
      sessionId: roomId,
      postId: realRoomPost.id,
      version: remotePost['editVersion'] as StagedPostVersion,
      newContent: 'Changed before deletion',
    );
    await openRoomPostActions(realRoomPost.id);
    await tester.tap(find.text('Delete post'));
    await tester.pump();
    await tester.tap(find.text('Delete').last);
    await waitFor(
      'This post changed or was deleted elsewhere. Refresh before deleting.',
    );
    expect(
      (await room.collection('posts').doc(realRoomPost.id).get()).exists,
      isTrue,
    );
    await tester.tap(find.byKey(const ValueKey('migration-room-refresh')));
    await tester.runAsync(() async {
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        final refresh = find.byKey(const ValueKey('migration-room-refresh'));
        if (tester.widget<IconButton>(refresh).onPressed != null) {
          return;
        }
      }
    });
    await openRoomPostActions(realRoomPost.id);
    await tester.tap(find.text('Delete post'));
    await tester.pump();
    await tester.tap(find.text('Delete').last);
    await tester.runAsync(() async {
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        if (find
            .byKey(ValueKey('migration-post-${realRoomPost.id}'))
            .evaluate()
            .isEmpty) {
          return;
        }
      }
    });
    expect(
      find.byKey(ValueKey('migration-post-${realRoomPost.id}')),
      findsNothing,
    );
    expect(
      (await room.collection('posts').doc(realRoomPost.id).get()).exists,
      isFalse,
    );
    expect(
      tester.state<SuperEditorBoxState>(find.byType(SuperEditorBox)).plainText,
      'Keep my draft',
    );
    await tester.tap(find.text('Cancel').last);
    await tester.pump();
    await tester.pageBack();
    await waitFor('Story refreshed.');
    await waitFor('Posts: 2');
    expect(find.text('Imported demo story'), findsOneWidget);
    expect(find.text('A restored story for testing.'), findsOneWidget);
    expect(find.text('Genre: Fantasy'), findsOneWidget);
    expect(find.text('The beginning'), findsNothing);
    expect(find.text('Story', findRichText: true), findsOneWidget);
    await tester.tap(find.widgetWithText(ChoiceChip, 'Prelude'));
    await tester.pumpAndSettle();
    expect(find.text('The beginning'), findsOneWidget);
    expect(find.text('Story', findRichText: true), findsNothing);
    await tester.tap(find.widgetWithText(ChoiceChip, 'Chapter 1'));
    await tester.pumpAndSettle();
    final addChapterButton = find.byKey(const ValueKey('add-room-chapter'));
    await tester.ensureVisible(addChapterButton);
    await tester.tap(addChapterButton);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Chapter name'),
      'Chapter 2',
    );
    await tester.tap(find.text('Save chapter'));
    await waitFor('Chapter added.');
    expect(
      (await room.collection('room_chapters').doc('chapter 2').get())
          .data()?['name'],
      'Chapter 2',
    );
    final chapterTwo = find.widgetWithText(ChoiceChip, 'Chapter 2');
    await tester.ensureVisible(chapterTwo);
    expect(tester.widget<ChoiceChip>(chapterTwo).selected, isTrue);
    final prelude = find.widgetWithText(ChoiceChip, 'Prelude');
    await tester.ensureVisible(prelude);
    await tester.tap(prelude);
    await tester.pumpAndSettle();

    final editor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    final quoteAlice = find.byKey(const ValueKey('quote-post-post-alice'));
    await tester.scrollUntilVisible(
      quoteAlice,
      120,
      scrollable: find
          .descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(quoteAlice);
    await tester.pumpAndSettle();
    expect(find.textContaining('Replying to Alice'), findsOneWidget);
    final chapterOne = find.widgetWithText(ChoiceChip, 'Chapter 1');
    await tester.scrollUntilVisible(
      chapterOne,
      -120,
      scrollable: find
          .descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(chapterOne);
    await tester.pumpAndSettle();
    editor.setText('  ');
    await tester.pump();
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Send post'))
          .onPressed,
      isNull,
    );
    editor.setText('  A new editor post  ');
    await tester.pump();
    await tester.pump();
    final expectedRuns = jsonDecode(encodeEditorRuns(editor.runs));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Discard draft?'), findsOneWidget);
    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    expect(editor.plainText, '  A new editor post  ');
    await tester.ensureVisible(find.text('Send post'));
    await tester.tap(find.text('Send post'));
    await waitFor('Post sent.');
    expect(find.text('Posts: 3'), findsOneWidget);
    expect(editor.plainText, isEmpty);
    final createdPosts = await room.collection('posts').get();
    final editorPost = createdPosts.docs.singleWhere(
      (doc) => doc.id != 'post' && doc.id != 'post-alice',
    );
    expect(editorPost.data()['encrypted'], isTrue);
    expect(editorPost.data()['chapter'], 'Chapter 1');
    expect(editorPost.data()['content'], isNot('A new editor post'));
    expect(editorPost.data()['contentRuns'], isNot(jsonEncode(expectedRuns)));
    final refreshed = await restore.loadPublishedPosts(
      sessionId: roomId,
      identity: bobKey,
    );
    final decrypted = refreshed.singleWhere(
      (post) => post['id'] == editorPost.id,
    );
    expect(decrypted['content'], 'A new editor post');
    expect(jsonDecode(decrypted['contentRuns'] as String), expectedRuns);
    expect(decrypted['quotedPostId'], 'post-alice');
    expect(decrypted['quotedContent'], 'The beginning');
    expect(decrypted['quotedAuthor'], 'Alice before migration');
    expect(editor.plainText, isEmpty);
    expect(find.textContaining('Replying to Alice'), findsNothing);
    await tester.drag(find.byType(ListView).first, const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text('A new editor post', findRichText: true), findsOneWidget);
    expect(find.byKey(const ValueKey('delete-post-post-alice')), findsNothing);
    expect(find.byKey(const ValueKey('edit-post-post-alice')), findsNothing);
    final deleteEditorPost = find.byKey(
      ValueKey('delete-post-${editorPost.id}'),
    );
    expect(deleteEditorPost, findsOneWidget);
    editor.setText('Draft kept during deletion');
    await tester.pump();
    await tester.pump();
    final editRestoredPost = find.byKey(const ValueKey('edit-post-post'));
    await tester.ensureVisible(editRestoredPost);
    await tester.tap(editRestoredPost);
    await tester.pumpAndSettle();
    final restoredEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    expect(restoredEditor.plainText, 'Story');
    expect(restoredEditor.runs.single.bold, isTrue);
    expect(restoredEditor.runs.single.speaker, isNull);
    await tester.ensureVisible(find.text('Cancel edit'));
    await tester.tap(find.text('Cancel edit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    expect(restoredEditor.plainText, 'Story');
    await tester.tap(find.text('Cancel edit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(editor.plainText, 'Draft kept during deletion');

    await tester.ensureVisible(editRestoredPost);
    await tester.tap(editRestoredPost);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Save edit'));
    await tester.tap(find.text('Save edit'));
    await waitFor('Post edited.');
    expect(editor.plainText, 'Draft kept during deletion');
    final editedStory = (await restore.loadPublishedPosts(
      sessionId: roomId,
      identity: bobKey,
    )).singleWhere((post) => post['id'] == 'post');
    final storyRuns = jsonDecode(editedStory['contentRuns'] as String) as List;
    expect(storyRuns.single['bold'], isTrue);
    expect(storyRuns.single['speaker'], isNull);
    expect(editedStory['content'], 'Story');

    final editEditorPost = find.byKey(ValueKey('edit-post-${editorPost.id}'));
    await tester.ensureVisible(editEditorPost);
    await tester.tap(editEditorPost);
    await tester.pumpAndSettle();
    final editBox = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    editBox.setText('Edited from the demo room');
    await tester.pump();
    await tester.pump();
    final editedRuns = jsonDecode(encodeEditorRuns(editBox.runs));
    await tester.ensureVisible(find.text('Save edit'));
    await tester.tap(find.text('Save edit'));
    await waitFor('Post edited.');
    expect(editor.plainText, 'Draft kept during deletion');
    final editedCiphertext =
        (await room.collection('posts').doc(editorPost.id).get()).data()!;
    expect(editedCiphertext['content'], isNot('Edited from the demo room'));
    expect(editedCiphertext['contentRuns'], isNot(jsonEncode(editedRuns)));
    final editedPost = (await restore.loadPublishedPosts(
      sessionId: roomId,
      identity: bobKey,
    )).singleWhere((post) => post['id'] == editorPost.id);
    expect(editedPost['content'], 'Edited from the demo room');
    expect(jsonDecode(editedPost['contentRuns'] as String), editedRuns);

    await tester.ensureVisible(editEditorPost);
    await tester.tap(editEditorPost);
    await tester.pumpAndSettle();
    final staleEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    staleEditor.setText('My unsaved edit');
    await tester.pump();
    await tester.pump();
    final raceVersion =
        (await restore.loadRoomPosts(
              sessionId: roomId,
              identity: bobKey,
              includeEditVersions: true,
            )).singleWhere((post) => post['id'] == editorPost.id)['editVersion']
            as StagedPostVersion;
    Future<bool> competingEdit(String text) async {
      try {
        await bobWriter.editPostIfUnchanged(
          sessionId: roomId,
          postId: editorPost.id,
          version: raceVersion,
          newContent: text,
        );
        return true;
      } on StagedPostConflictException {
        return false;
      }
    }

    final results = await Future.wait([
      competingEdit('Another device one'),
      competingEdit('Another device two'),
    ]);
    expect(results.where((result) => result), hasLength(1));
    await tester.ensureVisible(find.text('Save edit'));
    await tester.tap(find.text('Save edit'));
    await waitFor(
      'This post changed or was deleted elsewhere. Your edit was not saved. Refresh to compare; copy your edit before cancelling it and starting again.',
    );
    expect(staleEditor.plainText, 'My unsaved edit');
    await tester.ensureVisible(find.text('Refresh story'));
    await tester.tap(find.text('Refresh story'));
    await waitFor('Story refreshed.');
    expect(staleEditor.plainText, 'My unsaved edit');
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save edit'))
          .onPressed,
      isNull,
    );
    await tester.ensureVisible(find.text('Cancel edit'));
    await tester.tap(find.text('Cancel edit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(editor.plainText, 'Draft kept during deletion');

    final unsupportedId = await bobWriter.addPost(
      sessionId: roomId,
      content: 'Unsupported formatting',
      contentRuns: '[{"text":"Unsupported formatting","link":"example"}]',
    );
    await tester.ensureVisible(find.text('Refresh story'));
    await tester.tap(find.text('Refresh story'));
    await waitFor('Story refreshed.');
    final unsupportedEdit = find.byKey(ValueKey('edit-post-$unsupportedId'));
    await tester.scrollUntilVisible(
      unsupportedEdit,
      120,
      scrollable: find
          .descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.pumpAndSettle();
    await tester.tap(unsupportedEdit);
    await waitFor('Cannot edit this post: Unsupported post formatting.');
    expect(editor.plainText, 'Draft kept during deletion');
    expect(
      (await room.collection('posts').doc(unsupportedId).get()).exists,
      isTrue,
    );
    await bobWriter.deletePost(sessionId: roomId, postId: unsupportedId);
    await tester.ensureVisible(find.text('Refresh story'));
    await tester.tap(find.text('Refresh story'));
    await waitFor('Story refreshed.');

    await tester.ensureVisible(deleteEditorPost);
    await tester.tap(deleteEditorPost);
    await tester.pumpAndSettle();
    expect(find.text('Delete post?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(
      (await room.collection('posts').doc(editorPost.id).get()).exists,
      isTrue,
    );
    expect(editor.plainText, 'Draft kept during deletion');
    await tester.tap(deleteEditorPost);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitFor('Post deleted.');
    expect(find.text('Posts: 2'), findsOneWidget);
    expect(
      (await room.collection('posts').doc(editorPost.id).get()).exists,
      isFalse,
    );
    expect(editor.plainText, 'Draft kept during deletion');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        home: StagedPublishedStoryDemo(
          auth: auth,
          firestore: firestore,
          functions: functions,
          account: StagedAccount(
            uid: bob.uid,
            code: bob.code,
            name: 'Stale name',
          ),
          room: StagedRoom(
            id: roomId,
            requestId: 'unused',
            participants: [alice.code, bob.code],
          ),
        ),
      ),
    );
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '654321');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.tap(find.text('Open room'));
    await waitFor('Posts: 2');
    final failingEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    failingEditor.setText('Unsent draft');
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.text('Send post'));
    await tester.tap(find.text('Send post'));
    await waitFor(
      'Post could not be confirmed: The signed-in account changed.\n'
      'It may have been sent; refresh and check before retrying.',
    );
    expect(failingEditor.plainText, 'Unsent draft');
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Send post'))
          .onPressed,
      isNull,
    );
    await tester.ensureVisible(find.text('Refresh story'));
    await tester.tap(find.text('Refresh story'));
    await waitFor(
      'Story refreshed. Check whether your draft was sent before retrying.',
    );
    expect(failingEditor.plainText, 'Unsent draft');

    final deleteRestoredPost = find.byKey(const ValueKey('delete-post-post'));
    await tester.ensureVisible(deleteRestoredPost);
    await tester.tap(deleteRestoredPost);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitFor(
      'Deletion could not be confirmed: The signed-in account changed.\n'
      'It may have been deleted; refresh and check before retrying.',
    );
    expect((await room.collection('posts').doc('post').get()).exists, isTrue);
    expect(failingEditor.plainText, 'Unsent draft');
    expect(tester.widget<TextButton>(deleteRestoredPost).onPressed, isNull);
    await tester.ensureVisible(find.text('Refresh story'));
    await tester.tap(find.text('Refresh story'));
    await waitFor('Story refreshed.');
    expect(failingEditor.plainText, 'Unsent draft');

    await tester.ensureVisible(find.byKey(const ValueKey('edit-post-post')));
    await tester.tap(find.byKey(const ValueKey('edit-post-post')));
    await tester.pumpAndSettle();
    final failingEdit = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    failingEdit.setText('Unconfirmed edit');
    await tester.pump();
    await tester.pump();
    await tester.ensureVisible(find.text('Save edit'));
    await tester.tap(find.text('Save edit'));
    await waitFor(
      'Edit could not be confirmed: The signed-in account changed.\n'
      'It may have been saved; refresh and check before retrying.',
    );
    expect(failingEdit.plainText, 'Unconfirmed edit');
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save edit'))
          .onPressed,
      isNull,
    );
    await tester.ensureVisible(find.text('Refresh story'));
    await tester.tap(find.text('Refresh story'));
    await waitFor(
      'Story refreshed. Check whether your edit was saved before retrying.',
    );
    expect(failingEdit.plainText, 'Unconfirmed edit');

    await auth.signOut();
    await waitFor('The signed-in account changed. Return and sign in again.');
    expect(find.text('The beginning'), findsNothing);
    expect(find.text('Story', findRichText: true), findsNothing);
    expect(find.byType(SuperEditorBox), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await accounts.signIn(email: bobEmail, password: 'emulator-password');
    const emptySnapshot = MigrationRoomSnapshot(
      posts: [],
      chapters: ['Chapter 1'],
      postChapters: {},
    );
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: RPRoomScreen.migration(
          sessionId: roomId,
          title: 'Failure test',
          migration: MigrationRoomAdapter(
            auth: auth,
            accountUid: bob.uid,
            initial: emptySnapshot,
            refresh: () async => emptySnapshot,
            send: (_, _, _, _) async {
              attempts++;
              throw StateError('Simulated interruption');
            },
            runsForEdit: (_) => throw StateError('No editable posts.'),
            edit: (_, _, _, _) async => throw StateError('No editable posts.'),
            delete: (_, _) async => throw StateError('No deletable posts.'),
            openOoc: () async {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('migration-open-editor')));
    await tester.pump();
    final interruptedEditor = tester.state<SuperEditorBoxState>(
      find.byType(SuperEditorBox),
    );
    interruptedEditor.setText('Keep this draft');
    await tester.pump();
    await tester.tap(find.text('Post').last);
    await tester.pump();
    expect(find.textContaining('Post could not be confirmed:'), findsOneWidget);
    expect(interruptedEditor.plainText, 'Keep this draft');
    await tester.tap(find.text('Post').last);
    await tester.pump();
    expect(attempts, 1);
    await tester.tap(find.byKey(const ValueKey('migration-room-refresh')));
    await tester.pump();
    expect(
      find.text(
        'Story refreshed. Check whether your draft was sent before retrying.',
      ),
      findsOneWidget,
    );
    expect(interruptedEditor.plainText, 'Keep this draft');
    await auth.signOut();
    await waitFor('Room locked.');
    expect(find.text('Failure test'), findsNothing);
    expect(find.byType(SuperEditorBox), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('duplicate names remain recoverable on Android', (tester) async {
    final accounts = StagedAccountService(auth: auth, firestore: firestore);
    final name = 'Name${DateTime.now().microsecondsSinceEpoch}';
    final first = await accounts.register(
      email: '$name-first@example.invalid',
      password: 'emulator-password',
      name: name,
    );
    await auth.signOut();
    await expectLater(
      accounts.register(
        email: '$name-second@example.invalid',
        password: 'emulator-password',
        name: name,
      ),
      throwsA(isA<StagedNameUnavailable>()),
    );
    final recovered = await accounts.completeRegistration('${name}b');
    expect(recovered.uid, isNot(first.uid));
    expect(recovered.code, isNot(first.code));
  });

  testWidgets('demo screen creates, confirms and unlocks an account', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 3600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Future<void> waitFor(String text) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 300; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          if (find.text(text).evaluate().isNotEmpty) return;
        }
      });
      expect(
        find.text(text),
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((widget) => widget.data)
            .whereType<String>()
            .join(' | '),
      );
    }

    await tester.pumpWidget(
      MaterialApp(
        home: StagedAccountDemo(auth: auth, firestore: firestore),
      ),
    );
    await waitFor('Create an account');
    await tester.tap(find.text('Create an account'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'UiTester');
    await tester.enterText(
      find.widgetWithText(TextField, 'Email'),
      'ui@example.invalid',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Password'),
      'emulator-password',
    );
    await tester.ensureVisible(
      find.widgetWithText(FilledButton, 'Create account'),
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Create account'));
    await waitFor('Set up encryption');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.enterText(find.widgetWithText(TextField, 'New PIN'), '123456');
    await tester.enterText(
      find.widgetWithText(TextField, 'Confirm new PIN'),
      '123456',
    );
    await tester.ensureVisible(find.text('Create encryption keys'));
    await tester.tap(find.text('Create encryption keys'));
    await waitFor('Save your recovery key');
    final recovery = tester
        .widget<SelectableText>(find.byType(SelectableText))
        .data!;
    await tester.enterText(
      find.widgetWithText(TextField, 'Enter the recovery key to confirm'),
      recovery,
    );
    await tester.ensureVisible(find.text('Confirm saved key'));
    await tester.tap(find.text('Confirm saved key'));
    await waitFor('Unlock UiTester');

    final accounts = StagedAccountService(auth: auth, firestore: firestore);
    final uiAccount = await accounts.currentAccount();
    await auth.signOut();
    final partner = await accounts.register(
      email: 'ui-partner@example.invalid',
      password: 'emulator-password',
      name: 'UiPartner',
    );
    await StagedRoomInvites(
      auth: auth,
      firestore: firestore,
      accountUid: partner.uid,
    ).send(uiAccount.code);
    await auth.signOut();
    await accounts.signIn(
      email: 'ui@example.invalid',
      password: 'emulator-password',
    );
    final roomService = StagedRoomInvites(
      auth: auth,
      firestore: firestore,
      accountUid: uiAccount.uid,
    );
    final invitation = (await roomService.invitations()).single;
    await roomService.respond(invitation.id, accept: true);
    final roomId = (await roomService.rooms()).single.id;

    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '123456');
    await tester.enterText(
      find.widgetWithText(TextField, 'Account password'),
      'emulator-password',
    );
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.ensureVisible(find.text('Unlock with password and PIN'));
    await tester.tap(find.text('Unlock with password and PIN'));
    await waitFor('Demo account unlocked: UiTester');
    expect(find.byType(StagedRoomInvitesDemo), findsOneWidget);
    await waitFor('Participants: ${partner.code}, ${uiAccount.code}');
    expect(find.text('Room: $roomId'), findsNWidgets(2));
    await tester.ensureVisible(find.text('Lock'));
    await tester.tap(find.text('Lock'));
    await waitFor('Unlock UiTester');
    await tester.enterText(find.widgetWithText(TextField, 'PIN'), '123456');
    await tester.ensureVisible(find.text('Unlock with device PIN'));
    await tester.tap(find.text('Unlock with device PIN'));
    await waitFor('Demo account unlocked: UiTester');
    await tester.runAsync(() async {
      for (var i = 0; i < 300; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        final button = find.widgetWithText(OutlinedButton, 'Sign out');
        if (button.evaluate().isNotEmpty &&
            tester.widget<OutlinedButton>(button).onPressed != null) {
          return;
        }
      }
    });
    await tester.ensureVisible(find.text('Sign out'));
    await tester.tap(find.text('Sign out'));
    await waitFor('Create an account');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  if (app_main.migrationDemoEnabled) {
    testWidgets('real app shell opens an isolated demo account', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 3600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final name = 'Shell${DateTime.now().microsecondsSinceEpoch}';
      final email = '$name@example.invalid';
      final account = await StagedAccountService(
        auth: auth,
        firestore: firestore,
      ).register(email: email, password: 'emulator-password', name: name);
      await StagedIdentityService(
        auth: auth,
        firestore: firestore,
      ).initialize(pin: '123456', password: 'emulator-password');
      final originalUid = account.uid;
      final appsBefore = Firebase.apps.map((app) => app.name).toSet();
      await tester.pumpWidget(const app_main.LoreApp());
      await tester.runAsync(() async {
        for (var i = 0; i < 300; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          if (find.text('Create an account').evaluate().isNotEmpty) return;
        }
      });
      expect(find.text('Create an account'), findsOneWidget);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(find.byType(StagedAccountDemo), findsOneWidget);
      await tester.pumpAndSettle();
      final demoApp = Firebase.app('lore-migration-demo');
      expect(demoApp.options.projectId, 'demo-lore-migration');
      expect(
        Firebase.apps.map((app) => app.name).toSet().difference(appsBefore),
        {'lore-migration-demo'},
      );
      await tester.enterText(find.widgetWithText(TextField, 'Email'), email);
      await tester.pump();
      await tester.enterText(
        find.widgetWithText(TextField, 'Password'),
        'emulator-password',
      );
      await tester.pump();
      await tester.ensureVisible(find.widgetWithText(FilledButton, 'Sign in'));
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Email'))
            .controller!
            .text,
        email,
      );
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Password'))
            .controller!
            .text,
        'emulator-password',
      );
      await tester.runAsync(() async {
        await tester.tap(find.widgetWithText(FilledButton, 'Sign in'));
        for (var i = 0; i < 300; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          if (find.text('Unlock $name').evaluate().isNotEmpty) return;
        }
      });
      expect(
        find.text('Unlock $name'),
        findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((w) => w.data)
            .join(' | '),
      );
      expect(
        FirebaseAuth.instanceFor(app: demoApp).currentUser?.uid,
        originalUid,
      );
      expect(auth.currentUser?.uid, originalUid);
      await tester.enterText(find.widgetWithText(TextField, 'PIN'), '123456');
      await tester.enterText(
        find.widgetWithText(TextField, 'Account password'),
        'emulator-password',
      );
      await tester.ensureVisible(find.text('Unlock with password and PIN'));
      await tester.runAsync(() async {
        await tester.tap(find.text('Unlock with password and PIN'));
        for (var i = 0; i < 300; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
          if (find.text('Demo account unlocked: $name').evaluate().isNotEmpty) {
            return;
          }
        }
      });
      expect(find.text('Demo account unlocked: $name'), findsOneWidget);
      expect(find.byType(StagedRoomInvitesDemo), findsOneWidget);
      await FirebaseAuth.instanceFor(app: demoApp).signOut();
      expect(auth.currentUser?.uid, originalUid);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
