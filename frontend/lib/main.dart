import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/theme/quantis_theme.dart';
import 'core/widgets/pwa_install_button.dart';
import 'core/auth/session_manager.dart';
import 'core/constants/app_constants.dart';
import 'core/network/api_client.dart';
import 'core/utils/permission_helper.dart';
import 'core/widgets/sync_indicator.dart';
import 'core/widgets/command_palette_dialog.dart';
import 'features/auth/presentation/login_screen.dart';
import 'features/landing/presentation/landing_page_screen.dart';
import 'features/dashboard/presentation/action_dashboard_screen.dart';
import 'features/tiers/presentation/debiteurs_screen.dart';
import 'features/stock/presentation/arret_stock_screen.dart';
import 'features/tiers/presentation/clients_screen.dart';
import 'features/tiers/presentation/fournisseurs_screen.dart';
import 'features/achats/presentation/achats_screen.dart';
import 'features/sales/presentation/pos_screen.dart';
import 'features/documents/presentation/documents_screen.dart';
import 'features/comptabilite/presentation/comptabilite_screen.dart';
import 'features/stock/presentation/stock_screen.dart';
import 'features/auth/presentation/entreprise_screen.dart';
import 'features/auth/presentation/users_screen.dart';
import 'features/reports/presentation/exports_screen.dart';
import 'features/auth/presentation/audit_logs_screen.dart';
import 'features/auth/presentation/change_password_dialog.dart';
import 'features/auth/presentation/pin_lock_screen.dart';
import 'features/quantis_ai/presentation/quantis_ai_launcher.dart';
import 'features/quantis_ai/presentation/widgets/quantis_voice_dock.dart';
import 'features/quantis_ai/services/quantis_copilot_bridge.dart';
import 'features/produits/presentation/produits_screen.dart';
import 'features/admin/presentation/platform_admin_portal.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SessionManager.instance.configure(
    onSessionExpired: (reason) {
      if (ApiClient.hasQuickPin && ApiClient.hasValidRefreshToken) {
        ApiClient.lockSession(
          reason:
              'Verrouillé après ${AppConstants.sessionInactivityTimeout.inMinutes} min d\'inactivité',
        );
      } else {
        ApiClient.clearToken(expiredMessage: reason);
      }
    },
    onPersistLastActivity: ApiClient.saveLastActivity,
    onProactiveRefresh: ApiClient.refreshSessionIfNeeded,
    isAuthenticatedProvider: () =>
        ApiClient.isAuthenticated && !ApiClient.isSessionLocked,
  );
  await ApiClient.initialize();
  unawaited(ApiClient.autoConnectOnStartup());
  runApp(const ProviderScope(child: QuantisStockApp()));
}

class QuantisStockApp extends StatefulWidget {
  const QuantisStockApp({super.key});

  @override
  State<QuantisStockApp> createState() => _QuantisStockAppState();
}

class _QuantisStockAppState extends State<QuantisStockApp>
    with WidgetsBindingObserver {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_handleKeyEvent);
    ApiClient.authStateNotifier.addListener(_onAuthChanged);
    ApiClient.sessionLockedNotifier.addListener(_onLockChanged);
    // Auto-logout quand le refresh token expire côté serveur
    ApiClient.onSessionExpired = () {
      if (ApiClient.isAuthenticated) {
        ApiClient.clearToken(
          expiredMessage: 'Votre session a expiré. Veuillez vous reconnecter.',
        );
      }
    };
    // Si l'utilisateur déjà connecté n'a pas encore défini son code PIN (mise à jour app),
    // ouvrir directement l'assistant obligatoire dès le premier rendu.
    if (ApiClient.isAuthenticated &&
        !ApiClient.isSessionLocked &&
        ApiClient.pendingPinSetupPrompt) {
      ApiClient.pendingPinSetupPrompt = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final navCtx = _navigatorKey.currentContext;
        if (navCtx != null &&
            ApiClient.isAuthenticated &&
            !ApiClient.isSessionLocked) {
          PinSetupDialog.show(navCtx, isPostLoginPrompt: true);
        }
      });
    }
  }

  bool _handleKeyEvent(KeyEvent event) {
    if (ApiClient.isAuthenticated &&
        !ApiClient.isSessionLocked &&
        event is KeyDownEvent) {
      SessionManager.instance.recordActivity();
    }
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && ApiClient.isAuthenticated) {
      unawaited(ApiClient.warmUpInBackground());
    }
    if (!ApiClient.isAuthenticated || ApiClient.isSessionLocked) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      SessionManager.instance.onAppBackgrounded();
    } else if (state == AppLifecycleState.resumed) {
      SessionManager.instance.onAppResumed();
    }
  }

  void _onAuthChanged() {
    // Revenir à la route racine du Navigator unique (sans recréer MaterialApp)
    _navigatorKey.currentState?.popUntil((route) => route.isFirst);

    if (ApiClient.isAuthenticated && !ApiClient.isSessionLocked) {
      if (!SessionManager.instance.isActive) {
        SessionManager.instance.startSession();
      }
      if (ApiClient.pendingPinSetupPrompt) {
        ApiClient.pendingPinSetupPrompt = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final navCtx = _navigatorKey.currentContext;
          if (navCtx != null && ApiClient.isAuthenticated && !ApiClient.isSessionLocked) {
            PinSetupDialog.show(navCtx, isPostLoginPrompt: true);
          }
        });
      }
    } else if (!ApiClient.isAuthenticated) {
      SessionManager.instance.stopSession();
    }
    if (mounted) setState(() {});
  }

  void _onLockChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_handleKeyEvent);
    ApiClient.authStateNotifier.removeListener(_onAuthChanged);
    ApiClient.sessionLockedNotifier.removeListener(_onLockChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        if (ApiClient.isAuthenticated && !ApiClient.isSessionLocked) {
          SessionManager.instance.recordActivity();
        }
      },
      onPointerSignal: (_) {
        if (ApiClient.isAuthenticated && !ApiClient.isSessionLocked) {
          SessionManager.instance.recordActivity();
        }
      },
      child: MaterialApp(
        navigatorKey: _navigatorKey,
        title: 'Quantis-Stock',
        debugShowCheckedModeBanner: false,
        theme: QuantisTheme.lightTheme,
        darkTheme: QuantisTheme.darkTheme,
        themeMode: ThemeMode.light,
        builder: (context, child) {
          return Stack(
            children: [
              if (child != null) child,
              if (ApiClient.isAuthenticated && !ApiClient.isSessionLocked)
                ValueListenableBuilder<bool>(
                  valueListenable: ApiClient.serverWakingNotifier,
                  builder: (_, waking, __) {
                    if (!waking) return const SizedBox.shrink();
                    return Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                          child: Center(
                            child: Material(
                              elevation: 4,
                              borderRadius: BorderRadius.circular(24),
                              color: QuantisColors.blueDark,
                              child: const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: QuantisColors.luxuryGold,
                                      ),
                                    ),
                                    SizedBox(width: 10),
                                    Flexible(
                                      child: Text(
                                        'Réveil du serveur Cloud… les données arrivent',
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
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
                ),
              if (ApiClient.isAuthenticated && ApiClient.isSessionLocked)
                const Positioned.fill(child: PinLockScreen()),
            ],
          );
        },
        home: const _AuthGate(),
      ),
    );
  }
}

