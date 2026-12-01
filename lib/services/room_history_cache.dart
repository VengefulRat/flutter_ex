import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'room_story_cipher.dart';
import 'rp_story_export.dart';

class RoomHistoryCache {
  RoomHistoryCache({
    required this.projectId,
    required this.accountUid,
    required this.roomId,
    required this.kind,
    required this.key,
    required this.requireAccount,
  });

  final String projectId;
  final String accountUid;
  final String roomId;
  final String kind;
  final SecretKey key;
  final void Function() requireAccount;
  static final _tails = <String, Future<void>>{};
  final _cipher = RoomStoryCipher();

  String get _id => sha256
      .convert(utf8.encode(jsonEncode([projectId, accountUid, roomId, kind])))
      .toString();

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = Completer<T>();
    _tails[_id] = (_tails[_id] ?? Future.value()).then((_) async {
      try {
        result.complete(await action());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<File> _file() async {
    final root = await getApplicationSupportDirectory();
    final directory = await Directory(
      '${root.path}${Platform.pathSeparator}encrypted_room_history',
    ).create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_id');
  }

  static int _compare(StoryPost a, StoryPost b) {
    final time = (a.data['createdAt'] as Timestamp).compareTo(
      b.data['createdAt'] as Timestamp,
    );
    if (time != 0) return time;
    final left = utf8.encode(a.id);
    final right = utf8.encode(b.id);
    for (var index = 0; index < left.length && index < right.length; index++) {
      final order = left[index].compareTo(right[index]);
      if (order != 0) return order;
    }
    return left.length.compareTo(right.length);
  }

  static Map<String, dynamic> _encode(StoryPost post) {
    final data = Map<String, dynamic>.from(post.data);
    for (final field in ['createdAt', 'editedAt']) {
      final value = data[field];
      if (value is Timestamp) data[field] = [value.seconds, value.nanoseconds];
    }
    return {'id': post.id, 'data': data};
  }

  static StoryPost _decode(dynamic value) {
    if (value is! Map || value['id'] is! String || value['data'] is! Map) {
      throw const FormatException('Invalid cached room history.');
    }
    final data = Map<String, dynamic>.from(value['data'] as Map);
    for (final field in ['createdAt', 'editedAt']) {
      final timestamp = data[field];
      if (timestamp == null && field == 'editedAt') continue;
      if (timestamp is! List ||
          timestamp.length != 2 ||
          timestamp[0] is! int ||
          timestamp[1] is! int) {
        throw const FormatException('Invalid cached room timestamp.');
      }
      data[field] = Timestamp(timestamp[0] as int, timestamp[1] as int);
    }
    return StoryPost(value['id'] as String, data);
  }

  Future<List<StoryPost>> merge({
    required List<StoryPost> fetched,
    required int recentLimit,
    required bool replaceAll,
    String scope = '',
    List<StoryPost> refreshed = const [],
    Set<String> removedIds = const {},
  }) => _serial(() async {
    requireAccount();
    final file = await _file();
    var cached = <StoryPost>[];
    if (!replaceAll && await file.exists()) {
      final envelope = jsonDecode(await file.readAsString());
      if (envelope is! Map ||
          envelope['cipher'] is! String ||
          envelope['iv'] is! String) {
        throw const FormatException('Invalid encrypted room history.');
      }
      final decoded = jsonDecode(
        await _cipher.decrypt(
          envelope['cipher'] as String,
          envelope['iv'] as String,
          key,
        ),
      );
      if (decoded is! Map ||
          decoded['scope'] is! String ||
          decoded['posts'] is! List) {
        throw const FormatException('Invalid encrypted room history.');
      }
      if (decoded['scope'] == scope) {
        cached = (decoded['posts'] as List).map(_decode).toList();
      }
    }
    requireAccount();
    final latest = [...fetched]..sort(_compare);
    final result = <String, StoryPost>{};
    if (!replaceAll && latest.length >= recentLimit) {
      final boundary = latest.first;
      for (final post in cached) {
        if (_compare(post, boundary) < 0) result[post.id] = post;
      }
    }
    for (final post in latest) {
      result[post.id] = post;
    }
    for (final post in refreshed) {
      result[post.id] = post;
    }
    for (final id in removedIds) {
      result.remove(id);
    }
    final merged = result.values.toList()..sort(_compare);
    final encrypted = await _cipher.encrypt(
      jsonEncode({'scope': scope, 'posts': merged.map(_encode).toList()}),
      key,
    );
    requireAccount();
    final temp = File('${file.path}.${const Uuid().v4()}.tmp');
    try {
      await temp.writeAsString(jsonEncode(encrypted), flush: true);
      requireAccount();
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
    requireAccount();
    return merged;
  });
}
