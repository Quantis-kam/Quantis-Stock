import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/theme/quantis_theme.dart';
import '../../../../core/utils/whatsapp_share_helper.dart';
import '../../services/quantis_ai_service.dart';
import '../../services/quantis_copilot_bridge.dart';
import '../../services/quantis_voice_service.dart';
import '../models/chat_ui_message.dart';
import '../providers/quantis_ai_controller.dart';
import '../quantis_ai_launcher.dart';

/// Dock Vocal Flottant Quantis V2 — Design Fintech / Executive épuré.
///
/// Ne masque JAMAIS l'application sous un écran noir : flotte proprement en bas à droite
/// (ou en bas sur mobile), redirige automatiquement vers l'onglet exact dès qu'une action
/// est réalisée, et affiche la preuve en direct tout en parlant à l'utilisateur.
class QuantisVoiceDock extends ConsumerStatefulWidget {
  const QuantisVoiceDock({super.key});

  @override
  ConsumerState<QuantisVoiceDock> createState() => _QuantisVoiceDockState();
}

class _QuantisVoiceDockState extends ConsumerState<QuantisVoiceDock>
    with TickerProviderStateMixin {
  final _voiceService = QuantisVoiceService();
  final _inputController = TextEditingController();

  late final AnimationController _waveController;
  late final AnimationController _pulseController;

  VoiceState _state = VoiceState.standby;
  double _audioLevel = 0.0;
  String _currentTranscript = '';
  String _lastAssistantText = '';
  String? _pendingSummary;
  String? _activeStepLabel;
  String? _redirectedModuleKey;
  String? _redirectedModuleLabel;
  String? _lastWhatsappMessage;
  String? _voiceErrorHint;
  bool _awaitingReply = false;
  bool _conversationActive = true;
  // Forme réduite par défaut : plus élégante, discrète et facile à manier (clic pour passer en grande forme).
  bool _minimized = true;
  List<String> _dynamicReplies = [];
  Timer? _autoListenTimer;

  StreamSubscription? _stateSub;
  StreamSubscription? _audioSub;
  StreamSubscription? _partialSub;
  StreamSubscription? _finalSub;
  StreamSubscription? _audioCapturedSub;
  StreamSubscription? _silenceSub;
  StreamSubscription? _errorSub;

  static const _starterCommands = [
    'Faire une vente',
    'Qui me doit combien ?',
    'Bilan du jour',
    'Enregistrer une dépense',
  ];

  @override
  void initState() {
    super.initState();
    _waveController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    )..repeat(reverse: true);

    _state = _voiceService.state;

    _stateSub = _voiceService.stateStream.listen((state) {
      if (!mounted) return;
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
      // Conversation mains-libres continue : dès que Quantis finit de parler,
      // rouvrir automatiquement le micro (après la garde anti-écho JS) tant que la conversation est active !
      if (wasSpeaking && state == VoiceState.standby && _conversationActive) {
        _scheduleAutoRelisten(delayMs: 280);
      }
    });

    _silenceSub = _voiceService.silenceStream.listen((_) {
      if (mounted) {
        setState(() => _conversationActive = false);
      }
    });

    _audioSub = _voiceService.audioLevelStream.listen((lvl) {
      if (mounted) setState(() => _audioLevel = lvl);
    });

    _partialSub = _voiceService.partialTranscriptStream.listen((text) {
      if (mounted && _state == VoiceState.listening) {
        setState(() {
          _currentTranscript = text;
        });
      }
    });

    _finalSub = _voiceService.finalTranscriptStream.listen((text) {
      if (mounted &&
          text.trim().isNotEmpty &&
          _state != VoiceState.speaking &&
          _state != VoiceState.processing) {
        setState(() => _currentTranscript = text.trim());
        _submitCommand(text.trim());
      }
    });

    // Mode Vocal Universel (Brave, Firefox, Safari iOS, secours réseau Chrome) -> Gemini Audio natif !
    _audioCapturedSub = _voiceService.audioCapturedStream.listen((audio) {
      if (mounted && _state != VoiceState.speaking && _state != VoiceState.processing) {
        _submitVoiceAudio(audio);
      }
    });

    _errorSub = _voiceService.errorStream.listen((err) {
      if (mounted) setState(() => _voiceErrorHint = err);
    });

    // Ouvrir l'écoute micro dès l'apparition du dock (si pas déjà démarré dans le geste clic)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_voiceService.state != VoiceState.listening &&
          _voiceService.state != VoiceState.processing &&
          _voiceService.state != VoiceState.speaking &&
          _voiceService.state != VoiceState.error) {
        _voiceService.startListening();
      } else if (_voiceService.state == VoiceState.error && _voiceService.lastErrorMessage != null) {
        setState(() => _voiceErrorHint = _voiceService.lastErrorMessage);
      }
    });
  }

  @override
  void dispose() {
    _autoListenTimer?.cancel();
    _stateSub?.cancel();
    _audioSub?.cancel();
    _partialSub?.cancel();
    _finalSub?.cancel();
    _audioCapturedSub?.cancel();
    _silenceSub?.cancel();
    _errorSub?.cancel();
    _waveController.dispose();
    _pulseController.dispose();
    _inputController.dispose();
    _voiceService.stopListening();
    _voiceService.stopSpeaking();
    super.dispose();
  }

  void _scheduleAutoRelisten({int delayMs = 450}) {
    _autoListenTimer?.cancel();
    _autoListenTimer = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted) return;
      if (_state == VoiceState.standby && _voiceErrorHint == null) {
        setState(() => _currentTranscript = '');
        _voiceService.startListening();
      }
    });
  }

  bool _isStatusHint(String text) {
    final lower = text.trim().toLowerCase();
    return lower.startsWith('parlez') ||
        lower.startsWith('je vous entends') ||
        lower.startsWith('transcription') ||
        lower.startsWith('envoi');
  }

  void _toggleMic() {
    _autoListenTimer?.cancel();
    if (_state == VoiceState.listening) {
      final textToSend = _currentTranscript.trim();
      _voiceService.stopListening();
      if (textToSend.isNotEmpty && !_isStatusHint(textToSend)) {
        _submitCommand(textToSend);
      } else if (textToSend.isEmpty) {
        // L'utilisateur a volontairement coupé le micro : mettre en pause la conversation continue
        setState(() => _conversationActive = false);
      }
    } else {
      setState(() {
        _conversationActive = true;
        _currentTranscript = '';
        _voiceErrorHint = null;
        if (!_awaitingReply) {
          _redirectedModuleKey = null;
          _redirectedModuleLabel = null;
        }
      });
      _voiceService.startListening();
    }
  }

  Future<void> _submitVoiceAudio(CapturedAudio audio) async {
    if (_state == VoiceState.processing) return;

    _autoListenTimer?.cancel();
    setState(() {
      _currentTranscript = '';
      _activeStepLabel = 'Transcription en cours…';
      _voiceErrorHint = null;
    });

    _voiceService.setProcessing();

    final (response, transcript) = await ref
        .read(quantisAiProvider.notifier)
        .sendVoiceAudio(audio.base64, audio.mimeType);

    if (!mounted) return;
    if (transcript.isNotEmpty) {
      setState(() => _currentTranscript = transcript);
    }
    _applyAssistantResponse(response);
  }

  Future<void> _submitCommand(String rawText) async {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty || _state == VoiceState.processing) return;

    _autoListenTimer?.cancel();
    setState(() {
      _currentTranscript = trimmed;
      _activeStepLabel = 'Analyse en cours…';
      _voiceErrorHint = null;
    });

    _voiceService.stopListening();
    _voiceService.setProcessing();

    final response = await ref.read(quantisAiProvider.notifier).sendMessage(
      trimmed,
      onEvent: (event) {
        if (!mounted) return;
        if (event.type == ChatStreamEventType.step && event.label != null) {
          setState(() => _activeStepLabel = event.label);
        }
      },
    );

    if (!mounted) return;
    _applyAssistantResponse(response);
  }

  void _applyAssistantResponse(ChatUiMessage? response) {
    if (response == null) {
      setState(() {
        _activeStepLabel = null;
        _state = VoiceState.standby;
      });
      return;
    }

    final cleanDisplay = _formatCleanDisplayText(response.text);
    final shouldNavigate = response.navigateModule != null &&
        response.navigateModule!.isNotEmpty &&
        (response.autoNavigate || (!response.awaitingReply && response.actions.isNotEmpty));

    String? redirectedKey;
    String? redirectedLabel;

    if (shouldNavigate) {
      redirectedKey = response.navigateModule!;
      redirectedLabel = QuantisCopilotBridge.moduleDisplayName(redirectedKey);
      // Rediriger EN DIRECT sur l'onglet concerné AVANT de parler,
      // pour que la preuve visuelle apparaisse pendant que Quantis dit « C'est fait, voici… » !
      QuantisCopilotBridge.instance.navigateTo(
        redirectedKey,
        proofTitle: response.proofTitle ?? 'Action Quantis enregistrée',
        proofDetail: _firstSentence(cleanDisplay),
      );
    }

    setState(() {
      _activeStepLabel = null;
      _lastAssistantText = cleanDisplay;
      _awaitingReply = response.awaitingReply;
      _pendingSummary = response.pendingSummary;
      _dynamicReplies = response.awaitingReply ? response.suggestions : [];
      _lastWhatsappMessage = response.whatsappMessage;
      _redirectedModuleKey = redirectedKey;
      _redirectedModuleLabel = redirectedLabel;
      // Garder le micro disponible en continu pendant toute la conversation,
      // mais couper immédiatement sur fin de conversation OU en cas d'erreur (évite toute boucle infinie).
      _conversationActive = !response.endConversation && !response.isError;
      if (_state == VoiceState.processing) {
        _state = VoiceState.standby;
      }
    });

    // Réponse vocale naturelle (à la fin de sa parole, le micro se rouvre tout seul si _conversationActive == true)
    _voiceService.speak(cleanDisplay);

    if (_conversationActive && _voiceService.isMuted) {
      _scheduleAutoRelisten(delayMs: 550);
    }
  }

  static final RegExp _emojiStripRegex = RegExp(
    r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}\u{23F0}-\u{23FF}\u{200D}]',
    unicode: true,
  );

  /// Nettoie le markdown, les tableaux et tout emoji pour une lecture visuelle sobre et professionnelle.
  String _formatCleanDisplayText(String raw) {
    final noEmoji = raw.replaceAll(_emojiStripRegex, '');
    final lines = noEmoji.split('\n');
    final out = <String>[];
    for (final line in lines) {
      final t = line.trim();
      if (t.isEmpty) continue;
      // Ignorer séparateurs de tableau markdown "|---|---|"
      if (RegExp(r'^\|[\s\-:|]+\|$').hasMatch(t)) continue;
      if (t.startsWith('|') && t.endsWith('|')) {
        final cells = t
            .substring(1, t.length - 1)
            .split('|')
            .map((c) => c.replaceAll('**', '').trim())
            .where((c) => c.isNotEmpty)
            .toList();
        if (cells.isEmpty) continue;
        // Ignorer en-têtes génériques
        final lowerFirst = cells.first.toLowerCase();
        if (lowerFirst == 'indicateur' || lowerFirst == 'détail' || lowerFirst == 'poste') {
          continue;
        }
        out.add(cells.join(' : '));
      } else {
        out.add(
          t
              .replaceAll(RegExp(r'^#{1,4}\s*'), '')
              .replaceAll('**', '')
              .replaceAll('*', '')
              .replaceAll('`', '')
              .replaceAll(RegExp(r' {2,}'), ' ')
              .trim(),
        );
      }
    }
    return out.join('\n');
  }

  String _firstSentence(String text) {
    final cleaned = text.replaceAll('\n', ' ').trim();
    if (cleaned.length <= 120) return cleaned;
    return '${cleaned.substring(0, 117)}…';
  }

  @override
  Widget build(BuildContext context) {
    final aiState = ref.watch(quantisAiProvider);
    final isProcessing = aiState.isLoading || _state == VoiceState.processing;
    final effectiveState = isProcessing ? VoiceState.processing : _state;
    final mq = MediaQuery.of(context);
    final isWide = mq.size.width >= 760;

    if (_minimized) {
      return Positioned(
        right: isWide ? 24 : 12,
        left: isWide ? null : 12,
        bottom: isWide ? 24 : 76,
        child: Align(
          alignment: isWide ? Alignment.bottomRight : Alignment.bottomCenter,
          child: _buildMinimizedPill(effectiveState, isProcessing, isWide ? 370 : mq.size.width - 24),
        ),
      );
    }

    final double maxCardWidth = isWide ? 430 : mq.size.width - 20;
    final double maxBodyHeight = isWide ? 220 : math.min(180, mq.size.height * 0.28);

    return Positioned(
      right: isWide ? 24 : 10,
      left: isWide ? null : 10,
      bottom: isWide ? 24 : 72,
      child: Material(
        color: Colors.transparent,
        child: AnimatedBuilder(
          animation: _pulseController,
          builder: (context, child) {
            final isActive = effectiveState == VoiceState.listening ||
                effectiveState == VoiceState.speaking ||
                effectiveState == VoiceState.processing;
            final glowAlpha = isActive ? (0.18 + _pulseController.value * 0.16) : 0.08;
            return Container(
              width: maxCardWidth,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(22),
                gradient: isActive
                    ? LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: effectiveState == VoiceState.listening
                            ? [QuantisColors.royalBlue, QuantisColors.luxuryGold]
                            : effectiveState == VoiceState.speaking
                                ? [const Color(0xFF059669), QuantisColors.royalBlue]
                                : [QuantisColors.luxuryGold, QuantisColors.royalBlue],
                      )
                    : null,
                border: isActive ? null : Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF091442).withValues(alpha: glowAlpha),
                    blurRadius: isActive ? 28 : 20,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              padding: EdgeInsets.all(isActive ? 1.8 : 0),
              child: child,
            );
          },
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(20.5),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildHeader(effectiveState),
                const Divider(height: 1, color: Color(0xFFF1F5F9)),

                // Contenu principal épuré
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Badge preuve en direct lorsqu'une redirection vient d'avoir lieu
                      if (_redirectedModuleLabel != null) ...[
                        InkWell(
                          onTap: () {
                            if (_redirectedModuleKey != null) {
                              QuantisCopilotBridge.instance.navigateTo(
                                _redirectedModuleKey!,
                                proofTitle: 'Vue actualisée',
                              );
                            }
                          },
                          borderRadius: BorderRadius.circular(10),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            decoration: BoxDecoration(
                              color: const Color(0xFFECFDF5),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: const Color(0xFF10B981).withValues(alpha: 0.4)),
                            ),
                            child: Row(
                              children: [
                                const Icon(Icons.verified_rounded, size: 16, color: Color(0xFF059669)),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Text(
                                    'Affiché dans $_redirectedModuleLabel',
                                    style: const TextStyle(
                                      color: Color(0xFF065F46),
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const Text(
                                  'Preuve live',
                                  style: TextStyle(
                                    color: Color(0xFF059669),
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                      ],

                      // Badge opération guidée en cours (multi-tours)
                      if (_awaitingReply && _pendingSummary != null && _pendingSummary!.isNotEmpty) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEFCE8),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: QuantisColors.luxuryGold.withValues(alpha: 0.55)),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.auto_awesome_rounded, size: 14, color: Color(0xFFB45309)),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  _pendingSummary!,
                                  style: const TextStyle(
                                    color: Color(0xFF78350F),
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                      ],

                      // Zone transcription + réponse Quantis
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: maxBodyHeight),
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (_currentTranscript.isNotEmpty)
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: Container(
                                    margin: const EdgeInsets.only(bottom: 8, left: 28),
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                    decoration: BoxDecoration(
                                      color: QuantisColors.royalBlue.withValues(alpha: 0.08),
                                      borderRadius: const BorderRadius.only(
                                        topLeft: Radius.circular(14),
                                        topRight: Radius.circular(14),
                                        bottomLeft: Radius.circular(14),
                                        bottomRight: Radius.circular(4),
                                      ),
                                    ),
                                    child: Text(
                                      '« $_currentTranscript »',
                                      style: const TextStyle(
                                        color: Color(0xFF091442),
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        height: 1.35,
                                      ),
                                    ),
                                  ),
                                ),

                              if (isProcessing && _activeStepLabel != null)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF8FAFC),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: const Color(0xFFE2E8F0)),
                                  ),
                                  child: Row(
                                    children: [
                                      const SizedBox(
                                        width: 15,
                                        height: 15,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: QuantisColors.royalBlue,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Text(
                                          _activeStepLabel!,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            color: Color(0xFF334155),
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              else if (_lastAssistantText.isNotEmpty)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF8FAFC),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: const Color(0xFFE2E8F0)),
                                  ),
                                  child: Text(
                                    _lastAssistantText,
                                    style: const TextStyle(
                                      color: Color(0xFF0F172A),
                                      fontSize: 13.5,
                                      height: 1.45,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                )
                              else
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF8FAFC),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: const Text(
                                    'Parlez naturellement — je m\'occupe de vos ventes, crédits, dépenses et stocks, puis je vous affiche directement la preuve sur le bon onglet.',
                                    style: TextStyle(
                                      color: Color(0xFF475569),
                                      fontSize: 12.5,
                                      height: 1.4,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),

                      if (_voiceErrorHint != null) ...[
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFFFBEB),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: const Color(0xFFFCD34D)),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.mic_off_rounded, size: 15, color: Color(0xFFB45309)),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _voiceErrorHint!,
                                  style: const TextStyle(fontSize: 11.5, color: Color(0xFF92400E), height: 1.3),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],

                      if (_lastWhatsappMessage != null && _lastWhatsappMessage!.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: () => WhatsappShareHelper.sendDirectMessage(
                              phone: '',
                              message: _lastWhatsappMessage!,
                            ),
                            icon: const Icon(Icons.share_rounded, size: 16),
                            label: const Text(
                              'Envoyer le bilan sur WhatsApp',
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                            ),
                            style: TextButton.styleFrom(
                              backgroundColor: const Color(0xFF16A34A),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          ),
                        ),
                      ],

                      // Rangée unique horizontale de réponses rapides / raccourcis (zéro surcharge visuelle)
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 32,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: _dynamicReplies.isNotEmpty
                              ? _dynamicReplies.length
                              : _starterCommands.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 6),
                          itemBuilder: (context, idx) {
                            final label = _dynamicReplies.isNotEmpty
                                ? _dynamicReplies[idx]
                                : _starterCommands[idx];
                            final isCancel = label.toLowerCase().contains('annul');
                            return InkWell(
                              onTap: isProcessing ? null : () => _submitCommand(label),
                              borderRadius: BorderRadius.circular(16),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                                decoration: BoxDecoration(
                                  color: isCancel
                                      ? const Color(0xFFFEF2F2)
                                      : (_awaitingReply
                                          ? QuantisColors.royalBlue.withValues(alpha: 0.08)
                                          : const Color(0xFFF8FAFC)),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: isCancel
                                        ? const Color(0xFFFECACA)
                                        : (_awaitingReply
                                            ? QuantisColors.royalBlue.withValues(alpha: 0.35)
                                            : const Color(0xFFE2E8F0)),
                                  ),
                                ),
                                child: Center(
                                  child: Text(
                                    label,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: isCancel
                                          ? const Color(0xFFDC2626)
                                          : QuantisColors.royalBlue,
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),

                // Barre de contrôle unifiée : saisie discrète + bouton micro signature
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                  decoration: const BoxDecoration(
                    color: Color(0xFFFAFBFD),
                    borderRadius: BorderRadius.vertical(bottom: Radius.circular(20.5)),
                    border: Border(top: BorderSide(color: Color(0xFFF1F5F9))),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Container(
                          height: 44,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(22),
                            border: Border.all(color: const Color(0xFFE2E8F0)),
                          ),
                          child: Row(
                            children: [
                              const SizedBox(width: 14),
                              Expanded(
                                child: TextField(
                                  controller: _inputController,
                                  style: const TextStyle(fontSize: 13, color: Color(0xFF0F172A)),
                                  decoration: const InputDecoration(
                                    hintText: 'Parlez ou écrivez une demande…',
                                    hintStyle: TextStyle(fontSize: 12.5, color: Color(0xFF94A3B8)),
                                    border: InputBorder.none,
                                    isDense: true,
                                    contentPadding: EdgeInsets.symmetric(vertical: 10),
                                  ),
                                  onSubmitted: (val) {
                                    if (val.trim().isNotEmpty) {
                                      final text = val.trim();
                                      _inputController.clear();
                                      _submitCommand(text);
                                    }
                                  },
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.arrow_upward_rounded, size: 19, color: QuantisColors.royalBlue),
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                                tooltip: 'Envoyer',
                                onPressed: isProcessing
                                    ? null
                                    : () {
                                        final val = _inputController.text.trim();
                                        if (val.isNotEmpty) {
                                          _inputController.clear();
                                          _submitCommand(val);
                                        }
                                      },
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      _buildSignatureMicButton(effectiveState, isProcessing),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(VoiceState effectiveState) {
    final statusInfo = _statusInfo(effectiveState);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 11, 8, 10),
      child: Row(
        children: [
          // Badge Q + Ondes sonores minimalistes
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF091442), QuantisColors.royalBlue],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(color: QuantisColors.luxuryGold.withValues(alpha: 0.75), width: 1.2),
            ),
            child: Center(
              child: effectiveState == VoiceState.standby || effectiveState == VoiceState.error
                  ? const Text(
                      'Q',
                      style: TextStyle(
                        color: QuantisColors.luxuryGold,
                        fontWeight: FontWeight.w900,
                        fontSize: 16,
                        fontFamily: 'SpaceGrotesk',
                      ),
                    )
                  : _ExecutiveWaveBars(
                      animation: _waveController,
                      audioLevel: _audioLevel,
                      color: effectiveState == VoiceState.speaking
                          ? const Color(0xFF34D399)
                          : QuantisColors.luxuryGold,
                      isListening: effectiveState == VoiceState.listening,
                    ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Quantis Vocal',
                  style: TextStyle(
                    fontFamily: 'SpaceGrotesk',
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF091442),
                  ),
                ),
                const SizedBox(height: 1),
                Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: statusInfo.$2,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        statusInfo.$1,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: statusInfo.$2,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Ouvrir l\'historique Chat',
            icon: const Icon(Icons.forum_outlined, size: 18, color: Color(0xFF64748B)),
            visualDensity: VisualDensity.compact,
            onPressed: () {
              QuantisCopilotBridge.instance.closeVoice();
              showQuantisAiChat(context);
            },
          ),
          IconButton(
            tooltip: _voiceService.isMuted ? 'Activer la voix' : 'Couper la voix',
            icon: Icon(
              _voiceService.isMuted ? Icons.volume_off_outlined : Icons.volume_up_outlined,
              size: 18,
              color: _voiceService.isMuted ? const Color(0xFFDC2626) : const Color(0xFF64748B),
            ),
            visualDensity: VisualDensity.compact,
            onPressed: () => setState(() => _voiceService.isMuted = !_voiceService.isMuted),
          ),
          IconButton(
            tooltip: 'Réduire',
            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 20, color: Color(0xFF64748B)),
            visualDensity: VisualDensity.compact,
            onPressed: () => setState(() => _minimized = true),
          ),
          IconButton(
            tooltip: 'Fermer',
            icon: const Icon(Icons.close_rounded, size: 19, color: Color(0xFF64748B)),
            visualDensity: VisualDensity.compact,
            onPressed: () => QuantisCopilotBridge.instance.closeVoice(),
          ),
        ],
      ),
    );
  }

  Widget _buildSignatureMicButton(VoiceState state, bool isProcessing) {
    final isListening = state == VoiceState.listening;
    return AnimatedBuilder(
      animation: _pulseController,
      builder: (context, child) {
        final ringSpread = isListening ? (2.0 + _pulseController.value * 5.0) : 0.0;
        return Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: (isListening ? const Color(0xFFDC2626) : QuantisColors.royalBlue)
                    .withValues(alpha: isListening ? 0.35 : 0.22),
                blurRadius: isListening ? 14 : 8,
                spreadRadius: ringSpread,
              ),
            ],
          ),
          child: child,
        );
      },
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: isProcessing ? null : _toggleMic,
          customBorder: const CircleBorder(),
          child: Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                colors: isListening
                    ? [const Color(0xFFEF4444), const Color(0xFFDC2626)]
                    : [const Color(0xFF091442), QuantisColors.royalBlue],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              border: Border.all(
                color: isListening ? Colors.white.withValues(alpha: 0.4) : QuantisColors.luxuryGold,
                width: 1.5,
              ),
            ),
            child: Icon(
              isListening ? Icons.stop_rounded : Icons.mic_rounded,
              color: Colors.white,
              size: 22,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMinimizedPill(VoiceState state, bool isProcessing, double maxWidth) {
    final isListening = state == VoiceState.listening;
    final isSpeaking = state == VoiceState.speaking;

    String primaryLabel;
    String? subLabel;

    if (isProcessing) {
      primaryLabel = _activeStepLabel ?? 'Transcription en cours…';
    } else if (_voiceErrorHint != null && !isListening) {
      primaryLabel = 'Micro bloqué — touchez pour voir';
    } else if (isListening) {
      primaryLabel = (_currentTranscript.isNotEmpty && !_isStatusHint(_currentTranscript))
          ? _currentTranscript
          : (_currentTranscript.isNotEmpty ? _currentTranscript : 'À l\'écoute…');
    } else if (isSpeaking) {
      primaryLabel = 'Quantis répond…';
      if (_lastAssistantText.isNotEmpty) {
        subLabel = _firstSentence(_lastAssistantText);
      }
    } else {
      primaryLabel = _conversationActive ? 'Quantis Vocal • Prêt' : 'Quantis Vocal • En veille';
      if (_redirectedModuleLabel != null) {
        subLabel = 'Affiché dans $_redirectedModuleLabel';
      } else if (_lastAssistantText.isNotEmpty) {
        subLabel = _firstSentence(_lastAssistantText);
      }
    }

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          decoration: BoxDecoration(
            color: const Color(0xFF091442),
            borderRadius: BorderRadius.circular(32),
            border: Border.all(
              color: isListening
                  ? QuantisColors.luxuryGold
                  : isSpeaking
                      ? const Color(0xFF34D399)
                      : QuantisColors.luxuryGold.withValues(alpha: 0.7),
              width: 1.4,
            ),
            boxShadow: [
              BoxShadow(
                color: const Color(0xFF091442).withValues(alpha: 0.34),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Zone cliquable gauche+centre : agrandir vers la grande forme
              Flexible(
                child: InkWell(
                  onTap: () => setState(() => _minimized = false),
                  borderRadius: BorderRadius.circular(24),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isProcessing)
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: QuantisColors.luxuryGold,
                            ),
                          )
                        else if (isListening || isSpeaking)
                          _ExecutiveWaveBars(
                            animation: _waveController,
                            audioLevel: _audioLevel,
                            color: isSpeaking ? const Color(0xFF34D399) : QuantisColors.luxuryGold,
                            isListening: isListening,
                          )
                        else
                          Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: QuantisColors.royalBlue,
                              shape: BoxShape.circle,
                              border: Border.all(color: QuantisColors.luxuryGold, width: 1),
                            ),
                            child: const Center(
                              child: Text(
                                'Q',
                                style: TextStyle(
                                  color: QuantisColors.luxuryGold,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w900,
                                  fontFamily: 'SpaceGrotesk',
                                ),
                              ),
                            ),
                          ),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                primaryLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              if (subLabel != null && subLabel.isNotEmpty)
                                Text(
                                  subLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.72),
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              // Bouton micro/stop direct dans la bulle réduite
              InkWell(
                onTap: isProcessing ? null : _toggleMic,
                customBorder: const CircleBorder(),
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: isListening ? const Color(0xFFDC2626) : QuantisColors.royalBlue,
                    border: Border.all(
                      color: isListening ? Colors.white.withValues(alpha: 0.5) : QuantisColors.luxuryGold,
                      width: 1.2,
                    ),
                  ),
                  child: Icon(
                    isListening ? Icons.stop_rounded : Icons.mic_rounded,
                    color: Colors.white,
                    size: 16,
                  ),
                ),
              ),
              const SizedBox(width: 2),
              // Bouton agrandir
              InkWell(
                onTap: () => setState(() => _minimized = false),
                customBorder: const CircleBorder(),
                child: const Padding(
                  padding: EdgeInsets.all(5),
                  child: Icon(Icons.keyboard_arrow_up_rounded, color: QuantisColors.luxuryGold, size: 19),
                ),
              ),
              // Bouton fermer
              InkWell(
                onTap: () => QuantisCopilotBridge.instance.closeVoice(),
                customBorder: const CircleBorder(),
                child: Padding(
                  padding: const EdgeInsets.all(5),
                  child: Icon(Icons.close_rounded, color: Colors.white.withValues(alpha: 0.7), size: 16),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  (String, Color) _statusInfo(VoiceState state) {
    switch (state) {
      case VoiceState.listening:
        return ('Conversation active — À l\'écoute…', QuantisColors.royalBlue);
      case VoiceState.processing:
        return ('Exécution en cours…', const Color(0xFFD97706));
      case VoiceState.speaking:
        return ('Quantis répond…', const Color(0xFF059669));
      case VoiceState.error:
        return ('Micro en pause', const Color(0xFFD97706));
      case VoiceState.standby:
        if (_voiceErrorHint != null) {
          return ('Micro non autorisé — cliquez pour réessayer', const Color(0xFFD97706));
        }
        return (_conversationActive ? 'Reprise du micro…' : 'Micro en veille — cliquez pour parler', const Color(0xFF64748B));
    }
  }
}

/// 5 barres d'égaliseur vocal minimalistes et fluides (remplace l'orbe sci-fi).
class _ExecutiveWaveBars extends StatelessWidget {
  final Animation<double> animation;
  final double audioLevel;
  final Color color;
  final bool isListening;

  const _ExecutiveWaveBars({
    required this.animation,
    required this.audioLevel,
    required this.color,
    required this.isListening,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final t = animation.value * 2 * math.pi;
        final amp = isListening ? (0.35 + (audioLevel * 3.0).clamp(0.0, 0.65)) : 0.55;
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: List.generate(4, (i) {
            final phase = t + i * 1.1;
            final h = (5.0 + (math.sin(phase).abs() * 13.0 * amp)).clamp(4.0, 18.0);
            return Container(
              width: 3,
              height: h,
              margin: const EdgeInsets.symmetric(horizontal: 1.2),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(2),
              ),
            );
          }),
        );
      },
    );
  }
}

