import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:emie/api/client.dart';
import 'package:emie/core/config/env.dart';
import 'package:emie/core/localization/app_localizations.dart';
import 'package:emie/data/auth/auth_models.dart';
import 'package:emie/data/chat/chat_models.dart';
import 'package:emie/data/chat/chat_repository.dart';
import 'package:emie/data/chat/chat_session_models.dart';
import 'package:emie/features/chat/controller/chat_controller.dart';
import 'package:emie/features/chat/presentation/screens/chat_screen.dart';
import 'package:emie/features/chat/presentation/widgets/chat_input_bar.dart';
import 'package:emie/features/auth/controller/auth_controller.dart';
import 'package:emie/features/auth/presentation/screens/auth_screen.dart';
import 'package:emie/state/session_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class PublicFixtureAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  String variant = 'off';
  int maxAgeSeconds = 60;
  Completer<void>? gate;
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body,
      Future<void>? cancelFuture) async {
    requests.add(options);
    if (gate != null) await gate!.future;
    if (options.method != 'GET' || options.path != '/v1/capabilities') {
      throw StateError('Unexpected non-capability operation');
    }
    const unavailable = {'available': false, 'reason': 'unavailable'};
    const mailOff = {'available': false, 'reason': 'mail_disabled'};
    final aiEnabled = variant != 'off';
    final price = variant == 'partial'
        ? {'available': true, 'code': 'partial',
           'models': {'gpt-5.6-terra': true, 'gpt-5.6-luna': true, 'gpt-5.6-sol': false}}
        : {'available': false, 'code': 'pricing_unavailable',
           'models': {'gpt-5.6-terra': false, 'gpt-5.6-luna': false, 'gpt-5.6-sol': false}};
    final fixture = {
      'version': 1, 'max_age_seconds': maxAgeSeconds,
      'features': {
        'email_login': {'available': true, 'reason': null},
        'registration': mailOff, 'mail_recovery': mailOff,
        'verification_resend': mailOff, 'apple_login': unavailable,
        'google_login': unavailable, 'ai_generation': {'available': aiEnabled, 'reason': aiEnabled ? null : 'ai_disabled'},
      },
      if (variant != 'unknown') 'pricing': price,
    };
    return ResponseBody.fromString(jsonEncode(fixture), 200,
      headers: {Headers.contentTypeHeader: ['application/json']});
  }
  @override
  void close({bool force = false}) {}
}

class RejectPriceRepo extends ChatRepository {
  int posts = 0;
  @override
  Future<List<ChatSession>> listSessions() async => [];
  @override
  Future<ChatMessage> sendUserMessage({required String text, required String chatSessionId,
      String? actionId, String provider = 'openai', int maxTokens = 0, double temperature = .3}) async {
    posts++;
    final options = RequestOptions();
    throw DioException(requestOptions: options, response: Response(requestOptions: options,
      statusCode: 503, data: {'code': 'AI_PRICING'}));
  }
}

