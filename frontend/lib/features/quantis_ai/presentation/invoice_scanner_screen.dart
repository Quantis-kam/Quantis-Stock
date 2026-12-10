import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../../../core/theme/quantis_theme.dart';
import '../../stock/presentation/stock_screen.dart';
import '../../tiers/presentation/fournisseurs_screen.dart';
import '../services/quantis_ai_service.dart';

/// Écran V2 — Scanner IA de Facture / Bon de Livraison Fournisseur.
/// Extrait les lignes via Gemini Vision, relie au catalogue et enregistre Stock + Dette en 1 clic.
class InvoiceScannerScreen extends StatefulWidget {
  const InvoiceScannerScreen({super.key});

  @override
  State<InvoiceScannerScreen> createState() => _InvoiceScannerScreenState();
}

class _InvoiceScannerScreenState extends State<InvoiceScannerScreen> {
  final _numFmt = NumberFormat('#,##0', 'fr_FR');
  final _fournisseurCtrl = TextEditingController();
  final _telCtrl = TextEditingController();
  final _numeroDocCtrl = TextEditingController();

  bool _scanning = false;
  bool _applying = false;
  bool _enregistrerDette = true;
  String? _infoMessage;
  String? _fileName;
  final List<_EditableLine> _lines = [];
  Map<String, dynamic>? _applyResult;

  @override
  void dispose() {
    _fournisseurCtrl.dispose();
    _telCtrl.dispose();
    _numeroDocCtrl.dispose();
    for (final l in _lines) {
      l.dispose();
    }
    super.dispose();
  }

