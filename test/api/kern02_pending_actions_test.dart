import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:emie/core/config/env.dart';
import 'package:emie/data/auth/auth_models.dart';
import 'package:emie/data/chat/chat_models.dart';
import 'package:emie/data/chat/chat_repository.dart';
import 'package:emie/data/chat/chat_session_models.dart';
import 'package:emie/data/chat/pending_action.dart';
import 'package:emie/features/chat/controller/chat_controller.dart';
import 'package:emie/state/session_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

// In-memory transport fixture: no network or provider calls.
class ActionRepo extends ChatRepository {
  final actions = <String, String>{};
  final sessions = <String, String>{};
  final history = <String, List<ChatMessage>>{};
  final posts = <Map<String, String>>[];
  Completer<Map<String, dynamic>>? statusGate;
  bool timeout = true;

  @override
  Future<ChatMessage> sendUserMessage({required String text, required String chatSessionId,
      String? actionId, String provider = 'openai', int maxTokens = 400, double temperature = .3}) async {
    posts.add({'action': actionId!, 'session': chatSessionId});
    actions[actionId] = 'uncertain';
    sessions[actionId] = chatSessionId;
    if (timeout) throw DioException(requestOptions: RequestOptions(), type: DioExceptionType.receiveTimeout);
    return ChatMessage(id: 'r-$actionId', role: 'assistant', text: 'Synthetic response', createdAt: DateTime(2026));
  }
  @override
  Future<Map<String, dynamic>> actionStatus(String id) async {
    if (statusGate != null) return statusGate!.future;
    return {'state': actions[id], 'session_id': sessions[id], 'error_code': 'budget'};
  }
  @override
  Future<List<Map<String, dynamic>>> sessionActions(String id) async => actions.entries
      .where((e) => sessions[e.key] == id)
      .map((e) => {'id': e.key, 'state': e.value}).toList();
  @override
  Future<List<ChatMessage>> getMessages(String id) async => history[id] ?? [];
  @override
  Future<List<ChatSession>> listSessions() async => [];
}

class DelayedPendingStore extends PendingActionStore {
  final gate = Completer<List<Map<String, String>>>();
  @override
  Future<List<Map<String, String>>> readAll(String? owner) => gate.future;
}

class FailingRemoveStore extends PendingActionStore {
  @override
  Future<void> remove(String? owner, String action, String session) async => throw StateError('storage failed');
}

