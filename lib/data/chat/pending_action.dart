import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../core/config/env.dart';

/// Only opaque IDs, never a prompt, response or credential. Scoped to account/API.
class PendingActionStore {
  const PendingActionStore();
  static const _storage = FlutterSecureStorage();
  static final Map<String, Future<void>> _tails = {};
  String _key(String owner) => 'emie_pending_action_v1_${Env.apiBaseUrl}_$owner';

  Future<T> _locked<T>(String? owner, Future<T> Function(String key) task) async {
    if (owner == null || owner.isEmpty) throw StateError('Missing pending action owner');
    final key = _key(owner);
    final previous = _tails[key] ?? Future<void>.value();
    final done = Completer<void>();
    _tails[key] = done.future;
    await previous;
    try {
      return await task(key);
    } finally {
      if (identical(_tails[key], done.future)) _tails.remove(key);
      done.complete();
    }
  }

  List<Map<String, String>> _decode(String? value) {
    if (value == null) return [];
    final data = jsonDecode(value);
    // Existing v1 object is read without deletion or a separate migration write.
    final raw = data is List ? data : [data];
    return raw.map((item) {
      if (item is! Map || item.length != 2 || item['action'] is! String ||
          item['session'] is! String || (item['action'] as String).isEmpty ||
          (item['session'] as String).isEmpty) {
        throw const FormatException('Invalid pending action');
      }
      return {'action': item['action'] as String, 'session': item['session'] as String};
    }).toList();
  }

  Future<List<Map<String, String>>> readAll(String? owner) =>
      _locked(owner, (key) async => _decode(await _storage.read(key: key)));

  // Kept for callers of the original single-entry API.
  Future<Map<String, String>?> read(String? owner) async {
    final entries = await readAll(owner);
    return entries.isEmpty ? null : entries.first;
  }

  Future<void> save(String? owner, String action, String session) => _locked(owner, (key) async {
    final entries = _decode(await _storage.read(key: key));
    if (!entries.any((e) => e['action'] == action && e['session'] == session)) {
      entries.add({'action': action, 'session': session});
      await _storage.write(key: key, value: jsonEncode(entries));
    }
  });

  Future<void> remove(String? owner, String action, String session) => _locked(owner, (key) async {
    final entries = _decode(await _storage.read(key: key));
    entries.removeWhere((e) => e['action'] == action && e['session'] == session);
    // A single atomic storage write avoids a delete/write gap.
    await _storage.write(key: key, value: jsonEncode(entries));
  });
}
