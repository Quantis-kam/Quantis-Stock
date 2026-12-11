import 'dart:async';
import 'package:flutter/foundation.dart';

import '../../../core/constants/app_constants.dart';
import 'quantis_ai_service.dart';
import 'quantis_voice_bridge.dart';
import 'quantis_voice_native_service.dart';

enum VoiceState {
  /// En veille — écoute les claps en arrière-plan
  standby,
  /// Activé — écoute la voix de l'utilisateur
  listening,
  /// Traitement — Quantis analyse et exécute
  processing,
  /// Parole — Quantis répond à voix haute
  speaking,
  /// Erreur
  error,
}

/// Représente une étape d'action visible dans le HUD
class ActionStep {
  final String id;
  final String label;
  final String icon;
  final ActionStatus status;
  final String? result;
  final DateTime timestamp;

  const ActionStep({
    required this.id,
    required this.label,
    this.icon = '',
    this.status = ActionStatus.running,
    this.result,
    required this.timestamp,
  });

  ActionStep copyWith({ActionStatus? status, String? result}) {
    return ActionStep(
      id: id,
      label: label,
      icon: icon,
      status: status ?? this.status,
      result: result ?? this.result,
      timestamp: timestamp,
    );
  }
}

enum ActionStatus { running, success, error }

class CapturedAudio {
  final String base64;
  final String mimeType;
  const CapturedAudio({required this.base64, required this.mimeType});
}

/// Service Vocal Jarvis — Toujours prêt, activé par double clap ou push-to-talk
class QuantisVoiceService {
  static final QuantisVoiceService _instance = QuantisVoiceService._internal();
  factory QuantisVoiceService() => _instance;
  QuantisVoiceService._internal();

  bool _callbacksBound = false;
  VoiceState _state = VoiceState.standby;
  VoiceState get state => _state;
  String? _lastErrorMessage;
  String? get lastErrorMessage => _lastErrorMessage;

  // Streams publics
  final _stateController = StreamController<VoiceState>.broadcast();
  Stream<VoiceState> get stateStream => _stateController.stream;

  final _partialTranscriptController = StreamController<String>.broadcast();
  Stream<String> get partialTranscriptStream => _partialTranscriptController.stream;

  final _finalTranscriptController = StreamController<String>.broadcast();
  Stream<String> get finalTranscriptStream => _finalTranscriptController.stream;

  final _audioCapturedController = StreamController<CapturedAudio>.broadcast();
  Stream<CapturedAudio> get audioCapturedStream => _audioCapturedController.stream;

  final _audioLevelController = StreamController<double>.broadcast();
  Stream<double> get audioLevelStream => _audioLevelController.stream;

  final _wakeUpController = StreamController<void>.broadcast();
  Stream<void> get wakeUpStream => _wakeUpController.stream;

  final _speakWordController = StreamController<String>.broadcast();
  Stream<String> get speakWordStream => _speakWordController.stream;

  final _actionStepController = StreamController<List<ActionStep>>.broadcast();
  Stream<List<ActionStep>> get actionStepStream => _actionStepController.stream;

  final _silenceController = StreamController<void>.broadcast();
  Stream<void> get silenceStream => _silenceController.stream;

  final _errorController = StreamController<String>.broadcast();
  Stream<String> get errorStream => _errorController.stream;

  // État interne
  int _speakGeneration = 0;
  bool _isMuted = false;
  bool get isMuted => _isMuted;
  set isMuted(bool val) {
    _isMuted = val;
    if (_isMuted) stopSpeaking();
  }

  final List<ActionStep> _currentActions = [];
  List<ActionStep> get currentActions => List.unmodifiable(_currentActions);

  String _lastSpokenWord = '';
  String get lastSpokenWord => _lastSpokenWord;

  void _setState(VoiceState newState) {
    _state = newState;
    _stateController.add(newState);
  }

  /// Écoute de réveil en arrière-plan désactivée pour éviter toute demande
  /// intempestive d'autorisation micro.
  void initJarvisMode() {
    _ensureCallbacksBound();
    _setState(VoiceState.standby);
  }

  void _ensureCallbacksBound() {
    if (_callbacksBound) return;
    _setupCallbacks();
    _callbacksBound = true;
  }

