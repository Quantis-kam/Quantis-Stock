import 'package:flutter/material.dart';
import '../../../core/network/api_client.dart';
import '../../../core/theme/quantis_theme.dart';
import '../../../core/utils/permission_helper.dart';
import '../../../core/widgets/keyboard_safe_dialog.dart';
import '../../produits/data/produit_service.dart';
import '../data/stock_service.dart';

class MouvementRapideDialog extends StatefulWidget {
  final List<DepotModel> depots;
  final int? initialDepotId;

  /// Liste pré-chargée de produits (évite le chargement réseau si déjà en mémoire).
  final List<ProduitModel>? initialProduits;

  /// Stock courant par produitId pour afficher le stock disponible à côté de chaque article.
  final Map<int, double>? stockByProduitId;

  const MouvementRapideDialog({
    super.key,
    required this.depots,
    this.initialDepotId,
    this.initialProduits,
    this.stockByProduitId,
  });

  @override
  State<MouvementRapideDialog> createState() => _MouvementRapideDialogState();
}

class _MouvementRapideDialogState extends State<MouvementRapideDialog> {
  final _formKey = GlobalKey<FormState>();
  final _stockService = StockApiService();
  final _produitService = ProduitService();

  String _selectedType = 'ENTREE';
  String _selectedMotif = 'ACHAT';
  int? _selectedSourceDepotId;
  int? _selectedDestDepotId;

  List<ProduitModel> _produits = [];
  ProduitModel? _selectedProduit;
  VarianteModel? _selectedVariante;

  final _qtyCtrl = TextEditingController();
  final _refCtrl = TextEditingController();
  final _commentCtrl = TextEditingController();

  bool _loadingProduits = true;
  bool _submitting = false;
  bool _forcerSortie = false;
  bool _produitValidationError = false;

  @override
  void initState() {
    super.initState();
    _selectedSourceDepotId = null;
    _selectedDestDepotId =
        widget.initialDepotId ?? (widget.depots.isNotEmpty ? widget.depots.first.id : null);

    if (widget.initialProduits != null && widget.initialProduits!.isNotEmpty) {
      _produits = widget.initialProduits!.where((p) => p.actif).toList();
      _loadingProduits = false;
    } else {
      _loadProduits();
    }
  }

