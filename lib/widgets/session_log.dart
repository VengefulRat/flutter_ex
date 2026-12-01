import '../services/firestore_service.dart';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../theme.dart';
import '../models/world.dart';
import '../services/private_library.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'dart:async';

// ─────────────────────────────────────────
// DATA MODEL
// ─────────────────────────────────────────
enum LogEntryType { rule, character, location, event, note }

enum CharacterRole { main, side, npc }

class LogEntry {
  final String id;
  final LogEntryType type;
  final String title;
  final String body;
  final DateTime createdAt;
  final CharacterRole? role;
  final String? customTag; // e.g. Merchant, Villain, Ally — set by long-press
  final String? source;
  final Map<String, dynamic>? meta;
  final CharacterEntry? characterData; // NEW
  final WorldEntry? worldData; // NEW

  LogEntry({
    required this.id,
    required this.type,
    required this.title,
    required this.body,
    required this.createdAt,
    this.role,
    this.customTag,
    this.source,
    this.meta,
    this.characterData,
    this.worldData,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': type.name,
    'title': title,
    'body': body,
    'createdAt': createdAt.millisecondsSinceEpoch,
    if (role != null) 'role': role!.name,
    if (customTag != null && customTag!.isNotEmpty) 'customTag': customTag,
    if (source != null) 'source': source,
    if (meta != null) 'meta': meta,
    if (characterData != null) 'characterData': characterData!.toJson(),
    if (worldData != null) 'worldData': worldData!.toJson(),
  };

  static LogEntry fromJson(Map<String, dynamic> j) => LogEntry(
    id: j['id'] as String,
    type: LogEntryType.values.firstWhere(
      (t) => t.name == j['type'],
      orElse: () => LogEntryType.note,
    ),
    title: j['title'] as String? ?? '',
    body: j['body'] as String? ?? '',
    createdAt: DateTime.fromMillisecondsSinceEpoch(j['createdAt'] as int),
    customTag: j['customTag'] as String?,
    role: j['role'] != null
        ? CharacterRole.values.firstWhere(
            (r) => r.name == j['role'],
            orElse: () => CharacterRole.side,
          )
        : null,
    source: j['source'] as String?,
    meta: j['meta'] != null
        ? Map<String, dynamic>.from(j['meta'] as Map)
        : null,
    characterData: j['characterData'] != null
        ? CharacterEntry.fromJson(
            Map<String, dynamic>.from(j['characterData'] as Map),
          )
        : null,
    worldData: j['worldData'] != null
        ? WorldEntry.fromJson(Map<String, dynamic>.from(j['worldData'] as Map))
        : null,
  );
}

// ─────────────────────────────────────────
// STORAGE — one log per session
// ─────────────────────────────────────────
class SessionLog extends ChangeNotifier {
  SessionLog._(this._storageKey) : _secureLibrary = null;
  SessionLog.secure(String sessionId)
      : _storageKey = 'lore_log_$sessionId',
        _secureLibrary = PrivateLibrary.sharedRoom('log', sessionId);
  final String _storageKey;
  final PrivateLibrary? _secureLibrary;
  bool get isSecure => _secureLibrary != null;
  bool get hasConflict => _secureLibrary?.hasConflict == true;
  bool get isAccessible => _secureLibrary?.isAccessible ?? true;

  // Session ID is encoded in the storage key: 'lore_log_<sessionId>'
  String get sessionId {
    const prefix = 'lore_log_';
    if (_storageKey.startsWith(prefix)) return _storageKey.substring(prefix.length);
    return _storageKey;
  }

  static final Map<String, SessionLog> _cache = {};

  factory SessionLog.forSession(String sessionId) {
    final key = sessionId.isEmpty ? 'default' : sessionId;
    return _cache.putIfAbsent(key, () => SessionLog._('lore_log_$key'));
  }

  final List<LogEntry> _entries = [];
  bool _loaded = false;
  Future<void>? _loading;

  List<LogEntry> get all => List.unmodifiable(_entries);

  Future<void> load() {
    if (_loaded) return Future.value();
    return _loading ??= _doLoad();
  }

