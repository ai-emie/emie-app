import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:emie/data/auth/auth_models.dart';
import 'package:emie/data/chat/chat_api.dart';
import 'package:emie/data/chat/chat_repository.dart';
import 'package:emie/data/chat/chat_models.dart';
import 'package:emie/data/chat/chat_session_models.dart';
import 'package:emie/data/chat/pending_action.dart';
import 'package:emie/features/chat/controller/chat_controller.dart';
import 'package:emie/state/session_store.dart';
import 'package:flutter_test/flutter_test.dart';

class CaptureAdapter implements HttpClientAdapter {
  final bodies = <dynamic>[];
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body, Future<void>? cancel) async {
    bodies.add(options.data);
    return ResponseBody.fromString(jsonEncode({'reply': 'Synthetic'}), 200,
        headers: {Headers.contentTypeHeader: ['application/json']});
  }
  @override
  void close({bool force = false}) {}
}

class LocalStore extends PendingActionStore {
  final values = <Map<String, String>>[];
  @override
  Future<List<Map<String, String>>> readAll(String? owner) async => List.of(values);
  @override
  Future<void> save(String? owner, String action, String session) async => values.add({'action':action,'session':session});
  @override
  Future<void> remove(String? owner, String action, String session) async => values.removeWhere((e) => e['action']==action && e['session']==session);
}

class RefusingRepository extends ChatRepository {
  RefusingRepository(this.code);
  final String code;
  int calls = 0;
  @override
  Future<ChatMessage> sendUserMessage({required String text, required String chatSessionId, String? actionId,
      String provider='openai', int maxTokens=0, double temperature=.3}) async {
    calls++;
    final options = RequestOptions();
    throw DioException(requestOptions: options, response: Response(requestOptions: options,
        statusCode: 503, data: {'detail': {'code': code, 'message': 'unsafe synthetic details'}}));
  }
  @override
  Future<List<ChatSession>> listSessions() async => [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SessionStore.instance.clear();
    SessionStore.instance.updateUser(const UserProfile(id:'owner', email:'owner@example.invalid'));
  });
  test('new shared call sends null for server profile, explicit limit survives', () async {
    final adapter = CaptureAdapter();
    final dio = Dio(BaseOptions(baseUrl:'https://example.invalid'))..httpClientAdapter=adapter;
    final api = ChatApi(dio: dio);
    await api.sendMessage(text:'synthetic', chatSessionId:'session');
    await api.sendMessage(text:'synthetic', chatSessionId:'session', maxTokens: 123);
    expect((adapter.bodies[0] as Map)['max_tokens'], isNull);
    expect((adapter.bodies[1] as Map)['max_tokens'], 123);
    dio.close();
  });
  for (final language in ['de','en']) {
    for (final code in ['AI_LIMIT', 'AI_REFUSAL', 'AI_INVALID_RESPONSE', 'AI_PRICING', 'AI_AI_DISABLED', 'AI_BUDGET', 'AI_PROVIDER', 'AI_UNCERTAIN']) {
      test('terminal $code is honest in $language and does not retry', () async {
        SessionStore.instance.setLanguage(language);
        final repo=RefusingRepository(code);
        final controller=ChatController(repository:repo,pendingStore:LocalStore());
        await controller.send('synthetic');
        expect(repo.calls,1);
        expect(controller.lastSendConfirmed,isFalse);
        expect(controller.hasPendingAction, code == 'AI_UNCERTAIN');
        expect(controller.messages.where((m)=>m.role=='assistant'),isEmpty);
        expect(controller.error,isNot(contains('unsafe synthetic details')));
        expect(controller.error,isNotEmpty);
        if (language == 'en') {
          final expected = {
            'AI_LIMIT': 'response', 'AI_REFUSAL': 'provider', 'AI_INVALID_RESPONSE': 'response',
            'AI_PRICING': 'Pricing', 'AI_AI_DISABLED': 'disabled', 'AI_BUDGET': 'budget',
            'AI_PROVIDER': 'provider', 'AI_UNCERTAIN': 'unconfirmed',
          };
          expect(controller.error, contains(expected[code]));
        }
        controller.dispose();
      });
    }
  }
}
