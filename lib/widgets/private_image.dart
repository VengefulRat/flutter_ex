import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/private_library.dart';
import '../services/auth_service.dart';
import '../services/secure_room_media.dart';
import '../services/staged_room_key_service.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

class PrivateImage extends StatefulWidget {
  const PrivateImage(this.reference, {super.key, this.fit = BoxFit.cover});

  final String reference;
  final BoxFit fit;

  @override
  State<PrivateImage> createState() => _PrivateImageState();
}

class _PrivateImageState extends State<PrivateImage> {
  Future<Uint8List>? _image;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(PrivateImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reference != widget.reference) _load();
  }

  void _load() {
    if (widget.reference.startsWith(PrivateLibraryImage.prefix)) {
      _image = PrivateLibraryImage.load(widget.reference);
    } else if (widget.reference.startsWith(SecureRoomMedia.prefix)) {
      _image = _loadRoomImage();
    } else {
      _image = null;
    }
  }

  Future<Uint8List> _loadRoomImage() async {
    final parts = widget.reference.substring(SecureRoomMedia.prefix.length).split(':');
    final account = AuthService().secureAccount;
    final identity = AuthService().secureIdentity;
    if (parts.length != 2 || account == null || identity == null) {
      throw const FormatException('Invalid room image reference or locked account.');
    }
    return await SecureRoomMedia(
      auth: FirebaseAuth.instance,
      keys: StagedRoomKeyService.production(
        auth: FirebaseAuth.instance,
        firestore: FirebaseFirestore.instance,
      ),
      identity: identity,
      accountUid: account.uid,
      sessionId: parts[0],
    ).load(parts[1]);
  }
  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null) {
      return Image.network(widget.reference, fit: widget.fit);
    }
    return FutureBuilder<Uint8List>(
      future: image,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const Center(child: Icon(Icons.broken_image_outlined));
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        return Image.memory(snapshot.data!, fit: widget.fit);
      },
    );
  }
}
