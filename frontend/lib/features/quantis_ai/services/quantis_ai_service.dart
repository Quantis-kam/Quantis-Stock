import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../../../core/network/api_client.dart';

/// Type d'événement émis par le stream SSE.
enum ChatStreamEventType { step, complete, error }

/// Événement émis lors du streaming temps réel avec Quantis AI.
class ChatStreamEvent {
  final ChatStreamEventType type;
  final String? step;
  final String? label;
  final String? icon;
  final QuantisResponse? response;
  final String? error;

  const ChatStreamEvent.step({
    required this.step,
    required this.label,
    this.icon,
  })  : type = ChatStreamEventType.step,
        response = null,
        error = null;

  const ChatStreamEvent.complete(this.response)
      : type = ChatStreamEventType.complete,
        step = null,
        label = null,
        icon = null,
        error = null;

  const ChatStreamEvent.error(this.error)
      : type = ChatStreamEventType.error,
        step = null,
        label = null,
        icon = null,
        response = null;
}

/// Service API pour communiquer avec Quantis AI backend.
class QuantisAiService {
  /// Envoie un message à Quantis et retourne la réponse synchrone.
  static Future<QuantisResponse> chat(String message, {String? conversationId}) async {
    try {
      final response = await ApiClient.instance.post(
        '/quantis/chat',
        data: {
          'message': message,
          if (conversationId != null) 'conversationId': conversationId,
        },
      );

      return QuantisResponse.fromJson(response.data);
    } on DioException {
      return QuantisResponse(
        message: 'Impossible de contacter Quantis. Vérifiez votre connexion.',
        conversationId: conversationId ?? '',
        type: 'ERROR',
        suggestions: [],
      );
    }
  }

  /// Envoie un clip audio micro (base64) à Gemini Audio natif (Brave, Firefox, Safari iOS, Chrome).
  static Future<QuantisResponse> sendVoiceAudio(
    String audioBase64,
    String mimeType, {
    String? conversationId,
  }) async {
    try {
      final response = await ApiClient.instance.post(
        '/quantis/voice-audio',
        data: {
          'audioBase64': audioBase64,
          'mimeType': mimeType,
          if (conversationId != null) 'conversationId': conversationId,
        },
      );
      return QuantisResponse.fromJson(response.data);
    } on DioException {
      return QuantisResponse(
        message: 'Impossible d\'envoyer l\'audio à Quantis. Vérifiez votre connexion.',
        conversationId: conversationId ?? '',
        type: 'ERROR',
        suggestions: [],
      );
    }
  }

