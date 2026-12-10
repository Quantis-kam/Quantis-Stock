import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../../services/quantis_ai_service.dart';
import '../models/chat_ui_message.dart';

class QuantisAiState {
  final List<ChatUiMessage> messages;
  final bool isLoading;
  final String? conversationId;
  final List<String> currentSuggestions;
  final String? error;

  const QuantisAiState({
    this.messages = const [],
    this.isLoading = false,
    this.conversationId,
    this.currentSuggestions = const [],
    this.error,
  });

  QuantisAiState copyWith({
    List<ChatUiMessage>? messages,
    bool? isLoading,
    String? conversationId,
    List<String>? currentSuggestions,
    String? error,
  }) {
    return QuantisAiState(
      messages: messages ?? this.messages,
      isLoading: isLoading ?? this.isLoading,
      conversationId: conversationId ?? this.conversationId,
      currentSuggestions: currentSuggestions ?? this.currentSuggestions,
      error: error,
    );
  }
}

class QuantisAiNotifier extends StateNotifier<QuantisAiState> {
  QuantisAiNotifier() : super(const QuantisAiState()) {
    init();
  }

  static const _uuid = Uuid();

  Future<void> init() async {
    final convId = _uuid.v4();
    state = state.copyWith(conversationId: convId);

    // Initial greeting
    final welcomeMessage = ChatUiMessage(
      id: _uuid.v4(),
      text: 'Bonjour ! Je suis **Quantis**, votre Secrétaire Vocal IA connecté en direct à vos registres. 🎙️✨\n\n'
          'Parlez-moi ou tapez une commande simple : vente comptant ou à crédit, encaissement client, dépense de caisse, dettes fournisseurs ou bilan du jour — j\'enregistre tout directement dans vos vrais écrans !',
      sender: MessageSender.assistant,
      timestamp: DateTime.now(),
      suggestions: const [
        '💳 Qui me doit combien ?',
        '🏭 Je dois combien à qui ?',
        '📊 Combien j\'ai gagné aujourd\'hui ?',
        '💸 Dépense 5 000 carburant',
        '⚠️ Y a-t-il des ruptures de stock ?',
      ],
    );

    state = state.copyWith(
      messages: [welcomeMessage],
      currentSuggestions: welcomeMessage.suggestions,
    );

    try {
      final suggestions = await QuantisAiService.getSuggestions();
      if (suggestions.isNotEmpty && mounted) {
        state = state.copyWith(currentSuggestions: suggestions);
      }
    } catch (_) {}
  }

  Future<ChatUiMessage?> sendMessage(
    String text, {
    void Function(ChatStreamEvent event)? onEvent,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || state.isLoading) return null;

    final userMsg = ChatUiMessage(
      id: _uuid.v4(),
      text: trimmed,
      sender: MessageSender.user,
      timestamp: DateTime.now(),
    );

    state = state.copyWith(
      messages: [...state.messages, userMsg],
      isLoading: true,
      currentSuggestions: [],
      error: null,
    );

    try {
      ChatUiMessage? finalAssistantMsg;

      await for (final event in QuantisAiService.chatStream(
        trimmed,
        conversationId: state.conversationId,
      )) {
        onEvent?.call(event);

        if (event.type == ChatStreamEventType.complete && event.response != null) {
          final response = event.response!;
          final isError = response.type == 'ERROR';

          final actions = response.actions.map((act) {
            final isSuccess = act['success'] == true || act['success'] == 'true';
            return ActionPayload(
              title: act['name']?.toString() ?? 'Action',
              description: act['description']?.toString(),
              status: isSuccess ? ActionStatus.success : ActionStatus.failed,
            );
          }).toList();

          final navModule = response.data?['navigateModule']?.toString();
          final waMessage = response.data?['whatsappMessage']?.toString();
          final awaitingReply = response.data?['awaitingReply'] == true;
          final pendingSummary = response.data?['pendingSummary']?.toString();
          final autoNavigate = response.data?['autoNavigate'] == true;
          final proofTitle = response.data?['proofTitle']?.toString();
          final endConversation = response.data?['endConversation'] == true;

          finalAssistantMsg = ChatUiMessage(
            id: _uuid.v4(),
            text: response.message,
            sender: MessageSender.assistant,
            timestamp: DateTime.now(),
            isError: isError,
            suggestions: response.suggestions,
            actions: actions,
            navigateModule: navModule,
            whatsappMessage: waMessage,
            awaitingReply: awaitingReply,
            pendingSummary: pendingSummary,
            autoNavigate: autoNavigate,
            proofTitle: proofTitle,
            endConversation: endConversation,
          );

          state = state.copyWith(
            messages: [...state.messages, finalAssistantMsg],
            isLoading: false,
            conversationId: response.conversationId.isNotEmpty
                ? response.conversationId
                : state.conversationId,
            currentSuggestions: response.suggestions.isNotEmpty
                ? response.suggestions
                : state.currentSuggestions,
          );
        } else if (event.type == ChatStreamEventType.error) {
          final errorMsg = ChatUiMessage(
            id: _uuid.v4(),
            text: event.error ?? 'Erreur de communication avec Quantis.',
            sender: MessageSender.assistant,
            timestamp: DateTime.now(),
            isError: true,
          );
          state = state.copyWith(
            messages: [...state.messages, errorMsg],
            isLoading: false,
            error: event.error,
          );
          finalAssistantMsg = errorMsg;
        }
      }

      return finalAssistantMsg;
    } catch (e) {
      final errorMsg = ChatUiMessage(
        id: _uuid.v4(),
        text: 'Désolé, une erreur de communication est survenue. Veuillez vérifier votre connexion. 🔌',
        sender: MessageSender.assistant,
        timestamp: DateTime.now(),
        isError: true,
      );

      state = state.copyWith(
        messages: [...state.messages, errorMsg],
        isLoading: false,
        error: e.toString(),
      );
      return errorMsg;
    }
  }