/// Portail d'entrée réactif — bascule instantanément entre LoginScreen,
/// PlatformAdminPortal et MainShell sans recréer MaterialApp ni reparenter le Navigator.
/// Au démarrage à froid verrouillé par PIN, ne monte pas MainShell avant déverrouillage
/// (évite toute requête API avec un access token expiré avant la saisie du PIN).
/// En cours d'utilisation, conserve MainShell monté sous PinLockScreen pour préserver le panier.
class _AuthGate extends StatefulWidget {
  const _AuthGate();

  @override
  State<_AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<_AuthGate> {
  bool _hasMountedShell = false;
  bool _showLandingOnWeb = kIsWeb;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: ApiClient.authStateNotifier,
      builder: (_, isAuth, __) {
        return ValueListenableBuilder<bool>(
          valueListenable: ApiClient.sessionLockedNotifier,
          builder: (_, isLocked, __) {
            final authenticated = isAuth && ApiClient.isAuthenticated;
            if (!authenticated) {
              _hasMountedShell = false;
              if (kIsWeb &&
                  _showLandingOnWeb &&
                  ApiClient.sessionExpiredMessage == null) {
                return KeyedSubtree(
                  key: const ValueKey('landing'),
                  child: LandingPageScreen(
                    onGoToLogin: () => setState(() => _showLandingOnWeb = false),
                  ),
                );
              }
              return KeyedSubtree(
                key: const ValueKey('login'),
                child: LoginScreen(
                  onOpenLanding: kIsWeb
                      ? () => setState(() => _showLandingOnWeb = true)
                      : null,
                ),
              );
            }
            if (!isLocked) {
              _hasMountedShell = true;
            }
            if (!_hasMountedShell) {
              // Démarrage à froid verrouillé : PinLockScreen couvre tout l'écran en surcouche
              return const SizedBox.shrink();
            }
            final isSuper = ApiClient.isSuperAdmin;
            return KeyedSubtree(
              key: ValueKey('auth_$isSuper'),
              child: isSuper ? const PlatformAdminPortal() : const MainShell(),
            );
          },
        );
      },
    );
  }
}

/// Shell principal avec navigation simplifiée (V2 UX Refactoring).
class MainShell extends StatefulWidget {
  const MainShell({super.key});

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int _currentIndex = 0;
  int _pageRefreshVersion = 0;

  @override
  void initState() {
    super.initState();
    QuantisCopilotBridge.instance.registerNavigator(_navigateByModuleKey);
  }

  @override
  void dispose() {
    QuantisCopilotBridge.instance.unregisterNavigator();
    super.dispose();
  }

  void _navigateByModuleKey(String moduleKey, {String? proofTitle, String? proofDetail}) {
    if (!mounted) return;
    // Revenir au shell principal si un écran secondaire était empilé
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }

    final isWide = MediaQuery.of(context).size.width >= 800;
    final items = isWide ? _desktopItems : _mobileItems;
    final matchIdx = items.indexWhere((it) => it.moduleKey == moduleKey);