class HistoryRepo extends RejectPriceRepo {
  int historyReads = 0;
  @override
  Future<List<ChatSession>> listSessions() async {
    historyReads++;
    return [const ChatSession(id: 'old-session', title: 'Synthetic history', createdAt: null, updatedAt: null)];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final language in ['de', 'en']) {
    testWidgets('public unavailable auth flows remain blocked in $language', (tester) async {
      expect(Env.publicRequested, isTrue);
      FlutterSecureStorage.setMockInitialValues({});
      SessionStore.instance.beginSession();
      await SessionStore.instance.setLanguage(language);
      final adapter = PublicFixtureAdapter();
      final dio = ApiClient().dio;
      final oldAdapter = dio.httpClientAdapter;
      dio.httpClientAdapter = adapter;
      addTearDown(() { dio.httpClientAdapter = oldAdapter; });
      final auth = AuthController();
      addTearDown(auth.dispose);
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(ChangeNotifierProvider.value(value: auth,
        child: const MaterialApp(home: AuthScreen())));
      await tester.pumpAndSettle();
      expect(adapter.requests, isNotEmpty);
      expect(find.text(language == 'de' ? 'Apple- und Google-Anmeldung sind nicht bestätigt verfügbar.'
          : 'Apple and Google sign-in are not confirmed available.'), findsOneWidget);
      expect(find.text('Apple'), findsNothing);
      expect(find.text('Google'), findsNothing);
      final login = tester.widget<ElevatedButton>(find.byType(ElevatedButton).first);
      expect(login.onPressed, isNotNull); // Normal email login remains reachable.
      await tester.tap(find.text('Noch kein Account? Registrieren'));
      await tester.pumpAndSettle();
      expect(find.text(language == 'de' ? 'Registrierung und E-Mail sind derzeit nicht bestätigt verfügbar.'
          : 'Registration and email are not currently confirmed available.'), findsOneWidget);
      expect(tester.widget<ElevatedButton>(find.byType(ElevatedButton).first).onPressed, isNull);
      expect(adapter.requests.every((r) => r.method == 'GET'), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('public chat blocks unknown pricing and honours server under partial pricing', (tester) async {
    expect(Env.publicRequested, isTrue);
    FlutterSecureStorage.setMockInitialValues({});
    SessionStore.instance.beginSession();
    SessionStore.instance.updateUser(const UserProfile(id: 'fixture', email: 'fixture@example.invalid'));
    await SessionStore.instance.setLanguage('en');
    final adapter = PublicFixtureAdapter();
    final dio = ApiClient().dio;
    final previous = dio.httpClientAdapter;
    dio.httpClientAdapter = adapter;
    addTearDown(() { dio.httpClientAdapter = previous; });
    final repo = RejectPriceRepo();
    final chat = ChatController(repository: repo);
    addTearDown(chat.dispose);
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider.value(value: chat, child: const MaterialApp(
      locale: Locale('en'), localizationsDelegates: [AppLocalizations.delegate],
      supportedLocales: AppLocalizations.supportedLocales, home: ChatScreen())));
    await tester.pumpAndSettle();
    expect(find.text('AI responses are currently disabled.'), findsOneWidget);
    expect(tester.widget<ChatInputBar>(find.byType(ChatInputBar)).enabled, isFalse);
    expect(repo.posts, 0);
    adapter.variant = 'unknown';
    await tester.tap(find.text('Check status')); await tester.pumpAndSettle();
    expect(tester.widget<ChatInputBar>(find.byType(ChatInputBar)).enabled, isFalse);
    expect(repo.posts, 0);
    adapter.variant = 'partial';
    await tester.tap(find.text('Check status')); await tester.pumpAndSettle();
    expect(find.text('Pricing is unconfirmed for some models; individual requests may be blocked.'), findsOneWidget);
    expect(tester.widget<ChatInputBar>(find.byType(ChatInputBar)).enabled, isTrue);
    await tester.enterText(find.byType(TextField), 'Synthetic complex request');
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded)); await tester.pumpAndSettle();
    expect(repo.posts, 1);
    expect(chat.lastSendConfirmed, isFalse);
    expect(chat.messages.where((m) => m.role == 'assistant'), isEmpty);
    expect(chat.error, contains('Please try again later'));
    expect(adapter.requests.every((r) => r.method == 'GET'), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('stalled availability never blocks loading chat history', (tester) async {
    expect(Env.publicRequested, isTrue);
    FlutterSecureStorage.setMockInitialValues({});
    SessionStore.instance.beginSession();
    SessionStore.instance.updateUser(const UserProfile(id: 'fixture', email: 'fixture@example.invalid'));
    final adapter = PublicFixtureAdapter()..gate = Completer<void>();
    final dio = ApiClient().dio;
    final previous = dio.httpClientAdapter;
    dio.httpClientAdapter = adapter;
    addTearDown(() { dio.httpClientAdapter = previous; });
    final repo = HistoryRepo();
    final chat = ChatController(repository: repo);
    addTearDown(chat.dispose);
    await tester.pumpWidget(ChangeNotifierProvider.value(value: chat, child: const MaterialApp(
      localizationsDelegates: [AppLocalizations.delegate],
      supportedLocales: AppLocalizations.supportedLocales, home: ChatScreen())));
    for (var i = 0; i < 20 && (repo.historyReads == 0 || chat.sessions.isEmpty || adapter.requests.isEmpty); i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(adapter.requests, hasLength(1));
    expect(adapter.gate!.isCompleted, isFalse);
    expect(repo.historyReads, 1);
    expect(chat.sessions.single.title, 'Synthetic history');
    expect(tester.widget<ChatInputBar>(find.byType(ChatInputBar)).enabled, isFalse);
    expect(repo.posts, 0);
    adapter.gate!.complete();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('expired availability preserves draft and refresh controls exactly one send', (tester) async {
    expect(Env.publicRequested, isTrue);
    FlutterSecureStorage.setMockInitialValues({});
    SessionStore.instance.beginSession();
    SessionStore.instance.updateUser(const UserProfile(id: 'fixture', email: 'fixture@example.invalid'));
    await SessionStore.instance.setLanguage('en');
    final adapter = PublicFixtureAdapter()..variant = 'partial'..maxAgeSeconds = 1;
    final dio = ApiClient().dio;
    final previous = dio.httpClientAdapter;
    dio.httpClientAdapter = adapter;
    addTearDown(() { dio.httpClientAdapter = previous; });
    final repo = RejectPriceRepo();
    final chat = ChatController(repository: repo);
    addTearDown(chat.dispose);
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider.value(value: chat, child: const MaterialApp(
      locale: Locale('en'), localizationsDelegates: [AppLocalizations.delegate],
      supportedLocales: AppLocalizations.supportedLocales, home: ChatScreen())));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'synthetic retained draft');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1200)));
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(repo.posts, 0);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'synthetic retained draft');
    expect(tester.widget<ChatInputBar>(find.byType(ChatInputBar)).enabled, isFalse);
    expect(find.text('AI availability or pricing is unconfirmed.'), findsWidgets);
    final beforeRefresh = adapter.requests.length;
    adapter.variant = 'off';
    await tester.tap(find.text('Check status'));
    await tester.pumpAndSettle();
    expect(adapter.requests.length, beforeRefresh + 1);
    expect(repo.posts, 0);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'synthetic retained draft');
    expect(tester.widget<ChatInputBar>(find.byType(ChatInputBar)).enabled, isFalse);
    expect(find.text('AI availability or pricing is unconfirmed.'), findsNothing);
    expect(find.text('AI responses are currently disabled.'), findsOneWidget);
    adapter.variant = 'partial';
    adapter.maxAgeSeconds = 60;
    await tester.tap(find.text('Check status'));
    await tester.pumpAndSettle();
    expect(adapter.requests.length, beforeRefresh + 2);
    expect(adapter.requests.every((r) => r.method == 'GET'), isTrue);
    expect(repo.posts, 0);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'synthetic retained draft');
    expect(tester.widget<ChatInputBar>(find.byType(ChatInputBar)).enabled, isTrue);
    expect(find.text('AI availability or pricing is unconfirmed.'), findsNothing);
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(repo.posts, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

}