/// Bannière visuelle de preuve affichée en haut de l'écran cible lorsque Quantis redirige l'utilisateur.
class CopilotProofBannerOverlay extends StatelessWidget {
  const CopilotProofBannerOverlay({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<CopilotProofBanner?>(
      valueListenable: QuantisCopilotBridge.instance.proofBanner,
      builder: (context, banner, _) {
        if (banner == null) return const SizedBox.shrink();
        final isWide = MediaQuery.of(context).size.width >= 760;

        return Positioned(
          top: isWide ? 68 : 14,
          left: isWide ? 104 : 12,
          right: isWide ? 24 : 12,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Material(
                color: Colors.transparent,
                child: TweenAnimationBuilder<double>(
                  key: ValueKey(banner.createdAt.millisecondsSinceEpoch),
                  tween: Tween(begin: 0.0, end: 1.0),
                  duration: const Duration(milliseconds: 280),
                  curve: Curves.easeOutCubic,
                  builder: (context, val, child) => Opacity(
                    opacity: val,
                    child: Transform.translate(
                      offset: Offset(0, -14 * (1 - val)),
                      child: child,
                    ),
                  ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                    decoration: BoxDecoration(
                      color: const Color(0xFF091442),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFF10B981), width: 1.4),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF091442).withValues(alpha: 0.24),
                          blurRadius: 18,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 30,
                          height: 30,
                          decoration: const BoxDecoration(
                            color: Color(0xFF10B981),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(Icons.check_rounded, color: Colors.white, size: 18),
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      '${banner.title} • ${banner.moduleLabel}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: QuantisColors.luxuryGold,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (banner.detail != null && banner.detail!.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  banner.detail!,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    height: 1.3,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, color: Colors.white60, size: 18),
                          visualDensity: VisualDensity.compact,
                          onPressed: QuantisCopilotBridge.instance.dismissBanner,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