  /// Envoie un enregistrement audio (Brave, Safari, Firefox, Chrome) pour transcription + exécution Gemini.
  Future<(ChatUiMessage?, String)> sendVoiceAudio(
    String audioBase64,
    String mimeType,
  ) async {
    if (audioBase64.isEmpty || state.isLoading) return (null, '');

    state = state.copyWith(isLoading: true, error: null);
    try {
      final response = await QuantisAiService.sendVoiceAudio(
        audioBase64,
        mimeType,
        conversationId: state.conversationId,
      );

      final transcript = response.data?['transcript']?.toString().trim() ?? '';
      final isError = response.type == 'ERROR';

      final actions = response.actions.map((act) {
        final isSuccess = act['success'] == true || act['success'] == 'true';
        return ActionPayload(
          title: act['name']?.toString() ?? 'Action',
          description: act['description']?.toString(),
          status: isSuccess ? ActionStatus.success : ActionStatus.failed,
        );
      }).toList();

      final assistantMsg = ChatUiMessage(
        id: _uuid.v4(),
        text: response.message,
        sender: MessageSender.assistant,
        timestamp: DateTime.now(),
        isError: isError,
        suggestions: response.suggestions,
        actions: actions,
        navigateModule: response.data?['navigateModule']?.toString(),
        whatsappMessage: response.data?['whatsappMessage']?.toString(),
        awaitingReply: response.data?['awaitingReply'] == true,
        pendingSummary: response.data?['pendingSummary']?.toString(),
        autoNavigate: response.data?['autoNavigate'] == true,
        proofTitle: response.data?['proofTitle']?.toString(),
        endConversation: response.data?['endConversation'] == true,
      );

      final updatedMsgs = [...state.messages];
      if (transcript.isNotEmpty) {
        updatedMsgs.add(ChatUiMessage(
          id: _uuid.v4(),
          text: transcript,
          sender: MessageSender.user,
          timestamp: DateTime.now(),
        ));
      }
      updatedMsgs.add(assistantMsg);

      state = state.copyWith(
        messages: updatedMsgs,
        isLoading: false,
        conversationId: response.conversationId.isNotEmpty
            ? response.conversationId
            : state.conversationId,
        currentSuggestions: response.suggestions.isNotEmpty
            ? response.suggestions
            : state.currentSuggestions,
      );
      return (assistantMsg, transcript);
    } catch (e) {
      final errMsg = ChatUiMessage(
        id: _uuid.v4(),
        text: 'Erreur lors de l\'envoi audio. Vérifiez votre connexion.',
        sender: MessageSender.assistant,
        timestamp: DateTime.now(),
        isError: true,
      );
      state = state.copyWith(
        messages: [...state.messages, errMsg],
        isLoading: false,
        error: e.toString(),
      );
      return (errMsg, '');
    }
  }

  Future<void> clearHistory() async {
    if (state.conversationId != null) {
      await QuantisAiService.clearConversation(state.conversationId!);
    }
    state = const QuantisAiState();
    await init();
  }
}

final quantisAiProvider =
    StateNotifierProvider<QuantisAiNotifier, QuantisAiState>((ref) {
  return QuantisAiNotifier();
});
