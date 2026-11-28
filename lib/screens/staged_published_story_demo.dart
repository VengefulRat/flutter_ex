import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../services/staged_account_service.dart';
import '../services/staged_device_unlock.dart';
import '../services/staged_identity_service.dart';
import '../services/staged_restore_service.dart';
import '../services/staged_room_invites.dart';
import '../services/staged_room_post_writer.dart';
import '../widgets/super_editor_box.dart';
import 'rp_room.dart';

class StagedPublishedStoryDemo extends StatefulWidget {
  const StagedPublishedStoryDemo({
    super.key,
    required this.auth,
    required this.firestore,
    required this.functions,
    required this.account,
    required this.room,
    this.storage,
  });

  final FirebaseAuth auth;
  final FirebaseFirestore firestore;
  final FirebaseFunctions functions;
  final StagedAccount account;
  final StagedRoom room;
  final FlutterSecureStorage? storage;

  @override
  State<StagedPublishedStoryDemo> createState() =>
      _StagedPublishedStoryDemoState();
}

class _StagedPublishedStoryDemoState extends State<StagedPublishedStoryDemo> {
  late final StagedRestoreService _restore;
  late final StagedIdentityService _identity;
  late final StagedDeviceUnlock _device;
  late final StreamSubscription<User?> _authChanges;
  final _pin = TextEditingController();
  final _password = TextEditingController();
  final _editorKey = GlobalKey<SuperEditorBoxState>();
  final _editKey = GlobalKey<SuperEditorBoxState>();
  SimpleKeyPair? _unlockedIdentity;
  List<RPPost>? _posts;
  Map<String, String?> _rawRuns = {};
  Map<String, StagedPostVersion> _versions = {};
  RPPost? _editingPost;
  StagedPostVersion? _editVersion;
  RPPost? _quotedPost;
  List<EditorRun> _editRuns = const [];
  String? _error;
  String? _notice;
  bool _busy = false;
  bool _invalidated = false;
  bool _useDevice = false;
  bool _needsRefresh = false;
  bool _checkSentDraft = false;
  bool _checkEdit = false;
  bool _editConflict = false;
  bool _hasDraft = false;
  bool _hasContent = false;
  bool _editHasContent = false;
  bool _confirmingDiscard = false;
  bool _confirmingDelete = false;

  @override
  void initState() {
    super.initState();
    _restore = StagedRestoreService(
      auth: widget.auth,
      firestore: widget.firestore,
      functions: widget.functions,
    );
    _identity = StagedIdentityService(
      auth: widget.auth,
      firestore: widget.firestore,
    );
    _device = StagedDeviceUnlock(
      auth: widget.auth,
      firestore: widget.firestore,
      storage: widget.storage,
    );
    _authChanges = widget.auth.authStateChanges().listen(
      (user) {
        if (user?.uid != widget.account.uid || user?.isAnonymous == true) {
          _invalidate(
            'The signed-in account changed. Return and sign in again.',
          );
        }
      },
      onError: (Object error) =>
          _invalidate('Could not monitor the signed-in account: $error'),
    );
  }

  void _invalidate(String message) {
    if (!mounted) return;
    setState(() {
      _invalidated = true;
      _unlockedIdentity = null;
      _posts = null;
      _rawRuns = {};
      _versions = {};
      _editingPost = null;
      _editVersion = null;
      _quotedPost = null;
      _editRuns = const [];
      _hasDraft = false;
      _hasContent = false;
      _checkSentDraft = false;
      _checkEdit = false;
      _editConflict = false;
      _notice = null;
      _pin.clear();
      _password.clear();
      _error = message;
    });
  }

  void _requireUser() {
    final user = widget.auth.currentUser;
    if (!mounted ||
        _invalidated ||
        user == null ||
        user.isAnonymous ||
        user.uid != widget.account.uid) {
      throw StateError(
        'The signed-in account changed. Return and sign in again.',
      );
    }
  }

