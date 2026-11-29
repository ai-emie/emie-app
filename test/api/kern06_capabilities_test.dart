import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:emie/data/capabilities/capabilities.dart';
import 'package:emie/state/session_store.dart';
import 'package:flutter_test/flutter_test.dart';

class FixtureAdapter implements HttpClientAdapter {
  FixtureAdapter(this.value);
  Map<String, dynamic> value;
  Completer<void>? gate;
  final requests = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body, Future<void>? cancel) async {
    requests.add(options);
    if (gate != null) await gate!.future;
    return ResponseBody.fromString(jsonEncode(value), 200, headers: {Headers.contentTypeHeader: ['application/json']});
  }
  @override
  void close({bool force = false}) {}
}

Map<String, dynamic> fixture({String code = 'partial', int version = 1}) => {
  'version': version, 'max_age_seconds': 60,
  'features': {
    'email_login': {'available': true, 'reason': null},
    'apple_login': {'available': false, 'reason': 'unavailable'},
    'google_login': {'available': false, 'reason': 'unavailable'},
    'ai_generation': {'available': true, 'reason': null},
  },
  'pricing': {'available': true, 'code': code,
    'models': {'gpt-5.6-terra': true, 'gpt-5.6-luna': true, 'gpt-5.6-sol': false}},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SessionStore.instance.beginSession());
  test('partial pricing and disabled social are scoped, read-only hints', () async {
    final adapter = FixtureAdapter(fixture());
    final dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'))..httpClientAdapter = adapter;
    final snapshot = await CapabilityService(dio: dio).refresh();
    expect(snapshot?.allows('email_login'), true);
    expect(snapshot?.allows('ai_generation'), true);
    expect(snapshot?.allows('apple_login'), false);
    expect(snapshot?.reason('apple_login'), 'unavailable');
    expect(snapshot?.pricingCode, 'partial');
    expect(adapter.requests.single.method, 'GET');
    expect(adapter.requests.single.path, '/v1/capabilities');
    SessionStore.instance.beginSession();
    expect(snapshot?.allows('ai_generation'), false);
  });
  test('unknown version and missing or contradictory prices cannot grant generation', () async {
    final adapter = FixtureAdapter(fixture(version: 99));
    final dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'))..httpClientAdapter = adapter;
    expect(await CapabilityService(dio: dio).refresh(), isNull);
    adapter.value = fixture()..remove('pricing');
    expect((await CapabilityService(dio: dio).refresh())?.allows('ai_generation'), false);
    adapter.value = fixture();
    (adapter.value['pricing'] as Map)['models'] = {'some_other_model': true};
    expect((await CapabilityService(dio: dio).refresh())?.allows('ai_generation'), false);
    adapter.value = fixture(code: 'available');
    expect((await CapabilityService(dio: dio).refresh())?.allows('ai_generation'), false);
  });
  test('reply after account change is discarded', () async {
    final adapter = FixtureAdapter(fixture())..gate = Completer<void>();
    final dio = Dio(BaseOptions(baseUrl: 'https://example.invalid'))..httpClientAdapter = adapter;
    final pending = CapabilityService(dio: dio).refresh();
    await Future<void>.delayed(Duration.zero);
    SessionStore.instance.beginSession();
    adapter.gate!.complete();
    expect(await pending, isNull);
  });
}