    if (matchIdx >= 0) {
      setState(() {
        _currentIndex = matchIdx;
        _pageRefreshVersion++;
      });
      return;
    }

    // Sur mobile, si le module (ex: fournisseurs, produits, clients) n'est pas dans les 6 onglets du bas,
    // ouvrir directement la vraie page !
    Widget? fallbackScreen;
    switch (moduleKey) {
      case 'fournisseurs':
        fallbackScreen = const FournisseursScreen();
        break;
      case 'produits':
        fallbackScreen = const ProduitsScreen();
        break;
      case 'clients':
        fallbackScreen = const ClientsScreen();
        break;
      case 'credits':
        fallbackScreen = const DebiteursScreen();
        break;
      case 'factures':
        fallbackScreen = const DocumentsScreen();
        break;
      case 'caisse':
        fallbackScreen = const ComptabiliteScreen();
        break;
      case 'stock':
        fallbackScreen = const StockScreen();
        break;
    }
    if (fallbackScreen != null) {
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => fallbackScreen!));
    }
  }

  List<_NavItem> get _desktopItems {
    return [
      if (PermissionHelper.canViewDashboard)
        _NavItem(Icons.insights_outlined, Icons.insights, 'Tableau de bord', ActionDashboardScreen(onNavigate: _onNavigateToModule), moduleKey: 'dashboard'),
      if (PermissionHelper.canAccessAi)
        _NavItem(
          Icons.auto_awesome_outlined,
          Icons.auto_awesome,
          'Quantis AI',
          const QuantisAiScreen(),
          isPremium: false,
          moduleKey: 'ai',
        ),
      if (PermissionHelper.canAccessPos)
        _NavItem(Icons.point_of_sale_outlined, Icons.point_of_sale, 'Caisse POS', const PosScreen(), moduleKey: 'pos'),
      if (PermissionHelper.canAccessDocuments)
        _NavItem(Icons.receipt_long_outlined, Icons.receipt_long, 'Factures & Commandes', const DocumentsScreen(), moduleKey: 'factures'),
      if (PermissionHelper.canAccessDebiteurs)
        _NavItem(Icons.account_balance_wallet_outlined, Icons.account_balance_wallet, 'Crédits & Créances', const DebiteursScreen(), moduleKey: 'credits'),
      if (PermissionHelper.canAccessProduits)
        _NavItem(Icons.category_outlined, Icons.category, 'Articles & Produits', const ProduitsScreen(), moduleKey: 'produits'),
      if (PermissionHelper.canAccessClients)
        _NavItem(Icons.people_alt_outlined, Icons.people, 'Clients', const ClientsScreen(), moduleKey: 'clients'),
      if (PermissionHelper.canAccessStock)
        _NavItem(Icons.inventory_2_outlined, Icons.inventory_2, 'Stock', const StockScreen(), moduleKey: 'stock'),
      if (PermissionHelper.canAccessArretStock)
        _NavItem(Icons.camera_alt_outlined, Icons.camera_alt, 'Arrêts Stock', const ArretStockScreen(), moduleKey: 'arrets'),
      if (PermissionHelper.canAccessAchats)
        _NavItem(Icons.shopping_cart_outlined, Icons.shopping_cart, 'Achats', const AchatsScreen(), moduleKey: 'achats'),
      if (PermissionHelper.canAccessFournisseurs)
        _NavItem(Icons.business_outlined, Icons.business, 'Fournisseurs', const FournisseursScreen(), moduleKey: 'fournisseurs'),
      if (PermissionHelper.canAccessComptabilite)
        _NavItem(Icons.account_balance_wallet_outlined, Icons.account_balance_wallet, 'Caisse & Compta', const ComptabiliteScreen(), moduleKey: 'caisse'),
      if (PermissionHelper.canAccessExports)
        _NavItem(Icons.table_view_outlined, Icons.table_view, 'Exports Compta', const ExportsScreen(), moduleKey: 'exports'),
      if (PermissionHelper.canAccessEntreprise)
        _NavItem(Icons.storefront_outlined, Icons.storefront, 'Entreprise', const EntrepriseScreen(), moduleKey: 'entreprise'),
      if (PermissionHelper.canAccessUsers)
        _NavItem(Icons.manage_accounts_outlined, Icons.manage_accounts, 'Utilisateurs', const UsersScreen(), moduleKey: 'users'),
      if (PermissionHelper.canAccessAudit)
        _NavItem(Icons.history_edu_outlined, Icons.history_edu, 'Logs Audit', const AuditLogsScreen(), moduleKey: 'audit'),
    ];
  }

  List<_NavItem> get _mobileItems {
    final list = <_NavItem>[];
    if (PermissionHelper.canViewDashboard) {
      list.add(_NavItem(Icons.insights_outlined, Icons.insights, 'Rapports', ActionDashboardScreen(onNavigate: _onNavigateToModule), moduleKey: 'dashboard'));
    }
    if (PermissionHelper.canAccessPos) {
      list.add(_NavItem(Icons.point_of_sale_outlined, Icons.point_of_sale, 'POS', const PosScreen(), moduleKey: 'pos'));
    }
    if (PermissionHelper.canAccessDocuments) {
      list.add(_NavItem(Icons.receipt_long_outlined, Icons.receipt_long, 'Factures', const DocumentsScreen(), moduleKey: 'factures'));
    }
    if (PermissionHelper.canAccessDebiteurs) {
      list.add(_NavItem(Icons.credit_score_outlined, Icons.credit_score, 'Crédits', const DebiteursScreen(), moduleKey: 'credits'));
    }
    if (PermissionHelper.canAccessStock) {
      list.add(_NavItem(Icons.inventory_2_outlined, Icons.inventory_2, 'Stock', const StockScreen(), moduleKey: 'stock'));
    }
    if (PermissionHelper.canAccessComptabilite) {
      list.add(_NavItem(Icons.account_balance_wallet_outlined, Icons.account_balance_wallet, 'Caisse', const ComptabiliteScreen(), moduleKey: 'caisse'));
    }
    // Menu Plus pour les fonctionnalités autorisées restantes et paramètres de compte
    list.add(_NavItem(Icons.more_horiz_outlined, Icons.more_horiz, 'Plus', _buildPlusMenu(), moduleKey: 'more'));
    return list;
  }

  void _onNavigateToModule(int targetIndex) {
    final isWide = MediaQuery.of(context).size.width >= 800;
    final items = isWide ? _desktopItems : _mobileItems;
    if (targetIndex >= 0 && targetIndex < items.length) {
      setState(() => _currentIndex = targetIndex);
    }
  }

  Widget _buildPlusMenu() {
    return Scaffold(
      appBar: AppBar(title: const Text('Menu Plus & Paramètres')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (PermissionHelper.canAccessAi) ...[
            Container(
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [QuantisColors.royalBlue, QuantisColors.blueDark],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: QuantisColors.luxuryGold, width: 1.5),
              ),
              child: ListTile(
                leading: const Icon(Icons.auto_awesome, color: QuantisColors.luxuryGold),
                title: Row(
                  children: [
                    const Flexible(
                      child: Text(
                        'Quantis AI Assistant',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: QuantisColors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: QuantisColors.luxuryGold,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: const Text(
                        'VOCAL V2',
                        style: TextStyle(
                          color: QuantisColors.blueDark,
                          fontSize: 9,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 0.4,
                        ),
                      ),
                    ),
                  ],
                ),
                subtitle: const Text(
                  'Secrétaire Vocal IA • Ventes, Crédits, Dépenses & Bilan',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                ),
                trailing: const Icon(Icons.mic_rounded, color: QuantisColors.luxuryGold),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const QuantisAiScreen()),
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Divider(),
          ],
          // Accès direct & mis en avant : Caisse & Exports
          if (PermissionHelper.canAccessComptabilite || PermissionHelper.canAccessExports) ...[
            Row(
              children: [
                if (PermissionHelper.canAccessComptabilite)
                  Expanded(
                    child: InkWell(
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ComptabiliteScreen())),
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                        decoration: BoxDecoration(
                          color: QuantisColors.royalBlue.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: QuantisColors.royalBlue.withValues(alpha: 0.3)),
                        ),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: QuantisColors.royalBlue,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.account_balance_wallet, color: Colors.white, size: 20),
                            ),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Caisse',
                                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: QuantisColors.royalBlue),
                                  ),
                                  Text(
                                    'Sessions & Compta',
                                    style: TextStyle(fontSize: 10, color: QuantisColors.textMuted),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (PermissionHelper.canAccessComptabilite && PermissionHelper.canAccessExports)
                  const SizedBox(width: 10),
                if (PermissionHelper.canAccessExports)
                  Expanded(
                    child: InkWell(
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ExportsScreen())),
                      borderRadius: BorderRadius.circular(12),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                        decoration: BoxDecoration(
                          color: Colors.teal.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.teal.withValues(alpha: 0.3)),
                        ),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: Colors.teal,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.table_view_rounded, color: Colors.white, size: 20),
                            ),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Exports',
                                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Colors.teal),
                                  ),
                                  Text(
                                    'CSV Excel & Fisc',
                                    style: TextStyle(fontSize: 10, color: QuantisColors.textMuted),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            const Divider(),
          ],
          if (PermissionHelper.canAccessProduits) ...[
            ListTile(
              leading: const Icon(Icons.category, color: QuantisColors.royalBlue),
              title: const Text('Catalogue Articles & Produits'),
              subtitle: const Text('Créer des articles, prix, marges, codes-barres et catégories'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ProduitsScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessClients) ...[
            ListTile(
              leading: const Icon(Icons.people, color: QuantisColors.royalBlue),
              title: const Text('Clients & Débiteurs'),
              subtitle: const Text('Gestion de la base clients et créances'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ClientsScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessDebiteurs) ...[
            ListTile(
              leading: const Icon(Icons.account_balance, color: Colors.amber),
              title: const Text('Vue Débiteurs & Créances'),
              subtitle: const Text('Gestion dédiée des impayés et relances'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const DebiteursScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessArretStock) ...[
            ListTile(
              leading: const Icon(Icons.camera_alt, color: QuantisColors.royalBlue),
              title: const Text('Arrêts de Stock (Snapshots)'),
              subtitle: const Text('Gel du stock et audits de valorisation'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ArretStockScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessFournisseurs) ...[
            ListTile(
              leading: const Icon(Icons.business, color: Colors.teal),
              title: const Text('Fournisseurs'),
              subtitle: const Text('Gestion des partenaires et achats'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const FournisseursScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessAchats) ...[
            ListTile(
              leading: const Icon(Icons.shopping_cart, color: Colors.purple),
              title: const Text('Commandes Achats'),
              subtitle: const Text('Achats fournisseurs et approvisionnement'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AchatsScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessComptabilite) ...[
            ListTile(
              leading: const Icon(Icons.account_balance_wallet, color: QuantisColors.royalBlue),
              title: const Text('Caisse & Comptabilité'),
              subtitle: const Text('Journal de caisse, sessions, Grand Livre et clôtures'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ComptabiliteScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessExports) ...[
            ListTile(
              leading: const Icon(Icons.table_view_outlined, color: Colors.teal),
              title: const Text('Exports Comptables & Fiscaux'),
              subtitle: const Text('Exports CSV pour comptabilité, ventes, caisse, créances'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ExportsScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessEntreprise) ...[
            ListTile(
              leading: const Icon(Icons.storefront, color: QuantisColors.royalBlue),
              title: const Text('Profil Entreprise & Logo'),
              subtitle: const Text('Raison sociale, NIF, RCCM, logo, devise et facturation'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const EntrepriseScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessUsers) ...[
            ListTile(
              leading: const Icon(Icons.manage_accounts, color: QuantisColors.luxuryGold),
              title: const Text('Utilisateurs & Permissions'),
              subtitle: const Text('Gestion des comptes et droits granulaires'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const UsersScreen())),
            ),
            const Divider(),
          ],
          if (PermissionHelper.canAccessAudit) ...[
            ListTile(
              leading: const Icon(Icons.history_edu, color: Colors.blueGrey),
              title: const Text('Logs d\'Audit & Sécurité'),
              subtitle: const Text('Traçabilité des opérations et actions sensibles'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AuditLogsScreen())),
            ),
            const Divider(),
          ],
          if (ApiClient.hasQuickPin) ...[
            ListTile(
              leading: const Icon(Icons.lock_outline_rounded, color: QuantisColors.royalBlue),
              title: const Text('Verrouiller maintenant (Code PIN)'),
              subtitle: const Text('Revenir en 1 seconde sans retaper vos identifiants'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => ApiClient.lockSession(reason: 'Session verrouillée'),
            ),
            const Divider(),
          ],
          ListTile(
            leading: const Icon(Icons.pin_outlined, color: QuantisColors.royalBlue),
            title: const Text('Modifier mon code PIN (4 chiffres)'),
            subtitle: const Text('Connexion rapide sans email ni mot de passe'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => PinSetupDialog.show(context),
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.lock_reset, color: QuantisColors.royalBlue),
            title: const Text('Modifier mon mot de passe'),
            subtitle: const Text('Sécurité et accès au compte'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => showDialog(
              context: context,
              builder: (_) => const ChangePasswordDialog(),
            ),
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.logout, color: QuantisColors.error),
            title: const Text('Verrouiller / Changer de compte', style: TextStyle(color: QuantisColors.error, fontWeight: FontWeight.bold)),
            subtitle: const Text('Verrouiller par PIN ou déconnecter ce compte'),
            trailing: const Icon(Icons.chevron_right, color: QuantisColors.error),
            onTap: _logout,
          ),
          const SizedBox(height: 20),
          Center(
            child: Text(
              'Quantis Stock • Version 2.0.0',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: QuantisColors.textMuted.withValues(alpha: 0.8),
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],
      ),
    );
  }

  Widget _buildPage(int index, bool isWide) {
    final items = isWide ? _desktopItems : _mobileItems;
    if (items.isEmpty) {
      return const SizedBox.shrink();
    }
    final page = (index < 0 || index >= items.length) ? items[0].page : items[index].page;
    return KeyedSubtree(
      key: ValueKey('quantis_tab_${index}_$_pageRefreshVersion'),
      child: page,
    );
  }

  Future<void> _logout() async {
    if (ApiClient.hasQuickPin && mounted) {
      await LockOrLogoutDialog.show(
        context,
        onLockWithPin: () => ApiClient.lockSession(reason: 'Session verrouillée'),
        onFullLogout: _performFullLogout,
      );
      return;
    }
    await _performFullLogout();
  }

  Future<void> _performFullLogout() async {
    QuantisCopilotBridge.instance.closeVoice();
    QuantisCopilotBridge.instance.dismissBanner();
    try {
      await ApiClient.instance.post('/auth/logout');
    } catch (_) {}
    if (mounted) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    ApiClient.clearToken();
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.of(context).size.width >= 800;
    final items = isWide ? _desktopItems : _mobileItems;

    if (items.isEmpty) {
      return Scaffold(
        appBar: AppBar(
          title: Text(ApiClient.entrepriseNom),
          actions: [
            IconButton(icon: const Icon(Icons.logout), onPressed: _logout),
          ],
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.security, size: 64, color: QuantisColors.luxuryGold),
                const SizedBox(height: 16),
                const Text(
                  'Espace utilisateur restreint',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text(
                  'Votre compte (${ApiClient.userEmail}) n\'a aucun module attribué pour le moment.\nVeuillez contacter votre administrateur.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.grey),
                ),
                const SizedBox(height: 24),
                ElevatedButton.icon(
                  onPressed: _logout,
                  icon: const Icon(Icons.logout),
                  label: const Text('Déconnexion'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // Ajuster l'index si la liste d'items a changé
    if (_currentIndex >= items.length) {
      _currentIndex = 0;
    }

    final shortcuts = {
      const SingleActivator(LogicalKeyboardKey.keyK, control: true): () => CommandPaletteDialog.show(
        context,
        onNavigate: (i) => setState(() => _currentIndex = i),
        onOpenAi: () => showQuantisAiChat(context),
      ),
      const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () => CommandPaletteDialog.show(
        context,
        onNavigate: (i) => setState(() => _currentIndex = i),
        onOpenAi: () => showQuantisAiChat(context),
      ),
    };

    final Widget content;
    if (isWide) {
      content = CallbackShortcuts(
        bindings: shortcuts,
        child: Focus(
          autofocus: true,
          child: Scaffold(
            body: Row(
              children: [
                Container(
                  width: 80,
                  color: QuantisColors.royalBlue,
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.white,
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.25),
                                blurRadius: 8,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: ClipOval(
                            child: Padding(
                              padding: const EdgeInsets.all(2.5),
                              child: Image.asset(
                                'assets/images/quantis_emblem_circle.png',
                                fit: BoxFit.contain,
                                errorBuilder: (_, __, ___) => const Center(
                                  child: Text('Q', style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color: QuantisColors.royalBlue,
                                    fontSize: 22,
                                  )),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const Divider(color: Colors.white12, height: 1),
                      Expanded(
                        child: ListView.builder(
                          itemCount: items.length,
                          itemBuilder: (context, idx) {
                            final item = items[idx];
                            final isSelected = _currentIndex == idx;
                            return Tooltip(
                              message: item.label,
                              waitDuration: const Duration(milliseconds: 300),
                              child: InkWell(
                                onTap: () => setState(() => _currentIndex = idx),
                                borderRadius: BorderRadius.circular(8),
                                child: Container(
                                  margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                                  padding: const EdgeInsets.symmetric(vertical: 8),
                                  decoration: BoxDecoration(
                                    color: isSelected ? Colors.white.withValues(alpha: 0.15) : Colors.transparent,
                                    borderRadius: BorderRadius.circular(8),
                                    border: isSelected ? Border.all(color: QuantisColors.luxuryGold, width: 1.2) : null,
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        isSelected ? item.selectedIcon : item.icon,
                                        color: isSelected ? QuantisColors.luxuryGold : Colors.white70,
                                        size: 22,
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        item.label,
                                        textAlign: TextAlign.center,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                          color: isSelected ? QuantisColors.luxuryGold : Colors.white70,
                                        ),
                                      ),
                                      if (item.isPremium) ...[
                                        const SizedBox(height: 3),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: QuantisColors.luxuryGold,
                                            borderRadius: BorderRadius.circular(6),
                                          ),
                                          child: const Text(
                                            'PRO',
                                            style: TextStyle(
                                              fontSize: 8,
                                              fontWeight: FontWeight.w900,
                                              color: QuantisColors.blueDark,
                                              letterSpacing: 0.3,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                      const Divider(color: Colors.white24, height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const PwaInstallRailButton(),
                            Tooltip(
                              message: 'Code PIN rapide (4 chiffres)',
                              child: IconButton(
                                icon: const Icon(Icons.pin_outlined, color: QuantisColors.luxuryGold, size: 22),
                                onPressed: () => PinSetupDialog.show(context),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Tooltip(
                              message: 'Modifier mon mot de passe',
                              child: IconButton(
                                icon: const Icon(Icons.vpn_key_outlined, color: Colors.white70, size: 22),
                                onPressed: () {
                                  showDialog(
                                    context: context,
                                    builder: (_) => const ChangePasswordDialog(),
                                  );
                                },
                              ),
                            ),
                            const SizedBox(height: 4),
                            Tooltip(
                              message: 'Déconnexion',
                              child: IconButton(
                                icon: const Icon(Icons.logout_rounded, color: Color(0xFFEF4444), size: 22),
                                onPressed: _logout,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const VerticalDivider(thickness: 1, width: 1),
                Expanded(
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        decoration: const BoxDecoration(
                          color: QuantisColors.white,
                          border: Border(bottom: BorderSide(color: QuantisColors.border)),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children: [
                                // Bouton Recherche Universelle / Command Palette
                                InkWell(
                                  onTap: () => CommandPaletteDialog.show(
                                    context,
                                    onNavigate: (i) => setState(() => _currentIndex = i),
                                    onOpenAi: () => showQuantisAiChat(context),
                                  ),
                                  borderRadius: BorderRadius.circular(20),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                                    decoration: BoxDecoration(
                                      color: Colors.grey.shade100,
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: Colors.grey.shade300),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(Icons.search, size: 16, color: Colors.grey),
                                        const SizedBox(width: 8),
                                        Text(
                                          'Recherche universelle & Actions...',
                                          style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                                        ),
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                                          decoration: BoxDecoration(
                                            color: Colors.white,
                                            borderRadius: BorderRadius.circular(4),
                                            border: Border.all(color: Colors.grey.shade300),
                                          ),
                                          child: const Text('Ctrl K', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.grey)),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                // Bouton Parler à Quantis (Copilote Vocal direct accessible partout)
                                if (PermissionHelper.canAccessAi) ...[
                                  InkWell(
                                    onTap: () => showJarvisVoice(context),
                                    borderRadius: BorderRadius.circular(20),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                      decoration: BoxDecoration(
                                        gradient: const LinearGradient(
                                          colors: [Color(0xFF091442), QuantisColors.royalBlue],
                                        ),
                                        borderRadius: BorderRadius.circular(20),
                                        border: Border.all(
                                          color: QuantisColors.luxuryGold.withValues(alpha: 0.75),
                                        ),
                                      ),
                                      child: const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(Icons.mic_rounded, size: 15, color: QuantisColors.luxuryGold),
                                          SizedBox(width: 6),
                                          Text(
                                            'Parler à Quantis',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                ],
                                // Bouton Assistant Quantis IA (Chat)
                                InkWell(
                                  onTap: () => showQuantisAiChat(context),
                                  borderRadius: BorderRadius.circular(20),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                    decoration: BoxDecoration(
                                      color: QuantisColors.royalBlue.withValues(alpha: 0.08),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(
                                        color: QuantisColors.luxuryGold.withValues(alpha: 0.6),
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(Icons.auto_awesome, size: 16, color: QuantisColors.royalBlue),
                                        const SizedBox(width: 6),
                                        const Text(
                                          'Assistant Quantis IA',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: QuantisColors.royalBlue,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                          decoration: BoxDecoration(
                                            color: QuantisColors.luxuryGold,
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: const Text(
                                            'VOCAL',
                                            style: TextStyle(
                                              fontSize: 9,
                                              fontWeight: FontWeight.w900,
                                              color: QuantisColors.blueDark,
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
                            const SizedBox(width: 12),
                            Row(
                              children: [
                                const SyncIndicator(),
                                const SizedBox(width: 16),
                                PopupMenuButton<String>(
                                  tooltip: 'Compte & Options',
                                  offset: const Offset(0, 42),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                    decoration: BoxDecoration(
                                      color: QuantisColors.royalBlue.withValues(alpha: 0.06),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: QuantisColors.royalBlue.withValues(alpha: 0.2)),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        CircleAvatar(
                                          radius: 13,
                                          backgroundColor: QuantisColors.royalBlue,
                                          child: Text(
                                            (ApiClient.userName?.isNotEmpty == true ? ApiClient.userName![0] : 'U').toUpperCase(),
                                            style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              ApiClient.userName ?? 'Admin',
                                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: QuantisColors.textPrimary),
                                            ),
                                            Text(
                                              '${ApiClient.userRole ?? "ADMIN"} • ${ApiClient.entrepriseNom}',
                                              style: const TextStyle(fontSize: 10, color: QuantisColors.textMuted),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(width: 4),
                                        const Icon(Icons.arrow_drop_down, size: 20, color: QuantisColors.textMuted),
                                      ],
                                    ),
                                  ),
                                  onSelected: (val) {
                                    if (val == 'lock') {
                                      ApiClient.lockSession(reason: 'Session verrouillée');
                                    } else if (val == 'pin') {
                                      PinSetupDialog.show(context);
                                    } else if (val == 'password') {
                                      showDialog(
                                        context: context,
                                        builder: (_) => const ChangePasswordDialog(),
                                      );
                                    } else if (val == 'logout') {
                                      _logout();
                                    }
                                  },
                                  itemBuilder: (ctx) => [
                                    PopupMenuItem(
                                      value: 'header',
                                      enabled: false,
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(ApiClient.userName ?? 'Utilisateur', style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.black87)),
                                          Text(ApiClient.userEmail ?? '', style: const TextStyle(fontSize: 11, color: Colors.black54)),
                                          const SizedBox(height: 4),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: QuantisColors.royalBlue.withValues(alpha: 0.1),
                                              borderRadius: BorderRadius.circular(4),
                                            ),
                                            child: Text(ApiClient.entrepriseNom, style: const TextStyle(fontSize: 10, color: QuantisColors.royalBlue, fontWeight: FontWeight.bold)),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const PopupMenuDivider(),
                                    if (ApiClient.hasQuickPin)
                                      const PopupMenuItem(
                                        value: 'lock',
                                        child: Row(
                                          children: [
                                            Icon(Icons.lock_outline_rounded, size: 18, color: QuantisColors.royalBlue),
                                            SizedBox(width: 10),
                                            Text('Verrouiller (Code PIN)'),
                                          ],
                                        ),
                                      ),
                                    const PopupMenuItem(
                                      value: 'pin',
                                      child: Row(
                                        children: [
                                          Icon(Icons.pin_outlined, size: 18, color: QuantisColors.royalBlue),
                                          SizedBox(width: 10),
                                          Text('Modifier le code PIN'),
                                        ],
                                      ),
                                    ),
                                    const PopupMenuItem(
                                      value: 'password',
                                      child: Row(
                                        children: [
                                          Icon(Icons.lock_reset_rounded, size: 18, color: QuantisColors.royalBlue),
                                          SizedBox(width: 10),
                                          Text('Modifier le mot de passe'),
                                        ],
                                      ),
                                    ),
                                    const PopupMenuDivider(),
                                    const PopupMenuItem(
                                      value: 'logout',
                                      child: Row(
                                        children: [
                                          Icon(Icons.logout_rounded, size: 18, color: QuantisColors.error),
                                          SizedBox(width: 10),
                                          Text('Verrouiller / Changer de compte', style: TextStyle(color: QuantisColors.error, fontWeight: FontWeight.bold)),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      Expanded(child: _buildPage(_currentIndex, isWide)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    } else {
      content = CallbackShortcuts(
        bindings: shortcuts,
        child: Scaffold(
          drawer: _buildMobileDrawer(),
          body: _buildPage(_currentIndex, isWide),
          bottomNavigationBar: items.length >= 2
              ? NavigationBarTheme(
                  data: NavigationBarThemeData(
                    height: 64,
                    labelTextStyle: WidgetStateProperty.resolveWith((states) {
                      final isSelected = states.contains(WidgetState.selected);
                      return TextStyle(
                        fontSize: 10,
                        fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                        color: isSelected ? QuantisColors.royalBlue : QuantisColors.textSecondary,
                      );
                    }),
                    iconTheme: WidgetStateProperty.resolveWith((states) {
                      final isSelected = states.contains(WidgetState.selected);
                      return IconThemeData(
                        size: 21,
                        color: isSelected ? QuantisColors.royalBlue : QuantisColors.textSecondary,
                      );
                    }),
                    indicatorColor: QuantisColors.royalBlue.withValues(alpha: 0.12),
                  ),
                  child: NavigationBar(
                    selectedIndex: _currentIndex,
                    onDestinationSelected: (i) => setState(() => _currentIndex = i),
                    labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                    destinations: items.map((item) => NavigationDestination(
                      icon: Icon(item.icon),
                      selectedIcon: Icon(item.selectedIcon),
                      label: item.label,
                    )).toList(),
                  ),
                )
              : null,
        ),
      );
    }

    return Stack(
      children: [
        content,
        const CopilotProofBannerOverlay(),
        ValueListenableBuilder<bool>(
          valueListenable: QuantisCopilotBridge.instance.isVoiceOpen,
          builder: (context, open, _) {
            if (!open) return const SizedBox.shrink();
            return const QuantisVoiceDock();
          },
        ),
      ],
    );
  }

  Widget _buildMobileDrawer() {
    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  colors: [QuantisColors.royalBlue, QuantisColors.blueDark],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
              ),
              child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.white,
                    ),
                    child: ClipOval(
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Image.asset(
                          'assets/images/quantis_emblem_circle.png',
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => const Center(
                            child: Text('Q', style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: QuantisColors.royalBlue,
                              fontSize: 20,
                            )),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          ApiClient.entrepriseNom,
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${ApiClient.userName ?? "Utilisateur"} • ${ApiClient.userRole ?? "ADMIN"}',
                          style: const TextStyle(color: Colors.white70, fontSize: 11),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 8),
                children: [
                  for (final item in _desktopItems)
                    ListTile(
                      leading: Icon(item.icon, color: QuantisColors.royalBlue),
                      title: Text(item.label, style: const TextStyle(fontWeight: FontWeight.w500)),
                      trailing: item.isPremium
                          ? Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: QuantisColors.luxuryGold,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: const Text(
                                'PREMIUM',
                                style: TextStyle(
                                  fontSize: 9,
                                  fontWeight: FontWeight.w900,
                                  color: QuantisColors.blueDark,
                                ),
                              ),
                            )
                          : null,
                      onTap: () {
                        Navigator.pop(context);
                        Navigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => item.page),
                        );
                      },
                    ),
                  const Divider(),
                  PwaInstallDrawerTile(
                    onBeforeTap: () => Navigator.pop(context),
                  ),
                  ListTile(
                    leading: const Icon(Icons.pin_outlined, color: QuantisColors.royalBlue),
                    title: const Text('Code PIN rapide (4 chiffres)'),
                    onTap: () {
                      Navigator.pop(context);
                      PinSetupDialog.show(context);
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.lock_reset, color: QuantisColors.royalBlue),
                    title: const Text('Modifier mot de passe'),
                    onTap: () {
                      Navigator.pop(context);
                      showDialog(
                        context: context,
                        builder: (_) => const ChangePasswordDialog(),
                      );
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.logout, color: QuantisColors.error),
                    title: const Text('Déconnexion', style: TextStyle(color: QuantisColors.error, fontWeight: FontWeight.bold)),
                    onTap: () {
                      Navigator.pop(context);
                      _logout();
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NavItem {
  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final Widget page;
  final bool isPremium;
  final String moduleKey;
  const _NavItem(
    this.icon,
    this.selectedIcon,
    this.label,
    this.page, {
    this.isPremium = false,
    this.moduleKey = '',
  });
}
