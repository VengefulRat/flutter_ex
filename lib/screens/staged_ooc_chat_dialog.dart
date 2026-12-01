import 'dart:async';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../services/staged_account_service.dart';
import '../services/staged_room_ooc_service.dart';

class StagedOocChatDialog extends StatefulWidget {
  const StagedOocChatDialog({
    super.key,
    required this.auth,
    required this.firestore,
    required this.account,
    required this.identity,
    required this.sessionId,
    this.production = false,
  });

  final FirebaseAuth auth;
  final FirebaseFirestore firestore;
  final StagedAccount account;
  final SimpleKeyPair identity;
  final String sessionId;
  final bool production;

  @override
  State<StagedOocChatDialog> createState() => _StagedOocChatDialogState();
}

class _StagedOocChatDialogState extends State<StagedOocChatDialog> {
  late final StagedRoomOocService _service;
  late Stream<List<StagedOocMessage>> _messages;
  late final StreamSubscription<User?> _authChanges;
  final _message = TextEditingController();
  String? _error;
  bool _sending = false;
  bool _loadingOlder = false;
  bool _invalidated = false;
  String? _pendingImage;

  @override
  void initState() {
    super.initState();
    _service = widget.production
        ? StagedRoomOocService.production(
            auth: widget.auth,
            firestore: widget.firestore,
            account: widget.account,
            identity: widget.identity,
            sessionId: widget.sessionId,
          )
        : StagedRoomOocService(
            auth: widget.auth,
            firestore: widget.firestore,
            account: widget.account,
            identity: widget.identity,
            sessionId: widget.sessionId,
          );
    _messages = _service.messages();
    _authChanges = widget.auth.authStateChanges().listen(
      (user) {
        if (user?.uid != widget.account.uid || user?.isAnonymous == true) {
          if (!mounted) return;
          setState(() {
            _invalidated = true;
            _message.clear();
            _error = 'The signed-in account changed. Close this chat.';
          });
        }
      },
      onError: (Object error) {
        if (!mounted) return;
        setState(() {
          _invalidated = true;
          _message.clear();
          _error = 'Could not monitor the signed-in account: $error';
        });
      },
    );
  }

  @override
  void dispose() {
    _authChanges.cancel();
    _message.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final content = _message.text;
    if (_sending || _invalidated || content.trim().isEmpty) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await _service.sendMessage(content);
      if (!mounted || _invalidated) return;
      _message.clear();
    } on SecretBoxAuthenticationError {
      if (mounted) {
        setState(() => _error = 'Could not authenticate the room key.');
      }
    } on FirebaseException catch (error) {
      if (mounted) setState(() => _error = error.message ?? error.code);
    } on StagedAccountSetupRequired catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } on StateError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on ArgumentError catch (error) {
      if (mounted) setState(() => _error = error.message.toString());
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _sendImage() async {
    if (_sending || _invalidated) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      if (_pendingImage == null) {
        final image = await ImagePicker().pickImage(
          source: ImageSource.gallery,
        );
        if (image == null || !mounted || _invalidated) return;
        if (await image.length() > 20 * 1024 * 1024) {
          throw ArgumentError('Images must be at most 20 MB.');
        }
        if (!mounted || _invalidated) return;
        final id = await _service.uploadImage(await image.readAsBytes());
        if (!mounted || _invalidated) return;
        _pendingImage = id;
      }
      await _service.sendImage(_pendingImage!);
      if (mounted && !_invalidated) setState(() => _pendingImage = null);
    } catch (error) {
      if (mounted && !_invalidated) {
        setState(
          () => _error = _pendingImage == null
              ? 'Image upload failed: $error'
              : 'Image send could not be confirmed. Check the chat before retrying: $error',
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _reloadOlder() async {
    if (_loadingOlder || _invalidated) return;
    setState(() {
      _loadingOlder = true;
      _error = null;
    });
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || _invalidated) return;
    try {
      await _service.messages(reloadAll: true).first;
    } catch (error) {
      if (mounted && !_invalidated) {
        setState(() => _error = 'Could not reload older messages: $error');
      }
    } finally {
      if (mounted && !_invalidated) {
        setState(() {
          _messages = _service.messages();
          _loadingOlder = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('OOC chat'),
    content: SizedBox(
      width: 560,
      height: 480,
      child: Column(
        children: [
          Expanded(
            child: _invalidated
                ? const Center(child: Text('Chat locked.'))
                : _loadingOlder
                ? const Center(child: CircularProgressIndicator())
                : StreamBuilder<List<StagedOocMessage>>(
                    stream: _messages,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return Center(
                          child: Text(
                            'Could not load OOC chat: ${snapshot.error}',
                          ),
                        );
                      }
                      if (!snapshot.hasData) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final messages = snapshot.data!;
                      if (messages.isEmpty) {
                        return const Center(
                          child: Text('No OOC messages yet.'),
                        );
                      }
                      return ListView.builder(
                        key: const ValueKey('staged-ooc-messages'),
                        reverse: true,
                        itemCount: messages.length,
                        itemBuilder: (context, index) {
                          final message = messages[messages.length - 1 - index];
                          return ListTile(
                            title: Text(message.authorName),
                            subtitle: message.imageId == null
                                ? SelectionArea(child: Text(message.content))
                                : _OocImage(
                                    key: ValueKey(message.imageId),
                                    load: () =>
                                        _service.loadImage(message.imageId!),
                                  ),
                            trailing: message.authorCode == widget.account.code
                                ? const Icon(Icons.person)
                                : null,
                          );
                        },
                      );
                    },
                  ),
          ),
          if (widget.production)
            TextButton(
              onPressed: _loadingOlder || _invalidated ? null : _reloadOlder,
              child: const Text('Reload full OOC history'),
            ),
          if (_error != null)
            Align(
              alignment: Alignment.centerLeft,
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          TextField(
            key: const ValueKey('staged-ooc-input'),
            controller: _message,
            enabled: !_sending && !_invalidated,
            minLines: 1,
            maxLines: 3,
            textInputAction: TextInputAction.send,
            onSubmitted: (_) => _send(),
            decoration: const InputDecoration(hintText: 'Write an OOC message'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _sending ? null : () => Navigator.of(context).pop(),
        child: const Text('Close'),
      ),
      if (widget.production)
        TextButton(
          onPressed: _sending || _invalidated ? null : _sendImage,
          child: Text(_pendingImage == null ? 'Send image' : 'Retry image'),
        ),
      FilledButton(
        key: const ValueKey('send-staged-ooc'),
        onPressed: _sending || _invalidated ? null : _send,
        child: Text(_sending ? 'Sending...' : 'Send'),
      ),
    ],
  );
}

class _OocImage extends StatefulWidget {
  const _OocImage({super.key, required this.load});
  final Future<Uint8List> Function() load;

  @override
  State<_OocImage> createState() => _OocImageState();
}

class _OocImageState extends State<_OocImage> {
  late final Future<Uint8List> _image = widget.load();

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: _image,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Text('Could not load image: ${snapshot.error}');
      }
      if (!snapshot.hasData) return const CircularProgressIndicator();
      return Image.memory(snapshot.data!, fit: BoxFit.contain, height: 240);
    },
  );
}
