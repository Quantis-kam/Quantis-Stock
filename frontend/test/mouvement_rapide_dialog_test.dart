import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quantis_stock/features/produits/data/produit_service.dart';
import 'package:quantis_stock/features/stock/data/stock_service.dart';
import 'package:quantis_stock/features/stock/presentation/mouvement_rapide_dialog.dart';

void main() {
  testWidgets(
    'MouvementRapideDialog affiche immédiatement tous les produits au clic sans avoir à taper, puis filtre et sélectionne',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final depots = [
        DepotModel(id: 1, nom: 'Dépôt Principal'),
      ];
      final produits = [
        ProduitModel(id: 10, nom: 'Riz Parfumé 50kg', reference: 'RIZ-50', prixVente: 22500),
        ProduitModel(id: 11, nom: 'Huile Dinor 5L', reference: 'HUI-5L', prixVente: 6500),
        ProduitModel(id: 12, nom: 'Sucre SOSUCO 1kg', reference: 'SUC-1K', prixVente: 800),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MouvementRapideDialog(
              depots: depots,
              initialDepotId: 1,
              initialProduits: produits,
              stockByProduitId: const {10: 25, 11: 4, 12: 0},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Le champ produit indique immédiatement le nombre de produits disponibles
      expect(find.text('Choisir un produit (3 disponibles)'), findsOneWidget);

      // 1 clic ouvre la liste complète IMMÉDIATEMENT sans rien taper
      await tester.tap(find.byKey(const ValueKey('mouvement_produit_selector')));
      await tester.pumpAndSettle();

      expect(find.text('Riz Parfumé 50kg'), findsOneWidget);
      expect(find.text('Huile Dinor 5L'), findsOneWidget);
      expect(find.text('Sucre SOSUCO 1kg'), findsOneWidget);
      expect(find.text('25 u.'), findsOneWidget);

      // Le filtre fonctionne aussi si on tape une recherche
      await tester.enterText(find.byType(TextField).last, 'Dinor');
      await tester.pumpAndSettle();
      expect(find.text('Huile Dinor 5L'), findsOneWidget);
      expect(find.text('Riz Parfumé 50kg'), findsNothing);

      // 1 clic sélectionne le produit et ferme le sélecteur
      await tester.tap(find.text('Huile Dinor 5L'));
      await tester.pumpAndSettle();

      expect(find.text('Huile Dinor 5L'), findsOneWidget);
      expect(find.text('Stock : 4'), findsOneWidget);
    },
  );
}

