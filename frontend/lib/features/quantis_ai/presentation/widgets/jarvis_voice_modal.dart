import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/theme/quantis_theme.dart';
import '../../../../core/utils/whatsapp_share_helper.dart';
import '../../../comptabilite/presentation/comptabilite_screen.dart';
import '../../../documents/presentation/documents_screen.dart';
import '../../../produits/presentation/produits_screen.dart';
import '../../../stock/presentation/stock_screen.dart';
import '../../../tiers/presentation/debiteurs_screen.dart';
import '../../../tiers/presentation/fournisseurs_screen.dart';
import '../providers/quantis_ai_controller.dart';
import '../quantis_ai_launcher.dart';
import '../../services/quantis_ai_service.dart';
import '../../services/quantis_voice_service.dart';
import 'jarvis_orb_visualizer.dart';

/// Modal immersif plein écran — Secrétaire Vocal IA V2 (Voice-First)
/// S'ouvre directement sur l'écoute micro, exécute dans les vrais registres,
/// répond à voix haute et affiche le bouton de preuve cliquable vers le vrai écran.
class JarvisVoiceModal extends ConsumerStatefulWidget {
  final BuildContext? parentContext;
  const JarvisVoiceModal({super.key, this.parentContext});

  static Future<void> show(BuildContext context) {
    return showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Secrétaire Vocal Quantis',
      barrierColor: Colors.black.withValues(alpha: 0.85),
      pageBuilder: (dialogCtx, anim1, anim2) => JarvisVoiceModal(parentContext: context),
      transitionBuilder: (context, anim1, anim2, child) {
        return FadeTransition(
          opacity: anim1,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.96, end: 1.0).animate(
              CurvedAnimation(parent: anim1, curve: Curves.easeOutCubic),
            ),
            child: child,
          ),
        );
      },
    );
  }

  @override
  ConsumerState<JarvisVoiceModal> createState() => _JarvisVoiceModalState();
}

class _JarvisVoiceModalState extends ConsumerState<JarvisVoiceModal> {
  final _voiceService = QuantisVoiceService();
  final _manualInputController = TextEditingController();

  VoiceState _state = VoiceState.standby;
  String _currentTranscript = '';
  String _lastAssistantResponse = '';
  String? _lastNavigateModule;
  String? _lastWhatsappMessage;
  String? _pendingSummary;
  bool _awaitingReply = false;
  List<String> _dynamicReplies = [];
  String? _voiceErrorHint;
  double _audioLevel = 0.0;
  List<ActionStep> _actions = [];
  Timer? _autoListenTimer;

  StreamSubscription? _stateSub;
  StreamSubscription? _audioSub;
  StreamSubscription? _partialSub;
  StreamSubscription? _finalSub;
  StreamSubscription? _actionSub;
  StreamSubscription? _errorSub;

  static const _defaultQuickCommands = [
    ('🛒 Faire une vente', 'Fais une vente'),
    ('💳 Qui me doit combien ?', 'Qui me doit combien ?'),
    ('🏭 Je dois combien à qui ?', 'Je dois combien à qui ?'),
    ('💸 Enregistrer une dépense', 'Enregistre une dépense'),
    ('📊 Bilan du jour', 'Bilan du jour'),
  ];

