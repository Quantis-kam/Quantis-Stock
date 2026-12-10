import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../../../core/theme/quantis_theme.dart';
import '../../../core/utils/whatsapp_share_helper.dart';
import '../services/quantis_ai_service.dart';

/// Écran V2 — Inventaire Éclair 5 Produits (Contrôle rapide anti-coupage en 2 minutes).
class FlashInventoryScreen extends StatefulWidget {
  const FlashInventoryScreen({super.key});

  @override
  State<FlashInventoryScreen> createState() => _FlashInventoryScreenState();
}

class _FlashInventoryScreenState extends State<FlashInventoryScreen> {
  final _numFmt = NumberFormat('#,##0', 'fr_FR');

  bool _loading = true;
  bool _submitting = false;
  String? _error;
  int? _depotId;
  String _depotNom = 'Dépôt Principal';
  List<_FlashItem> _items = [];
  Map<String, dynamic>? _result;

  @override
  void initState() {
    super.initState();
    _loadRandomItems();
  }

  Future<void> _loadRandomItems() async {
    setState(() {
      _loading = true;
      _error = null;
      _result = null;
    });
    try {
      final data = await QuantisAiService.getFlashInventory();
      final rawItems = (data['items'] as List? ?? []);
      if (mounted) {
        setState(() {
          _depotId = data['depotId'] is num ? (data['depotId'] as num).toInt() : null;
          _depotNom = data['depotNom']?.toString() ?? 'Dépôt Principal';
          _items = rawItems.map((e) {
            final m = Map<String, dynamic>.from(e as Map);
            final theo = (m['quantiteTheorique'] is num) ? (m['quantiteTheorique'] as num).toDouble() : 0.0;
            final pa = (m['prixAchat'] is num) ? (m['prixAchat'] as num).toDouble() : 0.0;
            final pv = (m['prixVente'] is num) ? (m['prixVente'] as num).toDouble() : 0.0;
            return _FlashItem(
              produitId: (m['produitId'] as num).toInt(),
              nom: m['nom']?.toString() ?? 'Produit',
              sku: m['sku']?.toString() ?? '',
              theorique: theo,
              physique: theo,
              coutUnitaire: pa > 0 ? pa : pv,
            );
          }).toList();
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = 'Impossible de charger les produits du dépôt.';
          _loading = false;
        });
      }
    }
  }