  @override
  void dispose() {
    _qtyCtrl.dispose();
    _refCtrl.dispose();
    _commentCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadProduits() async {
    try {
      final list = await _produitService.getProduits(size: 200);
      if (!mounted) return;
      setState(() {
        _produits = list.where((p) => p.actif).toList();
        _loadingProduits = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingProduits = false);
    }
  }

  List<String> _getMotifs(String type) => switch (type) {
        'ENTREE' => ['ACHAT', 'RETOUR', 'AUTRE'],
        'SORTIE' => ['VENTE', 'CASSE', 'PERTE', 'AUTRE'],
        'TRANSFERT' => ['TRANSFERT', 'AUTRE'],
        'AJUSTEMENT' => ['INVENTAIRE', 'AUTRE'],
        _ => ['AUTRE'],
      };

  String _motifLabel(String motif) => switch (motif) {
        'ACHAT' => 'Réception Achat',
        'VENTE' => 'Vente / Livraison',
        'RETOUR' => 'Retour Client / Fournisseur',
        'CASSE' => 'Casse',
        'PERTE' => 'Perte / Vol',
        'TRANSFERT' => 'Transfert Inter-dépôt',
        'INVENTAIRE' => 'Régularisation Inventaire',
        _ => 'Autre motif',
      };

  void _onTypeChanged(String? type) {
    if (type == null) return;
    setState(() {
      _selectedType = type;
      final motifs = _getMotifs(type);
      _selectedMotif = motifs.first;

      if (type == 'ENTREE') {
        _selectedSourceDepotId = null;
        _selectedDestDepotId =
            widget.initialDepotId ?? (widget.depots.isNotEmpty ? widget.depots.first.id : null);
      } else if (type == 'SORTIE') {
        _selectedSourceDepotId =
            widget.initialDepotId ?? (widget.depots.isNotEmpty ? widget.depots.first.id : null);
        _selectedDestDepotId = null;
      } else if (type == 'TRANSFERT') {
        _selectedSourceDepotId = widget.depots.isNotEmpty ? widget.depots.first.id : null;
        _selectedDestDepotId = widget.depots.length > 1 ? widget.depots[1].id : null;
      } else if (type == 'AJUSTEMENT') {
        _selectedSourceDepotId =
            widget.initialDepotId ?? (widget.depots.isNotEmpty ? widget.depots.first.id : null);
        _selectedDestDepotId = null;
      }
    });
  }

  Future<void> _openProductPicker() async {
    if (_produits.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Aucun produit actif disponible dans le catalogue.')),
      );
      return;
    }

    final isMobile = MediaQuery.of(context).size.width < 650;
    ProduitModel? picked;

    if (isMobile) {
      picked = await showModalBottomSheet<ProduitModel>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) => _ProductPickerContent(
          produits: _produits,
          selectedProduit: _selectedProduit,
          stockByProduitId: widget.stockByProduitId,
          isBottomSheet: true,
        ),
      );
    } else {
      picked = await showDialog<ProduitModel>(
        context: context,
        builder: (ctx) => Dialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520, maxHeight: 560),
            child: _ProductPickerContent(
              produits: _produits,
              selectedProduit: _selectedProduit,
              stockByProduitId: widget.stockByProduitId,
              isBottomSheet: false,
            ),
          ),
        ),
      );
    }

    if (picked != null && mounted) {
      setState(() {
        _selectedProduit = picked;
        _selectedVariante = null;
        _produitValidationError = false;
      });
    }
  }

  Future<void> _submit() async {
    final formValid = _formKey.currentState!.validate();
    if (_selectedProduit == null) {
      setState(() => _produitValidationError = true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Veuillez sélectionner un produit')),
      );
      return;
    }
    if (!formValid) return;

    setState(() => _submitting = true);

    try {
      final qty = double.parse(_qtyCtrl.text.replaceAll(',', '.').trim());
      final Map<String, dynamic> payload = {
        'type': _selectedType,
        'motif': _selectedMotif,
        'produitId': _selectedProduit!.id,
        if (_selectedVariante != null) 'varianteId': _selectedVariante!.id,
        if (_selectedSourceDepotId != null) 'depotSourceId': _selectedSourceDepotId,
        if (_selectedDestDepotId != null) 'depotDestId': _selectedDestDepotId,
        'quantite': qty,
        if (_refCtrl.text.trim().isNotEmpty) 'reference': _refCtrl.text.trim(),
        if (_commentCtrl.text.trim().isNotEmpty) 'commentaire': _commentCtrl.text.trim(),
        if (_forcerSortie) 'forcerSortie': true,
      };

      await _stockService.enregistrerMouvement(payload);
      if (mounted) {
        Navigator.of(context).pop(true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Mouvement de stock enregistré avec succès !'),
            backgroundColor: QuantisColors.success,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        final errMsg = ApiClient.formatErrorMessage(
          e,
          fallback: e.toString().replaceFirst('Exception: ', ''),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(errMsg),
            backgroundColor: QuantisColors.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  String _formatQty(double value) {
    return value == value.roundToDouble()
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(2);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final motifs = _getMotifs(_selectedType);
    final selectedStock =
        (_selectedProduit?.id != null && widget.stockByProduitId != null)
            ? widget.stockByProduitId![_selectedProduit!.id!]
            : null;

    return KeyboardSafeDialog(
      desktopWidth: 520,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // En-tête
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: QuantisColors.royalBlue.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.swap_horiz, color: QuantisColors.royalBlue, size: 22),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Mouvement de Stock Rapide',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: QuantisColors.royalBlue,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                onPressed: _submitting ? null : () => Navigator.of(context).pop(),
                tooltip: 'Fermer',
              ),
            ],
          ),
          const SizedBox(height: 14),

          if (_loadingProduits)
            const SizedBox(
              height: 180,
              child: Center(child: CircularProgressIndicator()),
            )
          else
            Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Type de mouvement
                  DropdownButtonFormField<String>(
                    value: _selectedType,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Type de mouvement',
                      prefixIcon: Icon(Icons.category_outlined),
                    ),
                    items: const [
                      DropdownMenuItem(value: 'ENTREE', child: Text('Entrée de Stock')),
                      DropdownMenuItem(value: 'SORTIE', child: Text('Sortie de Stock')),
                      DropdownMenuItem(value: 'TRANSFERT', child: Text('Transfert Inter-dépôt')),
                      DropdownMenuItem(value: 'AJUSTEMENT', child: Text('Ajustement / Inventaire')),
                    ],
                    onChanged: _onTypeChanged,
                  ),
                  const SizedBox(height: 14),

                  // Motif de mouvement
                  DropdownButtonFormField<String>(
                    value: _selectedMotif,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Motif du mouvement',
                      prefixIcon: Icon(Icons.info_outline),
                    ),
                    items: motifs.map((m) {
                      return DropdownMenuItem(value: m, child: Text(_motifLabel(m)));
                    }).toList(),
                    onChanged: (val) => setState(() => _selectedMotif = val!),
                  ),
                  const SizedBox(height: 14),

                  // Source Depot (if required)
                  if (_selectedType == 'SORTIE' ||
                      _selectedType == 'TRANSFERT' ||
                      _selectedType == 'AJUSTEMENT')
                    Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: DropdownButtonFormField<int>(
                        value: _selectedSourceDepotId,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: _selectedType == 'TRANSFERT' ? 'Dépôt Source' : 'Dépôt',
                          prefixIcon: const Icon(Icons.warehouse_outlined),
                        ),
                        items: widget.depots.map((d) {
                          return DropdownMenuItem(value: d.id, child: Text(d.nom));
                        }).toList(),
                        validator: (val) => val == null ? 'Veuillez choisir un dépôt' : null,
                        onChanged: (val) => setState(() => _selectedSourceDepotId = val),
                      ),
                    ),

                  // Destination Depot (if required)
                  if (_selectedType == 'ENTREE' || _selectedType == 'TRANSFERT')
                    Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: DropdownButtonFormField<int>(
                        value: _selectedDestDepotId,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: _selectedType == 'TRANSFERT' ? 'Dépôt Destination' : 'Dépôt',
                          prefixIcon: const Icon(Icons.warehouse_outlined),
                        ),
                        items: widget.depots.map((d) {
                          return DropdownMenuItem(value: d.id, child: Text(d.nom));
                        }).toList(),
                        validator: (val) => val == null ? 'Veuillez choisir un dépôt' : null,
                        onChanged: (val) => setState(() => _selectedDestDepotId = val),
                      ),
                    ),

                  // Sélecteur Produit immédiat (affiche toute la liste au clic + filtre de recherche)
                  InkWell(
                    key: const ValueKey('mouvement_produit_selector'),
                    onTap: _openProductPicker,
                    borderRadius: BorderRadius.circular(12),
                    child: InputDecorator(
                      decoration: InputDecoration(
                        labelText: 'Produit *',
                        prefixIcon: const Icon(Icons.inventory_2_outlined),
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_selectedProduit != null)
                              IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                tooltip: 'Changer de produit',
                                onPressed: () => setState(() {
                                  _selectedProduit = null;
                                  _selectedVariante = null;
                                }),
                              ),
                            const Padding(
                              padding: EdgeInsets.only(right: 10),
                              child: Icon(Icons.keyboard_arrow_down_rounded),
                            ),
                          ],
                        ),
                        errorText: _produitValidationError ? 'Veuillez choisir un produit' : null,
                      ),
                      child: _selectedProduit == null
                          ? Text(
                              _produits.isEmpty
                                  ? 'Aucun produit disponible'
                                  : 'Choisir un produit (${_produits.length} disponible${_produits.length > 1 ? 's' : ''})',
                              style: const TextStyle(color: QuantisColors.textMuted, fontSize: 14),
                              overflow: TextOverflow.ellipsis,
                            )
                          : Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        _selectedProduit!.nom,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                          fontSize: 14,
                                          color: QuantisColors.textPrimary,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      if (_selectedProduit!.reference.isNotEmpty)
                                        Text(
                                          'Réf : ${_selectedProduit!.reference}',
                                          style: const TextStyle(
                                            fontSize: 11.5,
                                            color: QuantisColors.textSecondary,
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                    ],
                                  ),
                                ),
                                if (selectedStock != null)
                                  Container(
                                    margin: const EdgeInsets.only(left: 8),
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                    decoration: BoxDecoration(
                                      color: QuantisColors.royalBlue.withValues(alpha: 0.1),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Text(
                                      'Stock : ${_formatQty(selectedStock)}',
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                        color: QuantisColors.royalBlue,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Product Variants (if exists)
                  if (_selectedProduit != null && _selectedProduit!.variantes.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: DropdownButtonFormField<VarianteModel>(
                        value: _selectedVariante,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          labelText: 'Variante de produit',
                          prefixIcon: Icon(Icons.style_outlined),
                        ),
                        items: _selectedProduit!.variantes.map((v) {
                          return DropdownMenuItem(
                            value: v,
                            child: Text('${v.attribut} : ${v.valeur}'),
                          );
                        }).toList(),
                        validator: (val) => val == null ? 'Veuillez choisir une variante' : null,
                        onChanged: (val) => setState(() => _selectedVariante = val),
                      ),
                    ),

                  // Quantity
                  EnsureVisibleWhenFocused(
                    child: TextFormField(
                      controller: _qtyCtrl,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: const InputDecoration(
                        labelText: 'Quantité *',
                        prefixIcon: Icon(Icons.production_quantity_limits),
                      ),
                      validator: (val) {
                        if (val == null || val.trim().isEmpty) return 'La quantité est requise';
                        final q = double.tryParse(val.replaceAll(',', '.').trim());
                        if (q == null || q <= 0) return 'La quantité doit être supérieure à 0';
                        return null;
                      },
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Reference
                  EnsureVisibleWhenFocused(
                    child: TextFormField(
                      controller: _refCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Référence (N° Facture, Commande...)',
                        prefixIcon: Icon(Icons.tag),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Commentaire
                  EnsureVisibleWhenFocused(
                    child: TextFormField(
                      controller: _commentCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        labelText: 'Commentaire / Motif détaillé',
                        prefixIcon: Icon(Icons.comment_outlined),
                      ),
                    ),
                  ),

                  // Forcer Sortie (Admin uniquement)
                  if ((_selectedType == 'SORTIE' || _selectedType == 'TRANSFERT') &&
                      PermissionHelper.hasPermission('FORCE_SORTIE'))
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: CheckboxListTile(
                        value: _forcerSortie,
                        onChanged: (v) => setState(() => _forcerSortie = v ?? false),
                        title: const Text(
                          'Forcer la sortie (stock négatif)',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                        subtitle: const Text(
                          'Autorise le stock à devenir négatif',
                          style: TextStyle(fontSize: 11, color: QuantisColors.error),
                        ),
                        controlAffinity: ListTileControlAffinity.leading,
                        dense: true,
                        activeColor: QuantisColors.error,
                        contentPadding: EdgeInsets.zero,
                      ),
                    ),

                  const SizedBox(height: 18),

                  // Actions
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: _submitting ? null : () => Navigator.of(context).pop(),
                        child: const Text('Annuler', style: TextStyle(color: QuantisColors.textMuted)),
                      ),
                      const SizedBox(width: 8),
                      ElevatedButton(
                        onPressed: _submitting ? null : _submit,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: QuantisColors.royalBlue,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                        ),
                        child: _submitting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                              )
                            : const Text('Valider', style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Sélecteur de produit plein-confort : affiche immédiatement toute la liste des produits
/// existants sans obliger à taper, tout en offrant un filtre de recherche instantané.
class _ProductPickerContent extends StatefulWidget {
  final List<ProduitModel> produits;
  final ProduitModel? selectedProduit;
  final Map<int, double>? stockByProduitId;
  final bool isBottomSheet;

  const _ProductPickerContent({
    required this.produits,
    required this.selectedProduit,
    required this.stockByProduitId,
    required this.isBottomSheet,
  });

  @override
  State<_ProductPickerContent> createState() => _ProductPickerContentState();
}

class _ProductPickerContentState extends State<_ProductPickerContent> {
  final _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _formatQty(double value) {
    return value == value.roundToDouble()
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(2);
  }

  @override
  Widget build(BuildContext context) {
    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? widget.produits
        : widget.produits.where((p) {
            return p.nom.toLowerCase().contains(q) ||
                p.reference.toLowerCase().contains(q) ||
                (p.codeBarres?.toLowerCase().contains(q) ?? false) ||
                (p.categorieNom?.toLowerCase().contains(q) ?? false);
          }).toList();

    final media = MediaQuery.of(context);
    final double sheetHeight = widget.isBottomSheet
        ? ((media.size.height - media.viewInsets.bottom) * 0.78).clamp(280.0, media.size.height * 0.85)
        : 540.0;

    return Padding(
      padding: EdgeInsets.only(bottom: widget.isBottomSheet ? media.viewInsets.bottom : 0),
      child: Container(
        height: sheetHeight,
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: widget.isBottomSheet
              ? const BorderRadius.vertical(top: Radius.circular(20))
              : BorderRadius.circular(18),
        ),
        child: Column(
          children: [
            if (widget.isBottomSheet)
              Container(
                margin: const EdgeInsets.only(top: 10, bottom: 4),
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 8),
              child: Row(
                children: [
                  const Icon(Icons.inventory_2_outlined, color: QuantisColors.royalBlue, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Choisir un produit',
                          style: TextStyle(
                            fontFamily: 'SpaceGrotesk',
                            fontWeight: FontWeight.w700,
                            fontSize: 16,
                            color: QuantisColors.textPrimary,
                          ),
                        ),
                        Text(
                          '${filtered.length} produit${filtered.length > 1 ? 's' : ''} affiché${filtered.length > 1 ? 's' : ''}',
                          style: const TextStyle(fontSize: 12, color: QuantisColors.textSecondary),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: TextField(
                controller: _searchCtrl,
                decoration: InputDecoration(
                  hintText: 'Filtrer par nom, référence ou code-barres...',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _query.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.clear, size: 18),
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() => _query = '');
                          },
                        )
                      : null,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          'Aucun produit ne correspond à « $_query ».',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: QuantisColors.textMuted),
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      itemCount: filtered.length,
                      separatorBuilder: (_, __) => const Divider(height: 1, indent: 16, endIndent: 16),
                      itemBuilder: (ctx, idx) {
                        final p = filtered[idx];
                        final isSelected = widget.selectedProduit?.id != null &&
                            widget.selectedProduit?.id == p.id;
                        final stockQty =
                            (p.id != null && widget.stockByProduitId != null)
                                ? widget.stockByProduitId![p.id!]
                                : null;
                        final stockColor = stockQty == null
                            ? QuantisColors.textMuted
                            : (stockQty <= 0
                                ? QuantisColors.error
                                : (stockQty <= p.seuilAlerte
                                    ? QuantisColors.warning
                                    : QuantisColors.success));

                        return ListTile(
                          selected: isSelected,
                          selectedTileColor: QuantisColors.royalBlue.withValues(alpha: 0.06),
                          leading: CircleAvatar(
                            radius: 19,
                            backgroundColor: isSelected
                                ? QuantisColors.royalBlue
                                : QuantisColors.royalBlue.withValues(alpha: 0.1),
                            child: Icon(
                              isSelected ? Icons.check : Icons.inventory_2_outlined,
                              size: 18,
                              color: isSelected ? Colors.white : QuantisColors.royalBlue,
                            ),
                          ),
                          title: Text(
                            p.nom,
                            style: TextStyle(
                              fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
                              fontSize: 14,
                              color: QuantisColors.textPrimary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            [
                              if (p.reference.isNotEmpty) 'Réf : ${p.reference}',
                              if (p.categorieNom != null && p.categorieNom!.isNotEmpty)
                                p.categorieNom!,
                            ].join(' • '),
                            style: const TextStyle(fontSize: 12, color: QuantisColors.textSecondary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: stockQty != null
                              ? Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: stockColor.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(color: stockColor.withValues(alpha: 0.3)),
                                  ),
                                  child: Text(
                                    '${_formatQty(stockQty)} u.',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.bold,
                                      color: stockColor,
                                    ),
                                  ),
                                )
                              : null,
                          onTap: () => Navigator.of(context).pop(p),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
