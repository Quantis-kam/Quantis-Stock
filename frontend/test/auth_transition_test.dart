import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:quantis_stock/core/auth/pin_service.dart';
import 'package:quantis_stock/core/network/api_client.dart';
import 'package:quantis_stock/features/admin/presentation/platform_admin_portal.dart';
import 'package:quantis_stock/features/auth/presentation/login_screen.dart';
import 'package:quantis_stock/features/auth/presentation/pin_lock_screen.dart';
import 'package:quantis_stock/features/landing/presentation/landing_page_screen.dart';
import 'package:quantis_stock/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    final storage = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return key != null ? storage[key] : null;
        case 'write':
          if (key != null && args['value'] != null) {
            storage[key] = args['value'] as String;
          }
          return null;
        case 'delete':
          if (key != null) storage.remove(key);
          return null;
        default:
          return null;
      }
    });
  });

  testWidgets('Transition Login -> MainShell -> Verrouillage PIN -> Logout -> SuperAdmin', (tester) async {
    tester.view.physicalSize = const Size(2400, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    ApiClient.clearToken();
    await tester.pumpWidget(const ProviderScope(child: QuantisStockApp()));
    await tester.pump();
    expect(find.byType(LoginScreen), findsOneWidget);

    const validJwt =
        'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0QHF1YW50aXNiZi5jb20iLCJleHAiOjQ3MDAwMDAwMDB9.sig';

    // 1. Connexion commerçant + proposition PIN post-login
    await ApiClient.saveTokens(validJwt, validJwt);
    await ApiClient.setUserInfo(
      'VENDEUR',
      'Moussa Diallo',
      'moussa@boutique.bf',
      [],
      isSuperAdmin: false,
      notifyAuth: false,
    );
    ApiClient.pendingPinSetupPrompt = true;
    ApiClient.authStateNotifier.value = true;

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(MainShell), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);
    expect(find.byType(PinSetupDialog), findsOneWidget);

    // Création du code PIN obligatoire dès la 1re connexion (aucun bouton "Plus tard")
    expect(find.text('Plus tard'), findsNothing);
    expect(find.text('Créez votre Code PIN (4 chiffres)'), findsOneWidget);

    // Étape 1/2 : saisir 2-4-6-8
    for (final digit in ['2', '4', '6', '8']) {
      await tester.tap(find.text(digit).last);
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 200));

    // Étape 2/2 : confirmer 2-4-6-8
    for (final digit in ['2', '4', '6', '8']) {
      await tester.tap(find.text(digit).last);
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.byType(PinSetupDialog), findsNothing);
    expect(ApiClient.hasQuickPin, isTrue);

    // 2. Simulation fermeture/réouverture de l'app -> uniquement le code PIN est demandé
    await ApiClient.initialize();
    await tester.pump();
    expect(find.byType(PinLockScreen), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);
    expect(find.byType(MainShell), findsOneWidget);

    // 3. Déverrouillage PIN (saisie 2-4-6-8 sur le pavé numérique) -> retour direct à MainShell
    for (final digit in ['2', '4', '6', '8']) {
      await tester.tap(find.text(digit).last);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.byType(PinLockScreen), findsNothing);
    expect(find.byType(MainShell), findsOneWidget);

    // 4. Déconnexion -> retour propre à LoginScreen
    ApiClient.clearToken();
    await tester.pump();
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byType(MainShell), findsNothing);

    // 5. Connexion SuperAdmin -> PlatformAdminPortal
    await ApiClient.saveTokens(validJwt, validJwt);
    await ApiClient.setUserInfo(
      'SUPER_ADMIN',
      'Super Admin',
      'superadmin@quantisbf.com',
      [],
      isSuperAdmin: true,
      notifyAuth: false,
    );
    ApiClient.authStateNotifier.value = true;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(PlatformAdminPortal), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);

    // Nettoyage timers
    ApiClient.clearToken();
    await tester.pump();
  });

  testWidgets('Démarrage à froid avec PIN configuré : affiche directement PinLockScreen sans LoginScreen ni MainShell', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const validJwt =
        'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0QHF1YW50aXNiZi5jb20iLCJleHAiOjQ3MDAwMDAwMDB9.sig';

    // Simule une 1re connexion antérieure avec PIN 2468 enregistré
    ApiClient.clearToken();
    await ApiClient.saveTokens(validJwt, validJwt);
    await ApiClient.setUserInfo(
      'ADMIN',
      'Moussa Kaboré',
      'moussa@faso.bf',
      [],
      isSuperAdmin: false,
      notifyAuth: false,
    );
    await PinService.instance.setPin('moussa@faso.bf', '2468');

    // Simule un redémarrage à froid de l'application
    await ApiClient.initialize();
    await tester.pumpWidget(const ProviderScope(child: QuantisStockApp()));
    await tester.pump();

    // Uniquement l'écran Code PIN est visible : pas de LoginScreen, et MainShell pas encore monté
    expect(find.byType(PinLockScreen), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);
    expect(find.byType(MainShell), findsNothing);

    // Saisie du code PIN 2-4-6-8 -> déverrouillage direct vers MainShell
    for (final digit in ['2', '4', '6', '8']) {
      await tester.tap(find.text(digit).last);
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(find.byType(PinLockScreen), findsNothing);
    expect(find.byType(LoginScreen), findsNothing);
    expect(find.byType(MainShell), findsOneWidget);

    ApiClient.clearToken();
    await tester.pump();
  });

  testWidgets('Compte ayant déjà un PIN côté serveur : ne redemande PAS de créer un PIN sur un nouvel appareil', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const validJwt =
        'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJzYWxpZkBib3V0aXF1ZS5iZiIsImV4cCI6NDcwMDAwMDAwMH0.sig';

    // Simule une connexion par email + mot de passe sur un nouvel appareil (aucun PIN en cache local),
    // mais le backend retourne hasPin = true car le PIN est déjà rattaché au compte.
    ApiClient.clearToken();
    await tester.pumpWidget(const ProviderScope(child: QuantisStockApp()));
    await tester.pump();

    await ApiClient.saveTokens(validJwt, validJwt);
    await ApiClient.setUserInfo(
      'ADMIN',
      'Salif Ouédraogo',
      'salif@boutique.bf',
      [],
      isSuperAdmin: false,
      hasPin: true,
      notifyAuth: false,
    );
    await ApiClient.refreshQuickPinStatus();
    if (!ApiClient.hasQuickPin) {
      ApiClient.pendingPinSetupPrompt = true;
    }
    ApiClient.authStateNotifier.value = true;

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    // Doit entrer directement sur MainShell sans JAMAIS redemander de créer un PIN
    expect(ApiClient.hasQuickPin, isTrue);
    expect(ApiClient.accountHasPin, isTrue);
    expect(find.byType(MainShell), findsOneWidget);
    expect(find.byType(PinSetupDialog), findsNothing);

    // À la réouverture suivante sur ce nouvel appareil -> demande uniquement le code PIN
    await ApiClient.initialize();
    await tester.pump();
    expect(find.byType(PinLockScreen), findsOneWidget);
    expect(find.byType(LoginScreen), findsNothing);

    ApiClient.clearToken();
    await tester.pump();
  });

  testWidgets('LandingPageScreen affiche les formules Annuelle (100 000 / 120 000 F) et Mensuelle (10 100 F), WhatsApp/Email et bascule vers Login', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    bool wentToLogin = false;
    await tester.pumpWidget(
      MaterialApp(
        home: LandingPageScreen(
          onGoToLogin: () => wentToLogin = true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('QUANTIS-STOCK'), findsWidgets);
    expect(find.text('Abonnement Annuel'), findsOneWidget);
    expect(find.text('120 000 FCFA / an'), findsOneWidget);
    expect(find.text('100 000'), findsOneWidget);
    expect(find.text('Abonnement Mensuel'), findsOneWidget);
    expect(find.text('10 100'), findsOneWidget);
    expect(find.textContaining('ne s\'applique pas à la formule mensuelle'), findsOneWidget);
    expect(find.text('Envoyer via WhatsApp'), findsOneWidget);
    expect(find.text('Envoyer par Email'), findsOneWidget);
    expect(find.text('contact@quantisbf.com'), findsOneWidget);
    expect(find.text('+226 65 18 92 61'), findsOneWidget);

    await tester.tap(find.text('Se connecter').first);
    await tester.pump();
    expect(wentToLogin, isTrue);
  });

  testWidgets('LandingPageScreen rend les deux cartes tarifaires côte à côte sur desktop sans overflow', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: LandingPageScreen(
          onGoToLogin: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Abonnement Annuel'), findsOneWidget);
    expect(find.text('Abonnement Mensuel'), findsOneWidget);
    expect(find.text('100 000'), findsOneWidget);
    expect(find.text('10 100'), findsOneWidget);
  });

  testWidgets('Déverrouillage PIN local est instantané même si accountHasPin=true (sans blocage réseau)', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const validJwt =
        'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJwaW5mYXN0QHF1YW50aXNiZi5jb20iLCJleHAiOjQ3MDAwMDAwMDB9.sig';

    ApiClient.clearToken();
    await ApiClient.saveTokens(validJwt, validJwt);
    await ApiClient.setUserInfo(
      'ADMIN',
      'Kader Sawadogo',
      'pinfast@quantisbf.com',
      [],
      isSuperAdmin: false,
      hasPin: true,
      notifyAuth: false,
    );
    await PinService.instance.setPin('pinfast@quantisbf.com', '5678');

    await ApiClient.initialize();
    await tester.pumpWidget(const ProviderScope(child: QuantisStockApp()));
    await tester.pump();

    expect(find.byType(PinLockScreen), findsOneWidget);

    final sw = Stopwatch()..start();
    for (final digit in ['5', '6', '7', '8']) {
      await tester.tap(find.text(digit).last);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    sw.stop();

    expect(find.byType(PinLockScreen), findsNothing);
    expect(find.byType(MainShell), findsOneWidget);
    // Déverrouillage quasi-instantané (bien en dessous de 2 secondes)
    expect(sw.elapsedMilliseconds, lessThan(2000));

    ApiClient.clearToken();
    await tester.pump();
  });

  test('isTransientCloudColdStartError détecte les erreurs de réveil Render/Cloudflare sans réessayer 401/400', () {
    final req = RequestOptions(path: '/dashboard/patrimoine');
    expect(
      ApiClient.isTransientCloudColdStartError(
        DioException(requestOptions: req, type: DioExceptionType.receiveTimeout),
      ),
      isTrue,
    );
    expect(
      ApiClient.isTransientCloudColdStartError(
        DioException(
          requestOptions: req,
          type: DioExceptionType.badResponse,
          response: Response(requestOptions: req, statusCode: 502),
        ),
      ),
      isTrue,
    );
    expect(
      ApiClient.isTransientCloudColdStartError(
        DioException(
          requestOptions: req,
          type: DioExceptionType.badResponse,
          response: Response(requestOptions: req, statusCode: 524),
        ),
      ),
      isTrue,
    );
    expect(
      ApiClient.isTransientCloudColdStartError(
        DioException(
          requestOptions: req,
          type: DioExceptionType.badResponse,
          response: Response(requestOptions: req, statusCode: 401),
        ),
      ),
      isFalse,
    );
    expect(
      ApiClient.isTransientCloudColdStartError(
        DioException(
          requestOptions: req,
          type: DioExceptionType.badResponse,
          response: Response(requestOptions: req, statusCode: 400),
        ),
      ),
      isFalse,
    );
  });
}
