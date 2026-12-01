import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../services/auth_service.dart';
import '../services/staged_restore_service.dart';
import '../services/staged_room_post_writer.dart';
import '../services/staged_room_ooc_service.dart';
import '../widgets/super_editor_box.dart';
import 'rp_room.dart';
import 'staged_ooc_chat_dialog.dart';

class SecureRoomScreen extends StatefulWidget {
  const SecureRoomScreen({
    super.key,
    required this.sessionId,
    required this.partnerName,
    required this.partnerCode,
    required this.genre,
    required this.title,
    this.openOocOnLoad = false,
  });

  final String sessionId;
  final String partnerName;
  final String partnerCode;
  final String genre;
  final String title;
  final bool openOocOnLoad;

  @override
  State<SecureRoomScreen> createState() => _SecureRoomScreenState();
}

class _SecureRoomScreenState extends State<SecureRoomScreen> {
  final _auth = AuthService();
  final _firebaseAuth = FirebaseAuth.instance;
  final _firestore = FirebaseFirestore.instance;
  late final _reader = StagedRestoreService.forRoom(
    auth: _firebaseAuth,
    firestore: _firestore,
  );
  late Future<MigrationRoomSnapshot> _initial;
  Map<String, String?> _runs = {};
  final Set<String> _postsToReconcile = {};
  bool _openedInitialOoc = false;

  @override
  void initState() {
    super.initState();
    _initial = _load();
  }

  Future<MigrationRoomSnapshot> _load({bool reloadAllPosts = false}) async {
    final account = _auth.secureAccount;
    final identity = _auth.secureIdentity;
    if (account == null ||
        identity == null ||
        _firebaseAuth.currentUser?.uid != account.uid) {
      throw StateError('Unlock your account again before opening this room.');
    }
    final reconcile = Set<String>.of(_postsToReconcile);
    final content = await _reader.loadRoomContent(
      sessionId: widget.sessionId,
      identity: identity,
      includeEditVersions: true,
      recentPostLimit: 10,
      reloadAllPosts: reloadAllPosts,
      reconcilePostIds: reconcile,
    );
    if (_auth.secureAccount?.uid != account.uid ||
        _firebaseAuth.currentUser?.uid != account.uid) {
      throw StateError('The signed-in account changed.');
    }
    _postsToReconcile.removeAll(reconcile);
    final metadata = content.session ?? const <String, dynamic>{};
    final rawChapters = metadata['chapters'];
    if (rawChapters != null &&
        (rawChapters is! List ||
            rawChapters.any(
              (value) => value is! String || value.trim().isEmpty,
            ))) {
      throw const FormatException('Story chapters are invalid.');
    }
    final chapters = rawChapters == null
        ? <String>['Chapter 1']
        : List<String>.from(rawChapters as List);
    if (chapters.isEmpty) chapters.add('Chapter 1');
    final rawPostChapters = metadata['postChapters'];
    if (rawPostChapters != null &&
        (rawPostChapters is! Map ||
            rawPostChapters.entries.any(
              (e) =>
                  e.key is! String ||
                  e.value is! String ||
                  (e.value as String).trim().isEmpty,
            ))) {
      throw const FormatException('Story chapter assignments are invalid.');
    }
    final postChapters = rawPostChapters == null
        ? <String, String>{}
        : Map<String, String>.from(rawPostChapters as Map);
    final versions = <String, StagedPostVersion>{};
    final runs = <String, String?>{};
    final posts = <RPPost>[];
    for (final data in content.posts) {
      final id = data['id'];
      final version = data['editVersion'];
      final chapter = data['chapter'];
      final rawRuns = data['contentRuns'];
      if (id is! String ||
          version is! StagedPostVersion ||
          (chapter != null && (chapter is! String || chapter.trim().isEmpty)) ||
          (rawRuns != null && rawRuns is! String)) {
        throw const FormatException('Story post data is invalid.');
      }
      final postChapter =
          postChapters[id] ?? (chapter as String?) ?? chapters.first;
      postChapters[id] = postChapter;
      if (!chapters.contains(postChapter)) chapters.add(postChapter);
      versions[id] = version;
      runs[id] = rawRuns as String?;
      posts.add(RPPost.fromData(data, account.code));
    }
    _runs = runs;
    return MigrationRoomSnapshot(
      posts: List.unmodifiable(posts),
      chapters: List.unmodifiable(chapters),
      postChapters: Map.unmodifiable(postChapters),
      postVersions: Map.unmodifiable(versions),
    );
  }

