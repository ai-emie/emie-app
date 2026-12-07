// ===============================================
// Emie • Chat Controller (Brain v2 + User-saved History)
// Pfad: lib/features/chat/controller/chat_controller.dart
// ===============================================

import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../../api/api_error.dart';
import '../../../core/config/env.dart';
import '../../../state/session_store.dart';
import '../../../data/chat/chat_models.dart';
import '../../../data/chat/pending_action.dart';
import '../../../data/chat/chat_repository.dart';
import '../../../data/chat/chat_session_models.dart';

class ChatController extends ChangeNotifier {
  ChatController({ChatRepository? repository, PendingActionStore? pendingStore})
      : _repository = repository ?? ChatRepository(),
        _pendingStore = pendingStore ?? const PendingActionStore(),
        _generation = SessionStore.instance.generation,
        _owner = SessionStore.instance.user == null ? null :
          (SessionStore.instance.user!.id.isNotEmpty ? SessionStore.instance.user!.id : 'email:${SessionStore.instance.user!.email}') {
    _chatSessionId = _generateSessionId();
  }

  final ChatRepository _repository;
  final PendingActionStore _pendingStore;
  final int _generation;
  final String? _owner;
  final List<Map<String, String>> _pendingActions = [];
  Future<void>? _pendingLoad;
  bool _userNavigated = false;
  bool _pendingReady = false;
  String? _selectedPendingAction;
  String? _detailsAction;
  String _memoryWriteStatus = 'unknown';
  String _backgroundStatus = 'unknown';
  String? _backgroundReason;
  bool _checkingDetails = false;
  int _detailsRequest = 0;
  bool get hasActionDetails => _detailsAction != null;
  bool get isCheckingActionDetails => _checkingDetails;
  String get memoryWriteStatus => _memoryWriteStatus;
  String get backgroundStatus => _backgroundStatus;
  String? get backgroundReason => _backgroundReason;

  void _clearActionDetails() {
    ++_detailsRequest;
    _checkingDetails = false;
    _detailsAction = null;
    _memoryWriteStatus = 'unknown';
    _backgroundStatus = 'unknown';
    _backgroundReason = null;
  }

  void _applyActionDetails(Map<String, dynamic> status) {
    const memory = {'not_observed', 'no_confirmation', 'unconfirmed', 'rolled_back',
      'confirmed_items', 'partially_confirmed'};
    const background = {'unknown', 'skipped', 'started', 'no_change',
      'memory_saved', 'failed', 'uncertain'};
    final result = status['result'];
    final write = result is Map ? result['memory_write_status'] : null;
    final work = status['background_status'];
    final state = work is Map ? work['state'] : null;
    final reason = work is Map ? work['reason'] : null;
    _memoryWriteStatus = write is String && memory.contains(write) ? write : 'unknown';
    _backgroundStatus = state is String && background.contains(state) ? state : 'unknown';
    const reasons = {'ai_disabled', 'empty_input', 'user_unavailable', 'legacy_guard',
      'budget_or_emergency', 'memory_forbidden', 'memory_input_unsafe', 'memory_safety_unavailable',
      'stale_memory', 'source_unavailable'};
    _backgroundReason = _backgroundStatus == 'skipped' && reason is String && reasons.contains(reason)
        ? reason : null;
  }

  /// Read the action only; never retry the chat or background operation.
  Future<void> checkActionDetails() async {
    final action = _detailsAction;
    if (_inactive || action == null || _checkingDetails) return;
    final session = _chatSessionId;
    final request = ++_detailsRequest;
    _checkingDetails = true;
    notifyListeners();
    try {
      final status = await _repository.actionStatus(action);
      if (_inactive || request != _detailsRequest || _chatSessionId != session ||
          _detailsAction != action) {
        return;
      }
      if (status['session_id'] == session && status['state'] == 'completed') {
        _applyActionDetails(status);
      } else {
        _memoryWriteStatus = _backgroundStatus = 'unknown';
        _backgroundReason = null;
      }
    } catch (_) {
      if (!_inactive && request == _detailsRequest && _chatSessionId == session) {
        _memoryWriteStatus = _backgroundStatus = 'unknown';
        _backgroundReason = null;
      }
    } finally {
      if (!_inactive && request == _detailsRequest && _chatSessionId == session) {
        _checkingDetails = false;
        notifyListeners();
      }
    }
  }
  List<Map<String, String>> get pendingActions => List.unmodifiable(
    _pendingActions.map((e) => Map<String, String>.unmodifiable(e)));