  /// Synthétise une voix neurale française naturelle côté serveur (retourne null en cas de secours navigateur).
  static Future<(String, String)?> synthesizeSpeech(
    String text, {
    String voice = 'Aoede',
  }) async {
    final clean = text.trim();
    if (clean.isEmpty) return null;
    try {
      final response = await ApiClient.instance.post(
        '/quantis/tts',
        data: {
          'text': clean,
          'voice': voice,
        },
        options: Options(
          receiveTimeout: const Duration(seconds: 12),
          sendTimeout: const Duration(seconds: 8),
        ),
      );
      if (response.data is Map) {
        final map = Map<String, dynamic>.from(response.data as Map);
        final b64 = map['audioBase64']?.toString() ?? '';
        final mime = map['mimeType']?.toString() ?? 'audio/wav';
        if (b64.isNotEmpty) {
          return (b64, mime);
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Écoute en streaming SSE (mobile/desktop) ou appel direct propre (Web — évite le double appel Dio Web).
  static Stream<ChatStreamEvent> chatStream(
    String message, {
    String? conversationId,
  }) async* {
    if (kIsWeb) {
      yield const ChatStreamEvent.step(
        step: 'thinking',
        label: 'Quantis analyse et exécute votre demande…',
        icon: '',
      );
      final res = await chat(message, conversationId: conversationId);
      yield ChatStreamEvent.complete(res);
      return;
    }

    bool completed = false;
    try {
      final response = await ApiClient.instance.post<ResponseBody>(
        '/quantis/chat-stream',
        data: {
          'message': message,
          if (conversationId != null) 'conversationId': conversationId,
        },
        options: Options(
          responseType: ResponseType.stream,
          headers: {
            'Accept': 'text/event-stream',
          },
        ),
      );

      final responseBody = response.data;
      if (responseBody == null) {
        throw Exception('Flux SSE vide');
      }

      String currentEvent = 'message';
      final buffer = StringBuffer();

      await for (final line in responseBody.stream
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) {
          if (buffer.isNotEmpty) {
            final dataStr = buffer.toString();
            buffer.clear();
            try {
              final json = jsonDecode(dataStr) as Map<String, dynamic>;
              if (currentEvent == 'step') {
                yield ChatStreamEvent.step(
                  step: json['step']?.toString(),
                  label: json['label']?.toString(),
                  icon: json['icon']?.toString(),
                );
              } else if (currentEvent == 'complete') {
                completed = true;
                yield ChatStreamEvent.complete(QuantisResponse.fromJson(json));
              } else if (currentEvent == 'error') {
                completed = true;
                yield ChatStreamEvent.error(json['error']?.toString() ?? 'Erreur SSE');
              }
            } catch (_) {}
          }
          currentEvent = 'message';
          continue;
        }

        if (trimmed.startsWith('event:')) {
          currentEvent = trimmed.substring(6).trim();
        } else if (trimmed.startsWith('data:')) {
          buffer.write(trimmed.substring(5).trim());
        }
      }

      if (!completed && buffer.isNotEmpty) {
        try {
          final json = jsonDecode(buffer.toString()) as Map<String, dynamic>;
          if (currentEvent == 'complete') {
            completed = true;
            yield ChatStreamEvent.complete(QuantisResponse.fromJson(json));
          }
        } catch (_) {}
      }
    } catch (_) {
      if (completed) return;
      // Fallback résilient uniquement si le stream n'a rien renvoyé
      yield const ChatStreamEvent.step(
        step: 'processing',
        label: 'Exécution en cours…',
        icon: '',
      );
      final fallbackRes = await chat(message, conversationId: conversationId);
      yield ChatStreamEvent.complete(fallbackRes);
    }
  }

  /// Récupère les suggestions initiales.
  static Future<List<String>> getSuggestions() async {
    try {
      final response = await ApiClient.instance.get('/quantis/suggestions');
      return List<String>.from(response.data);
    } catch (_) {
      return [
        'Comment va mon stock ?',
        'Y a-t-il des ruptures ?',
        'Chiffre d\'affaires du mois ?',
      ];
    }
  }

  /// Vérifie le statut de l'IA.
  static Future<Map<String, dynamic>> getStatus() async {
    try {
      final response = await ApiClient.instance.get('/quantis/status');
      return Map<String, dynamic>.from(response.data);
    } catch (_) {
      return {'enabled': false, 'provider': 'unknown'};
    }
  }

  /// Efface l'historique d'une conversation.
  static Future<void> clearConversation(String conversationId) async {
    try {
      await ApiClient.instance.delete('/quantis/chat/$conversationId');
    } catch (_) {}
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // V2 — BILAN DU JOUR WHATSAPP, INVENTAIRE ÉCLAIR 5 PRODUITS, SCAN FACTURE IA
  // ═══════════════════════════════════════════════════════════════════════════

  /// Récupère le bilan du jour en temps réel (ventes, bénéfice net estimé, alertes anti-vol, texte WhatsApp).
  static Future<Map<String, dynamic>> getDailyBrief() async {
    final response = await ApiClient.instance.get('/quantis/daily-brief');
    final body = response.data;
    if (body is Map && body['data'] is Map) {
      return Map<String, dynamic>.from(body['data'] as Map);
    }
    return Map<String, dynamic>.from(body as Map);
  }

  /// Tire 5 produits aléatoires du dépôt actif pour l'Inventaire Éclair du soir.
  static Future<Map<String, dynamic>> getFlashInventory() async {
    final response = await ApiClient.instance.get('/quantis/flash-inventory');
    final body = response.data;
    if (body is Map && body['data'] is Map) {
      return Map<String, dynamic>.from(body['data'] as Map);
    }
    return Map<String, dynamic>.from(body as Map);
  }

  /// Valide l'Inventaire Éclair 5 produits et retourne les écarts + message alerte WhatsApp.
  static Future<Map<String, dynamic>> applyFlashInventory({
    int? depotId,
    required List<Map<String, dynamic>> items,
  }) async {
    final response = await ApiClient.instance.post(
      '/quantis/flash-inventory/apply',
      data: {
        if (depotId != null) 'depotId': depotId,
        'items': items,
      },
    );
    final body = response.data;
    if (body is Map && body['data'] is Map) {
      return Map<String, dynamic>.from(body['data'] as Map);
    }
    return Map<String, dynamic>.from(body as Map);
  }

  /// Envoie une photo de facture fournisseur (base64) à Gemini Vision pour extraction automatique.
  static Future<Map<String, dynamic>> scanSupplierInvoice({
    required String imageBase64,
    String mimeType = 'image/jpeg',
  }) async {
    final response = await ApiClient.instance.post(
      '/quantis/scan-invoice',
      data: {
        'imageBase64': imageBase64,
        'mimeType': mimeType,
      },
    );
    final body = response.data;
    if (body is Map && body['data'] is Map) {
      return Map<String, dynamic>.from(body['data'] as Map);
    }
    return Map<String, dynamic>.from(body as Map);
  }

  /// Applique les articles scannés en entrées de stock réelles (+ dette fournisseur optionnelle).
  static Future<Map<String, dynamic>> applyScannedInvoice({
    String? fournisseurNom,
    String? fournisseurTelephone,
    String? numeroDocument,
    int? depotId,
    bool enregistrerDette = true,
    required List<Map<String, dynamic>> lignes,
  }) async {
    final response = await ApiClient.instance.post(
      '/quantis/scan-invoice/apply',
      data: {
        if (fournisseurNom != null) 'fournisseurNom': fournisseurNom,
        if (fournisseurTelephone != null) 'fournisseurTelephone': fournisseurTelephone,
        if (numeroDocument != null) 'numeroDocument': numeroDocument,
        if (depotId != null) 'depotId': depotId,
        'enregistrerDette': enregistrerDette,
        'lignes': lignes,
      },
    );
    final body = response.data;
    if (body is Map && body['data'] is Map) {
      return Map<String, dynamic>.from(body['data'] as Map);
    }
    return Map<String, dynamic>.from(body as Map);
  }
}

/// Modèle de réponse Quantis AI.
class QuantisResponse {
  final String message;
  final String conversationId;
  final String type;
  final List<String> suggestions;
  final List<Map<String, dynamic>> actions;
  final Map<String, dynamic>? data;

  QuantisResponse({
    required this.message,
    required this.conversationId,
    required this.type,
    required this.suggestions,
    this.actions = const [],
    this.data,
  });

  factory QuantisResponse.fromJson(Map<String, dynamic> json) {
    return QuantisResponse(
      message: json['message'] ?? '',
      conversationId: json['conversationId'] ?? '',
      type: json['type'] ?? 'TEXT',
      suggestions: json['suggestions'] != null
          ? List<String>.from(json['suggestions'])
          : [],
      actions: json['actions'] != null
          ? List<Map<String, dynamic>>.from(
              (json['actions'] as List).map((e) => Map<String, dynamic>.from(e)))
          : [],
      data: json['data'] != null ? Map<String, dynamic>.from(json['data']) : null,
    );
  }
}
