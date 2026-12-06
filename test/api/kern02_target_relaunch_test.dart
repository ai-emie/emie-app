import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:emie/api/client.dart';
import 'package:emie/core/config/env.dart';
import 'package:emie/core/localization/app_localizations.dart';
import 'package:emie/data/auth/auth_models.dart';
import 'package:emie/features/chat/controller/chat_controller.dart';
import 'package:emie/features/chat/presentation/screens/chat_screen.dart';
import 'package:emie/state/session_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

const _enabled = bool.fromEnvironment('KERN02_LIFECYCLE_TEST');
const _stage = String.fromEnvironment('KERN02_STAGE');
const _sharedPath = String.fromEnvironment('KERN02_SHARED_FILE');
const _originA = 'https://a.example.test';
const _originB = 'https://b.example.test';
const _account = 'kern02-synthetic-owner';

/// Only this in-memory transport is installed on the actual app ApiClient.
class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter(this.origin, {this.pendingSession});

  final String origin;
  final String? pendingSession;
  final requests = <RequestOptions>[];

  ResponseBody _json(Object value) => ResponseBody.fromString(
        jsonEncode(value),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json']
        },
      );

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body,
      Future<void>? cancelFuture) async {
    requests.add(options);
    if (options.uri.origin != origin) {
      throw StateError('Unexpected synthetic target');
    }
    if (options.method == 'GET' && options.uri.path == '/v1/capabilities') {
      return _json({
        'version': 1,
        'max_age_seconds': 60,
        'features': {
          'ai_generation': {'available': true, 'reason': null},
        },
        'pricing': {
          'available': true,
          'code': 'available',
          'models': {
            'gpt-5.6-terra': true,
            'gpt-5.6-luna': true,
            'gpt-5.6-sol': true,
          },
        },
      });
    }
    if (options.method == 'GET' && options.uri.path == '/v1/chat/sessions') {
      return _json({'items': []});
    }
    if (options.method == 'POST' && options.uri.path == '/v1/chat/respond') {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.receiveTimeout,
      );
    }
    if (options.method == 'GET' &&
        options.uri.path.startsWith('/v1/chat/actions/')) {
      return _json({'state': 'uncertain', 'session_id': pendingSession});
    }
    throw StateError('Unexpected synthetic operation');
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('pending action follows the configured backend across relaunches',
      (tester) async {
    // The runner owns this private temporary path; normal suite runs skip it.
    expect(_stage, anyOf('create', 'foreign', 'return'));
    expect(
      _sharedPath,
      matches(RegExp(
          r'^/private/tmp/emie-kern05-flutter-[A-Za-z0-9_]+/kern02-target-test\.[A-Za-z0-9_]{8}/shared\.json$')),
    );
    final sharedFile = File(_sharedPath);
    Map<String, dynamic> state;
    if (_stage == 'create') {
      expect(sharedFile.existsSync(), isFalse);
      state = {
        'version': 1,
        'next': 'create',
        'storage': <String, String>{},
        'requests': []
      };
    } else {
      expect(sharedFile.existsSync(), isTrue);
      state = Map<String, dynamic>.from(
          jsonDecode(sharedFile.readAsStringSync()) as Map);
      expect(state['version'], 1);
      expect(state['next'], _stage);
    }

    final storage = Map<String, String>.from(state['storage'] as Map);
    FlutterSecureStorage.setMockInitialValues(storage);
    final session = SessionStore.instance;
    session.clear();
    session.beginSession();
    session.updateTokens('kern02-synthetic-access');
    session.updateUser(
        const UserProfile(id: _account, email: 'kern02@example.invalid'));
    session.finishBootstrap();
    expect(session.isAuthenticated, isTrue);

    final expectedOrigin = _stage == 'foreign' ? _originB : _originA;
    expect(Env.apiBaseUrl, expectedOrigin);
    final dio = ApiClient().dio;
    expect(dio.options.baseUrl, expectedOrigin);
    final previousAdapter = dio.httpClientAdapter;
    final adapter = _RecordingAdapter(expectedOrigin,
        pendingSession: state['session'] as String?);
    dio.httpClientAdapter = adapter;
    addTearDown(() => dio.httpClientAdapter = previousAdapter);

    final chat = ChatController();
    addTearDown(chat.dispose);
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: chat,
      child: const MaterialApp(
        locale: Locale('de'),
        localizationsDelegates: [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    Iterable<RequestOptions> posts() => adapter.requests
        .where((r) => r.method == 'POST' && r.uri.path == '/v1/chat/respond');
    Iterable<RequestOptions> statuses() => adapter.requests.where(
        (r) => r.method == 'GET' && r.uri.path.startsWith('/v1/chat/actions/'));

    if (_stage == 'create') {
      expect(find.text('Offene Anfragen'), findsNothing);
      await tester.enterText(
          find.byType(TextField), 'Synthetische KERN-02-Anfrage');
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pumpAndSettle();
      expect(posts(), hasLength(1));
      expect(statuses(), isEmpty);
      final payload = Map<String, dynamic>.from(posts().single.data as Map);
      expect(payload['action_id'], isA<String>());
      expect(payload['chat_session_id'], isA<String>());
      final action = payload['action_id'] as String;
      final chatSession = payload['chat_session_id'] as String;
      expect(action, isNotEmpty);
      expect(chatSession, isNotEmpty);
      expect(chat.lastSendConfirmed, isFalse);
      expect(chat.pendingActions.single,
          {'action': action, 'session': chatSession});
      expect(find.text('Offene Anfragen'), findsOneWidget);
      state['action'] = action;
      state['session'] = chatSession;
      state['next'] = 'foreign';
    } else if (_stage == 'foreign') {
      expect(state['action'], isA<String>());
      expect(chat.pendingActions, isEmpty);
      expect(find.text('Offene Anfragen'), findsNothing);
      expect(find.textContaining(state['action'] as String), findsNothing);
      expect(posts(), isEmpty);
      expect(statuses(), isEmpty);
      state['next'] = 'return';
    } else {
      final action = state['action'] as String;
      final chatSession = state['session'] as String;
      expect(chat.pendingActions.single,
          {'action': action, 'session': chatSession});
      expect(find.text('Offene Anfragen'), findsOneWidget);
      expect(posts(), isEmpty);
      expect(statuses(), isEmpty);
      await tester.tap(find.text('Offene Anfragen'));
      await tester.pumpAndSettle();
      expect(find.text('Anfrage: $action'), findsOneWidget);
      await tester.tap(find.text('Anfrage: $action'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Antwortstatus prüfen'));
      await tester.pumpAndSettle();
      expect(statuses(), hasLength(1));
      expect(statuses().single.uri,
          Uri.parse('$_originA/v1/chat/actions/$action'));
      expect(posts(), isEmpty);
      expect(chat.pendingActions.single,
          {'action': action, 'session': chatSession});
      state['next'] = 'done';
    }

    expect(
        adapter.requests.every((r) => r.uri.origin == expectedOrigin), isTrue);
    final recorded = adapter.requests
        .map((r) => {
              'stage': _stage,
              'method': r.method,
              'uri': r.uri.toString(),
            })
        .toList();
    final allRequests = List<dynamic>.from(state['requests'] as List)
      ..addAll(recorded);
    state['requests'] = allRequests;
    state['storage'] = await const FlutterSecureStorage().readAll();
    sharedFile.writeAsStringSync(jsonEncode(state), flush: true);
    // A compact transcript makes the observed sends/checks reviewable.
    // ignore: avoid_print
    print(jsonEncode({
      'stage': _stage,
      'origin': expectedOrigin,
      'chat_posts': posts().length,
      'status_uris': statuses().map((r) => r.uri.toString()).toList()
    }));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  }, skip: !_enabled);
}