  bool get hasPendingAction => _pendingActions.any((entry) => entry['session'] == _chatSessionId);
  bool get _inactive => _disposed || !SessionStore.instance.isCurrent(_generation);

  Future<void> _restorePending() async {
    final load = _pendingLoad ??= _readPending();
    try {
      await load;
    } catch (_) {
      if (identical(_pendingLoad, load)) _pendingLoad = null;
      rethrow;
    }
  }

  Future<void> _readPending() async {
    if (Env.localAi || Env.offline) { _pendingReady = true; return; }
    final entries = await _pendingStore.readAll(_owner);
    if (_inactive) return;
    _pendingReady = true;
    _pendingActions..clear()..addAll(entries);
    // On initial restoration expose the old waiting conversation. Explicitly
    // navigating away later does not alter or erase its durable identity.
    if (!_userNavigated && entries.isNotEmpty && _messages.isEmpty && _sessions.isEmpty) {
      _chatSessionId = entries.first['session']!;
    }
  }

  Future<void> checkPendingAction() async {
    if (_inactive || _isSending || _isOpeningChat) return;
    _isSending = true;
    notifyListeners();
    try {
      await _restorePending();
      final session = _chatSessionId;
      final matches = _pendingActions.where((e) => e['session'] == session);
      if (_inactive || matches.isEmpty) return;
      final chosen = matches.where((e) => e['action'] == _selectedPendingAction);
      final id = (chosen.isNotEmpty ? chosen.first : matches.first)['action']!;
      final status = await _repository.actionStatus(id);
      if (_inactive || status['session_id'] != session) return;
      final state = status['state'];
      if (state == 'completed' || state == 'failed') {
        final messages = await _repository.getMessages(session);
        if (_inactive) return;
        await _pendingStore.remove(_owner, id, session);
        if (_inactive) return;
        _pendingActions.removeWhere((e) => e['action'] == id && e['session'] == session);
        if (_chatSessionId != session) return;
        _messages..clear()..addAll(messages.map((m) => m.role == 'assistant'
          ? ChatMessage(id: m.id, role: m.role, text: _sanitizeAssistantText(m.text), createdAt: m.createdAt)
          : m));
        _lastSendConfirmed = state == 'completed';
        if (state == 'completed') {
          _detailsAction = id;
          _applyActionDetails(status);
        }
        _error = state == 'completed' ? null : _actionError(status['error_code']);
      } else if (_chatSessionId == session) {
        _error = _unconfirmedReply;
      }
    } catch (_) {
      if (!_inactive) _error = _unconfirmedReply;
    } finally {
      if (!_inactive) { _isSending = false; notifyListeners(); }
    }
  }