  List<EditorRun> _runsForEdit(RPPost post) {
    if (!_runs.containsKey(post.id)) {
      throw const FormatException('Post formatting is unavailable.');
    }
    final raw = _runs[post.id];
    if (raw == null || raw.isEmpty) {
      return [
        EditorRun(
          text: post.content,
          color: post.textColor.toARGB32(),
          size: post.fontSize,
        ),
      ];
    }
    final decoded = jsonDecode(raw);
    if (decoded is! List || decoded.isEmpty) {
      throw const FormatException('Unsupported post formatting.');
    }
    final runs = <EditorRun>[];
    for (final value in decoded) {
      if (value is! Map ||
          value.keys.any(
            (key) => !{
              'text',
              'bold',
              'italic',
              'underline',
              'color',
              'size',
              'speaker',
            }.contains(key),
          ) ||
          value['text'] is! String ||
          (value['bold'] != null && value['bold'] is! bool) ||
          (value['italic'] != null && value['italic'] is! bool) ||
          (value['underline'] != null && value['underline'] is! bool) ||
          (value['color'] != null && value['color'] is! int) ||
          (value['size'] != null && value['size'] is! num) ||
          (value['speaker'] != null && value['speaker'] is! String)) {
        throw const FormatException('Unsupported post formatting.');
      }
      runs.add(
        EditorRun(
          text: value['text'] as String,
          bold: value['bold'] as bool? ?? false,
          italic: value['italic'] as bool? ?? false,
          underline: value['underline'] as bool? ?? false,
          color: value['color'] as int? ?? post.textColor.toARGB32(),
          size: (value['size'] as num?)?.toDouble() ?? post.fontSize,
          speaker: value['speaker'] as String?,
        ),
      );
    }
    final text = runs.map((run) => run.text).join();
    if (text != post.content && text != post.content.trim()) {
      throw const FormatException('Post formatting does not match its text.');
    }
    return runs;
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<MigrationRoomSnapshot>(
    future: _initial,
    builder: (context, snapshot) {
      if (!snapshot.hasData) {
        return Scaffold(
          appBar: AppBar(
            title: Text(
              widget.title.isEmpty ? widget.partnerName : widget.title,
            ),
          ),
          body: Center(
            child: snapshot.hasError
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('Could not open room: ${snapshot.error}'),
                      TextButton(
                        onPressed: () => setState(() => _initial = _load()),
                        child: const Text('Retry'),
                      ),
                      TextButton(
                        onPressed: () => setState(
                          () => _initial = _load(reloadAllPosts: true),
                        ),
                        child: const Text('Reload full RP history'),
                      ),
                    ],
                  )
                : const CircularProgressIndicator(),
          ),
        );
      }
      final account = _auth.secureAccount;
      final identity = _auth.secureIdentity;
      if (account == null || identity == null) {
        return const Scaffold(
          body: Center(child: Text('Account locked. Sign in again.')),
        );
      }
      Future<void> openOoc() async {
        await showDialog<void>(
          context: context,
          builder: (_) => StagedOocChatDialog(
            production: true,
            auth: _firebaseAuth,
            firestore: _firestore,
            account: account,
            identity: identity,
            sessionId: widget.sessionId,
          ),
        );
      }

      if (widget.openOocOnLoad && !_openedInitialOoc) {
        _openedInitialOoc = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted &&
              _auth.secureAccount?.uid == account.uid &&
              _firebaseAuth.currentUser?.uid == account.uid) {
            openOoc();
          }
        });
      }
      final writer = StagedRoomPostWriter.production(
        auth: _firebaseAuth,
        firestore: _firestore,
        account: account,
        identity: identity,
      );
      final adapter = MigrationRoomAdapter(
        production: true,
        auth: _firebaseAuth,
        accountUid: account.uid,
        initial: snapshot.data!,
        refresh: _load,
        refreshOlder: () => _load(reloadAllPosts: true),
        send: (text, runs, chapter, quote) async {
          final quoted = quote?.content;
          await writer.addPost(
            sessionId: widget.sessionId,
            content: text,
            chapter: chapter,
            contentRuns: runs == null ? null : encodeEditorRuns(runs),
            quotedPostId: quote?.id,
            quotedContent: quoted == null
                ? null
                : (quoted.length > 100 ? quoted.substring(0, 100) : quoted),
            quotedAuthor: quote?.author,
          );
        },
        runsForEdit: _runsForEdit,
        edit: (post, version, text, runs) async {
          await writer.editPostIfUnchanged(
            sessionId: widget.sessionId,
            postId: post.id,
            version: version,
            newContent: text,
            contentRuns: encodeEditorRuns(runs),
            textColor: post.textColor,
          );
          _postsToReconcile.add(post.id);
        },
        delete: (post, version) async {
          await writer.deletePostIfUnchanged(
            sessionId: widget.sessionId,
            postId: post.id,
            version: version,
          );
          _postsToReconcile.add(post.id);
        },
        addChapter: (name) =>
            writer.addChapter(sessionId: widget.sessionId, name: name),
        sendOoc: (text) async {
          await StagedRoomOocService.production(
            auth: _firebaseAuth,
            firestore: _firestore,
            account: account,
            identity: identity,
            sessionId: widget.sessionId,
          ).sendMessage(text);
        },
        openOoc: openOoc,
      );
      return RPRoomScreen.migration(
        sessionId: widget.sessionId,
        title: widget.title,
        partnerName: widget.partnerName,
        partnerCode: widget.partnerCode,
        genre: widget.genre,
        migration: adapter,
      );
    },
  );
}