  @override
  void initState() {
    super.initState();
    _state = _voiceService.state;
    _actions = _voiceService.currentActions;

    _stateSub = _voiceService.stateStream.listen((state) {
      if (mounted) {
        final wasSpeaking = _state == VoiceState.speaking;
        setState(() {
          _state = state;
          if (state == VoiceState.listening) {
            _voiceErrorHint = null;
          }
          if (state == VoiceState.speaking) {
            _autoListenTimer?.cancel();
          }
        });
        if (wasSpeaking &&
            state == VoiceState.standby &&
            (_awaitingReply || (!_voiceService.isMuted && _lastNavigateModule == null))) {
          _scheduleAutoRelisten(delayMs: 550);
        }
      }
    });

    _audioSub = _voiceService.audioLevelStream.listen((lvl) {
      if (mounted) setState(() => _audioLevel = lvl);
    });

    _partialSub = _voiceService.partialTranscriptStream.listen((text) {
      if (mounted && _state == VoiceState.listening) {
        setState(() {
          _currentTranscript = text;
          if (!_awaitingReply) {
            _lastAssistantResponse = '';
            _lastNavigateModule = null;
            _lastWhatsappMessage = null;
          }
        });
      }
    });

    _finalSub = _voiceService.finalTranscriptStream.listen((text) {
      if (mounted && text.isNotEmpty && _state != VoiceState.speaking && _state != VoiceState.processing) {
        setState(() => _currentTranscript = text);
        _handleFinalSpeech(text);
      }
    });

    _actionSub = _voiceService.actionStepStream.listen((actions) {
      if (mounted) setState(() => _actions = actions);
    });

    _errorSub = _voiceService.errorStream.listen((errMsg) {
      if (mounted) {
        setState(() => _voiceErrorHint = errMsg);
      }
    });

    // Démarrer l'écoute vocale dès l'ouverture
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _voiceService.startListening();
    });
  }

  @override
  void dispose() {
    _autoListenTimer?.cancel();
    _stateSub?.cancel();
    _audioSub?.cancel();
    _partialSub?.cancel();
    _finalSub?.cancel();
    _actionSub?.cancel();
    _errorSub?.cancel();
    _manualInputController.dispose();
    _voiceService.stopListening();
    _voiceService.stopSpeaking();
    super.dispose();
  }

  void _scheduleAutoRelisten({int delayMs = 700}) {
    _autoListenTimer?.cancel();
    _autoListenTimer = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted) return;
      if (_state == VoiceState.standby && _voiceErrorHint == null) {
        setState(() => _currentTranscript = '');
        _voiceService.startListening();
      }
    });
  }

  void _toggleListening() {
    _autoListenTimer?.cancel();
    if (_state == VoiceState.listening) {
      final textToSubmit = _currentTranscript.trim();
      _voiceService.stopListening();
      if (textToSubmit.isNotEmpty) {
        _handleFinalSpeech(textToSubmit);
      }
    } else {
      setState(() {
        _currentTranscript = '';
        if (!_awaitingReply) {
          _lastAssistantResponse = '';
          _lastNavigateModule = null;
          _lastWhatsappMessage = null;
        }
        _voiceErrorHint = null;
      });
      _voiceService.startListening();
    }
  }

  Future<void> _handleFinalSpeech(String speechText) async {
    final trimmed = speechText.trim();
    if (trimmed.isEmpty || _state == VoiceState.processing) return;

    setState(() {
      _currentTranscript = trimmed;
      _lastAssistantResponse = '';
      _lastNavigateModule = null;
      _lastWhatsappMessage = null;
    });

    _voiceService.stopListening();
    _voiceService.setProcessing();
    _voiceService.clearActions();

    final response = await ref.read(quantisAiProvider.notifier).sendMessage(
      trimmed,
      onEvent: (event) {
        if (!mounted) return;
        if (event.type == ChatStreamEventType.step) {
          final stepId = event.step ?? 'step_${DateTime.now().millisecondsSinceEpoch}';
          for (final a in _voiceService.currentActions) {
            if (a.status == ActionStatus.running) {
              _voiceService.updateAction(a.id, ActionStatus.success);
            }
          }
          _voiceService.addAction(
            stepId,
            event.label ?? 'Traitement en cours...',
            icon: event.icon ?? '⚙️',
          );
        } else if (event.type == ChatStreamEventType.complete) {
          for (final a in _voiceService.currentActions) {
            if (a.status == ActionStatus.running) {
              _voiceService.updateAction(a.id, ActionStatus.success);
            }
          }
        } else if (event.type == ChatStreamEventType.error) {
          for (final a in _voiceService.currentActions) {
            if (a.status == ActionStatus.running) {
              _voiceService.updateAction(a.id, ActionStatus.error);
            }
          }
        }
      },
    );

    if (response != null && mounted) {
      setState(() {
        _lastAssistantResponse = response.text;
        _lastNavigateModule = response.navigateModule;
        _lastWhatsappMessage = response.whatsappMessage;
        _awaitingReply = response.awaitingReply;
        _pendingSummary = response.pendingSummary;
        _dynamicReplies = response.awaitingReply ? response.suggestions : [];
        if (_state == VoiceState.processing) {
          _state = VoiceState.standby;
        }
      });

      _voiceService.addAction(
        'speak',
        response.awaitingReply ? 'Quantis attend votre réponse...' : 'Réponse vocale...',
        icon: response.awaitingReply ? '💬' : '🔊',
      );
      _voiceService.speak(response.text);

      Future.delayed(const Duration(milliseconds: 1200), () {
        if (mounted) {
          _voiceService.updateAction('speak', ActionStatus.success);
        }
      });

      // Si le son est coupé, ré-ouvrir rapidement le micro après une question.
      // Si Quantis parle à voix haute, on attend STRICTEMENT onSpeakEnd (+ garde anti-écho 500ms)
      // pour que le micro n'entende JAMAIS les haut-parleurs de Quantis !
      if (response.awaitingReply && _voiceService.isMuted) {
        _scheduleAutoRelisten(delayMs: 550);
      }
    } else if (mounted) {
      _voiceService.stopListening();
      setState(() => _state = VoiceState.standby);
    }
  }

  String _moduleLabel(String key) {
    switch (key) {
      case 'credits':
        return 'Vérifier dans Crédits Clients';
      case 'factures':
        return 'Vérifier dans Factures';
      case 'fournisseurs':
        return 'Vérifier dans Fournisseurs';
      case 'caisse':
        return 'Vérifier dans Caisse & Compta';
      case 'stock':
        return 'Vérifier dans Stock';
      case 'produits':
        return 'Vérifier dans Catalogue';
      default:
        return 'Voir le détail';
    }
  }

  void _openRealModule(String moduleKey) {
    Widget? screen;
    switch (moduleKey) {
      case 'credits':
        screen = const DebiteursScreen();
        break;
      case 'factures':
        screen = const DocumentsScreen();
        break;
      case 'fournisseurs':
        screen = const FournisseursScreen();
        break;
      case 'caisse':
        screen = const ComptabiliteScreen();
        break;
      case 'stock':
        screen = const StockScreen();
        break;
      case 'produits':
        screen = const ProduitsScreen();
        break;
      case 'dashboard':
        Navigator.of(context).pop();
        return;
    }
    if (screen != null) {
      final parentCtx = widget.parentContext;
      Navigator.of(context).pop();
      if (parentCtx != null && parentCtx.mounted) {
        Navigator.of(parentCtx).push(MaterialPageRoute(builder: (_) => screen!));
      }
    }
  }

  void _switchToChat() {
    final parentCtx = widget.parentContext;
    Navigator.of(context).pop();
    if (parentCtx != null && parentCtx.mounted) {
      showQuantisAiChat(parentCtx);
    }
  }

  @override
  Widget build(BuildContext context) {
    final aiState = ref.watch(quantisAiProvider);
    final isProcessing = aiState.isLoading || _state == VoiceState.processing;
    final effectiveState = isProcessing ? VoiceState.processing : _state;
    final screenHeight = MediaQuery.of(context).size.height;
    final orbSize = screenHeight < 700 ? 150.0 : 196.0;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Container(
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: Alignment.topCenter,
            radius: 1.3,
            colors: [
              const Color(0xFF0F1E54).withValues(alpha: 0.98),
              const Color(0xFF04091E).withValues(alpha: 0.99),
            ],
          ),
        ),
        child: SafeArea(
          child: Column(
            children: [
              // Header
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xFF00E5FF).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: QuantisColors.luxuryGold.withValues(alpha: 0.55),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: const BoxDecoration(
                              color: Color(0xFF00E5FF),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Text(
                            'QUANTIS // SECRÉTAIRE VOCAL IA',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.9,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: _switchToChat,
                      icon: const Icon(Icons.chat_bubble_outline_rounded, size: 16, color: QuantisColors.luxuryGold),
                      label: const Text(
                        'Chat',
                        style: TextStyle(color: QuantisColors.luxuryGold, fontWeight: FontWeight.w700, fontSize: 12.5),
                      ),
                      style: TextButton.styleFrom(
                        backgroundColor: Colors.white.withValues(alpha: 0.08),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: _voiceService.isMuted ? 'Activer la voix' : 'Couper la voix',
                      icon: Icon(
                        _voiceService.isMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                        color: Colors.white70,
                      ),
                      onPressed: () {
                        setState(() {
                          _voiceService.isMuted = !_voiceService.isMuted;
                        });
                      },
                    ),
                    IconButton(
                      tooltip: 'Fermer',
                      icon: const Icon(Icons.close_rounded, color: Colors.white70),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),

              // Zone centrale scrollable (évite tout débordement)
              Expanded(
                child: Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 640),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Orbe holographique vocal
                          JarvisOrbVisualizer(
                            state: effectiveState,
                            audioLevel: _audioLevel,
                            size: orbSize,
                            onTap: _toggleListening,
                          ),

                          const SizedBox(height: 18),

                          // Statut live
                          Text(
                            _getStatusText(effectiveState),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: _getStatusColor(effectiveState),
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.3,
                            ),
                          ),

                          const SizedBox(height: 10),

                          // Vu-mètre audio en direct
                          if (_state == VoiceState.listening)
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 32),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        _audioLevel > 0.04 ? Icons.graphic_eq_rounded : Icons.mic_none_rounded,
                                        size: 16,
                                        color: _audioLevel > 0.04 ? const Color(0xFF00E5FF) : Colors.white54,
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        _audioLevel > 0.04
                                            ? 'Micro actif — Parlez naturellement...'
                                            : 'Micro ouvert — En attente de votre voix...',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                          color: _audioLevel > 0.04 ? const Color(0xFF00E5FF) : Colors.white60,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(4),
                                    child: LinearProgressIndicator(
                                      value: (_audioLevel * 3.5).clamp(0.05, 1.0),
                                      backgroundColor: Colors.white12,
                                      valueColor: AlwaysStoppedAnimation(
                                        _audioLevel > 0.04 ? const Color(0xFF00E5FF) : Colors.white30,
                                      ),
                                      minHeight: 4,
                                    ),
                                  ),
                                ],
                              ),
                            ),

                          // Message d'aide si micro bloqué / absent
                          if (_voiceErrorHint != null) ...[
                            const SizedBox(height: 10),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.45)),
                              ),
                              child: Row(
                                children: [
                                  const Icon(Icons.info_outline_rounded, color: Color(0xFFFBBF24), size: 18),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      _voiceErrorHint!,
                                      style: const TextStyle(color: Color(0xFFFEF3C7), fontSize: 12.5, height: 1.35),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],

                          // Timeline d'actions en temps réel
                          if (_actions.isNotEmpty) ...[
                            const SizedBox(height: 14),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.04),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: _actions.map((action) => Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: Row(
                                    children: [
                                      SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: action.status == ActionStatus.running
                                            ? CircularProgressIndicator(
                                                strokeWidth: 2,
                                                valueColor: AlwaysStoppedAnimation(_getStatusColor(effectiveState)),
                                              )
                                            : Icon(
                                                action.status == ActionStatus.success
                                                    ? Icons.check_circle_rounded
                                                    : Icons.error_rounded,
                                                color: action.status == ActionStatus.success
                                                    ? const Color(0xFF10B981)
                                                    : const Color(0xFFEF4444),
                                                size: 16,
                                              ),
                                      ),
                                      const SizedBox(width: 10),
                                      Text(action.icon, style: const TextStyle(fontSize: 13)),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          action.label,
                                          style: TextStyle(
                                            color: action.status == ActionStatus.running ? Colors.white : Colors.white70,
                                            fontSize: 13,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                )).toList(),
                              ),
                            ),
                          ],

                          // Bandeau « Opération en cours » (mémoire conversationnelle multi-tours)
                          if (_awaitingReply && _pendingSummary != null && _pendingSummary!.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                              decoration: BoxDecoration(
                                color: QuantisColors.luxuryGold.withValues(alpha: 0.16),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: QuantisColors.luxuryGold.withValues(alpha: 0.65)),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.pending_actions_rounded, color: QuantisColors.luxuryGold, size: 17),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      _pendingSummary!,
                                      style: const TextStyle(
                                        color: QuantisColors.luxuryGold,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],

                          const SizedBox(height: 14),

                          // Boîte Transcription & Réponse Quantis
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 250),
                            width: double.infinity,
                            constraints: const BoxConstraints(minHeight: 74, maxHeight: 200),
                            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.06),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: _lastAssistantResponse.isNotEmpty
                                    ? QuantisColors.luxuryGold.withValues(alpha: 0.45)
                                    : Colors.white.withValues(alpha: 0.12),
                              ),
                            ),
                            child: SingleChildScrollView(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_currentTranscript.isNotEmpty)
                                    Padding(
                                      padding: EdgeInsets.only(bottom: _lastAssistantResponse.isNotEmpty ? 8 : 0),
                                      child: Text(
                                        '🗣️ « $_currentTranscript »',
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          color: Color(0xFF00E5FF),
                                          fontSize: 14.5,
                                          fontStyle: FontStyle.italic,
                                          height: 1.35,
                                        ),
                                      ),
                                    ),
                                  if (_lastAssistantResponse.isNotEmpty)
                                    Text(
                                      _lastAssistantResponse.replaceAll('**', ''),
                                      textAlign: TextAlign.left,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 14,
                                        height: 1.45,
                                      ),
                                    ),
                                  if (_currentTranscript.isEmpty && _lastAssistantResponse.isEmpty)
                                    const Text(
                                      'Parlez directement (ex : « Soma BTP a pris 5 sacs de ciment à crédit », « Dépense 5 000 carburant », « Qui me doit combien ? ») ou cliquez une commande ci-dessous.',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: Colors.white70,
                                        fontSize: 13.5,
                                        height: 1.4,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),

                          // Boutons PREUVE V2 + WHATSAPP (directement dans le mode vocal !)
                          if (_lastNavigateModule != null || _lastWhatsappMessage != null) ...[
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                if (_lastNavigateModule != null && _lastNavigateModule!.isNotEmpty)
                                  ElevatedButton.icon(
                                    onPressed: () => _openRealModule(_lastNavigateModule!),
                                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                                    label: Text(
                                      _moduleLabel(_lastNavigateModule!),
                                      style: const TextStyle(fontWeight: FontWeight.w800),
                                    ),
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: QuantisColors.luxuryGold,
                                      foregroundColor: const Color(0xFF091442),
                                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                    ),
                                  ),
                                if (_lastWhatsappMessage != null && _lastWhatsappMessage!.isNotEmpty)
                                  ElevatedButton.icon(
                                    onPressed: () => WhatsappShareHelper.sendDirectMessage(
                                      phone: '',
                                      message: _lastWhatsappMessage!,
                                    ),
                                    icon: const Icon(Icons.share_rounded, size: 17),
                                    label: const Text(
                                      'Envoyer sur WhatsApp',
                                      style: TextStyle(fontWeight: FontWeight.w800),
                                    ),
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: const Color(0xFF16A34A),
                                      foregroundColor: Colors.white,
                                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                    ),
                                  ),
                              ],
                            ),
                          ],

                          // Commandes rapides 1-clic (dynamiques si Quantis attend une réponse !)
                          const SizedBox(height: 16),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: (_dynamicReplies.isNotEmpty
                                    ? _dynamicReplies.map((r) => (r, r)).toList()
                                    : _defaultQuickCommands)
                                .map((cmd) {
                              final isCancel = cmd.$1.contains('Annuler');
                              return InkWell(
                                onTap: isProcessing ? null : () => _handleFinalSpeech(cmd.$2),
                                borderRadius: BorderRadius.circular(20),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: isCancel
                                        ? const Color(0xFFEF4444).withValues(alpha: 0.16)
                                        : (_awaitingReply
                                            ? const Color(0xFF00E5FF).withValues(alpha: 0.15)
                                            : Colors.white.withValues(alpha: 0.08)),
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                      color: isCancel
                                          ? const Color(0xFFEF4444).withValues(alpha: 0.5)
                                          : (_awaitingReply
                                              ? const Color(0xFF00E5FF).withValues(alpha: 0.55)
                                              : Colors.white.withValues(alpha: 0.16)),
                                    ),
                                  ),
                                  child: Text(
                                    cmd.$1,
                                    style: TextStyle(
                                      color: isCancel ? const Color(0xFFFCA5A5) : Colors.white,
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // Barre inférieure : saisie texte rapide + gros bouton Micro
              Container(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(30),
                          border: Border.all(
                            color: const Color(0xFF00E5FF).withValues(alpha: 0.3),
                          ),
                        ),
                        child: Row(
                          children: [
                            const SizedBox(width: 16),
                            Expanded(
                              child: TextField(
                                controller: _manualInputController,
                                style: const TextStyle(color: Colors.white, fontSize: 14),
                                decoration: const InputDecoration(
                                  hintText: 'Ou tapez une commande (ex: Soma BTP a pris 5 sacs de ciment à crédit)...',
                                  hintStyle: TextStyle(color: Colors.white38, fontSize: 13),
                                  border: InputBorder.none,
                                ),
                                onSubmitted: (val) {
                                  if (val.trim().isNotEmpty) {
                                    final text = val.trim();
                                    _manualInputController.clear();
                                    _handleFinalSpeech(text);
                                  }
                                },
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.send_rounded, color: Color(0xFF00E5FF), size: 20),
                              onPressed: () {
                                final val = _manualInputController.text.trim();
                                if (val.isNotEmpty) {
                                  _manualInputController.clear();
                                  _handleFinalSpeech(val);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      InkWell(
                        onTap: isProcessing ? null : _toggleListening,
                        borderRadius: BorderRadius.circular(40),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: _state == VoiceState.listening
                                  ? [const Color(0xFFEF4444), const Color(0xFFDC2626)]
                                  : [const Color(0xFF00E5FF), const Color(0xFF2563EB)],
                            ),
                            borderRadius: BorderRadius.circular(40),
                            boxShadow: [
                              BoxShadow(
                                color: (_state == VoiceState.listening
                                        ? const Color(0xFFEF4444)
                                        : const Color(0xFF00E5FF))
                                    .withValues(alpha: 0.35),
                                blurRadius: 18,
                                spreadRadius: 1,
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _state == VoiceState.listening
                                    ? Icons.stop_rounded
                                    : Icons.mic_rounded,
                                color: Colors.white,
                                size: 22,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                _state == VoiceState.listening
                                    ? 'Arrêter & Valider'
                                    : 'Activer le micro',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _getStatusText(VoiceState state) {
    switch (state) {
      case VoiceState.listening:
        return '🎙️ Je vous écoute...';
      case VoiceState.processing:
        return '🧠 Enregistrement dans vos registres...';
      case VoiceState.speaking:
        return '🔊 Quantis vous répond...';
      case VoiceState.error:
        return '⚠️ Micro en pause — utilisez le clavier ou un clic rapide';
      case VoiceState.standby:
        return '✨ Prêt — Cliquez le micro ou choisissez une action';
    }
  }

  Color _getStatusColor(VoiceState state) {
    switch (state) {
      case VoiceState.listening:
        return const Color(0xFF00E5FF);
      case VoiceState.processing:
        return const Color(0xFFA78BFA);
      case VoiceState.speaking:
        return const Color(0xFF34D399);
      case VoiceState.error:
        return const Color(0xFFFBBF24);
      case VoiceState.standby:
        return Colors.white;
    }
  }
}
