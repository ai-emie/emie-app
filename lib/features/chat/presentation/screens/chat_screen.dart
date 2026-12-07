// ===============================================
// Emie • Chat Screen
// Theme-aware Chat UI
// Pfad: lib/features/chat/presentation/screens/chat_screen.dart
// ===============================================

import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../../core/localization/app_localizations.dart';
import '../../../../core/config/env.dart';
import '../../../../core/localization/b2_text.dart';
import '../../../../data/chat/chat_models.dart';
import '../../../../data/capabilities/capabilities.dart';
import '../../../../data/chat/chat_session_models.dart';
import '../../../../shared/widgets/emie_app_bar.dart';
import '../../controller/chat_controller.dart';

import '../widgets/chat_input_bar.dart';
import '../widgets/windows_chat_status.dart';
import '../widgets/emie_response_card.dart';
import '../widgets/emie_typing_line.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatViewState();
}

class _ChatViewState extends State<ChatScreen> {
  final TextEditingController _textController = TextEditingController();

  final ScrollController _scrollController = ScrollController();

  int _lastMessageCount = 0;
  String? _uiHint;
  bool _uiHintIsAvailability = false;
  String? _pendingHintSession;
  bool _p3Ready = false;
  CapabilitySnapshot? _capabilities;
  bool _checkingCapabilities = false;

  Future<void> _refreshCapabilities() async {
    if (_checkingCapabilities || !Env.publicRequested) return;
    setState(() => _checkingCapabilities = true);
    final value = await CapabilityService().refresh();
    if (!mounted) return;
    setState(() {
      _capabilities = value;
      _checkingCapabilities = false;
      // The status row below reflects the new result, including failures. A
      // previous send-time availability message no longer describes it.
      if (_uiHintIsAvailability) {
        _uiHint = null;
        _uiHintIsAvailability = false;
      }
    });
  }

  bool get _canGenerate => !Env.publicRequested || (_capabilities?.allows('ai_generation') == true);
  String _availabilityMessage(BuildContext context) {
    final reason = _capabilities?.reason('ai_generation');
    if (reason == 'ai_disabled') {
      return _t(context, de: 'KI-Antworten sind derzeit ausgeschaltet.', en: 'AI responses are currently disabled.');
    }
    if (reason == 'pricing_unavailable') {
      return _t(context, de: 'Für KI-Antworten liegt keine aktuelle Preisfreigabe vor.', en: 'Current AI pricing is not confirmed.');
    }
    return _t(context, de: 'KI-Freigabe oder Preisstatus nicht bestätigt.', en: 'AI availability or pricing is unconfirmed.');
  }

  @override
  void initState() {
    super.initState();

    Future.microtask(() async {
      if (!mounted) return;

      final chat = context.read<ChatController>();
      // Availability is an independent hint; a stalled GET must not delay history.
      if (Env.publicRequested) _refreshCapabilities();
      if (chat.sessions.isEmpty) {
        await chat.loadSessions();
      }
    });
  }

  @override
  void dispose() {
    _textController.dispose();
    _scrollController.dispose();

    super.dispose();
  }

  // ===============================================
  // SEND
  // ===============================================

  Future<void> _send(
    BuildContext context,
  ) async {
    final chat = context.read<ChatController>();

    final text = _textController.text.trim();

    if (Env.publicRequested && !_canGenerate) {
      setState(() {
        _pendingHintSession = null;
        _uiHint = _availabilityMessage(context);
        _uiHintIsAvailability = true;
      });
      return;
    }

    if (Env.offline || (Env.p3 && !_p3Ready) || text.isEmpty || chat.isSending || chat.isLoadingHistory || chat.isDeleting) {
      return;
    }

    // Tastatur nach dem Senden schließen.
    FocusScope.of(context).unfocus();

    setState(
      () { _uiHint = null; _uiHintIsAvailability = false; _pendingHintSession = null; },
    );

    final sendSession = chat.chatSessionId;
    _textController.clear();

    await chat.send(text);

    if (!mounted) return;

    final err = chat.error;
    if (chat.lastSendRejected && !chat.hasPendingAction &&
        chat.chatSessionId == sendSession && _textController.text.isEmpty) {
      _textController.text = text;
    }

    if (err != null && !chat.lastSendConfirmed && chat.hasPendingAction) {
      setState(
        () { _pendingHintSession = chat.chatSessionId; _uiHintIsAvailability = false; _uiHint = _t(
          context,
          de: 'Ausgang nicht bestätigt. Bitte erst die Historie prüfen, bevor du erneut sendest.',
          en: 'Outcome unconfirmed. Check history before sending again.',
        ); },
      );
    }
  }