  Future<void> _pickAndScanImage() async {
    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.image,
        withData: true,
      );
      if (picked == null || picked.files.isEmpty) return;
      final file = picked.files.first;
      final bytes = file.bytes;
      if (bytes == null || bytes.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Impossible de lire les données de cette image.')),
          );
        }
        return;
      }

      setState(() {
        _scanning = true;
        _fileName = file.name;
        _infoMessage = 'Lecture IA de votre facture en cours...';
        _applyResult = null;
      });

      final ext = (file.extension ?? 'jpg').toLowerCase();
      final mime = ext == 'png' ? 'image/png' : (ext == 'webp' ? 'image/webp' : 'image/jpeg');
      final b64 = base64Encode(bytes);

      final res = await QuantisAiService.scanSupplierInvoice(
        imageBase64: b64,
        mimeType: mime,
      );

      if (!mounted) return;
      for (final l in _lines) {
        l.dispose();
      }
      _lines.clear();

      _fournisseurCtrl.text = res['fournisseurNom']?.toString() ?? '';
      _telCtrl.text = res['fournisseurTelephone']?.toString() ?? '';
      _numeroDocCtrl.text = res['numeroDocument']?.toString() ?? '';

      final rawLines = (res['lignes'] as List? ?? []);
      for (final item in rawLines) {
        final m = Map<String, dynamic>.from(item as Map);
        _lines.add(_EditableLine(
          produitId: m['produitId'] is num ? (m['produitId'] as num).toInt() : null,
          matched: m['matched'] == true,
          designation: m['designation']?.toString() ?? '',
          quantite: (m['quantite'] is num) ? (m['quantite'] as num).toDouble() : 1,
          prixAchat: (m['prixAchat'] is num) ? (m['prixAchat'] as num).toDouble() : 0,
          prixVente: (m['prixVente'] is num) ? (m['prixVente'] as num).toDouble() : 0,
        ));
      }

      if (_lines.isEmpty) {
        _addEmptyLine();
      }

      setState(() {
        _scanning = false;
        _infoMessage = res['message']?.toString();
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _scanning = false;
          _infoMessage = 'Erreur lors du scan : $e';
        });
      }
    }
  }

  void _addEmptyLine() {
    setState(() {
      _lines.add(_EditableLine(designation: '', quantite: 1, prixAchat: 0, prixVente: 0));
    });
  }

  Future<void> _applyInvoice() async {
    final validLines = _lines
        .where((l) => l.nameCtrl.text.trim().isNotEmpty && (double.tryParse(l.qtyCtrl.text.trim()) ?? 0) > 0)
        .map((l) => {
              if (l.produitId != null) 'produitId': l.produitId,
              'designation': l.nameCtrl.text.trim(),
              'quantite': double.tryParse(l.qtyCtrl.text.trim().replaceAll(',', '.')) ?? 1,
              'prixAchat': double.tryParse(l.priceCtrl.text.trim().replaceAll(' ', '')) ?? 0,
            })
        .toList();

    if (validLines.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Ajoutez au moins un article avec nom et quantité.')),
      );
      return;
    }

    setState(() => _applying = true);
    try {
      final res = await QuantisAiService.applyScannedInvoice(
        fournisseurNom: _fournisseurCtrl.text.trim(),
        fournisseurTelephone: _telCtrl.text.trim(),
        numeroDocument: _numeroDocCtrl.text.trim(),
        enregistrerDette: _enregistrerDette,
        lignes: validLines,
      );
      if (mounted) {
        setState(() {
          _applying = false;
          _applyResult = res;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _applying = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Erreur : $e'), backgroundColor: QuantisColors.error),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalEstime = _lines.fold<double>(0, (acc, l) {
      final q = double.tryParse(l.qtyCtrl.text.trim().replaceAll(',', '.')) ?? 0;
      final p = double.tryParse(l.priceCtrl.text.trim().replaceAll(' ', '')) ?? 0;
      return acc + q * p;
    });

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: const Text('Scanner Facture Fournisseur IA'),
        backgroundColor: QuantisColors.royalBlue,
        foregroundColor: Colors.white,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header CTA Scan
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(colors: [Color(0xFF091442), QuantisColors.royalBlue]),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: QuantisColors.luxuryGold, width: 1.5),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '📸 Fini de saisir 30 articles à la main',
                        style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        'Importez la photo du bon de livraison ou de la facture fournisseur : Quantis IA extrait les articles, met à jour votre stock et suit votre dette fournisseur en 1 clic.',
                        style: TextStyle(color: Colors.white70, fontSize: 12.5, height: 1.35),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          ElevatedButton.icon(
                            onPressed: _scanning ? null : _pickAndScanImage,
                            icon: _scanning
                                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                                : const Icon(Icons.document_scanner_rounded),
                            label: Text(_scanning ? 'Analyse photo IA...' : 'Choisir / Photographier une facture'),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: QuantisColors.luxuryGold,
                              foregroundColor: const Color(0xFF091442),
                              textStyle: const TextStyle(fontWeight: FontWeight.bold),
                              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: _addEmptyLine,
                            icon: const Icon(Icons.add, color: Colors.white),
                            label: const Text('Saisie rapide multi-lignes', style: TextStyle(color: Colors.white)),
                            style: OutlinedButton.styleFrom(side: const BorderSide(color: Colors.white54)),
                          ),
                        ],
                      ),
                      if (_fileName != null) ...[
                        const SizedBox(height: 8),
                        Text('Fichier : $_fileName', style: const TextStyle(color: Color(0xFFF6DE86), fontSize: 11.5)),
                      ],
                    ],
                  ),
                ),

                if (_infoMessage != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: QuantisColors.royalBlue.withValues(alpha: 0.3)),
                    ),
                    child: Text(_infoMessage!, style: const TextStyle(fontSize: 12.5, color: QuantisColors.royalBlue)),
                  ),
                ],

                if (_applyResult != null) ...[
                  const SizedBox(height: 16),
                  _buildApplySuccessCard(_applyResult!),
                ],

                if (_lines.isNotEmpty && _applyResult == null) ...[
                  const SizedBox(height: 16),
                  Card(
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Informations Fournisseur', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                flex: 2,
                                child: TextField(
                                  controller: _fournisseurCtrl,
                                  decoration: const InputDecoration(
                                    labelText: 'Nom du fournisseur (ex: CIMAF)',
                                    border: OutlineInputBorder(),
                                    isDense: true,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: TextField(
                                  controller: _numeroDocCtrl,
                                  decoration: const InputDecoration(
                                    labelText: 'N° BL / Facture',
                                    border: OutlineInputBorder(),
                                    isDense: true,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            value: _enregistrerDette,
                            onChanged: (v) => setState(() => _enregistrerDette = v),
                            title: const Text('Ajouter ce montant à ma dette fournisseur (« Je dois combien à qui ? »)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                            activeColor: QuantisColors.royalBlue,
                          ),
                          const Divider(height: 20),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text('Articles détectés (${_lines.length})', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                              TextButton.icon(
                                onPressed: _addEmptyLine,
                                icon: const Icon(Icons.add, size: 18),
                                label: const Text('Ajouter ligne'),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          ..._lines.asMap().entries.map((entry) {
                            final idx = entry.key;
                            final line = entry.value;
                            return Container(
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF8FAFC),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: QuantisColors.border),
                              ),
                              child: Column(
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: TextField(
                                          controller: line.nameCtrl,
                                          decoration: InputDecoration(
                                            labelText: 'Désignation produit',
                                            suffix: line.matched
                                                ? const Text('✓ Catalogue', style: TextStyle(color: QuantisColors.success, fontSize: 11, fontWeight: FontWeight.bold))
                                                : null,
                                            isDense: true,
                                            border: const OutlineInputBorder(),
                                          ),
                                        ),
                                      ),
                                      IconButton(
                                        icon: const Icon(Icons.delete_outline, color: QuantisColors.error, size: 20),
                                        onPressed: () {
                                          setState(() {
                                            _lines[idx].dispose();
                                            _lines.removeAt(idx);
                                          });
                                        },
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: TextField(
                                          controller: line.qtyCtrl,
                                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                          onChanged: (_) => setState(() {}),
                                          decoration: const InputDecoration(
                                            labelText: 'Quantité',
                                            isDense: true,
                                            border: OutlineInputBorder(),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        flex: 2,
                                        child: TextField(
                                          controller: line.priceCtrl,
                                          keyboardType: TextInputType.number,
                                          onChanged: (_) => setState(() {}),
                                          decoration: const InputDecoration(
                                            labelText: 'Prix d\'achat unitaire (FCFA)',
                                            isDense: true,
                                            border: OutlineInputBorder(),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          }),
                          const SizedBox(height: 10),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text('Total facture estimé :', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                              Text(
                                '${_numFmt.format(totalEstime.round())} FCFA',
                                style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 18, color: QuantisColors.royalBlue),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          SizedBox(
                            width: double.infinity,
                            height: 50,
                            child: ElevatedButton.icon(
                              onPressed: _applying ? null : _applyInvoice,
                              icon: _applying
                                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                                  : const Icon(Icons.inventory_rounded),
                              label: Text(
                                _applying ? 'Enregistrement...' : 'Valider : Ajouter au Stock & Enregistrer la Dette',
                                style: const TextStyle(fontWeight: FontWeight.bold),
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: QuantisColors.royalBlue,
                                foregroundColor: Colors.white,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildApplySuccessCard(Map<String, dynamic> res) {
    final nb = res['nbArticlesAjoutes'] ?? 0;
    final total = (res['totalFacture'] is num) ? (res['totalFacture'] as num).toDouble() : 0.0;
    final fourn = res['fournisseurNom']?.toString();
    final dette = (res['nouvelleDetteFournisseur'] is num) ? (res['nouvelleDetteFournisseur'] as num).toDouble() : null;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: const Color(0xFFF0FDF4),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: QuantisColors.success, width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '✅ $nb article(s) ajouté(s) au stock (${res['depotNom']}) !',
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: QuantisColors.success),
          ),
          const SizedBox(height: 6),
          Text('Montant total : ${_numFmt.format(total.round())} FCFA'),
          if (fourn != null && dette != null)
            Text(
              'Dette fournisseur $fourn mise à jour : ${_numFmt.format(dette.round())} FCFA',
              style: const TextStyle(fontWeight: FontWeight.bold, color: QuantisColors.error),
            ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              ElevatedButton.icon(
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const StockScreen())),
                icon: const Icon(Icons.inventory_2_rounded, size: 16),
                label: const Text('Voir le Stock'),
                style: ElevatedButton.styleFrom(backgroundColor: QuantisColors.royalBlue, foregroundColor: Colors.white),
              ),
              if (fourn != null)
                ElevatedButton.icon(
                  onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const FournisseursScreen())),
                  icon: const Icon(Icons.business_rounded, size: 16),
                  label: const Text('Voir Dette Fournisseur'),
                  style: ElevatedButton.styleFrom(backgroundColor: QuantisColors.luxuryGold, foregroundColor: const Color(0xFF091442)),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _EditableLine {
  final int? produitId;
  final bool matched;
  final TextEditingController nameCtrl;
  final TextEditingController qtyCtrl;
  final TextEditingController priceCtrl;

  _EditableLine({
    this.produitId,
    this.matched = false,
    required String designation,
    required double quantite,
    required double prixAchat,
    double prixVente = 0,
  })  : nameCtrl = TextEditingController(text: designation),
        qtyCtrl = TextEditingController(text: quantite.toStringAsFixed(0)),
        priceCtrl = TextEditingController(text: prixAchat.toStringAsFixed(0));

  void dispose() {
    nameCtrl.dispose();
    qtyCtrl.dispose();
    priceCtrl.dispose();
  }
}
