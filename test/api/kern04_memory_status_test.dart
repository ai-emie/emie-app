import 'dart:async';
import 'package:emie/data/auth/auth_models.dart';
import 'package:emie/data/chat/chat_models.dart';
import 'package:emie/data/chat/chat_repository.dart';
import 'package:emie/data/chat/chat_session_models.dart';
import 'package:emie/features/chat/controller/chat_controller.dart';
import 'package:emie/state/session_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

// All responses are synthetic and read from this in-memory fixture.
class StatusRepo extends ChatRepository {
  int posts = 0, reads = 0;
  String? action, session;
  Map<String, dynamic> status = {};
  String? initialMemoryStatus;
  Completer<Map<String, dynamic>>? gate;
  @override
  Future<ChatMessage> sendUserMessage({required String text, required String chatSessionId,
      String? actionId, String provider = 'openai', int maxTokens = 400, double temperature = .3}) async {
    posts++; action = actionId; session = chatSessionId;
    return ChatMessage(id: 'synthetic-reply', role: 'assistant', text: 'Synthetic answer',
        createdAt: DateTime(2026), memoryWriteStatus: initialMemoryStatus);
  }
  @override
  Future<Map<String, dynamic>> actionStatus(String id) async {
    reads++;
    if (gate != null) return gate!.future;
    return {'state': 'completed', 'session_id': session, ...status};
  }
  @override
  Future<List<Map<String, dynamic>>> sessionActions(String id) async =>
      id == session ? [{'id': action, 'state': 'completed'}] : [];
  @override
  Future<List<ChatMessage>> getMessages(String id) async => [];
  @override
  Future<List<ChatSession>> listSessions() async => [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SessionStore.instance.clear();
    SessionStore.instance.updateUser(const UserProfile(id: 'owner-a', email: 'a@example.invalid'));
  });

  test('main reply remains usable while memory and background are checked separately', () async {
    final repo = StatusRepo();
    final chat = ChatController(repository: repo);
    await chat.send('synthetic message');
    expect(chat.lastSendConfirmed, isTrue);
    expect(chat.messages.last.text, 'Synthetic answer');
    expect(chat.memoryWriteStatus, 'unknown');
    expect(chat.backgroundStatus, 'unknown');
    repo.status = {'result': {'memory_write_status': 'confirmed_items'},
      'background_status': {'state': 'started', 'reason': null}};
    await chat.checkActionDetails();
    expect(chat.memoryWriteStatus, 'confirmed_items');
    expect(chat.backgroundStatus, 'started');
    expect(chat.lastSendConfirmed, isTrue);
    expect(repo.posts, 1); expect(repo.reads, 1);
    repo.status = {'result': {'memory_write_status': 'unconfirmed'},
      'background_status': {'state': 'skipped', 'reason': 'memory_forbidden'}};
    await chat.checkActionDetails();
    expect(chat.memoryWriteStatus, 'unconfirmed');
    expect(chat.backgroundStatus, 'skipped');
    expect(chat.backgroundReason, 'memory_forbidden');
    expect(repo.posts, 1);
    chat.dispose();
  });

  test('older server and unknown enum cannot report a saved memory', () async {
    final repo = StatusRepo(); final chat = ChatController(repository: repo);
    await chat.send('hello');
    await chat.checkActionDetails();
    expect(chat.memoryWriteStatus, 'unknown'); expect(chat.backgroundStatus, 'unknown');
    repo.status = {'result': {'memory_write_status': 'invented'}, 'background_status': {'state': 'invented'}};
    await chat.checkActionDetails();
    expect(chat.memoryWriteStatus, 'unknown'); expect(chat.backgroundStatus, 'unknown');
    chat.dispose();
  });

  test('direct confirmed chat response supplies synchronous memory status', () async {
    final repo = StatusRepo()..initialMemoryStatus = 'rolled_back';
    final chat = ChatController(repository: repo);
    await chat.send('hello');
    expect(chat.lastSendConfirmed, isTrue);
    expect(chat.memoryWriteStatus, 'rolled_back');
    expect(chat.backgroundStatus, 'unknown');
    expect(repo.reads, 0);
    chat.dispose();
  });

  test('late background status cannot cross a chat or account switch', () async {
    final repo = StatusRepo(); final chat = ChatController(repository: repo);
    await chat.send('hello');
    repo.gate = Completer<Map<String, dynamic>>();
    final checking = chat.checkActionDetails();
    chat.newChat();
    repo.gate!.complete({'state': 'completed', 'session_id': repo.session,
      'result': {'memory_write_status': 'confirmed_items'}, 'background_status': {'state': 'memory_saved'}});
    await checking;
    expect(chat.hasActionDetails, isFalse); expect(chat.memoryWriteStatus, 'unknown');
    await chat.send('second');
    repo.gate = Completer<Map<String, dynamic>>();
    final delayed = chat.checkActionDetails();
    SessionStore.instance.beginSession();
    repo.gate!.complete({'state': 'completed', 'session_id': repo.session,
      'result': {'memory_write_status': 'confirmed_items'}, 'background_status': {'state': 'memory_saved'}});
    await delayed;
    expect(chat.memoryWriteStatus, 'unknown');
    expect(repo.posts, 2); chat.dispose();
  });

  test('opening existing conversation permits read-only status after restart', () async {
    final repo = StatusRepo(); final previous = ChatController(repository: repo);
    await previous.send('hello'); final session = repo.session!; previous.dispose();
    final chat = ChatController(repository: repo);
    await chat.openChat(session);
    expect(chat.hasActionDetails, isTrue);
    repo.status = {'result': {'memory_write_status': 'partially_confirmed'},
      'background_status': {'state': 'no_change'}};
    await chat.checkActionDetails();
    expect(chat.memoryWriteStatus, 'partially_confirmed');
    expect(chat.backgroundStatus, 'no_change');
    expect(repo.posts, 1); chat.dispose();
  });
}