  Future<void> _load() async {
    if (_busy || _invalidated) return;
    setState(() {
      _busy = true;
      _posts = null;
      _error = null;
    });
    try {
      _requireUser();
      final SimpleKeyPair identity;
      try {
        identity = _useDevice
            ? await _device.unlock(pin: _pin.text)
            : await _identity.unlock(pin: _pin.text, password: _password.text);
      } on SecretBoxAuthenticationError {
        throw StateError('The password or PIN is incorrect.');
      }
      _requireUser();
      final data = await _restore.loadRoomPosts(
        sessionId: widget.room.id,
        identity: identity,
        includeEditVersions: true,
      );
      _requireUser();
      setState(() {
        _unlockedIdentity = identity;
        _posts = data
            .map((post) => RPPost.fromData(post, widget.account.code))
            .toList();
        _rawRuns = {
          for (final post in data)
            post['id'] as String: post['contentRuns'] as String?,
        };
        _versions = {
          for (final post in data)
            post['id'] as String: post['editVersion'] as StagedPostVersion,
        };
      });
    } on SecretBoxAuthenticationError {
      if (mounted && !_invalidated) {
        setState(() => _error = 'Could not authenticate the encrypted story.');
      }
    } on FirebaseException catch (error) {
      if (mounted && !_invalidated) {
        setState(() => _error = error.message ?? error.code);
      }
    } on PlatformException catch (error) {
      if (mounted && !_invalidated) {
        setState(() => _error = error.message ?? error.code);
      }
    } on MissingPluginException catch (error) {
      if (mounted && !_invalidated) setState(() => _error = error.toString());
    } on FormatException catch (error) {
      if (mounted && !_invalidated) setState(() => _error = error.message);
    } on StateError catch (error) {
      if (mounted && !_invalidated) setState(() => _error = error.message);
    } on ArgumentError catch (error) {
      if (mounted && !_invalidated) {
        setState(() => _error = error.message.toString());
      }
    } on UnsupportedError catch (error) {
      if (mounted && !_invalidated) {
        setState(() => _error = error.message ?? error.toString());
      }
    } finally {
      if (mounted) {
        _pin.clear();
        _password.clear();
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _storyAction(
    Future<void> Function() action, {
    required String Function(String) failureMessage,
  }) async {
    if (_busy || _invalidated) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    void fail(String message) {
      if (mounted && !_invalidated) {
        setState(() {
          _needsRefresh = true;
          _error = failureMessage(message);
        });
      }
    }

    try {
      _requireUser();
      await action();
    } on StagedPostConflictException {
      if (mounted && !_invalidated) {
        setState(() {
          _needsRefresh = true;
          _editConflict = true;
          _checkEdit = false;
          _error =
              'This post changed or was deleted elsewhere. Your edit was not saved. Refresh to compare; copy your edit before cancelling it and starting again.';
        });
      }
    } on SecretBoxAuthenticationError {
      fail('Could not authenticate the encrypted story.');
    } on FirebaseException catch (error) {
      fail(error.message ?? error.code);
    } on PlatformException catch (error) {
      fail(error.message ?? error.code);
    } on MissingPluginException catch (error) {
      fail(error.toString());
    } on FormatException catch (error) {
      fail(error.message);
    } on StateError catch (error) {
      fail(error.message);
    } on ArgumentError catch (error) {
      fail(error.message.toString());
    } on UnsupportedError catch (error) {
      fail(error.message ?? error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _refreshPosts(SimpleKeyPair identity) async {
    final data = await _restore.loadRoomPosts(
      sessionId: widget.room.id,
      identity: identity,
      includeEditVersions: true,
    );
    _requireUser();
    setState(() {
      _posts = data
          .map((post) => RPPost.fromData(post, widget.account.code))
          .toList();
      _rawRuns = {
        for (final post in data)
          post['id'] as String: post['contentRuns'] as String?,
      };
      _versions = {
        for (final post in data)
          post['id'] as String: post['editVersion'] as StagedPostVersion,
      };
      _needsRefresh = false;
    });
  }

  Future<void> _refresh() async {
    final identity = _unlockedIdentity;
    if (identity == null) return;
    final checkDraft = _checkSentDraft && _hasDraft;
    final checkEdit = _checkEdit && _editingPost != null;
    await _storyAction(() async {
      await _refreshPosts(identity);
      setState(() {
        _checkSentDraft = false;
        _checkEdit = false;
        _notice = checkDraft
            ? 'Story refreshed. Check whether your draft was sent before retrying.'
            : checkEdit
            ? 'Story refreshed. Check whether your edit was saved before retrying.'
            : 'Story refreshed.';
      });
    }, failureMessage: (error) => 'Could not refresh the story: $error');
  }

  Future<void> _send() async {
    final identity = _unlockedIdentity;
    final editor = _editorKey.currentState;
    if (_busy ||
        _invalidated ||
        _needsRefresh ||
        _editingPost != null ||
        identity == null ||
        editor == null) {
      return;
    }
    final text = editor.plainText.trim();
    if (text.isEmpty) return;
    final runs = encodeEditorRuns(editor.runs);
    var sent = false;
    _checkSentDraft = true;
    FocusScope.of(context).unfocus();
    await _storyAction(
      () async {
        await StagedRoomPostWriter(
          auth: widget.auth,
          firestore: widget.firestore,
          account: widget.account,
          identity: identity,
        ).addPost(
          sessionId: widget.room.id,
          content: text,
          contentRuns: runs,
          quotedPostId: _quotedPost?.id,
          quotedContent: _quotedPost == null
              ? null
              : _quoteExcerpt(_quotedPost!.content),
          quotedAuthor: _quotedPost == null
              ? null
              : _quotedPost!.characterName ?? _quotedPost!.author,
        );
        sent = true;
        _checkSentDraft = false;
        _requireUser();
        editor.clear();
        setState(() => _quotedPost = null);
        await _refreshPosts(identity);
        setState(() => _notice = 'Post sent.');
      },
      failureMessage: (error) => sent
          ? 'Post sent, but the story could not be refreshed: $error\nRefresh before posting again.'
          : 'Post could not be confirmed: $error\nIt may have been sent; refresh and check before retrying.',
    );
  }

  String _quoteExcerpt(String content) =>
      content.length > 100 ? content.substring(0, 100) : content;

  void _quote(RPPost post) {
    if (_busy || _invalidated || _needsRefresh || _editingPost != null) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _quotedPost = post;
      _notice = null;
    });
  }

  List<EditorRun> _runsForEdit(RPPost post) {
    if (!_rawRuns.containsKey(post.id)) {
      throw const FormatException('Post formatting is unavailable.');
    }
    final raw = _rawRuns[post.id];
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

  void _beginEdit(RPPost post) {
    if (_busy ||
        _invalidated ||
        _needsRefresh ||
        _editingPost != null ||
        !post.isUser) {
      return;
    }
    try {
      final runs = _runsForEdit(post);
      final version = _versions[post.id];
      if (version == null) {
        throw const FormatException('Post version is unavailable.');
      }
      FocusScope.of(context).unfocus();
      setState(() {
        _editingPost = post;
        _editVersion = version;
        _editConflict = false;
        _editRuns = runs;
        _editHasContent = post.content.trim().isNotEmpty;
        _error = null;
        _notice = null;
      });
    } on FormatException catch (error) {
      setState(() => _error = 'Cannot edit this post: ${error.message}');
    }
  }

  Future<void> _saveEdit() async {
    final identity = _unlockedIdentity;
    final post = _editingPost;
    final version = _editVersion;
    final editor = _editKey.currentState;
    if (_busy ||
        _invalidated ||
        _needsRefresh ||
        _editConflict ||
        identity == null ||
        post == null ||
        version == null ||
        editor == null) {
      return;
    }
    final text = editor.plainText.trim();
    if (text.isEmpty) return;
    final runs = encodeEditorRuns(editor.runs);
    var saved = false;
    _checkEdit = true;
    FocusScope.of(context).unfocus();
    await _storyAction(
      () async {
        await StagedRoomPostWriter(
          auth: widget.auth,
          firestore: widget.firestore,
          account: widget.account,
          identity: identity,
        ).editPostIfUnchanged(
          sessionId: widget.room.id,
          postId: post.id,
          version: version,
          newContent: text,
          contentRuns: runs,
          textColor: post.textColor,
        );
        saved = true;
        _checkEdit = false;
        _requireUser();
        setState(() {
          _editingPost = null;
          _editVersion = null;
          _quotedPost = null;
          _editRuns = const [];
        });
        await _refreshPosts(identity);
        setState(() => _notice = 'Post edited.');
      },
      failureMessage: (error) => saved
          ? 'Post edited, but the story could not be refreshed: $error\nRefresh before making changes.'
          : 'Edit could not be confirmed: $error\nIt may have been saved; refresh and check before retrying.',
    );
  }

  Future<void> _cancelEdit() async {
    if (_busy || _editingPost == null || _confirmingDiscard) return;
    _confirmingDiscard = true;
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Discard edit?'),
        content: const Text('Your unsaved edit will be lost.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep editing'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    _confirmingDiscard = false;
    if (discard == true && mounted && !_invalidated) {
      setState(() {
        _editingPost = null;
        _editVersion = null;
        _editRuns = const [];
        _checkEdit = false;
        _editConflict = false;
      });
    }
  }

  Future<void> _delete(RPPost post) async {
    final identity = _unlockedIdentity;
    if (_busy ||
        _invalidated ||
        _needsRefresh ||
        _editingPost != null ||
        _confirmingDelete ||
        identity == null ||
        !post.isUser) {
      return;
    }
    _confirmingDelete = true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete post?'),
        content: const Text(
          'This permanently deletes the post for both participants.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    _confirmingDelete = false;
    if (confirmed != true || !mounted || _invalidated || _needsRefresh) return;

    var deleted = false;
    await _storyAction(
      () async {
        await StagedRoomPostWriter(
          auth: widget.auth,
          firestore: widget.firestore,
          account: widget.account,
          identity: identity,
        ).deletePost(sessionId: widget.room.id, postId: post.id);
        deleted = true;
        _requireUser();
        await _refreshPosts(identity);
        setState(() => _notice = 'Post deleted.');
      },
      failureMessage: (error) => deleted
          ? 'Post deleted, but the story could not be refreshed: $error\nRefresh before making changes.'
          : 'Deletion could not be confirmed: $error\nIt may have been deleted; refresh and check before retrying.',
    );
  }

  Future<void> _confirmDiscard() async {
    if (_busy || (!_hasDraft && _editingPost == null) || _confirmingDiscard) {
      return;
    }
    _confirmingDiscard = true;
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Discard draft?'),
        content: const Text(
          'Your unsent draft and any unsaved edit will be lost.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep editing'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    _confirmingDiscard = false;
    if (discard == true && mounted && !_invalidated) {
      setState(() {
        _hasDraft = false;
        _editingPost = null;
        _editVersion = null;
        _editRuns = const [];
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).pop();
      });
    }
  }

  @override
  void dispose() {
    _authChanges.cancel();
    _unlockedIdentity = null;
    _posts = null;
    _rawRuns = {};
    _versions = {};
    _editingPost = null;
    _editVersion = null;
    _editRuns = const [];
    _pin.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final posts = _posts;
    return PopScope(
      canPop: !_busy && !_hasDraft && _editingPost == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmDiscard();
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Demo room')),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Column(
                children: [
                  Expanded(
                    child: ListView.builder(
                      padding: const EdgeInsets.all(24),
                      itemCount: 1 + (posts?.length ?? 0),
                      itemBuilder: (context, index) {
                        if (index > 0) {
                          final post = posts![index - 1];
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              SelectionArea(child: ReadOnlyRPPost(post: post)),
                              Wrap(
                                children: [
                                  TextButton(
                                    key: ValueKey('quote-post-${post.id}'),
                                    onPressed:
                                        _busy ||
                                            _needsRefresh ||
                                            _editingPost != null
                                        ? null
                                        : () => _quote(post),
                                    child: const Text('Quote post'),
                                  ),
                                  if (post.isUser) ...[
                                    TextButton(
                                      key: ValueKey('edit-post-${post.id}'),
                                      onPressed:
                                          _busy ||
                                              _needsRefresh ||
                                              _editingPost != null
                                          ? null
                                          : () => _beginEdit(post),
                                      child: const Text('Edit post'),
                                    ),
                                    TextButton(
                                      key: ValueKey('delete-post-${post.id}'),
                                      onPressed:
                                          _busy ||
                                              _needsRefresh ||
                                              _editingPost != null
                                          ? null
                                          : () => _delete(post),
                                      child: const Text('Delete post'),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          );
                        }
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const Text('LOCAL EMULATOR DEMO — encrypted room.'),
                            if (posts == null) ...[
                              TextField(
                                controller: _pin,
                                enabled: !_busy && !_invalidated,
                                obscureText: true,
                                autocorrect: false,
                                enableSuggestions: false,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: 'PIN',
                                ),
                              ),
                              if (!kIsWeb)
                                CheckboxListTile(
                                  value: _useDevice,
                                  onChanged: _busy || _invalidated
                                      ? null
                                      : (value) => setState(() {
                                          _useDevice = value ?? false;
                                          _password.clear();
                                        }),
                                  title: const Text(
                                    'Use this device’s PIN unlock',
                                  ),
                                ),
                              if (!_useDevice)
                                TextField(
                                  controller: _password,
                                  enabled: !_busy && !_invalidated,
                                  obscureText: true,
                                  autocorrect: false,
                                  enableSuggestions: false,
                                  decoration: const InputDecoration(
                                    labelText: 'Account password',
                                  ),
                                ),
                              FilledButton(
                                onPressed: _busy || _invalidated ? null : _load,
                                child: const Text('Open room'),
                              ),
                            ],
                            if (_busy) const LinearProgressIndicator(),
                            if (_error != null && posts == null)
                              Text(
                                _error!,
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                            if (posts != null) ...[
                              Text('Posts: ${posts.length}'),
                              if (posts.isEmpty)
                                const Text('This room has no posts yet.'),
                            ],
                          ],
                        );
                      },
                    ),
                  ),
                  if (posts != null && _unlockedIdentity != null)
                    Flexible(
                      flex: 2,
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (_error != null)
                              Text(
                                _error!,
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                            if (_notice != null) Text(_notice!),
                            if (_quotedPost case final quoted?) ...[
                              Text(
                                'Replying to ${quoted.characterName ?? quoted.author}: ${_quoteExcerpt(quoted.content)}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              TextButton(
                                onPressed: _busy
                                    ? null
                                    : () => setState(() => _quotedPost = null),
                                child: const Text('Cancel quote'),
                              ),
                            ],
                            if (_editConflict)
                              const Text(
                                'This edit is stale and cannot be saved. Copy it before cancelling and starting again.',
                              ),
                            const Text('Drafts are not saved when you leave.'),
                            Offstage(
                              offstage: _editingPost != null,
                              child: AbsorbPointer(
                                absorbing: _busy,
                                child: ExcludeFocus(
                                  excluding: _busy || _editingPost != null,
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxHeight: 180,
                                    ),
                                    child: SuperEditorBox(
                                      key: _editorKey,
                                      characterColor: Colors.white,
                                      characterName: widget.account.name,
                                      onChanged: (text) {
                                        final hasDraft = text.isNotEmpty;
                                        final hasContent = text
                                            .trim()
                                            .isNotEmpty;
                                        if (_hasDraft != hasDraft ||
                                            _hasContent != hasContent) {
                                          setState(() {
                                            _hasDraft = hasDraft;
                                            _hasContent = hasContent;
                                          });
                                        }
                                      },
                                      onPost: (_, _) => _send(),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (_editingPost != null) ...[
                              const Text('Editing post.'),
                              AbsorbPointer(
                                absorbing: _busy,
                                child: ExcludeFocus(
                                  excluding: _busy,
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxHeight: 180,
                                    ),
                                    child: SuperEditorBox(
                                      key: _editKey,
                                      initialText: _editingPost!.content,
                                      initialRuns: _editRuns,
                                      preserveUnnamedSpeakers: true,
                                      characterColor: _editingPost!.textColor,
                                      characterName: widget.account.name,
                                      onChanged: (text) {
                                        final hasContent = text
                                            .trim()
                                            .isNotEmpty;
                                        if (_editHasContent != hasContent) {
                                          setState(
                                            () => _editHasContent = hasContent,
                                          );
                                        }
                                      },
                                      onPost: (_, _) => _saveEdit(),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                            Wrap(
                              spacing: 8,
                              children: [
                                if (_editingPost == null)
                                  FilledButton(
                                    onPressed:
                                        _busy || _needsRefresh || !_hasContent
                                        ? null
                                        : _send,
                                    child: const Text('Send post'),
                                  )
                                else ...[
                                  FilledButton(
                                    onPressed:
                                        _busy ||
                                            _needsRefresh ||
                                            _editConflict ||
                                            !_editHasContent
                                        ? null
                                        : _saveEdit,
                                    child: const Text('Save edit'),
                                  ),
                                  TextButton(
                                    onPressed: _busy ? null : _cancelEdit,
                                    child: const Text('Cancel edit'),
                                  ),
                                ],
                                TextButton(
                                  onPressed: _busy ? null : _refresh,
                                  child: const Text('Refresh story'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