  String _formatVoiceError(dynamic err) {
    final raw = (err?.toString() ?? '').toLowerCase();
    if (raw.contains('not-allowed') || raw.contains('notallowed') || raw.contains('permission')) {
      return 'Micro bloqué par le navigateur/téléphone. Autorisez le Microphone dans les paramètres du site (icône cadenas en haut), puis appuyez sur le bouton micro.';
    }
    if (raw.contains('audio-capture') || raw.contains('notfound')) {
      return 'Aucun microphone détecté sur cet appareil. Utilisez les commandes rapides ou tapez votre demande.';
    }
    if (raw.contains('network')) {
      return 'Reconnaissance vocale Chrome temporairement indisponible hors-ligne. Tapez ou cliquez une commande ci-dessous.';
    }
    if (raw.contains('non support')) {
      return 'La dictée vocale web nécessite Google Chrome ou Edge. Vous pouvez cliquer ou taper votre commande.';
    }
    if (raw.contains('trop court') || raw.contains('aucun son')) {
      return err.toString();
    }
    return 'Micro indisponible ($err). Vous pouvez cliquer une commande ou taper ci-dessous.';
  }

  void _setupCallbacks() {
    if (kIsWeb) {
      try {
        if (!VoiceBridge.isSupported) return;

        VoiceBridge.setupCallbacks(
          onWakeUp: () {
            debugPrint('[QuantisVoice] WAKE UP !');
            _wakeUpController.add(null);
            startListening();
          },
          onPartialTranscript: (text) {
            _partialTranscriptController.add(text);
          },
          onFinalTranscript: (text) {
            _finalTranscriptController.add(text);
          },
          onAudioCaptured: (b64, mime) {
            if (b64.isNotEmpty) {
              _audioCapturedController.add(CapturedAudio(base64: b64, mimeType: mime));
            }
          },
          onAudioLevel: (level) {
            _audioLevelController.add(level);
          },
          onListenStart: () {
            _setState(VoiceState.listening);
          },
          onListenEnd: () {
            if (_state == VoiceState.listening) {
              _setState(VoiceState.standby);
            }
          },
          onSpeakStart: () {
            _setState(VoiceState.speaking);
          },
          onSpeakWord: (word, charIndex, totalLength) {
            _lastSpokenWord = word;
            _speakWordController.add(word);
          },
          onSpeakEnd: () {
            if (_state == VoiceState.speaking) {
              _setState(VoiceState.standby);
            }
          },
          onSilenceTimeout: () {
            _silenceController.add(null);
            stopListening();
          },
          onError: (err) {
            debugPrint('[QuantisVoice] Erreur: $err');
            _lastErrorMessage = _formatVoiceError(err);
            _errorController.add(_lastErrorMessage!);
            _setState(VoiceState.error);
            Future.delayed(const Duration(seconds: 3), () {
              if (_state == VoiceState.error) {
                _setState(VoiceState.standby);
              }
            });
          },
        );
      } catch (e) {
        debugPrint('[QuantisVoice] Erreur setup callbacks web: $e');
      }
    } else {
      final native = QuantisVoiceNativeService();
      native.onListenStart = () => _setState(VoiceState.listening);
      native.onListenEnd = () {
        if (_state == VoiceState.listening) {
          _setState(VoiceState.standby);
        }
      };
      native.onPartialTranscript = (text) => _partialTranscriptController.add(text);
      native.onFinalTranscript = (text) => _finalTranscriptController.add(text);
      native.onAudioLevel = (level) => _audioLevelController.add(level);
      native.onSpeakStart = () => _setState(VoiceState.speaking);
      native.onSpeakWord = (word) {
        _lastSpokenWord = word;
        _speakWordController.add(word);
      };
      native.onSpeakEnd = () {
        if (_state == VoiceState.speaking) {
          _setState(VoiceState.standby);
        }
      };
      native.onError = (err) {
        debugPrint('[QuantisVoice] Erreur native: $err');
        _lastErrorMessage = _formatVoiceError(err);
        _errorController.add(_lastErrorMessage!);
        _setState(VoiceState.error);
        Future.delayed(const Duration(seconds: 3), () {
          if (_state == VoiceState.error) {
            _setState(VoiceState.standby);
          }
        });
      };
    }
  }

  /// Démarre l'écoute vocale active (uniquement si le module IA Premium est activé)
  void startListening({String lang = 'fr-FR'}) {
    if (!AppConstants.isQuantisAiPremiumEnabled) return;
    if (_state == VoiceState.listening) return;
    try {
      _speakGeneration++;
      _lastErrorMessage = null;
      _ensureCallbacksBound();
      stopSpeaking();
      if (kIsWeb) {
        if (VoiceBridge.isSupported) {
          VoiceBridge.startListening(lang);
          _setState(VoiceState.listening);
        } else {
          _lastErrorMessage = 'Pont vocal web non détecté. Actualisez la page (Ctrl+Shift+R) ou tapez votre commande.';
          _errorController.add(_lastErrorMessage!);
          _setState(VoiceState.error);
        }
      } else {
        QuantisVoiceNativeService().startListening(lang: lang == 'fr-FR' ? 'fr_FR' : lang);
        _setState(VoiceState.listening);
      }
    } catch (e) {
      debugPrint('[QuantisVoice] startListening error: $e');
      _lastErrorMessage = _formatVoiceError(e);
      _errorController.add(_lastErrorMessage!);
      _setState(VoiceState.error);
    }
  }