  Future<void> _checkPendingAction() async {
    final chat = context.read<ChatController>();
    final session = chat.chatSessionId;
    await chat.checkPendingAction();
    if (!mounted) return;
    if (_pendingHintSession != null && !_uiHintIsAvailability &&
        _pendingHintSession == session && chat.chatSessionId == session &&
        chat.lastSendConfirmed && !chat.hasPendingAction && chat.error == null) {
      setState(() {
        _uiHint = null;
        _pendingHintSession = null;
      });
    }
  }

  // ===============================================
  // NEW CHAT
  // ===============================================

  Future<void> _handleNewChat(
    BuildContext context,
  ) async {
    final chat = context.read<ChatController>();

    if (chat.isSending) {
      setState(
        () { _pendingHintSession = null; _uiHintIsAvailability = false; _uiHint = _t(
          context,
          de: 'Bitte kurz warten…',
          en: 'Please wait…',
        ); },
      );

      return;
    }

    if (chat.hasPendingAction) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(_t(context, de: 'In neuem Chat weiterarbeiten', en: 'Continue in a new chat')),
          content: Text(_t(context,
            de: 'Der Ausgang der bisherigen Anfrage ist weiterhin unklar. Sie wird nicht erneut gesendet. Du kannst ihren Status im ursprünglichen Chat prüfen.',
            en: 'The outcome of the previous request is still unclear. It will not be sent again. You can check its status in the original chat.')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(_t(context, de: 'Abbrechen', en: 'Cancel'))),
            TextButton(onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(_t(context, de: 'In neuem Chat weiterarbeiten', en: 'Continue in a new chat'))),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      chat.continueInNewChat();
      _textController.clear();
    } else {
      chat.newChat();
    }

    if (!mounted) return;