  String _actionError(dynamic code) {
    final normalized = code.toString().toUpperCase().replaceFirst(RegExp(r'^AI_'), '');
    final de = SessionStore.instance.language == 'de';
    switch (normalized) {
      case 'PRICING':
        return de ? 'Für diese Anfrage ist keine sichere Kostenbewertung freigegeben.' : 'Pricing for this request is not confirmed.';
      case 'AI_DISABLED':
        return de ? 'KI-Antworten sind derzeit ausgeschaltet.' : 'AI responses are currently disabled.';
      case 'BUDGET':
        return de ? 'Das KI-Kostenlimit ist erreicht oder nicht freigegeben.' : 'The AI budget is reached or unavailable.';
      case 'PROVIDER':
        return de ? 'Der KI-Anbieter konnte keine bestätigte Antwort liefern.' : 'The AI provider did not return a confirmed response.';
      case 'UNCERTAIN':
      case 'IN_PROGRESS':
      case 'STORAGE':
        return de ? 'Ausgang nicht bestätigt. Status oder Verlauf prüfen; nicht erneut senden.' : 'Outcome unconfirmed. Check status or history; do not resend.';
      case 'LIMIT':
        return de ? 'Die Antwort wurde wegen einer Begrenzung nicht vollständig bestätigt.' : 'The response was not confirmed complete because of a limit.';
      case 'REFUSAL':
        return de ? 'Der Anbieter hat diese Anfrage abgelehnt.' : 'The provider declined this request.';
      case 'INVALID_RESPONSE':
        return de ? 'Der Anbieter lieferte keine gültige vollständige Antwort.' : 'The provider did not return a valid complete response.';
      default:
        return ApiError.fromDio(DioException(
          requestOptions: RequestOptions(),
          response: Response(requestOptions: RequestOptions(), statusCode: 503,
            data: {'detail': {'code': 'AI_$normalized'}}),
        )).message;
    }
  }
  String get _unconfirmedReply => SessionStore.instance.language == 'de'
      ? 'Antwort nicht bestätigt. Bitte prüfe die Historie, bevor du erneut sendest.'
      : 'Response unconfirmed. Please check history before sending again.';
  // Requests may finish after the authenticated subtree has been removed.
  // Every async result belongs only to this controller's lifetime.
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _clearActionDetails();
    _messages.clear();
    _sessions.clear();
    _chatSessionId = '';
    _isSending = false;
    _isLoadingHistory = false;
    _isOpeningChat = false;
    _isDeleting = false;
    _lastSendConfirmed = false;
    _error = null;
    super.dispose();
  }

  // ----------------------------------------------
  // State: Sessions + Messages
  // ----------------------------------------------
  final List<ChatSession> _sessions = [];
  final List<ChatMessage> _messages = [];

  bool _isSending = false;
  bool _isDeleting = false;
  bool _isOpeningChat = false;
  bool _lastSendConfirmed = false;
  bool get lastSendConfirmed => _lastSendConfirmed;
  bool _lastSendRejected = false;
  bool get lastSendRejected => _lastSendRejected;
  bool get isDeleting => _isDeleting;
  int _historyRequest = 0;
  int _openRequest = 0;
  bool _isLoadingHistory = false;
  String? _error;

  late String _chatSessionId;

  // ----------------------------------------------
  // Getters
  // ----------------------------------------------
  String get chatSessionId => _chatSessionId;

  List<ChatSession> get sessions =>
      List.unmodifiable(_sessions);

  List<ChatMessage> get messages =>
      List.unmodifiable(_messages);

  bool get isSending => _isSending;

  bool get isLoadingHistory =>
      _isLoadingHistory || _isOpeningChat;

  String? get error => _error;

  // ----------------------------------------------
  // Sicheres Dio Debug-Logging
  // ----------------------------------------------
  //
  // Niemals komplette DioExceptions loggen.
  // Darin könnten Request-Daten, Chat-Inhalte,
  // Header oder andere Nutzerdaten enthalten sein.
  void _debugDio(
    String source,
    DioException error,
  ) {
    if (!kDebugMode) return;

    debugPrint(
      '$source: '
      'status=${error.response?.statusCode ?? '-'}, '
      'type=${error.type}',
    );
  }

  // ----------------------------------------------
  // Sicheres generisches Debug-Logging
  // ----------------------------------------------
  //
  // Nur Exception-Typ.
  // Kein toString() und kein Stacktrace.
  void _debugErrorType(
    String source,
    Object error,
  ) {
    if (!kDebugMode) return;

    debugPrint(
      '$source: ${error.runtimeType}',
    );
  }

  // ----------------------------------------------
  // DAILY WELCOME
  // ----------------------------------------------
  Future<String> getDailyWelcome({bool reportErrors = false}) async {
    if (_inactive) return '';
    try {
      final welcome = await _repository.getDailyWelcome();
      return _inactive ? '' : welcome;
    } catch (_) {
      if (reportErrors && !_disposed) rethrow;
      // Kein scheinbar personalisierter Fallback.
      // Leerer String wird im HomeScreen als
      // neutraler Empty State dargestellt.
      return '';
    }
  }

  // ----------------------------------------------
  // INIT / LOAD
  // ----------------------------------------------
  Future<void> loadSessions() async {
    if (_inactive) return;
    final request = ++_historyRequest;
    _error = null;
    _isLoadingHistory = true;

    notifyListeners();

    try {
      if (_inactive || request != _historyRequest) return;
      final items = await _repository.listSessions();
      await _restorePending();
      if (_inactive || request != _historyRequest) return;

      _sessions
        ..clear()
        ..addAll(items);
    } on DioException catch (e) {
      if (_inactive || request != _historyRequest) return;
      _debugDio(
        'ChatController.loadSessions DioException',
        e,
      );

      _error =
          'history_load_failed';
    } catch (e) {
      if (_inactive || request != _historyRequest) return;
      _debugErrorType(
        'ChatController.loadSessions error',
        e,
      );

      _error =
          'history_load_failed';
    } finally {
      if (!_inactive && request == _historyRequest) {
        _isLoadingHistory = false;
        notifyListeners();
      }
    }
  }

  Future<void> openChat(
    String sessionId,
  ) async {
    if (_inactive || _isSending || _isDeleting) return;
    _clearActionDetails();
    _userNavigated = true;
    _selectedPendingAction = null;
    final request = ++_openRequest;

    _error = null;
    _lastSendConfirmed = false;
    _isOpeningChat = true;

    notifyListeners();

    try {
      if (_inactive || request != _openRequest) return;


      // Backend:
      // GET /v1/chat/sessions/{id}
      // → Messages inline
      final msgs =
          await _repository.getMessages(
        sessionId,
      );
      if (_inactive || request != _openRequest) return;

      if (!Env.localAi && !Env.offline) {
        await _restorePending();
        final actions = await _repository.sessionActions(sessionId);
        if (_inactive || request != _openRequest) return;
        final completed = actions.where((a) => a['state'] == 'completed' && a['id'] is String);
        if (completed.isNotEmpty) _detailsAction = completed.first['id'] as String;
        final unresolved = actions.where((a) => a['state'] == 'in_progress' || a['state'] == 'uncertain');
        for (final entry in unresolved) {
          final action = entry['id'] as String;
          await _pendingStore.save(_owner, action, sessionId);
          if (_inactive || request != _openRequest) return;
          if (!_pendingActions.any((e) => e['action'] == action && e['session'] == sessionId)) {
            _pendingActions.add({'action': action, 'session': sessionId});
          }
        }
        if (_pendingActions.any((e) => e['session'] == sessionId)) _error = _unconfirmedReply;
      }
      _chatSessionId = sessionId;
      _messages
        ..clear()
        ..addAll(msgs.map((message) => message.role == 'assistant'
            ? ChatMessage(
                id: message.id,
                role: message.role,
                text: _sanitizeAssistantText(message.text),
                createdAt: message.createdAt,
              )
            : message));
    } on DioException catch (e) {
      if (_inactive || request != _openRequest) return;
      _debugDio(
        'ChatController.openChat DioException',
        e,
      );

      _error =
          'chat_open_failed';
    } catch (e) {
      if (_inactive || request != _openRequest) return;
      _debugErrorType(
        'ChatController.openChat error',
        e,
      );

      _error =
          'chat_open_failed';
    } finally {
      if (!_inactive && request == _openRequest) {
        _isOpeningChat = false;
        notifyListeners();
      }
    }
  }

  // ----------------------------------------------
  // NEW CHAT (LOCAL ONLY)
  //
  // WICHTIG:
  // Kein POST /sessions im Backend.
  //
  // Die Session entsteht automatisch im Backend,
  // sobald send() mit chat_session_id aufgerufen wird.
  // ----------------------------------------------
  void newChat() {
    if (_inactive || _isSending || _isDeleting || hasPendingAction) return;
    if (!Env.localAi && !Env.offline && !_pendingReady) {
      _restorePending().then((_) {
        if (!_inactive) notifyListeners();
      }).catchError((_) {
        if (!_inactive) { _error = _unconfirmedReply; notifyListeners(); }
      });
      return;
    }
    _openNewChat();
  }

  /// User explicitly leaves the waiting view; the server action remains intact.
  void continueInNewChat() {
    if (_inactive || _isSending || _isDeleting || !hasPendingAction) return;
    _openNewChat();
  }

  void _openNewChat() {
    _clearActionDetails();
    _userNavigated = true;
    _selectedPendingAction = null;
    _openRequest++;
    _isOpeningChat = false;
    _lastSendConfirmed = false;

    _error = null;

    _messages.clear();

    _chatSessionId =
        _generateSessionId();

    notifyListeners();
  }

  /// Select a durable local identity even when the server has no session yet.
  void selectPendingAction(String action, String session) {
    if (_inactive || _isSending || _isDeleting ||
        !_pendingActions.any((e) => e['action'] == action && e['session'] == session)) {
      return;
    }
    _clearActionDetails();
    _userNavigated = true;
    _openRequest++;
    _isOpeningChat = false;
    _selectedPendingAction = action;
    _chatSessionId = session;
    _messages.clear();
    _lastSendConfirmed = false;
    _error = _unconfirmedReply;
    notifyListeners();
  }

  // ----------------------------------------------
  // DELETE CHAT
  // ----------------------------------------------
  Future<bool> deleteChat(String sessionId) async {
    if (_inactive || _isSending || _isDeleting) return false;
    _openRequest++;
    _isOpeningChat = false;
    _isDeleting = true;
    _error = null;
    notifyListeners();
    try {
      await _repository.deleteSession(sessionId);
      if (_inactive) return false;
      _sessions.removeWhere((session) => session.id == sessionId);
      if (_chatSessionId == sessionId) {
        _clearActionDetails();
        _openRequest++;
        _isOpeningChat = false;
        _lastSendConfirmed = false;
        _messages.clear();
        _chatSessionId = _generateSessionId();
      }
      await loadSessions();
      return !_inactive;
    } catch (_) {
      if (!_inactive) _error = 'delete_unconfirmed';
      return false;
    } finally {
      if (!_inactive) { _isDeleting = false; notifyListeners(); }
    }
  }

  // ----------------------------------------------
  // SEND
  // ----------------------------------------------
  Future<void> send(
    String text,
  ) async {
    final trimmed = text.trim();

    if (_inactive || Env.offline ||
        trimmed.isEmpty ||
        _isSending || _isDeleting || isLoadingHistory) {
      return;
    }

    _lastSendRejected = false;
    _isSending = true;
    try {
      if (!Env.localAi) await _restorePending();
    } catch (_) {
      if (!_inactive) {
        _error = _unconfirmedReply;
        _isSending = false;
        notifyListeners();
      }
      return;
    }
    if (_inactive) return;
    if (hasPendingAction) {
      _isSending = false;
      await checkPendingAction();
      return;
    }
    _error = null;
    _lastSendConfirmed = false;
    _clearActionDetails();

    // Safety:
    // Falls aus irgendeinem Grund keine
    // Session-ID vorhanden ist.
    if (_chatSessionId.trim().isEmpty) {
      _chatSessionId =
          _generateSessionId();
    }

    final userMsg = ChatMessage(
      id: UniqueKey().toString(),
      role: 'user',
      text: trimmed,
      createdAt: DateTime.now(),
    );

    _messages.add(userMsg);

    final typingMsg = ChatMessage(
      id: UniqueKey().toString(),
      role: 'assistant',
      text: '…',
      createdAt: DateTime.now(),
    );

    _messages.add(typingMsg);

    notifyListeners();

    String? action;
    final sendSession = _chatSessionId;
    try {
      if (_inactive) return;
      if (hasPendingAction) {
        _messages.removeWhere((m) => m.id == typingMsg.id || m.id == userMsg.id);
        _error = _unconfirmedReply;
        return;
      }
      action = _generateSessionId();
      if (!Env.localAi) {
        await _pendingStore.save(_owner, action, _chatSessionId);
        if (_inactive) return;
        _pendingActions.add({'action': action, 'session': _chatSessionId});
      }
      final reply = await _repository.sendUserMessage(
        text: trimmed,
        chatSessionId: _chatSessionId,
        actionId: action,
      );
      if (_inactive) return;

      final cleanText =
          _sanitizeAssistantText(
        reply.text,
      );

      final cleanReply = ChatMessage(
        id: reply.id,
        role: reply.role,
        text: cleanText,
        createdAt: reply.createdAt,
      );

      final idx =
          _messages.indexWhere(
        (message) =>
            message.id == typingMsg.id,
      );

      if (idx >= 0) {
        _messages[idx] =
            cleanReply;
      } else {
        _messages.add(
          cleanReply,
        );
      }

      if (!Env.localAi) await _pendingStore.remove(_owner, action, _chatSessionId);
      if (_inactive) return;
      _pendingActions.removeWhere((e) => e['action'] == action && e['session'] == _chatSessionId);
      _lastSendConfirmed = true;
      if (!Env.localAi) {
        _detailsAction = action;
        _applyActionDetails({'result': {'memory_write_status': reply.memoryWriteStatus}});
      }
      // Nach dem Senden Sessions neu laden.
      // title / updated_at kommen aus der DB.
      await loadSessions();
    } on DioException catch (e) {
      if (_inactive) return;
      _debugDio(
        'ChatController.send DioException',
        e,
      );

      final apiError =
          ApiError.fromDio(e);

      final body = e.response?.data;
      final detail = body is Map ? body['detail'] : null;
      final code = detail is Map ? detail['code'] : (body is Map ? body['code'] : null);
      const terminal = {'AI_BUDGET', 'AI_AI_DISABLED', 'AI_PRICING', 'AI_PROVIDER',
        'AI_LIMIT', 'AI_REFUSAL', 'AI_INVALID_RESPONSE', 'AI_ACTION_REQUIRED', 'AI_ACTION_CONFLICT'};
      if (!Env.localAi && terminal.contains(code)) {
        try {
          if (action != null) await _pendingStore.remove(_owner, action, sendSession);
          if (_inactive) return;
          _pendingActions.removeWhere((e) => e['action'] == action && e['session'] == sendSession);
        } catch (_) { /* Keep the pending ID if durable local cleanup fails. */ }
      }
      _lastSendRejected = (code == 'AI_PRICING' || code == 'AI_BUDGET') &&
          !hasPendingAction;
      _error = _lastSendRejected
          ? (SessionStore.instance.language == 'de'
              ? 'Deine Nachricht konnte nicht beantwortet werden. Bitte versuche es später erneut.'
              : 'Your message could not be answered. Please try again later.')
          : code is String && code.startsWith('AI_') ? _actionError(code) : apiError.message;
      if ((apiError.type == ApiErrorType.network || apiError.type == ApiErrorType.timeout)) {
        _error = SessionStore.instance.language == 'de'
            ? 'Verbindung unterbrochen oder Zeitüberschreitung. Ausgang unklar; nicht erneut senden. Historie und lokalen Status prüfen.'
            : 'Connection interrupted or timed out. Outcome unknown; do not resend. Check history and status.';
      }

      _messages.removeWhere((message) => message.id == typingMsg.id);
    } catch (e) {
      if (_inactive) return;
      _debugErrorType(
        'ChatController.send unknown error',
        e,
      );

      _error =
          'Es ist ein unerwarteter Fehler aufgetreten.';

      _messages.removeWhere((message) => message.id == typingMsg.id);
    } finally {
      if (!_inactive) {
        _isSending = false;
        notifyListeners();
      }
    }
  }

  // ----------------------------------------------
  // ERROR
  // ----------------------------------------------
  void clearError() {
    if (_inactive) return;
    _error = null;

    notifyListeners();
  }

  // ----------------------------------------------
  // OUTPUT FILTER
  // ----------------------------------------------
  String _sanitizeAssistantText(
    String raw,
  ) {
    var text = raw;

    text = text.replaceAll(
      RegExp(
        r'ID:\s*CLARIFY:[A-Za-z0-9+/=_-]+',
      ),
      '',
    );

    text = text.replaceAll(
      RegExp(
        r'^ID:\s*.*$',
        multiLine: true,
      ),
      '',
    );

    text = text.replaceAll(
      RegExp(r'\n{3,}'),
      '\n\n',
    );

    return text.trim();
  }

  // ----------------------------------------------
  // UUID v4 (no extra package)
  // ----------------------------------------------
  String _generateSessionId() {
    final rand =
        Random.secure();

    String hex(
      int value,
      int width,
    ) =>
        value
            .toRadixString(16)
            .padLeft(width, '0');

    // JavaScript bitwise shifts are 32-bit; 1 << 32 becomes zero on web.
    const uint32Range = 0x100000000;

    final a =
        hex(
      rand.nextInt(uint32Range),
      8,
    );

    final b =
        hex(
      rand.nextInt(1 << 16),
      4,
    );

    final c =
        hex(
      0x4000 |
          rand.nextInt(1 << 12),
      4,
    );

    final d =
        hex(
      0x8000 |
          rand.nextInt(1 << 14),
      4,
    );

    final e =
        hex(
          rand.nextInt(uint32Range),
          8,
        ) +
        hex(
          rand.nextInt(1 << 16),
          4,
        );

    return '$a-$b-$c-$d-$e';
  }
}