  /// Arrête l'écoute et retourne en veille
  void stopListening() {
    try {
      if (kIsWeb) {
        if (VoiceBridge.isSupported) {
          VoiceBridge.stopListening();
        }
      } else {
        QuantisVoiceNativeService().stopListening();
      }
      if (_state == VoiceState.listening) {
        _setState(VoiceState.standby);
      }
    } catch (e) {
      debugPrint('[QuantisVoice] stopListening error: $e');
    }
  }

  /// Passe en mode processing (pendant l'appel API)
  void setProcessing() {
    _setState(VoiceState.processing);
  }

  /// Fait parler Quantis avec une voix neurale française naturelle (et secours navigateur transparent)
  void speak(String text) {
    if (_isMuted) return;
    try {
      _ensureCallbacksBound();
      final spoken = formatForFrenchSpeech(text);
      if (spoken.isEmpty) return;
      final gen = ++_speakGeneration;

      if (kIsWeb) {
        if (!VoiceBridge.isSupported) return;
        // Passer immédiatement en mode speaking (coupe le micro et affiche les barres d'ondes vertes)
        _setState(VoiceState.speaking);
        QuantisAiService.synthesizeSpeech(spoken).then((audio) {
          if (gen != _speakGeneration || _isMuted) return;
          if (audio != null && audio.$1.isNotEmpty) {
            VoiceBridge.playAudio(audio.$1, audio.$2, fallbackText: spoken);
          } else {
            VoiceBridge.speak(spoken);
          }
        }).catchError((_) {
          if (gen != _speakGeneration || _isMuted) return;
          VoiceBridge.speak(spoken);
        });
      } else {
        QuantisVoiceNativeService().speak(spoken);
      }
    } catch (e) {
      debugPrint('[QuantisVoice] speak error: $e');
    }
  }

  /// Convertit proprement les sommes en FCFA et grands nombres pour une prononciation
  /// française naturelle (ex: "200 000 FCFA" -> "deux cent mille francs CFA").
  static String formatForFrenchSpeech(String raw) {
    if (raw.trim().isEmpty) return '';
    String text = raw
        .replaceAll(RegExp(r'[*#_`~>|]'), ' ')
        .replaceAll(RegExp(r'\[([^\]]+)\]\([^)]+\)'), r'$1')
        .replaceAll('×', ' fois ')
        .replaceAll('•', ', ')
        .replaceAll('—', ', ');

    // 1. Montants avec devise (ex: "200 000 FCFA", "14 500,00 F CFA", "5 000 F", "25000.00 FCFA")
    final currencyRegex = RegExp(
      r'(?<![+\d])(\d{1,3}(?:[\s\u00A0\u202F]\d{3})+|\d+)(?:[.,]00)?\s*(?:F\s*CFA|FCFA|XOF|francs?\s*CFA|francs?|F(?=\b|[^a-zA-ZÀ-ÿ]))',
      caseSensitive: false,
    );
    text = text.replaceAllMapped(currencyRegex, (m) {
      final digits = m.group(1)!.replaceAll(RegExp(r'[\s\u00A0\u202F]'), '');
      final n = int.tryParse(digits);
      if (n == null || n > 999999999) {
        return '$digits francs CFA';
      }
      return '${_intToFrenchWords(n)} francs CFA';
    });

    // 2. Autres grands nombres séparés par des espaces de milliers (ex: "1 500 sacs", sans toucher aux téléphones 70 44 12 88)
    final groupedNumberRegex = RegExp(r'(?<![+\d])(\d{1,3}(?:[\s\u00A0\u202F]\d{3})+)(?:[.,]00)?(?!\d)');
    text = text.replaceAllMapped(groupedNumberRegex, (m) {
      final digits = m.group(1)!.replaceAll(RegExp(r'[\s\u00A0\u202F]'), '');
      final n = int.tryParse(digits);
      if (n == null || n > 999999999) return digits;
      return _intToFrenchWords(n);
    });

    // 3. Abréviations restantes
    text = text
        .replaceAll(RegExp(r'\bF\s*CFA\b|\bFCFA\b|\bXOF\b', caseSensitive: false), 'francs CFA')
        .replaceAll(RegExp(r'\bHT\b'), 'hors taxes')
        .replaceAll(RegExp(r'\bTTC\b'), 'toutes taxes comprises')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    return text;
  }

