import 'dart:async';
import 'package:flutter/foundation.dart';

/// Bannière visuelle de preuve affichée en haut de l'onglet cible après une action Quantis IA.
class CopilotProofBanner {
  final String title;
  final String moduleKey;
  final String moduleLabel;
  final String? detail;
  final DateTime createdAt;

  const CopilotProofBanner({
    required this.title,
    required this.moduleKey,
    required this.moduleLabel,
    this.detail,
    required this.createdAt,
  });
}

/// Bus léger reliant le Copilote Vocal Quantis au Shell principal de l'application :
/// - Ouvre / ferme le Dock Vocal flottant sans masquer les vrais écrans ERP
/// - Redirige en direct vers l'onglet exact concerné (Factures, Crédits, Caisse, Stock...)
/// - Déclenche le rechargement des données + la bannière visuelle de preuve.
class QuantisCopilotBridge {
  QuantisCopilotBridge._();
  static final QuantisCopilotBridge instance = QuantisCopilotBridge._();

  final ValueNotifier<bool> isVoiceOpen = ValueNotifier<bool>(false);
  final ValueNotifier<CopilotProofBanner?> proofBanner = ValueNotifier<CopilotProofBanner?>(null);

  void Function(String moduleKey, {String? proofTitle, String? proofDetail})? _navigator;
  Timer? _bannerTimer;

  bool get hasNavigator => _navigator != null;

  void registerNavigator(
    void Function(String moduleKey, {String? proofTitle, String? proofDetail}) handler,
  ) {
    _navigator = handler;
  }

  void unregisterNavigator() {
    _navigator = null;
  }

  void openVoice() {
    isVoiceOpen.value = true;
  }

  void closeVoice() {
    isVoiceOpen.value = false;
  }

  void toggleVoice() {
    isVoiceOpen.value = !isVoiceOpen.value;
  }

  void dismissBanner() {
    _bannerTimer?.cancel();
    proofBanner.value = null;
  }

  /// Redirige immédiatement vers l'onglet métier concerné et affiche la preuve visuelle.
  bool navigateTo(String moduleKey, {String? proofTitle, String? proofDetail}) {
    final normalized = moduleKey.trim().toLowerCase();
    if (normalized.isEmpty) return false;

    final label = moduleDisplayName(normalized);
    _bannerTimer?.cancel();
    proofBanner.value = CopilotProofBanner(
      title: (proofTitle != null && proofTitle.trim().isNotEmpty)
          ? proofTitle.trim()
          : 'Action Quantis terminée',
      moduleKey: normalized,
      moduleLabel: label,
      detail: proofDetail,
      createdAt: DateTime.now(),
    );
    _bannerTimer = Timer(const Duration(seconds: 9), () {
      proofBanner.value = null;
    });

    if (_navigator != null) {
      _navigator!(normalized, proofTitle: proofTitle, proofDetail: proofDetail);
      return true;
    }
    return false;
  }

  static String moduleDisplayName(String key) {
    switch (key.toLowerCase()) {
      case 'factures':
        return 'Factures & Commandes';
      case 'credits':
        return 'Crédits & Créances';
      case 'fournisseurs':
        return 'Fournisseurs';
      case 'caisse':
        return 'Caisse & Compta';
      case 'stock':
        return 'Stock';
      case 'produits':
        return 'Articles & Produits';
      case 'clients':
        return 'Clients';
      case 'dashboard':
        return 'Tableau de bord';
      default:
        return 'Registre Quantis';
    }
  }
}

