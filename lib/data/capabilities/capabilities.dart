import 'package:dio/dio.dart';
import '../../api/client.dart';
import '../../core/config/env.dart';
import '../../state/session_store.dart';

/// Public, short-lived hints. Server-side policy remains authoritative.
/// A missing, expired, malformed or stale reply never grants an action.
class CapabilitySnapshot {
  CapabilitySnapshot._(this._features, this._reasons, this.pricingCode, this._origin, this._generation, this._expires);
  final Map<String, bool> _features;
  final Map<String, String> _reasons;
  final String pricingCode;
  final String _origin;
  final int _generation;
  final DateTime _expires;

  bool get fresh => Env.apiBaseUrl == _origin &&
      SessionStore.instance.isCurrent(_generation) && DateTime.now().isBefore(_expires);
  bool allows(String feature) => fresh && _features[feature] == true;
  String reason(String feature) => fresh ? (_reasons[feature] ?? 'unknown') : 'unknown';
}

class CapabilityService {
  CapabilityService({Dio? dio}) : _dio = dio ?? ApiClient().dio;
  final Dio _dio;

  /// One bounded GET per explicit refresh; no polling, writes or auth replay.
  Future<CapabilitySnapshot?> refresh() async {
    final origin = Env.apiBaseUrl;
    final generation = SessionStore.instance.generation;
    try {
      final response = await _dio.get('/v1/capabilities',
          options: ApiClient.sessionOptions(generation, noRefresh: true));
      if (!SessionStore.instance.isCurrent(generation) || Env.apiBaseUrl != origin) return null;
      final data = response.data;
      if (data is! Map || data['version'] != 1 || data['max_age_seconds'] is! int ||
          data['max_age_seconds'] <= 0 || data['max_age_seconds'] > 60 || data['features'] is! Map) return null;
      final raw = data['features'] as Map;
      final features = <String, bool>{};
      final reasons = <String, String>{};
      const allowedReasons = {'unavailable', 'mail_disabled', 'ai_disabled', 'pricing_unavailable'};
      for (final entry in raw.entries) {
        if (entry.key is! String || entry.value is! Map || (entry.value as Map)['available'] is! bool) return null;
        features[entry.key as String] = (entry.value as Map)['available'] as bool;
        final reason = (entry.value as Map)['reason'];
        if (reason is String && allowedReasons.contains(reason)) reasons[entry.key as String] = reason;
      }
      final price = data['pricing'];
      var code = 'unknown';
      if (price is Map && price['available'] is bool && price['models'] is Map &&
          price['code'] is String && {'available', 'partial', 'pricing_unavailable'}.contains(price['code'])) {
        final models = price['models'] as Map;
        if (models.keys.toSet().length == 3 && models.keys.toSet().containsAll(
              {'gpt-5.6-terra', 'gpt-5.6-luna', 'gpt-5.6-sol'}) &&
            models.values.every((v) => v is bool) &&
            (price['available'] == models.values.any((v) => v == true)) &&
            ((price['code'] == 'available' && models.values.every((v) => v == true)) ||
             (price['code'] == 'partial' && models.values.any((v) => v == true) && models.values.any((v) => v == false)) ||
             (price['code'] == 'pricing_unavailable' && models.values.every((v) => v == false)))) {
          code = price['code'] as String;
        }
      }
      if (code == 'unknown' || code == 'pricing_unavailable') features['ai_generation'] = false;
      return CapabilitySnapshot._(features, reasons, code, origin, generation,
          DateTime.now().add(Duration(seconds: data['max_age_seconds'] as int)));
    } catch (_) {
      return null;
    }
  }
}