    setState(
      () { _uiHint = null; _uiHintIsAvailability = false; _pendingHintSession = null; },
    );
  }

  Future<void> _showPendingActions(BuildContext context, ChatController chat) async {
    await showDialog<void>(context: context, builder: (dialogContext) => AlertDialog(
      title: Text(_t(context, de: 'Offene Anfragen', en: 'Pending requests')),
      content: SizedBox(width: double.maxFinite, child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: chat.pendingActions.map((entry) =>
          ListTile(
            title: Text('${_t(context, de: 'Anfrage', en: 'Request')}: ${entry['action']}'),
            subtitle: Text('${_t(context, de: 'Chat', en: 'Chat')}: ${entry['session']}'),
            onTap: () {
              chat.selectPendingAction(entry['action']!, entry['session']!);
              Navigator.pop(dialogContext);
            },
          )).toList()),
      )),
      actions: [TextButton(onPressed: () => Navigator.pop(dialogContext),
        child: Text(_t(context, de: 'Schließen', en: 'Close')))],
    ));
  }

  String _memoryStatus(BuildContext context, String status) {
    switch (status) {
      case 'confirmed_items':
        return _t(context, de: 'Erinnerung: mindestens ein Eintrag bestätigt.', en: 'Memory: at least one entry confirmed.');
      case 'partially_confirmed':
        return _t(context, de: 'Erinnerung: teilweise bestätigt; weitere Änderungen unklar.', en: 'Memory: partly confirmed; other changes unconfirmed.');
      case 'no_confirmation':
      case 'not_observed':
        return _t(context, de: 'Erinnerung: keine Änderung bestätigt.', en: 'Memory: no change confirmed.');
      case 'unconfirmed':
        return _t(context, de: 'Erinnerung: Ausgang nicht bestätigt.', en: 'Memory: outcome unconfirmed.');
      case 'rolled_back':
        return _t(context, de: 'Erinnerung: Änderung zurückgerollt.', en: 'Memory: change rolled back.');
      default:
        return _t(context, de: 'Erinnerungsstatus: unbekannt.', en: 'Memory status: unknown.');
    }
  }

  String _backgroundStatus(BuildContext context, String status, String? reason) {
    switch (status) {
      case 'skipped':
        switch (reason) {
          case 'ai_disabled':
            return _t(context, de: 'Hintergrundverarbeitung: KI ist ausgeschaltet.', en: 'Background processing: AI is disabled.');
          case 'memory_forbidden':
            return _t(context, de: 'Hintergrundverarbeitung: auf deinen Wunsch nicht gespeichert.', en: 'Background processing: not saved at your request.');
          case 'memory_input_unsafe':
          case 'memory_safety_unavailable':
          case 'legacy_guard':
            return _t(context, de: 'Hintergrundverarbeitung: aus Sicherheitsgründen übersprungen.', en: 'Background processing: skipped for safety.');
          case 'stale_memory':
            return _t(context, de: 'Hintergrundverarbeitung: Erinnerung wurde inzwischen geändert.', en: 'Background processing: memory changed in the meantime.');
          case 'source_unavailable':
            return _t(context, de: 'Hintergrundverarbeitung: Quelle nicht mehr verfügbar.', en: 'Background processing: source no longer available.');
          case 'budget_or_emergency':
            return _t(context, de: 'Hintergrundverarbeitung: durch eine Grenze oder Sperre übersprungen.', en: 'Background processing: skipped due to a limit or safety stop.');
          case 'user_unavailable':
            return _t(context, de: 'Hintergrundverarbeitung: Konto nicht verfügbar.', en: 'Background processing: account unavailable.');
          case 'empty_input':
            return _t(context, de: 'Hintergrundverarbeitung: keine Eingabe.', en: 'Background processing: no input.');
        }
        return _t(context, de: 'Hintergrundverarbeitung: übersprungen.', en: 'Background processing: skipped.');
      case 'started':
        return _t(context, de: 'Hintergrundverarbeitung: begonnen; Abschluss nicht bestätigt.', en: 'Background processing: started; completion unconfirmed.');
      case 'no_change':
        return _t(context, de: 'Hintergrundverarbeitung: abgeschlossen, keine Änderung.', en: 'Background processing: completed, no change.');
      case 'memory_saved':
        return _t(context, de: 'Hintergrundverarbeitung: Erinnerungsänderung bestätigt.', en: 'Background processing: memory change confirmed.');
      case 'failed':
        return _t(context, de: 'Hintergrundverarbeitung: fehlgeschlagen.', en: 'Background processing: failed.');
      case 'uncertain':
        return _t(context, de: 'Hintergrundverarbeitung: Ausgang unklar.', en: 'Background processing: outcome uncertain.');
      default:
        return _t(context, de: 'Hintergrundstatus: unbekannt.', en: 'Background status: unknown.');
    }
  }

  // ===============================================
  // AUTO SCROLL
  // ===============================================

  void _autoScrollIfNeeded(
    int currentCount,
  ) {
    if (currentCount == _lastMessageCount) {
      return;
    }

    _lastMessageCount = currentCount;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) {
        return;
      }

      final max = _scrollController.position.maxScrollExtent;

      _scrollController.animateTo(
        max + 160,
        duration: const Duration(
          milliseconds: 260,
        ),
        curve: Curves.easeOutCubic,
      );
    });
  }

  // ===============================================
  // BUILD
  // ===============================================

  @override
  Widget build(
    BuildContext context,
  ) {
    final l10n = context.l10n;

    final chat = context.watch<ChatController>();

    final isDark = Theme.of(context).brightness == Brightness.dark;

    final c = _ChatColors(
      isDark: isDark,
    );

    _autoScrollIfNeeded(
      chat.messages.length,
    );

    return Scaffold(
      backgroundColor: c.bg,
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: c.gradient,
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: Stack(
          children: [
            _ChatLuxuryBackground(
              colors: c,
            ),
            SafeArea(
              child: Column(
                children: [
                  if (Env.offline) const Padding(
                    padding: EdgeInsets.all(8),
                    child: Text('Lokale Offline-Entwicklung · echte KI nicht freigegeben'),
                  ),
                  if (Env.p1) const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text('Lokale Entwicklung · echte API-Kosten · Kontingent: Terminal status'),
                  ),
                  if (Env.p3) WindowsChatStatus(onReady: (ready) {
                    if (mounted && ready != _p3Ready) setState(() => _p3Ready = ready);
                  }),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      22,
                      18,
                      22,
                      14,
                    ),
                    child: EmieAppBar(
                      section: 'chat',
                      icon: Icons.history_rounded,
                      onIconTap: () => _showChatListSheet(
                        context,
                        c,
                      ),
                    ),
                  ),
                  Expanded(
                    child: chat.messages.isEmpty
                        ? _buildEmptyChat(
                            c,
                          )
                        : _buildMessageList(
                            chat: chat,
                            colors: c,
                          ),
                  ),
                  if (chat.isLoadingHistory || chat.isDeleting) const LinearProgressIndicator(),
                  if (chat.lastSendConfirmed) Padding(padding: const EdgeInsets.symmetric(horizontal: 22),
                    child: Text(_t(context, de: 'Nachrichten gespeichert.', en: 'Messages saved.'))),
                  if (chat.hasActionDetails) Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 22),
                    child: Column(children: [
                      Text(_memoryStatus(context, chat.memoryWriteStatus)),
                      Text(_backgroundStatus(context, chat.backgroundStatus, chat.backgroundReason)),
                      TextButton(
                        onPressed: chat.isCheckingActionDetails ? null : chat.checkActionDetails,
                        child: Text(_t(context, de: 'Speicherstatus prüfen', en: 'Check memory status'))),
                    ]),
                  ),
                  if (chat.error != null) Padding(padding: const EdgeInsets.symmetric(horizontal: 22),
                    child: Text(chat.error == 'history_load_failed'
                      ? _t(context, de: 'Historie nicht aktuell. Bitte neu laden.', en: 'History is not up to date. Please reload.')
                      : chat.error == 'chat_open_failed'
                        ? _t(context, de: 'Gespräch konnte nicht geöffnet werden. Bitte erneut versuchen.', en: 'Could not open conversation. Please try again.')
                        : chat.error!)),
                  if (chat.pendingActions.isNotEmpty) TextButton(
                    onPressed: chat.isSending ? null : () => _showPendingActions(context, chat),
                    child: Text(_t(context, de: 'Offene Anfragen', en: 'Pending requests'))),
                  if (chat.hasPendingAction) Wrap(alignment: WrapAlignment.center, children: [
                    TextButton(onPressed: chat.isSending ? null : _checkPendingAction,
                      child: Text(_t(context, de: 'Antwortstatus prüfen', en: 'Check response status'))),
                    TextButton(onPressed: chat.isSending ? null : () => _handleNewChat(context),
                      child: Text(_t(context, de: 'In neuem Chat weiterarbeiten', en: 'Continue in a new chat'))),
                  ]),
                  if (_uiHint != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        20,
                        0,
                        20,
                        8,
                      ),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          _uiHint!,
                          style: TextStyle(
                            color: c.muted,
                            fontSize: 12,
                            fontFamily: 'Inter',
                          ),
                        ),
                      ),
                    ),
                  if (Env.publicRequested && _canGenerate && _capabilities?.pricingCode == 'partial')
                    Padding(padding: const EdgeInsets.symmetric(horizontal: 22),
                      child: Text(_t(context, de: 'Für manche Modelle fehlt eine aktuelle Preisprüfung; einzelne Anfragen können gesperrt sein.', en: 'Pricing is unconfirmed for some models; individual requests may be blocked.'))),
                  if (Env.publicRequested && !_canGenerate)
                    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Flexible(child: Text(_availabilityMessage(context))),
                      TextButton(onPressed: _checkingCapabilities ? null : _refreshCapabilities,
                        child: Text(_t(context, de: 'Status prüfen', en: 'Check status'))),
                    ]),
                  ChatInputBar(
                    enabled: _canGenerate && !chat.hasPendingAction && !Env.offline && (!Env.p3 || _p3Ready) && !chat.isSending && !chat.isLoadingHistory && !chat.isDeleting,
                    controller: _textController,
                    onSend: () => _send(context),
                    onSnack: (_) {},
                    surface: c.surface,
                    border: c.border,
                    textPrimary: c.text,
                    textSecondary: c.muted,
                    bg: c.bg,
                    hintText: l10n.askEmie,
                    attachHintText: _t(
                      context,
                      de: 'Anhänge sind aktuell nicht verfügbar.',
                      en: 'Attachments are not available yet.',
                    ),
                  ),
                  const SizedBox(
                    height: 88,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ===============================================
  // EMPTY CHAT
  // ===============================================

  Widget _buildEmptyChat(
    _ChatColors c,
  ) {
    return ListView(
      controller: _scrollController,
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        22,
        56,
        22,
        20,
      ),
      children: [
        Text(
          _t(
            context,
            de: 'Neuer Chat.',
            en: 'New chat.',
          ),
          style: TextStyle(
            color: c.text.withOpacity(0.94),
            fontSize: 25,
            height: 1.18,
            fontWeight: FontWeight.w400,
            letterSpacing: -0.2,
            fontFamily: 'Inter',
          ),
        ),
      ],
    );
  }

  // ===============================================
  // MESSAGE LIST
  // ===============================================

  Widget _buildMessageList({
    required ChatController chat,
    required _ChatColors colors,
  }) {
    return ListView.builder(
      controller: _scrollController,
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        18,
        18,
        18,
        20,
      ),
      itemCount: chat.messages.length,
      itemBuilder: (
        context,
        index,
      ) {
        final ChatMessage msg = chat.messages[index];

        final text = msg.text;

        final isUser = msg.role == 'user';

        final messageKey = ValueKey(
          '${msg.role}_${msg.text.hashCode}_$index',
        );

        // ---------------------------------------
        // TYPING STATE
        // ---------------------------------------

        if (!isUser && text.trim() == '…') {
          return KeyedSubtree(
            key: messageKey,
            child: EmieTypingLine(
              surface: colors.surface,
              border: colors.border,
              textSecondary: colors.muted,
            ),
          );
        }

        // ---------------------------------------
        // USER MESSAGE
        // ---------------------------------------

        if (isUser) {
          return KeyedSubtree(
            key: messageKey,
            child: _UserPlainMessage(
              text: text,
              colors: colors,
            ),
          );
        }

        // ---------------------------------------
        // ASSISTANT MESSAGE
        // ---------------------------------------

        return KeyedSubtree(
          key: messageKey,
          child: EmieResponseCard(
            markdown: text,
            bg: colors.bg,
            surface: colors.surface,
            border: colors.border,
            textPrimary: colors.text,
            textSecondary: colors.muted,
          ),
        );
      },
    );
  }

  // ===============================================
  // CHAT HISTORY SHEET
  // ===============================================

  void _showChatListSheet(
    BuildContext context,
    _ChatColors c,
  ) {
    String searchQuery = '';
    context.read<ChatController>().loadSessions();

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (
        sheetContext,
      ) {
        return StatefulBuilder(
          builder: (
            sheetContext,
            setSheetState,
          ) {
            return Consumer<ChatController>(
              builder: (
                context,
                chat,
                _,
              ) {
                final query = searchQuery.trim().toLowerCase();

                // Nur Sessions mit valider ID
                // können geöffnet/gelöscht werden.
                final validSessions = chat.sessions
                    .where(
                      (session) => session.id.trim().isNotEmpty,
                    )
                    .toList();

                // Suche primär über echten Backend-Titel.
                // ID bleibt zusätzlich als technischer
                // Suchanker möglich.
                final sessions = validSessions.where((session) {
                  if (query.isEmpty) {
                    return true;
                  }

                  final title = session.title.trim().toLowerCase();

                  final id = session.id.trim().toLowerCase();

                  return title.contains(
                        query,
                      ) ||
                      id.contains(
                        query,
                      );
                }).toList();

                return ClipRRect(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(26),
                  ),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(
                      sigmaX: 18,
                      sigmaY: 18,
                    ),
                    child: Container(
                      height: MediaQuery.of(
                            context,
                          ).size.height *
                          0.72,
                      padding: const EdgeInsets.fromLTRB(
                        20,
                        18,
                        20,
                        24,
                      ),
                      decoration: BoxDecoration(
                        color: c.sheet,
                        border: Border(
                          top: BorderSide(
                            color: c.border,
                            width: 0.7,
                          ),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // -----------------------------
                          // HEADER
                          // -----------------------------

                          Row(
                            children: [
                              Text(
                                _t(
                                  context,
                                  de: 'Chats',
                                  en: 'Chats',
                                ),
                                style: TextStyle(
                                  color: c.goldText,
                                  fontSize: 24,
                                  fontWeight: FontWeight.w400,
                                  letterSpacing: 0.2,
                                  fontFamily: 'Inter',
                                ),
                              ),
                              const Spacer(),
                              IconButton(
                                tooltip: _t(context, de: 'Neuer Chat', en: 'New chat'),
                                onPressed: () {
                                  Navigator.of(
                                    sheetContext,
                                  ).pop();

                                  _handleNewChat(
                                    context,
                                  );
                                },
                                icon: Icon(
                                  Icons.add_rounded,
                                  color: c.goldText.withOpacity(
                                    0.82,
                                  ),
                                ),
                              ),
                            ],
                          ),

                          const SizedBox(
                            height: 16,
                          ),

                          // -----------------------------
                          // SEARCH
                          // -----------------------------

                          Container(
                            height: 46,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                            ),
                            decoration: BoxDecoration(
                              color: c.surface,
                              borderRadius: BorderRadius.circular(
                                18,
                              ),
                              border: Border.all(
                                color: c.border,
                                width: 0.7,
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.search_rounded,
                                  color: c.muted,
                                  size: 19,
                                ),
                                const SizedBox(
                                  width: 10,
                                ),
                                Expanded(
                                  child: TextField(
                                    onChanged: (value) => setSheetState(
                                      () {
                                        searchQuery = value;
                                      },
                                    ),
                                    style: TextStyle(
                                      color: c.text,
                                      fontSize: 14,
                                      fontFamily: 'Inter',
                                    ),
                                    decoration: InputDecoration(
                                      hintText: _t(
                                        context,
                                        de: 'Chats suchen...',
                                        en: 'Search chats...',
                                      ),
                                      hintStyle: TextStyle(
                                        color: c.muted,
                                        fontSize: 14,
                                        fontFamily: 'Inter',
                                      ),
                                      border: InputBorder.none,
                                      isCollapsed: true,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),

                          const SizedBox(
                            height: 18,
                          ),

                          // -----------------------------
                          // CONTENT
                          // -----------------------------

                          Expanded(
                            child: _buildChatHistoryContent(
                              context: context,
                              chat: chat,
                              sessions: sessions,
                              query: query,
                              colors: c,
                              closeSheet: () {
                                Navigator.of(
                                  sheetContext,
                                ).pop();
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  // ===============================================
  // CHAT HISTORY CONTENT
  // ===============================================

  Widget _buildChatHistoryContent({
    required BuildContext context,
    required ChatController chat,
    required List<ChatSession> sessions,
    required String query,
    required _ChatColors colors,
    required VoidCallback closeSheet,
  }) {
    // Beim initialen Laden nicht fälschlich
    // einen Empty State anzeigen.
    if (chat.isLoadingHistory && chat.sessions.isEmpty) {
      return Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(
            strokeWidth: 1.8,
            color: colors.goldText,
          ),
        ),
      );
    }

    if (chat.error != null && !chat.isLoadingHistory) {
      return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Text(_t(context, de: 'Historie nicht aktuell. Bitte erneut laden.', en: 'History is not up to date. Please reload.')),
        TextButton(onPressed: chat.loadSessions, child: Text(_t(context, de: 'Erneut laden', en: 'Reload'))),
      ]);
    }
    if (sessions.isEmpty) {
      final hasSearch = query.isNotEmpty;

      return Center(
        child: Text(
          _t(
            context,
            de: hasSearch
                ? 'Keine passenden Chats gefunden.'
                : 'Noch keine gespeicherten Chats.',
            en: hasSearch ? 'No matching chats found.' : 'No saved chats yet.',
          ),
          textAlign: TextAlign.center,
          style: TextStyle(
            color: colors.muted,
            fontSize: 14,
            fontFamily: 'Inter',
          ),
        ),
      );
    }

    return ListView.separated(
      physics: const BouncingScrollPhysics(),
      itemCount: sessions.length,
      separatorBuilder: (_, __) => const SizedBox(
        height: 10,
      ),
      itemBuilder: (
        context,
        index,
      ) {
        final session = sessions[index];

        final title = _sessionTitle(
          context,
          session,
        );

        final subtitle = _formatSessionTimestamp(
          context,
          session.updatedAt ?? session.createdAt,
        );

        return _ChatHistoryItem(
          title: title,
          subtitle: subtitle,
          colors: colors,
          onTap: () async {
            closeSheet();

            await chat.openChat(
              session.id,
            );
          },
          onDelete: () async {
            if (chat.isDeleting || !await b2Confirm(context, 'Gespräch endgültig löschen?', 'Permanently delete conversation?')) return;
            if (!context.mounted) return;
            final confirmed = await chat.deleteChat(session.id);
            if (!context.mounted) return;
            b2Notice(context, confirmed ? 'Gespräch gelöscht.' : 'Löschen nicht bestätigt. Bitte Historie neu laden.',
              confirmed ? 'Conversation deleted.' : 'Deletion unconfirmed. Please reload history.');
          },
        );
      },
    );
  }

  // ===============================================
  // SESSION TITLE
  // ===============================================

  String _sessionTitle(
    BuildContext context,
    ChatSession session,
  ) {
    final title = session.title.trim();

    if (title.isNotEmpty) {
      return title;
    }

    // Neutraler UI-Zustand.
    // Kein erfundener Chat-Inhalt.
    return _t(
      context,
      de: 'Chat ohne Titel',
      en: 'Untitled chat',
    );
  }

  // ===============================================
  // SESSION TIMESTAMP
  // ===============================================

  String? _formatSessionTimestamp(
    BuildContext context,
    DateTime? value,
  ) {
    if (value == null) {
      return null;
    }

    final local = value.toLocal();

    final now = DateTime.now();

    final today = DateTime(
      now.year,
      now.month,
      now.day,
    );

    final messageDay = DateTime(
      local.year,
      local.month,
      local.day,
    );

    final yesterday = today.subtract(
      const Duration(
        days: 1,
      ),
    );

    final time = '${_twoDigits(local.hour)}:'
        '${_twoDigits(local.minute)}';

    if (messageDay == today) {
      return _t(
        context,
        de: 'Heute, $time',
        en: 'Today, $time',
      );
    }

    if (messageDay == yesterday) {
      return _t(
        context,
        de: 'Gestern, $time',
        en: 'Yesterday, $time',
      );
    }

    final language = Localizations.localeOf(
      context,
    ).languageCode;

    if (language == 'de') {
      return '${_twoDigits(local.day)}.'
          '${_twoDigits(local.month)}.'
          '${local.year}, $time';
    }

    return '${local.year}-'
        '${_twoDigits(local.month)}-'
        '${_twoDigits(local.day)}, '
        '$time';
  }

  String _twoDigits(
    int value,
  ) {
    return value.toString().padLeft(
          2,
          '0',
        );
  }

  // ===============================================
  // LOCAL TEXT
  // ===============================================

  String _t(
    BuildContext context, {
    required String de,
    required String en,
  }) {
    final code = Localizations.localeOf(
      context,
    ).languageCode;

    return code == 'de' ? de : en;
  }
}

// ===============================================
// COLORS
// ===============================================

class _ChatColors {
  const _ChatColors({
    required this.isDark,
  });

  final bool isDark;

  Color get bg => isDark ? const Color(0xFF050307) : const Color(0xFFF4F1EA);

  Color get bg2 => isDark ? const Color(0xFF0A0712) : const Color(0xFFFFFBF3);

  Color get surface =>
      isDark ? const Color(0xFF141312) : const Color(0xFFFCF8F1);

  Color get text => isDark ? Colors.white : const Color(0xFF17130C);

  Color get muted => isDark ? const Color(0xFF8E8B85) : const Color(0xFF736B5F);

  Color get goldText =>
      isDark ? const Color(0xFFFCF6BA) : const Color(0xFF8A6117);

  Color get amber => isDark ? const Color(0xFFFFC96B) : const Color(0xFFB88922);

  Color get border => goldText.withOpacity(
        isDark ? 0.16 : 0.22,
      );

  Color get sheet => isDark
      ? Colors.black.withOpacity(
          0.88,
        )
      : const Color(
          0xFFFFFBF3,
        ).withOpacity(
          0.94,
        );

  List<Color> get gradient => [
        bg,
        bg2,
        bg,
      ];
}

// ===============================================
// BACKGROUND
// ===============================================

class _ChatLuxuryBackground extends StatelessWidget {
  const _ChatLuxuryBackground({
    required this.colors,
  });

  final _ChatColors colors;

  @override
  Widget build(
    BuildContext context,
  ) {
    return Stack(
      children: [
        Positioned(
          top: -100,
          right: -130,
          child: Container(
            width: 330,
            height: 330,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  colors.amber.withOpacity(
                    colors.isDark ? 0.10 : 0.14,
                  ),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ===============================================
// USER MESSAGE
// ===============================================

class _UserPlainMessage extends StatelessWidget {
  const _UserPlainMessage({
    required this.text,
    required this.colors,
  });

  final String text;
  final _ChatColors colors;

  @override
  Widget build(
    BuildContext context,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        42,
        10,
        2,
        14,
      ),
      child: Align(
        alignment: Alignment.centerRight,
        child: Text(
          text,
          textAlign: TextAlign.right,
          style: TextStyle(
            color: colors.text.withOpacity(
              0.92,
            ),
            fontSize: 15,
            height: 1.45,
            fontWeight: FontWeight.w400,
            fontFamily: 'Inter',
          ),
        ),
      ),
    );
  }
}

// ===============================================
// CHAT HISTORY ITEM
// ===============================================

class _ChatHistoryItem extends StatelessWidget {
  const _ChatHistoryItem({
    required this.title,
    required this.subtitle,
    required this.onTap,
    required this.onDelete,
    required this.colors,
  });

  final String title;
  final String? subtitle;
  final VoidCallback onTap;
  final VoidCallback onDelete;
  final _ChatColors colors;

  @override
  Widget build(
    BuildContext context,
  ) {
    final cleanSubtitle = subtitle?.trim();

    return Container(
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(
          18,
        ),
        border: Border.all(
          color: colors.border,
          width: 0.7,
        ),
      ),
      child: ListTile(
        onTap: onTap,
        contentPadding: const EdgeInsets.only(
          left: 16,
          right: 6,
          top: 4,
          bottom: 4,
        ),
        title: Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: colors.goldText.withOpacity(
              0.92,
            ),
            fontSize: 14.5,
            fontWeight: FontWeight.w500,
            fontFamily: 'Inter',
          ),
        ),
        subtitle: cleanSubtitle == null || cleanSubtitle.isEmpty
            ? null
            : Text(
                cleanSubtitle,
                style: TextStyle(
                  color: colors.muted,
                  fontSize: 12.5,
                  fontFamily: 'Inter',
                ),
              ),
        trailing: IconButton(
          onPressed: onDelete,
          icon: Icon(
            Icons.delete_outline_rounded,
            color: colors.muted,
            size: 20,
          ),
        ),
      ),
    );
  }
}