  Future<void> _submit() async {
    if (_items.isEmpty || _submitting) return;
    setState(() => _submitting = true);
    try {
      final payload = _items
          .map((it) => {
                'produitId': it.produitId,
                'quantitePhysique': it.physique,
              })
          .toList();
      final res = await QuantisAiService.applyFlashInventory(
        depotId: _depotId,
        items: payload,
      );
      if (mounted) {
        setState(() {
          _result = res;
          _submitting = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _submitting = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Erreur lors de la validation : $e'), backgroundColor: QuantisColors.error),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalDiffFcfa = _items.fold<double>(
      0,
      (acc, it) => acc + (it.physique - it.theorique) * it.coutUnitaire,
    );
    final nbMismatches = _items.where((it) => (it.physique - it.theorique).abs() > 0.001).length;

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: const Text('Inventaire Éclair (5 Produits)'),
        backgroundColor: QuantisColors.royalBlue,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            icon: const Icon(Icons.shuffle_rounded),
            tooltip: 'Tirer 5 autres articles',
            onPressed: _loading ? null : _loadRandomItems,
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline, size: 48, color: QuantisColors.error),
                        const SizedBox(height: 12),
                        Text(_error!, textAlign: TextAlign.center),
                        const SizedBox(height: 16),
                        ElevatedButton(onPressed: _loadRandomItems, child: const Text('Réessayer')),
                      ],
                    ),
                  ),
                )
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              gradient: const LinearGradient(
                                colors: [Color(0xFF091442), QuantisColors.royalBlue],
                              ),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(color: QuantisColors.luxuryGold, width: 1.5),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: QuantisColors.luxuryGold.withValues(alpha: 0.2),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: const Icon(Icons.shield_rounded, color: QuantisColors.luxuryGold, size: 28),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Contrôle Anti-Coupage • $_depotNom',
                                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
                                      ),
                                      const SizedBox(height: 4),
                                      const Text(
                                        'Comptez uniquement ces 5 articles tirés au hasard (2 min). Tout écart ajuste votre stock et prépare une alerte WhatsApp au Patron.',
                                        style: TextStyle(color: Colors.white70, fontSize: 12.5, height: 1.35),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 16),

                          if (_items.isEmpty)
                            const Card(
                              child: Padding(
                                padding: EdgeInsets.all(24),
                                child: Center(
                                  child: Text('Ajoutez d\'abord des produits à votre catalogue pour lancer l\'inventaire éclair.'),
                                ),
                              ),
                            )
                          else ...[
                            ..._items.asMap().entries.map((entry) {
                              final item = entry.value;
                              final diff = item.physique - item.theorique;
                              final hasDiff = diff.abs() > 0.001;
                              final impact = diff * item.coutUnitaire;

                              return Card(
                                margin: const EdgeInsets.only(bottom: 10),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14),
                                  side: BorderSide(
                                    color: hasDiff ? QuantisColors.error.withValues(alpha: 0.6) : QuantisColors.border,
                                    width: hasDiff ? 1.5 : 1,
                                  ),
                                ),
                                color: hasDiff ? const Color(0xFFFEF2F2) : Colors.white,
                                child: Padding(
                                  padding: const EdgeInsets.all(14),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              item.nom,
                                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: QuantisColors.textPrimary),
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              'Stock système : ${item.theorique.toStringAsFixed(0)}  •  ${hasDiff ? "Écart ${diff > 0 ? "+" : ""}${diff.toStringAsFixed(0)} (${_numFmt.format(impact.round())} FCFA)" : "Conforme ✓"}',
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: hasDiff ? FontWeight.bold : FontWeight.w500,
                                                color: hasDiff ? QuantisColors.error : QuantisColors.success,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            icon: const Icon(Icons.remove_circle_outline),
                                            color: QuantisColors.royalBlue,
                                            onPressed: _result != null
                                                ? null
                                                : () => setState(() {
                                                      item.physique = (item.physique - 1).clamp(0, 999999);
                                                    }),
                                          ),
                                          InkWell(
                                            onTap: _result != null ? null : () => _editCountDialog(item),
                                            borderRadius: BorderRadius.circular(8),
                                            child: Container(
                                              constraints: const BoxConstraints(minWidth: 46),
                                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                              decoration: BoxDecoration(
                                                color: Colors.white,
                                                borderRadius: BorderRadius.circular(8),
                                                border: Border.all(color: QuantisColors.border),
                                              ),
                                              child: Text(
                                                item.physique.toStringAsFixed(0),
                                                textAlign: TextAlign.center,
                                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                                              ),
                                            ),
                                          ),
                                          IconButton(
                                            icon: const Icon(Icons.add_circle_outline),
                                            color: QuantisColors.royalBlue,
                                            onPressed: _result != null
                                                ? null
                                                : () => setState(() {
                                                      item.physique += 1;
                                                    }),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            }),

                            const SizedBox(height: 12),

                            if (_result == null) ...[
                              if (nbMismatches > 0)
                                Container(
                                  width: double.infinity,
                                  margin: const EdgeInsets.only(bottom: 12),
                                  padding: const EdgeInsets.all(14),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF2F2),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: QuantisColors.error),
                                  ),
                                  child: Text(
                                    '⚠️ $nbMismatches écart(s) détecté(s) — Impact estimé : ${_numFmt.format(totalDiffFcfa.round())} FCFA',
                                    style: const TextStyle(color: QuantisColors.error, fontWeight: FontWeight.bold, fontSize: 13),
                                  ),
                                ),
                              SizedBox(
                                width: double.infinity,
                                height: 50,
                                child: ElevatedButton.icon(
                                  onPressed: _submitting ? null : _submit,
                                  icon: _submitting
                                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                                      : const Icon(Icons.check_circle_rounded),
                                  label: Text(
                                    _submitting ? 'Enregistrement en cours...' : 'Valider l\'Inventaire Éclair',
                                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                                  ),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: nbMismatches > 0 ? QuantisColors.error : QuantisColors.royalBlue,
                                    foregroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                                  ),
                                ),
                              ),
                            ] else ...[
                              _buildResultCard(_result!),
                            ],
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
    );
  }

  Widget _buildResultCard(Map<String, dynamic> res) {
    final nbEcarts = (res['nbEcarts'] is num) ? (res['nbEcarts'] as num).toInt() : 0;
    final impact = (res['impactFinancierTotal'] is num) ? (res['impactFinancierTotal'] as num).toDouble() : 0.0;
    final waText = res['whatsappAlertMessage']?.toString() ?? '';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: nbEcarts > 0 ? const Color(0xFFFEF2F2) : const Color(0xFFF0FDF4),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: nbEcarts > 0 ? QuantisColors.error : QuantisColors.success, width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            nbEcarts > 0
                ? '🚨 Inventaire validé : $nbEcarts écart(s) (${_numFmt.format(impact.round())} FCFA)'
                : '✅ Inventaire validé : Stock 100 % conforme ce soir !',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 15,
              color: nbEcarts > 0 ? QuantisColors.error : QuantisColors.success,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'Les ajustements et le journal d\'audit ont été enregistrés automatiquement dans Quantis-Stock.',
            style: TextStyle(fontSize: 13, color: QuantisColors.textSecondary),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              ElevatedButton.icon(
                onPressed: () {
                  WhatsappShareHelper.sendDirectMessage(phone: '', message: waText);
                },
                icon: const Icon(Icons.share_rounded, size: 18),
                label: Text(nbEcarts > 0 ? 'Alerter le Patron sur WhatsApp' : 'Envoyer confirmation WhatsApp'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF25D366),
                  foregroundColor: const Color(0xFF091442),
                  textStyle: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
              OutlinedButton.icon(
                onPressed: _loadRandomItems,
                icon: const Icon(Icons.shuffle_rounded, size: 18),
                label: const Text('5 autres articles'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _editCountDialog(_FlashItem item) async {
    final ctrl = TextEditingController(text: item.physique.toStringAsFixed(0));
    final val = await showDialog<double>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(item.nom, style: const TextStyle(fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(
            labelText: 'Quantité réelle comptée',
            helperText: 'Attendu système : ${item.theorique.toStringAsFixed(0)}',
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annuler')),
          ElevatedButton(
            onPressed: () {
              final parsed = double.tryParse(ctrl.text.trim().replaceAll(',', '.'));
              Navigator.pop(ctx, parsed);
            },
            child: const Text('OK'),
          ),
        ],
      ),
    );
    if (val != null && val >= 0) {
      setState(() => item.physique = val);
    }
  }
}

class _FlashItem {
  final int produitId;
  final String nom;
  final String sku;
  final double theorique;
  double physique;
  final double coutUnitaire;

  _FlashItem({
    required this.produitId,
    required this.nom,
    required this.sku,
    required this.theorique,
    required this.physique,
    required this.coutUnitaire,
  });
}

