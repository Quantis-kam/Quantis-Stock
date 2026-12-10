import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quantis_stock/core/constants/app_constants.dart';
import 'package:quantis_stock/features/quantis_ai/presentation/providers/quantis_ai_controller.dart';
import 'package:quantis_stock/features/quantis_ai/presentation/quantis_ai_launcher.dart';
import 'package:quantis_stock/features/quantis_ai/presentation/quantis_chat_view.dart';
import 'package:quantis_stock/features/quantis_ai/services/quantis_voice_service.dart';

class _TestQuantisAiNotifier extends QuantisAiNotifier {
  @override
  Future<void> init() async {
    state = const QuantisAiState(
      conversationId: 'test-conv',
      currentSuggestions: ['💳 Qui me doit combien ?', '🏭 Je dois combien à qui ?'],
    );
  }
}

void main() {
  test('Quantis AI V2 est activé et accessible par défaut', () {
    expect(AppConstants.isQuantisAiPremiumEnabled, isTrue);
  });

  test('Prononciation vocale française des sommes en FCFA', () {
    expect(
      QuantisVoiceService.formatForFrenchSpeech('Total : 200 000 FCFA'),
      equals('Total : deux cent mille francs CFA'),
    );
    expect(
      QuantisVoiceService.formatForFrenchSpeech('Reste dû : 14\u202f500 F'),
      equals('Reste dû : quatorze mille cinq cents francs CFA'),
    );
    expect(
      QuantisVoiceService.formatForFrenchSpeech('Montant : 1 250 000,00 FCFA'),
      equals('Montant : un million deux cent cinquante mille francs CFA'),
    );
    expect(
      QuantisVoiceService.formatForFrenchSpeech('Facture 18 408 FCFA pour +226 70 44 12 88'),
      equals('Facture dix-huit mille quatre cent huit francs CFA pour +226 70 44 12 88'),
    );
  });

  testWidgets('QuantisAiScreen ouvre directement le Secrétaire Vocal QuantisChatView', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          quantisAiProvider.overrideWith((ref) => _TestQuantisAiNotifier()),
        ],
        child: const MaterialApp(
          home: QuantisAiScreen(),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(QuantisChatView), findsOneWidget);
    expect(find.text('Quantis AI'), findsOneWidget);
    expect(find.text('💳 Qui me doit combien ?'), findsOneWidget);
  });
}