class FailingPendingStore extends PendingActionStore {
  @override
  Future<void> save(String? owner, String action, String session) async => throw StateError('storage failed');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SessionStore.instance.clear();
    SessionStore.instance.updateUser(const UserProfile(id: 'owner-a', email: 'a@example.invalid'));
  });

  test('legacy identity survives migration, concurrent additions and exact removal', () async {
    const storage = FlutterSecureStorage();
    final legacyKey = 'emie_pending_action_v1_${Env.apiBaseUrl}_owner-a';
    await storage.write(key: legacyKey, value: jsonEncode({'action': 'old', 'session': 's-old'}));
    const store = PendingActionStore();
    expect(await store.readAll('owner-a'), [{'action': 'old', 'session': 's-old'}]);
    await Future.wait([store.save('owner-a', 'new-1', 's1'), store.save('owner-a', 'new-2', 's2')]);
    expect((await store.readAll('owner-a')).map((x) => x['action']).toSet(), {'old', 'new-1', 'new-2'});
    await store.remove('owner-a', 'old', 's-old');
    expect((await store.readAll('owner-a')).map((x) => x['action']).toSet(), {'new-1', 'new-2'});
    expect(await store.readAll('owner-b'), isEmpty);
  });

  test('explicit new chat keeps old ID, makes no POST, survives restart and uses a new ID', () async {
    final repo = ActionRepo();
    const store = PendingActionStore();
    final first = ChatController(repository: repo, pendingStore: store);
    await first.send('first synthetic message');
    final old = Map<String, String>.from(repo.posts.single);
    expect(first.hasPendingAction, isTrue);
    first.continueInNewChat();
    expect(repo.posts, hasLength(1));
    expect(first.hasPendingAction, isFalse);
    expect(first.chatSessionId, isNot(old['session']));
    expect(first.messages, isEmpty);
    await first.send('second synthetic message');
    expect(repo.posts, hasLength(2));
    final next = repo.posts.last;
    expect(next['action'], isNot(old['action']));
    expect(next['session'], isNot(old['session']));
    expect((await store.readAll('owner-a')).map((x) => x['action']).toSet(), {old['action'], next['action']});
    first.dispose();
    final resumed = ChatController(repository: repo, pendingStore: store);
    await resumed.loadSessions();
    expect((await store.readAll('owner-a')).map((x) => x['action']).toSet(), {old['action'], next['action']});
    await resumed.openChat(old['session']!);
    expect(resumed.hasPendingAction, isTrue);
    expect(resumed.chatSessionId, old['session']);
    resumed.dispose();
  });

  test('completed recovery reads original history once without generating a second response', () async {
    final repo = ActionRepo();
    final chat = ChatController(repository: repo, pendingStore: const PendingActionStore());
    await chat.send('synthetic');
    final old = repo.posts.single;
    repo.actions[old['action']!] = 'completed';
    repo.history[old['session']!] = [ChatMessage(id: 'answer', role: 'assistant', text: 'Stored result', createdAt: DateTime(2026))];
    await chat.checkPendingAction();
    await chat.checkPendingAction();
    expect(repo.posts, hasLength(1));
    expect(chat.messages.where((m) => m.text == 'Stored result'), hasLength(1));
    expect(chat.lastSendConfirmed, isTrue);
    chat.dispose();
  });
  test('storage failure never claims the action was sent or confirmed', () async {
    final repo = ActionRepo();
    final chat = ChatController(repository: repo, pendingStore: FailingPendingStore());
    await chat.send('synthetic');
    expect(repo.posts, isEmpty);
    expect(chat.lastSendConfirmed, isFalse);
    expect(chat.error, isNotNull);
    chat.dispose();
  });

  test('uncertain and failed status remain distinguishable', () async {
    final repo = ActionRepo();
    final chat = ChatController(repository: repo, pendingStore: const PendingActionStore());
    await chat.send('synthetic');
    final id = repo.posts.single['action']!;
    await chat.checkPendingAction();
    expect(chat.hasPendingAction, isTrue);
    expect(chat.lastSendConfirmed, isFalse);
    repo.actions[id] = 'failed';
    await chat.checkPendingAction();
    expect(chat.hasPendingAction, isFalse);
    expect(chat.error, isNotNull);
    expect(chat.messages.where((m) => m.role == 'assistant'), isEmpty);
    expect(repo.posts, hasLength(1));
    chat.dispose();
  });

  test('late initial restoration cannot override explicit conversation navigation', () async {
    final store = DelayedPendingStore();
    final chat = ChatController(repository: ActionRepo(), pendingStore: store);
    final loading = chat.loadSessions();
    await Future<void>.delayed(Duration.zero);
    final opening = chat.openChat('chosen-session');
    store.gate.complete([{'action': 'old', 'session': 'old-session'}]);
    await Future.wait([loading, opening]);
    expect(chat.chatSessionId, 'chosen-session');
    expect(chat.hasPendingAction, isFalse);
    expect(chat.pendingActions.single['action'], 'old');
    chat.dispose();
  });

  test('late completed status cannot clear a different newly saved action', () async {
    final repo = ActionRepo();
    const store = PendingActionStore();
    final oldChat = ChatController(repository: repo, pendingStore: store);
    await oldChat.send('first');
    final old = Map<String, String>.from(repo.posts.first);
    repo.statusGate = Completer<Map<String, dynamic>>();
    final check = oldChat.checkPendingAction();
    await Future<void>.delayed(Duration.zero);
    await store.save('owner-a', 'new-action', 'new-session');
    repo.statusGate!.complete({'state': 'completed', 'session_id': old['session']});
    await check;
    final left = await store.readAll('owner-a');
    expect(left.map((e) => e['action']), contains('new-action'));
    expect(left.map((e) => e['action']), isNot(contains(old['action'])));
    expect(repo.posts, hasLength(1));
    oldChat.dispose();
  });

  test('orphan actions remain selectable and read-only across restart', () async {
    const store = PendingActionStore();
    await store.save('owner-a', 'orphan-1', 'missing-session-1');
    await store.save('owner-a', 'orphan-2', 'missing-session-2');
    final repo = ActionRepo();
    repo.actions.addAll({'orphan-1': 'uncertain', 'orphan-2': 'in_progress'});
    repo.sessions.addAll({'orphan-1': 'missing-session-1', 'orphan-2': 'missing-session-2'});
    final chat = ChatController(repository: repo, pendingStore: store);
    await chat.loadSessions();
    expect(chat.pendingActions, hasLength(2));
    chat.selectPendingAction('orphan-2', 'missing-session-2');
    await chat.checkPendingAction();
    expect(chat.hasPendingAction, isTrue);
    expect(repo.posts, isEmpty);
    expect(await store.readAll('owner-a'), hasLength(2));
    chat.dispose();
  });

  test('a different API storage key and account cannot leak identities', () async {
    const storage = FlutterSecureStorage();
    await storage.write(key: 'emie_pending_action_v1_https://other.example_owner-a',
        value: jsonEncode({'action': 'foreign-api', 'session': 'foreign-session'}));
    const store = PendingActionStore();
    await store.save('owner-b', 'other-owner', 'other-session');
    expect(await store.readAll('owner-a'), isEmpty);
    await store.save('owner-a', 'here', 'session');
    expect((await store.readAll('owner-a')).single['action'], 'here');
    expect((await store.readAll('owner-b')).single['action'], 'other-owner');
  });

  test('404 and failed cleanup preserve identity without claiming completion', () async {
    final repo = ActionRepo();
    final store = FailingRemoveStore();
    final chat = ChatController(repository: repo, pendingStore: store);
    await chat.send('synthetic');
    final action = repo.posts.single;
    repo.statusGate = Completer<Map<String, dynamic>>();
    final check404 = chat.checkPendingAction();
    await Future<void>.delayed(Duration.zero);
    repo.statusGate!.completeError(DioException(requestOptions: RequestOptions(),
      response: Response(requestOptions: RequestOptions(), statusCode: 404)));
    await check404;
    expect(chat.hasPendingAction, isTrue);
    expect(chat.lastSendConfirmed, isFalse);
    repo.statusGate = null;
    repo.actions[action['action']!] = 'completed';
    await chat.checkPendingAction();
    expect(chat.hasPendingAction, isTrue);
    expect(chat.lastSendConfirmed, isFalse);
    expect((await store.readAll('owner-a')).single['action'], action['action']);
    expect(repo.posts, hasLength(1));
    chat.dispose();
  });

  test('concurrent checks and continue do not discard identity or send', () async {
    final repo = ActionRepo();
    final chat = ChatController(repository: repo, pendingStore: const PendingActionStore());
    await chat.send('synthetic');
    final old = repo.posts.single;
    repo.statusGate = Completer<Map<String, dynamic>>();
    final one = chat.checkPendingAction();
    await Future<void>.delayed(Duration.zero);
    final two = chat.checkPendingAction();
    chat.continueInNewChat();
    repo.statusGate!.complete({'state': 'uncertain', 'session_id': old['session']});
    await Future.wait([one, two]);
    expect(repo.posts, hasLength(1));
    expect((await const PendingActionStore().readAll('owner-a')).single['action'], old['action']);
    expect(chat.hasPendingAction, isTrue);
    chat.continueInNewChat();
    expect(chat.hasPendingAction, isFalse);
    expect(repo.posts, hasLength(1));
    chat.dispose();
  });

  test('late old completion cannot alter new controller or its pending action', () async {
    final repo = ActionRepo();
    const store = PendingActionStore();
    final oldChat = ChatController(repository: repo, pendingStore: store);
    await oldChat.send('first');
    final old = Map<String, String>.from(repo.posts.first);
    repo.statusGate = Completer<Map<String, dynamic>>();
    final checking = oldChat.checkPendingAction();
    await Future<void>.delayed(Duration.zero);
    final newChat = ChatController(repository: repo, pendingStore: store);
    await newChat.loadSessions();
    newChat.continueInNewChat();
    await newChat.send('second');
    final current = Map<String, String>.from(repo.posts.last);
    final currentSession = newChat.chatSessionId;
    repo.history[old['session']!] = [ChatMessage(id: 'old-result', role: 'assistant', text: 'Old result', createdAt: DateTime(2026))];
    repo.statusGate!.complete({'state': 'completed', 'session_id': old['session']});
    await checking;
    expect(newChat.chatSessionId, currentSession);
    expect(newChat.messages.where((m) => m.text == 'Old result'), isEmpty);
    expect(newChat.hasPendingAction, isTrue);
    expect((await store.readAll('owner-a')).map((e) => e['action']), contains(current['action']));
    expect(repo.posts, hasLength(2));
    oldChat.dispose();
    newChat.dispose();
  });

  test('late status after account change cannot alter the new account', () async {
    final repo = ActionRepo();
    const store = PendingActionStore();
    final oldChat = ChatController(repository: repo, pendingStore: store);
    await oldChat.send('first');
    final old = Map<String, String>.from(repo.posts.first);
    repo.statusGate = Completer<Map<String, dynamic>>();
    final checking = oldChat.checkPendingAction();
    await Future<void>.delayed(Duration.zero);
    SessionStore.instance.beginSession();
    SessionStore.instance.updateUser(const UserProfile(id: 'owner-b', email: 'b@example.invalid'));
    final newChat = ChatController(repository: repo, pendingStore: store);
    await newChat.loadSessions();
    final newSession = newChat.chatSessionId;
    repo.statusGate!.complete({'state': 'completed', 'session_id': old['session']});
    await checking;
    expect(newChat.chatSessionId, newSession);
    expect(newChat.messages, isEmpty);
    expect(await store.readAll('owner-b'), isEmpty);
    expect((await store.readAll('owner-a')).single['action'], old['action']);
    oldChat.dispose();
    newChat.dispose();
  });

}