  Future<void> _doLoad() async {
    if (_secureLibrary != null) {
      try {
        final entries = await _secureLibrary.load();
        _entries
          ..clear()
          ..addAll(entries.map(LogEntry.fromJson))
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        _loaded = true;
        notifyListeners();
        return;
      } finally {
        _loading = null;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey);
    if (raw != null) {
      try {
        final list = jsonDecode(raw) as List<dynamic>;
        _entries
          ..clear()
          ..addAll(
            list.map(
              (e) => LogEntry.fromJson(Map<String, dynamic>.from(e as Map)),
            ),
          );
      } catch (_) {}
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> _save() async {
    if (_secureLibrary != null) {
      notifyListeners();
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _storageKey,
      jsonEncode(_entries.map((e) => e.toJson()).toList()),
    );
    notifyListeners();
  }

  Future<void> _add(LogEntry e) async {
  await load();
  _entries.insert(0, e);
  await _save();
  await pushToCloud(e);
}

  Future<void> addRule(String title, String body) =>
      _add(_make(type: LogEntryType.rule, title: title, body: body));

  Future<void> addCharacter(String name, String desc, CharacterRole role) =>
      _add(
        _make(
          type: LogEntryType.character,
          title: name,
          body: desc,
          role: role,
        ),
      );

  Future<void> addLocation(String name, String desc) =>
      _add(_make(type: LogEntryType.location, title: name, body: desc));

  Future<void> addNote(String title, String body) =>
      _add(_make(type: LogEntryType.note, title: title, body: body));

  Future<void> addEvent({
    required String title,
    required String body,
    String? source,
    Map<String, dynamic>? meta,
  }) => _add(
    _make(
      type: LogEntryType.event,
      title: title,
      body: body,
      source: source,
      meta: meta,
    ),
  );

  Future<void> addCharacterEntry(CharacterEntry c) async {
    await load();
    if (_entries.any((e) => e.characterData?.id == c.id)) return;
    final entry = LogEntry(
      id: '${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(9999)}',
      type: LogEntryType.character,
      title: c.name,
      body: c.personality.isNotEmpty ? c.personality : c.backstory,
      createdAt: DateTime.now(),
      role: c.type == CharacterType.playerCharacter ? CharacterRole.main : CharacterRole.side,
      characterData: c,
    );
    _entries.insert(0, entry);
    await _save();
    await pushToCloud(entry);
  }

  Future<void> addWorldEntry(WorldEntry w) async {
    await load();
    final existing = _entries.indexWhere((e) => e.worldData?.id == w.id);
    if (existing != -1) {
      // World edited in Sandbox + re-imported: refresh the stored copy
      // instead of keeping the stale one.
      final old = _entries[existing];
      _entries[existing] = LogEntry(
        id: old.id,
        type: old.type,
        title: w.name,
        body: w.overview,
        createdAt: old.createdAt,
        worldData: w,
      );
      await _save();
      notifyListeners();
      await pushToCloud(_entries[existing]);
      return;
    }

    final entry = LogEntry(
      id: '${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(9999)}',
      type: LogEntryType.location,
      title: w.name,
      body: w.overview,
      createdAt: DateTime.now(),
      worldData: w,
    );
    _entries.insert(0, entry);
    await _save();
    await pushToCloud(entry);
  }

    Future<void> setCustomTag(LogEntry e, String? tag) async {
    await load();
    final i = _entries.indexWhere((x) => x.id == e.id);
    if (i == -1) return;
    final old = _entries[i];
    _entries[i] = LogEntry(
      id: old.id,
      type: old.type,
      title: old.title,
      body: old.body,
      createdAt: old.createdAt,
      role: old.role,
      customTag: (tag ?? '').trim().isEmpty ? null : tag!.trim(),
      source: old.source,
      meta: old.meta,
      characterData: old.characterData,
      worldData: old.worldData,
    );
    await _save();
    await pushToCloud(_entries[i]);
  }

  Future<void> remove(String id) async {
  _entries.removeWhere((e) => e.id == id);
  await _save();
  await deleteFromCloud(id);
}

  Future<void> addRestoredEntry(LogEntry entry) async {
    if (_entries.any((e) => e.id == entry.id)) return;
    _entries.add(entry);
    _entries.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    await _save();
    notifyListeners();
  }

  // Pull shared log from Firestore into THIS log only.
  // Never touches _importedCharacters, Sandbox, or bottom write-as.
  Future<void> syncFromCloud() async {
    if (_secureLibrary != null) {
      _loaded = false;
      await load();
      return;
    }
    try {
      final cloud = await FirestoreService().logEntries(sessionId).first;
      await load();
      for (final json in cloud) {
        final id = json['id'] as String?;
        if (id == null) continue;
        if (_entries.any((e) => e.id == id)) continue;
        try { await addRestoredEntry(LogEntry.fromJson(json)); } catch (_) {}
      }
    } catch (e) {
      print('Failed to merge shared log: $e');
    }
  }

  Future<void> pushToCloud(LogEntry e) async {
    if (_secureLibrary != null) {
      await _secureLibrary.save(e.toJson());
      return;
    }
    try { await FirestoreService().upsertLogEntry(sessionId: sessionId, entryJson: e.toJson()); } catch (err) { print('push log failed: $err'); }
  }

  Future<void> deleteFromCloud(String id) async {
    if (_secureLibrary != null) {
      await _secureLibrary.delete(id);
      return;
    }
    try { await FirestoreService().deleteLogEntry(sessionId: sessionId, entryId: id); } catch (err) { print('delete log cloud failed: $err'); }
  }

  StreamSubscription? _liveSub;

Future<void> startLiveSync() async {
  if (_secureLibrary != null) return;
  if (_liveSub != null) return;
  await load();
  _liveSub = FirestoreService().logEntries(sessionId).listen((cloud) async {
    // ... your code as-is ...
  });
}

Future<void> keepConflictAsCopy() async {
  if (_secureLibrary == null) throw StateError('The log is not secure.');
  await _secureLibrary.keepConflictAsCopy();
  _loaded = false;
  await load();
}

  Future<void> update(LogEntry e) async {
    final i = _entries.indexWhere((x) => x.id == e.id);
    if (i != -1) {
      _entries[i] = e;
      await _save();
      await pushToCloud(e);
    }
  }

  LogEntry _make({
    required LogEntryType type,
    required String title,
    required String body,
    CharacterRole? role,
    String? source,
    Map<String, dynamic>? meta,
  }) => LogEntry(
    id: '${DateTime.now().microsecondsSinceEpoch}_${Random().nextInt(9999)}',
    type: type,
    title: title,
    body: body,
    createdAt: DateTime.now(),
    role: role,
    source: source,
    meta: meta,
  );
}

// ─────────────────────────────────────────
// PUBLIC ENTRY POINTS
// ─────────────────────────────────────────
class SessionLogSheet {
  static Future<void> show(BuildContext context, String sessionId, {SessionLog? secureLog}) async {
    final log = secureLog ?? SessionLog.forSession(sessionId);
    await log.load();
    await log.syncFromCloud();
    await log.startLiveSync();
    if (!context.mounted) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: SessionLogView(log: log),
      ),
    );
  }

  static Future<void> promptFromSelection({
    required BuildContext context,
    required String sessionId,
    required String selectedText,
    SessionLog? secureLog,
  }) async {
    final log = secureLog ?? SessionLog.forSession(sessionId);
    await log.load();
    await log.syncFromCloud();
    if (!context.mounted) return;
    final error = await showDialog<Object>(
      context: context,
      builder: (_) =>
          _AddFromSelectionDialog(log: log, selectedText: selectedText),
    );
    if (error != null) throw StateError('Log sync failed: $error');
  }
}

// ─────────────────────────────────────────
// SHEET
// ─────────────────────────────────────────
class SessionLogView extends StatefulWidget {
  final SessionLog log;
  final bool isSidebar;
  const SessionLogView({super.key, required this.log, this.isSidebar = false});
  @override
  State<SessionLogView> createState() => _SessionLogViewState();
}

class _SessionLogViewState extends State<SessionLogView> {
  int _tab = 0;
  final _searchCtrl = TextEditingController();
  String _query = '';
  String? _expandedId;
  String? _syncError;
  StreamSubscription<User?>? _authChanges;

