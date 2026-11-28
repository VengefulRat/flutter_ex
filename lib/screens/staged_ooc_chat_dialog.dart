import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cryptography/cryptography.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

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
  });

  final FirebaseAuth auth;
  final FirebaseFirestore firestore;
  final StagedAccount account;
  final SimpleKeyPair identity;
  final String sessionId;

  @override
  State<StagedOocChatDialog> createState() => _StagedOocChatDialogState();
}

class _StagedOocChatDialogState extends State<StagedOocChatDialog> {
  late final StagedRoomOocService _service;
  late final Stream<List<StagedOocMessage>> _messages;
  late final StreamSubscription<User?> _authChanges;
  final _message = TextEditingController();
  String? _error;
  bool _sending = false;
  bool _invalidated = false;

  @override
  void initState() {
    super.initState();
    _service = StagedRoomOocService(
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
                        itemCount: messages.length,
                        itemBuilder: (context, index) {
                          final message = messages[index];
                          return ListTile(
                            title: Text(message.authorName),
                            subtitle: SelectionArea(
                              child: Text(message.content),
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
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Close'),
      ),
      FilledButton(
        key: const ValueKey('send-staged-ooc'),
        onPressed: _sending || _invalidated ? null : _send,
        child: Text(_sending ? 'Sending...' : 'Send'),
      ),
    ],
  );
}