  static String _intToFrenchWords(int n) {
    if (n == 0) return 'zéro';
    if (n < 0) return 'moins ${_intToFrenchWords(-n)}';

    final parts = <String>[];
    final millions = n ~/ 1000000;
    final remMillions = n % 1000000;
    if (millions > 0) {
      parts.add(millions == 1 ? 'un million' : '${_under1000ToFrench(millions)} millions');
    }

    final thousands = remMillions ~/ 1000;
    final remThousands = remMillions % 1000;
    if (thousands > 0) {
      parts.add(thousands == 1 ? 'mille' : '${_under1000ToFrench(thousands, beforeMille: true)} mille');
    }

    if (remThousands > 0) {
      parts.add(_under1000ToFrench(remThousands));
    }
    return parts.join(' ');
  }

  static String _under1000ToFrench(int n, {bool beforeMille = false}) {
    const units = [
      '', 'un', 'deux', 'trois', 'quatre', 'cinq', 'six', 'sept', 'huit', 'neuf',
      'dix', 'onze', 'douze', 'treize', 'quatorze', 'quinze', 'seize',
      'dix-sept', 'dix-huit', 'dix-neuf',
    ];
    const tens = ['', '', 'vingt', 'trente', 'quarante', 'cinquante', 'soixante'];

    final parts = <String>[];
    final hundreds = n ~/ 100;
    final rem = n % 100;

    if (hundreds > 0) {
      if (hundreds == 1) {
        parts.add('cent');
      } else {
        parts.add('${units[hundreds]} ${(rem == 0 && !beforeMille) ? 'cents' : 'cent'}');
      }
    }

    if (rem > 0) {
      if (rem < 20) {
        parts.add(units[rem]);
      } else if (rem < 70) {
        final t = rem ~/ 10;
        final u = rem % 10;
        if (u == 0) {
          parts.add(tens[t]);
        } else if (u == 1) {
          parts.add('${tens[t]}-et-un');
        } else {
          parts.add('${tens[t]}-${units[u]}');
        }
      } else if (rem < 80) {
        final u = rem - 60;
        parts.add(u == 11 ? 'soixante-et-onze' : 'soixante-${units[u]}');
      } else {
        final u = rem - 80;
        if (u == 0) {
          parts.add(beforeMille ? 'quatre-vingt' : 'quatre-vingts');
        } else {
          parts.add('quatre-vingt-${units[u]}');
        }
      }
    }
    return parts.join(' ');
  }

  /// Arrête la parole
  void stopSpeaking() {
    _speakGeneration++;
    try {
      if (kIsWeb) {
        if (VoiceBridge.isSupported) {
          VoiceBridge.stopSpeaking();
        }
      } else {
        QuantisVoiceNativeService().stopSpeaking();
      }
      if (_state == VoiceState.speaking) {
        _setState(VoiceState.standby);
      }
    } catch (e) {
      debugPrint('[QuantisVoice] stopSpeaking error: $e');
    }
  }

  // ═══════════════════════════════════════════
  // Timeline d'actions pour le HUD
  // ═══════════════════════════════════════════

  /// Ajoute une étape d'action visible dans le HUD
  void addAction(String id, String label, {String icon = ''}) {
    _currentActions.add(ActionStep(
      id: id,
      label: label,
      icon: icon,
      timestamp: DateTime.now(),
    ));
    _actionStepController.add(List.from(_currentActions));
  }

  /// Met à jour le statut d'une action
  void updateAction(String id, ActionStatus status, {String? result}) {
    final idx = _currentActions.indexWhere((a) => a.id == id);
    if (idx >= 0) {
      _currentActions[idx] = _currentActions[idx].copyWith(
        status: status,
        result: result,
      );
      _actionStepController.add(List.from(_currentActions));
    }
  }

  /// Efface toutes les actions (fin de cycle)
  void clearActions() {
    _currentActions.clear();
    _actionStepController.add([]);
  }

  void dispose() {
    _stateController.close();
    _partialTranscriptController.close();
    _finalTranscriptController.close();
    _audioCapturedController.close();
    _audioLevelController.close();
    _wakeUpController.close();
    _speakWordController.close();
    _actionStepController.close();
    _silenceController.close();
    _errorController.close();
  }
}