  Future<void> _sync(Future<void> Function() action) async {
    try {
      await action();
      if (mounted) setState(() => _syncError = null);
    } catch (error) {
      if (mounted) setState(() => _syncError = 'Log sync failed: $error');
    }
  }

  static const _tabLabels = ['RULES', 'CAST', 'PLACES', 'LOG', 'NOTES'];

  @override
  void initState() {
    super.initState();
    widget.log.addListener(_onLogChanged);
    if (widget.log.isSecure) {
      _authChanges = FirebaseAuth.instance.authStateChanges().listen(
        (_) { if (mounted) setState(() {}); },
        onError: (Object error) {
          if (mounted) setState(() => _syncError = 'Could not monitor account: $error');
        },
      );
    }
    _searchCtrl.addListener(() {
      setState(() => _query = _searchCtrl.text.trim().toLowerCase());
    });
  }

  @override
  void dispose() {
    widget.log.removeListener(_onLogChanged);
    _authChanges?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onLogChanged() {
    if (mounted) setState(() {});
  }

  List<LogEntry> get _filtered {
    return widget.log.all.where((e) {
      switch (_tab) {
        case 0:
          if (e.type != LogEntryType.rule) return false;
          break;
        case 1:
          if (e.type != LogEntryType.character) return false;
          break;
        case 2:
          if (e.type != LogEntryType.location) return false;
          break;
        case 3:
          if (e.type != LogEntryType.event) return false;
          break;
        case 4:
          if (e.type != LogEntryType.note) return false;
          break;
      }
      if (_query.isEmpty) return true;
      final hay = '${e.title} ${e.body} ${e.source ?? ''} ${e.customTag ?? ''}'.toLowerCase();
      return hay.contains(_query);
    }).toList();
  }

  Future<void> _addNew() async {
    final defaultType = (_tab == 3 || _tab == 4)
        ? LogEntryType.note
        : _tabToType(_tab);
    final result = await showDialog<_AddResult>(
      context: context,
      builder: (_) => _AddEntryDialog(type: defaultType),
    );
    if (result == null) return;
    await _sync(() => _commit(result));
  }

  LogEntryType _tabToType(int tab) {
    switch (tab) {
      case 0:
        return LogEntryType.rule;
      case 1:
        return LogEntryType.character;
      case 2:
        return LogEntryType.location;
      default:
        return LogEntryType.note;
    }
  }

  Future<void> _commit(_AddResult r) async {
    switch (r.type) {
      case LogEntryType.rule:
        await widget.log.addRule(r.title, r.body);
        break;
      case LogEntryType.character:
        await widget.log.addCharacter(
          r.title,
          r.body,
          r.role ?? CharacterRole.side,
        );
        break;
      case LogEntryType.location:
        await widget.log.addLocation(r.title, r.body);
        break;
      case LogEntryType.event:
      case LogEntryType.note:
        await widget.log.addNote(r.title, r.body);
        break;
    }
  }

  Future<void> _editEntry(LogEntry e) async {
    final result = await showDialog<_AddResult>(
      context: context,
      builder: (_) => _AddEntryDialog(
        type: e.type,
        initialTitle: e.title,
        initialBody: e.body,
        initialRole: e.role,
        isEditing: true,
      ),
    );
    if (result == null) return;
    await _sync(() => widget.log.update(
      LogEntry(
        id: e.id,
        type: result.type,
        title: result.title,
        body: result.body,
        createdAt: e.createdAt,
        role: result.role,
        customTag: e.customTag,
        source: e.source,
        meta: e.meta,
        characterData: e.characterData,
        worldData: e.worldData,
      ),
    ));
  }

  Future<void> _deleteEntry(LogEntry e) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: cInk,
        shape: const RoundedRectangleBorder(),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'DELETE ENTRY',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9,
                  color: cEmber,
                  letterSpacing: 4,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                e.title.isEmpty ? '(untitled)' : e.title,
                style: const TextStyle(
                  fontSize: 14,
                  color: cMist,
                  fontStyle: FontStyle.italic,
                ),
              ),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: GestureDetector(
                      onTap: () => Navigator.pop(ctx, false),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        decoration: BoxDecoration(
                          border: Border.all(color: cAsh),
                        ),
                        child: const Center(
                          child: Text(
                            'Cancel',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 9,
                              color: cSmoke,
                              letterSpacing: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GestureDetector(
                      onTap: () => Navigator.pop(ctx, true),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        color: cEmber.withValues(alpha: 0.8),
                        child: const Center(
                          child: Text(
                            'Delete',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 9,
                              color: cParchment,
                              letterSpacing: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (confirm == true) {
      await _sync(() => widget.log.remove(e.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.log.isAccessible) {
      return const Center(child: Text('Account locked. Close this log.'));
    }
    final mq = MediaQuery.of(context);
    return Container(
      constraints: widget.isSidebar
          ? const BoxConstraints()
          : BoxConstraints(maxHeight: mq.size.height * 0.85),
      decoration: BoxDecoration(
        color: cInk,
        borderRadius: widget.isSidebar
            ? BorderRadius.zero
            : const BorderRadius.vertical(top: Radius.circular(14)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!widget.isSidebar)
            Container(
              margin: const EdgeInsets.only(top: 10, bottom: 4),
              width: 32,
              height: 3,
              decoration: BoxDecoration(
                color: cAsh,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
            child: Row(
              children: [
                const Text(
                  'SESSION LOG',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: cGold,
                    letterSpacing: 4,
                  ),
                ),
                const Spacer(),
                if (widget.log.isSecure)
                  IconButton(
                    tooltip: 'Refresh shared log',
                    onPressed: () => _sync(widget.log.syncFromCloud),
                    icon: const Icon(Icons.refresh, color: cSmoke, size: 18),
                  ),
                if (!widget.isSidebar)
                  GestureDetector(
                    onTap: () => Navigator.pop(context),
                    child: const Icon(Icons.close, size: 18, color: cSmoke),
                  ),
              ],
            ),
          ),
          if (_syncError != null)
            Column(children: [
              Text(_syncError!, style: const TextStyle(color: cEmber)),
              TextButton(
                onPressed: () => _sync(widget.log.hasConflict
                    ? widget.log.keepConflictAsCopy
                    : widget.log.syncFromCloud),
                child: Text(widget.log.hasConflict ? 'Keep both versions' : 'Retry'),
              ),
            ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
            child: TextField(
              controller: _searchCtrl,
              style: const TextStyle(fontSize: 13, color: cParchment),
              decoration: InputDecoration(
                hintText: 'Search entries...',
                hintStyle: const TextStyle(
                  fontSize: 13,
                  color: cSmoke,
                  fontStyle: FontStyle.italic,
                ),
                prefixIcon: const Icon(Icons.search, size: 16, color: cSmoke),
                suffixIcon: _query.isNotEmpty
                    ? GestureDetector(
                        onTap: () => _searchCtrl.clear(),
                        child: const Icon(Icons.close, size: 14, color: cSmoke),
                      )
                    : null,
                filled: true,
                fillColor: cVoid,
                contentPadding: const EdgeInsets.symmetric(
                  vertical: 4,
                  horizontal: 8,
                ),
                enabledBorder: const OutlineInputBorder(
                  borderSide: BorderSide(color: cAsh),
                  borderRadius: BorderRadius.zero,
                ),
                focusedBorder: const OutlineInputBorder(
                  borderSide: BorderSide(color: cSmoke),
                  borderRadius: BorderRadius.zero,
                ),
              ),
              cursorColor: cGold,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
            child: Row(
              children: List.generate(_tabLabels.length, (i) {
                final active = _tab == i;
                return Expanded(
                  child: GestureDetector(
                    onTap: () => setState(() {
                      _tab = i;
                      _expandedId = null;
                    }),
                    child: Container(
                      margin: EdgeInsets.only(
                        right: i < _tabLabels.length - 1 ? 6 : 0,
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: active
                            ? cGold.withValues(alpha: 0.1)
                            : Colors.transparent,
                        border: Border.all(color: active ? cGold : cAsh),
                      ),
                      child: Center(
                        child: Text(
                          _tabLabels[i],
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 9,
                            letterSpacing: 1,
                            color: active ? cGold : cSmoke,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
          const Divider(color: cAsh, height: 1),
          Expanded(
            child: _filtered.isEmpty
                ? _buildEmpty()
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
                    itemCount: _filtered.length,
                    itemBuilder: (_, i) => _buildEntryCard(_filtered[i]),
                  ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
            decoration: const BoxDecoration(
              border: Border(top: BorderSide(color: cAsh)),
            ),
            child: GestureDetector(
              onTap: _addNew,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 14),
                color: cParchment,
                child: const Center(
                  child: Text(
                    '+ ADD NEW ENTRY',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10,
                      color: cVoid,
                      letterSpacing: 2,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

    Future<void> _showTagPicker(LogEntry e) async {
    const presets = [
      'Main', 'Side', 'NPC',
      'Merchant', 'Villain', 'Ally', 'Family',
      'Royalty', 'Mentor', 'Rival', 'Deceased',
    ];
    final ctrl = TextEditingController(text: e.customTag ?? '');
    final picked = await showModalBottomSheet<String?>(
      context: context,
      backgroundColor: cInk,
      shape: const RoundedRectangleBorder(),
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(
          left: 20, right: 20, top: 20,
          bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'TAG — ${e.title.toUpperCase()}',
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: cGold,
                letterSpacing: 2,
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8, runSpacing: 8,
              children: presets.map((p) {
                final active =
                    (e.customTag ?? '').toLowerCase() == p.toLowerCase();
                return GestureDetector(
                  onTap: () => Navigator.pop(ctx, p),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: active
                          ? cGold.withValues(alpha: 0.2)
                          : Colors.transparent,
                      border: Border.all(
                          color: active ? cGold : cAsh),
                    ),
                    child: Text(p,
                        style: TextStyle(
                            fontSize: 12,
                            color: active ? cGold : cMist)),
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: ctrl,
              cursorColor: cGold,
              style: const TextStyle(color: cParchment),
              decoration: const InputDecoration(
                hintText: 'Or write your own tag… e.g. Tavern Keeper',
                hintStyle: TextStyle(color: cSmoke),
                enabledBorder: UnderlineInputBorder(
                    borderSide: BorderSide(color: cAsh)),
                focusedBorder: UnderlineInputBorder(
                    borderSide: BorderSide(color: cGold)),
              ),
              onSubmitted: (v) => Navigator.pop(ctx, v),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, ''),
                  child: const Text(
                    'CLEAR TAG',
                    style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10, color: cEmber),
                  ),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () => Navigator.pop(ctx, ctrl.text),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 12),
                    color: cParchment,
                    child: const Text('SAVE TAG',
                        style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10, color: cVoid)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (picked == null) return;
    await _sync(() => widget.log.setCustomTag(e, picked.isEmpty ? null : picked));
  }

  Widget _buildEmpty() {
    final label = _query.isEmpty
        ? 'Nothing in this section yet.'
        : 'No matches for "$_query".';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 13,
            color: cSmoke,
            fontStyle: FontStyle.italic,
          ),
        ),
      ),
    );
  }


  // Long-press menu for ANY log entry: Tag (characters only) + Delete.
  // Delete reuses the existing _deleteEntry — same confirm, same remove().
  Future<void> _showEntryActions(LogEntry e) async {
    final isCharacter = e.type == LogEntryType.character;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isCharacter)
              ListTile(
                leading: const Icon(Icons.label_outline),
                title: const Text('Edit tag'),
                onTap: () => Navigator.pop(ctx, 'tag'),
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.red),
              title: const Text('Delete', style: TextStyle(color: Colors.red)),
              subtitle: Text(
                isCharacter
                    ? 'Removes from CAST. Does not delete your Sandbox character.'
                    : e.worldData != null
                        ? 'Removes world from this session. Does not delete your Sandbox world.'
                        : 'Removes from this session log.',
              ),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('Cancel'),
              onTap: () => Navigator.pop(ctx, 'cancel'),
            ),
          ],
        ),
      ),
    );
    if (action == 'tag') {
      await _showTagPicker(e);
    } else if (action == 'delete') {
      await _deleteEntry(e);
    }
  }

  Widget _buildEntryCard(LogEntry e) {
    final expanded = _expandedId == e.id;
    final (label, color) = _labelAndColor(e);
    final isDesktop = MediaQuery.of(context).size.width > 900;
    final hoverPreview = e.body.isEmpty ? '' : (e.body.length > 300 ? '${e.body.substring(0, 300)}...' : e.body);
    final card = GestureDetector(
      onTap: () => setState(() => _expandedId = expanded ? null : e.id),
      onLongPress: () => _showEntryActions(e),
      child: Container(
        margin: EdgeInsets.only(bottom: isDesktop ? 6 : 10),
        decoration: BoxDecoration(
          color: cVoid,
          border: Border(
            left: BorderSide(color: color, width: 2),
            top: const BorderSide(color: cAsh),
            right: const BorderSide(color: cAsh),
            bottom: const BorderSide(color: cAsh),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(12, isDesktop ? 7 : 10, 12, isDesktop ? 6 : 8),
              child: Row(
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 8,
                      color: color,
                      letterSpacing: 2,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _humanTime(e.createdAt),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 8,
                      color: cSmoke,
                      letterSpacing: 1,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
              child: Text(
                e.title.isEmpty ? '(untitled)' : e.title,
                style: TextStyle(
                  fontSize: isDesktop ? 14 : 15,
                  fontWeight: FontWeight.w300,
                  fontStyle: FontStyle.italic,
                  color: cParchment,
                ),
              ),
            ),
            if (e.body.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                child: Text(
                  expanded ? e.body : _preview(e.body),
                  style: const TextStyle(
                    fontSize: 13,
                    color: cMist,
                    height: 1.6,
                  ),
                ),
              ),

            // ── RICH DATA PREVIEW ──
            if (expanded && e.characterData != null) ...[
              _buildRichCharacter(e.characterData!),
            ] else if (expanded && e.worldData != null) ...[
              _buildRichWorld(e.worldData!),
            ],

            if (expanded) ...[
              Container(height: 1, color: cAsh),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  children: [
                    GestureDetector(
                      onTap: () => _editEntry(e),
                      child: const Padding(
                        padding: EdgeInsets.all(8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.edit_outlined, size: 12, color: cSmoke),
                            SizedBox(width: 6),
                            Text(
                              'Edit',
                              style: TextStyle(
                                fontSize: 11,
                                color: cSmoke,
                                letterSpacing: 1,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const Spacer(),
                    GestureDetector(
                      onTap: () => _deleteEntry(e),
                      child: const Padding(
                        padding: EdgeInsets.all(8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.delete_outline, size: 12, color: cEmber),
                            SizedBox(width: 6),
                            Text(
                              'Delete',
                              style: TextStyle(
                                fontSize: 11,
                                color: cEmber,
                                letterSpacing: 1,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
    if (!isDesktop || hoverPreview.isEmpty) return card;
    return Tooltip(
      message: hoverPreview,
      waitDuration: const Duration(milliseconds: 400),
      child: card,
    );
  }

  Widget _buildRichCharacter(CharacterEntry c) {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cInk,
        border: Border.all(color: cAsh),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (c.pronouns.isNotEmpty || c.age.isNotEmpty) ...[
            Text(
              [
                if (c.pronouns.isNotEmpty) c.pronouns,
                if (c.age.isNotEmpty) c.age,
              ].join(' · '),
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: cSmoke,
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (c.appearance.isNotEmpty) ...[
            const Text(
              'APPEARANCE',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 8,
                color: cGold,
                letterSpacing: 2,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              c.appearance,
              style: const TextStyle(fontSize: 13, color: cMist, height: 1.5),
            ),
            const SizedBox(height: 8),
          ],
          if (c.backstory.isNotEmpty) ...[
            const Text(
              'BACKSTORY',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 8,
                color: cGold,
                letterSpacing: 2,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              c.backstory,
              style: const TextStyle(fontSize: 13, color: cMist, height: 1.5),
            ),
          ],
        ],
      ),
    );
  }

    Widget _buildRichWorld(WorldEntry w) {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cInk,
        border: Border.all(color: cAsh),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (w.genre.isNotEmpty) ...[
            Text(
              w.genre,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: cGold,
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (w.tone.isNotEmpty) _richSection('TONE', w.tone),
          if (w.history.isNotEmpty) _richSection('HISTORY', w.history),
          if (w.rules.isNotEmpty) _richSection('RULES', w.rules),
          if (w.notes.isNotEmpty) _richSection('NOTES', w.notes),
          if (w.factions.isNotEmpty)
            _richSection(
              'FACTIONS',
              w.factions
                  .map((f) => f.description.isEmpty
                      ? '• ${f.name}'
                      : '• ${f.name} — ${f.description}')
                  .join('\n'),
            ),
          if (w.locations.isNotEmpty)
            _richSection(
              'PLACES',
              w.locations
                  .map((l) => l.description.isEmpty
                      ? '• ${l.name}'
                      : '• ${l.name} — ${l.description}')
                  .join('\n'),
            ),
        ],
      ),
    );
  }

  Widget _richSection(String label, String body) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 8,
              color: cGold,
              letterSpacing: 2,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            body,
            style: const TextStyle(fontSize: 13, color: cMist, height: 1.5),
          ),
        ],
      ),
    );
  }
  String _preview(String s) {
    if (s.length <= 120) return s;
    return '${s.substring(0, 120)}…';
  }

  (String, Color) _labelAndColor(LogEntry e) {
    switch (e.type) {
      case LogEntryType.rule:
        return ('RULE', cGold);
      case LogEntryType.character:
        if ((e.customTag ?? '').trim().isNotEmpty) {
          return (e.customTag!.trim().toUpperCase(), cGold);
        }
        switch (e.role ?? CharacterRole.side) {
          case CharacterRole.main:
            return ('MAIN CHARACTER', cEmber);
          case CharacterRole.side:
            return ('SIDE CHARACTER', cIce);
          case CharacterRole.npc:
            return ('NPC', cSmoke);
        }
      case LogEntryType.location:
        return ('LOCATION', cVine);
      case LogEntryType.event:
        final s = (e.source ?? '').toLowerCase();
        if (s == 'dice') return ('DICE ROLL', cMagic);
        if (s == 'mood') return ('MOOD', cIce);
        if (s == 'location') return ('LOCATION CHANGE', cVine);
        if (s == 'character') return ('CHARACTER SWITCH', cEmber);
        return ('EVENT', cMist);
      case LogEntryType.note:
        return ('NOTE', cMist);
    }
  }

  String _humanTime(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inSeconds < 60) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes}m ago';
    if (d.inHours < 24) return '${d.inHours}h ago';
    if (d.inDays < 7) return '${d.inDays}d ago';
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')}';
  }
}

// ─────────────────────────────────────────
// ADD / EDIT DIALOG
// ─────────────────────────────────────────
class _AddResult {
  final LogEntryType type;
  final String title;
  final String body;
  final CharacterRole? role;
  _AddResult({
    required this.type,
    required this.title,
    required this.body,
    this.role,
  });
}

class _AddEntryDialog extends StatefulWidget {
  final LogEntryType type;
  final String? initialTitle;
  final String? initialBody;
  final CharacterRole? initialRole;
  final bool isEditing;

  const _AddEntryDialog({
    required this.type,
    this.initialTitle,
    this.initialBody,
    this.initialRole,
    this.isEditing = false,
  });

  @override
  State<_AddEntryDialog> createState() => _AddEntryDialogState();
}

class _AddEntryDialogState extends State<_AddEntryDialog> {
  late LogEntryType _type;
  late TextEditingController _titleCtrl;
  late TextEditingController _bodyCtrl;
  CharacterRole _role = CharacterRole.side;

  @override
  void initState() {
    super.initState();
    _type = widget.type;
    _titleCtrl = TextEditingController(text: widget.initialTitle ?? '');
    _bodyCtrl = TextEditingController(text: widget.initialBody ?? '');
    _role = widget.initialRole ?? CharacterRole.side;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  String _titleHint() {
    switch (_type) {
      case LogEntryType.rule:
        return 'Rule name...';
      case LogEntryType.character:
        return 'Character name...';
      case LogEntryType.location:
        return 'Place name...';
      case LogEntryType.event:
      case LogEntryType.note:
        return 'Title...';
    }
  }

  void _save() {
    final title = _titleCtrl.text.trim();
    final body = _bodyCtrl.text.trim();
    if (title.isEmpty && body.isEmpty) return;
    Navigator.pop(
      context,
      _AddResult(
        type: _type,
        title: title.isEmpty ? _autoTitle(body) : title,
        body: body,
        role: _type == LogEntryType.character ? _role : null,
      ),
    );
  }

  String _autoTitle(String body) {
    final first = body.split(RegExp(r'[\n\.!?]')).first.trim();
    if (first.length <= 40) return first;
    return '${first.substring(0, 40)}…';
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: cInk,
      shape: const RoundedRectangleBorder(),
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.isEditing ? 'EDIT ENTRY' : 'NEW ENTRY',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9,
                  color: cGold,
                  letterSpacing: 4,
                ),
              ),
              const SizedBox(height: 16),
              if (!widget.isEditing) ...[
                const Text(
                  'TYPE',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9,
                    color: cSmoke,
                    letterSpacing: 2,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _typeChip('Rule', LogEntryType.rule),
                    _typeChip('Character', LogEntryType.character),
                    _typeChip('Location', LogEntryType.location),
                    _typeChip('Note', LogEntryType.note),
                  ],
                ),
                const SizedBox(height: 16),
              ],
              if (_type == LogEntryType.character) ...[
                const Text(
                  'ROLE',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9,
                    color: cSmoke,
                    letterSpacing: 2,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _roleChip('Main', CharacterRole.main),
                    _roleChip('Side', CharacterRole.side),
                    _roleChip('NPC', CharacterRole.npc),
                  ],
                ),
                const SizedBox(height: 16),
              ],
              TextField(
                controller: _titleCtrl,
                autofocus: true,
                style: const TextStyle(fontSize: 14, color: cParchment),
                decoration: InputDecoration(
                  hintText: _titleHint(),
                  hintStyle: const TextStyle(
                    fontSize: 13,
                    color: cSmoke,
                    fontStyle: FontStyle.italic,
                  ),
                  filled: true,
                  fillColor: cVoid,
                  enabledBorder: const OutlineInputBorder(
                    borderSide: BorderSide(color: cAsh),
                    borderRadius: BorderRadius.zero,
                  ),
                  focusedBorder: const OutlineInputBorder(
                    borderSide: BorderSide(color: cGold),
                    borderRadius: BorderRadius.zero,
                  ),
                ),
                cursorColor: cGold,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _bodyCtrl,
                maxLines: 6,
                minLines: 3,
                style: const TextStyle(fontSize: 13, color: cMist, height: 1.6),
                decoration: const InputDecoration(
                  hintText: 'Description or details...',
                  hintStyle: TextStyle(
                    fontSize: 13,
                    color: cSmoke,
                    fontStyle: FontStyle.italic,
                  ),
                  filled: true,
                  fillColor: cVoid,
                  enabledBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: cAsh),
                    borderRadius: BorderRadius.zero,
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: cGold),
                    borderRadius: BorderRadius.zero,
                  ),
                ),
                cursorColor: cGold,
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: GestureDetector(
                      onTap: () => Navigator.pop(context),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        decoration: BoxDecoration(
                          border: Border.all(color: cAsh),
                        ),
                        child: const Center(
                          child: Text(
                            'Cancel',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10,
                              color: cSmoke,
                              letterSpacing: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GestureDetector(
                      onTap: _save,
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        color: cParchment,
                        child: const Center(
                          child: Text(
                            'Save',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10,
                              color: cVoid,
                              letterSpacing: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _typeChip(String label, LogEntryType t) {
    final active = _type == t;
    return GestureDetector(
      onTap: () => setState(() => _type = t),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          border: Border.all(color: active ? cGold : cAsh),
          color: active ? cGold.withValues(alpha: 0.1) : Colors.transparent,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 10,
            letterSpacing: 1,
            color: active ? cGold : cSmoke,
          ),
        ),
      ),
    );
  }

  Widget _roleChip(String label, CharacterRole r) {
    final active = _role == r;
    return GestureDetector(
      onTap: () => setState(() => _role = r),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          border: Border.all(color: active ? cGold : cAsh),
          color: active ? cGold.withValues(alpha: 0.1) : Colors.transparent,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 10,
            letterSpacing: 1,
            color: active ? cGold : cSmoke,
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────
// ADD FROM HIGHLIGHTED TEXT
// ─────────────────────────────────────────
class _AddFromSelectionDialog extends StatefulWidget {
  final SessionLog log;
  final String selectedText;
  const _AddFromSelectionDialog({
    required this.log,
    required this.selectedText,
  });
  @override
  State<_AddFromSelectionDialog> createState() =>
      _AddFromSelectionDialogState();
}

class _AddFromSelectionDialogState extends State<_AddFromSelectionDialog> {
  LogEntryType _type = LogEntryType.character;
  CharacterRole _role = CharacterRole.side;
  late TextEditingController _titleCtrl;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: _autoTitle(widget.selectedText));
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    super.dispose();
  }

  String _autoTitle(String body) {
    final first = body.split(RegExp(r'[\n\.!?]')).first.trim();
    if (first.length <= 40) return first;
    return '${first.substring(0, 40)}…';
  }

  Future<void> _save() async {
    final title = _titleCtrl.text.trim();
    final body = widget.selectedText.trim();
    if (title.isEmpty) return;

    try {
      switch (_type) {
        case LogEntryType.rule:
          await widget.log.addRule(title, body);
          break;
        case LogEntryType.character:
          await widget.log.addCharacter(title, body, _role);
          break;
        case LogEntryType.location:
          await widget.log.addLocation(title, body);
          break;
        case LogEntryType.event:
        case LogEntryType.note:
          await widget.log.addNote(title, body);
          break;
      }
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) Navigator.pop(context, error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final preview = widget.selectedText.length > 200
        ? '${widget.selectedText.substring(0, 200)}…'
        : widget.selectedText;

    return Dialog(
      backgroundColor: cInk,
      shape: const RoundedRectangleBorder(),
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'ADD TO LOG',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9,
                  color: cGold,
                  letterSpacing: 4,
                ),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: const BoxDecoration(
                  border: Border(left: BorderSide(color: cSmoke, width: 2)),
                ),
                child: Text(
                  '"$preview"',
                  style: const TextStyle(
                    fontSize: 12,
                    color: cMist,
                    fontStyle: FontStyle.italic,
                    height: 1.6,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                'TYPE',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9,
                  color: cSmoke,
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _chip('Rule', LogEntryType.rule),
                  _chip('Character', LogEntryType.character),
                  _chip('Location', LogEntryType.location),
                  _chip('Note', LogEntryType.note),
                ],
              ),
              if (_type == LogEntryType.character) ...[
                const SizedBox(height: 16),
                const Text(
                  'ROLE',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9,
                    color: cSmoke,
                    letterSpacing: 2,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    _rchip('Main', CharacterRole.main),
                    _rchip('Side', CharacterRole.side),
                    _rchip('NPC', CharacterRole.npc),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              const Text(
                'TITLE',
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9,
                  color: cSmoke,
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _titleCtrl,
                style: const TextStyle(fontSize: 14, color: cParchment),
                decoration: const InputDecoration(
                  filled: true,
                  fillColor: cVoid,
                  enabledBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: cAsh),
                    borderRadius: BorderRadius.zero,
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: cGold),
                    borderRadius: BorderRadius.zero,
                  ),
                ),
                cursorColor: cGold,
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: GestureDetector(
                      onTap: () => Navigator.pop(context),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        decoration: BoxDecoration(
                          border: Border.all(color: cAsh),
                        ),
                        child: const Center(
                          child: Text(
                            'Cancel',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10,
                              color: cSmoke,
                              letterSpacing: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GestureDetector(
                      onTap: _save,
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        color: cParchment,
                        child: const Center(
                          child: Text(
                            'Save',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10,
                              color: cVoid,
                              letterSpacing: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(String label, LogEntryType t) {
    final active = _type == t;
    return GestureDetector(
      onTap: () => setState(() => _type = t),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          border: Border.all(color: active ? cGold : cAsh),
          color: active ? cGold.withValues(alpha: 0.1) : Colors.transparent,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 10,
            letterSpacing: 1,
            color: active ? cGold : cSmoke,
          ),
        ),
      ),
    );
  }

  Widget _rchip(String label, CharacterRole r) {
    final active = _role == r;
    return GestureDetector(
      onTap: () => setState(() => _role = r),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          border: Border.all(color: active ? cGold : cAsh),
          color: active ? cGold.withValues(alpha: 0.1) : Colors.transparent,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 10,
            letterSpacing: 1,
            color: active ? cGold : cSmoke,
          ),
        ),
      ),
    );
  }
}
