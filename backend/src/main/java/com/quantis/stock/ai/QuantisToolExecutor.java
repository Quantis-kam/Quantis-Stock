package com.quantis.stock.ai;

import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.quantis.stock.dto.MouvementRequest;
import com.quantis.stock.dto.PosSaleRequest;
import com.quantis.stock.dto.PosSaleResponse;
import com.quantis.stock.dto.ProduitRequest;
import com.quantis.stock.dto.ReglementClientRequest;
import com.quantis.stock.model.*;
import com.quantis.stock.model.enums.MotifMouvement;
import com.quantis.stock.model.enums.MoyenPaiement;
import com.quantis.stock.model.enums.TypeCaisse;
import com.quantis.stock.model.enums.TypeMouvement;
import com.quantis.stock.repository.*;
import com.quantis.stock.security.SecurityUtils;
import com.quantis.stock.service.*;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.data.domain.Page;
import org.springframework.data.domain.PageRequest;
import org.springframework.stereotype.Component;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.util.*;

/**
 * Exécute les appels d'outils (function calls) demandés par Quantis AI
 * directement sur les vrais services métier Spring Boot (multi-tenant isolé).
 */
@Slf4j
@Component
@RequiredArgsConstructor
public class QuantisToolExecutor {

    private final DashboardService dashboardService;
    private final StockService stockService;
    private final ProduitService produitService;
    private final DocumentService documentService;
    private final ComptabiliteService comptabiliteService;
    private final QuantisAssistantFeaturesService featuresService;
    private final ProduitRepository produitRepository;
    private final DepotRepository depotRepository;
    private final ClientRepository clientRepository;
    private final FournisseurRepository fournisseurRepository;
    private final UtilisateurRepository utilisateurRepository;
    private final EntrepriseRepository entrepriseRepository;
    private final SecurityUtils securityUtils;
    private final ObjectMapper objectMapper;

    public ToolResult execute(String toolName, String argsJson, String userEmail) {
        try {
            Map<String, Object> args = parseArgs(argsJson);
            log.info("Exécution outil V2 '{}' pour {} avec args: {}", toolName, userEmail, args);

            return switch (toolName) {
                // ── Consultation ──
                case "get_dashboard_kpis" -> getDashboardKpis();
                case "get_daily_summary" -> getDailySummary(userEmail);
                case "get_stock_alerts" -> getStockAlerts();
                case "get_stock_ruptures" -> getStockRuptures();
                case "search_products" -> searchProducts(args, userEmail);
                case "get_product_details" -> getProductDetails(args);
                case "get_stock_by_product" -> getStockByProduct(args);
                case "get_patrimoine" -> getPatrimoine();
                case "get_ventes_par_mois" -> getVentesParMois(args);
                case "get_client_debts" -> getClientDebts(userEmail);
                case "get_supplier_debts" -> getSupplierDebts(userEmail);

                // ── Actions métier réelles (écrivent dans les vrais modules) ──
                case "create_sale" -> createSale(args, userEmail);
                case "collect_client_credit" -> collectClientCredit(args, userEmail);
                case "record_expense" -> recordExpense(args, userEmail);
                case "create_product" -> createProduct(args);
                case "stock_entry" -> stockEntry(args, userEmail);
                case "stock_exit" -> stockExit(args, userEmail);
                case "stock_adjustment" -> stockAdjustment(args, userEmail);
                case "open_module" -> openModule(args);

                default -> ToolResult.error("Outil inconnu : " + toolName);
            };
        } catch (Exception e) {
            log.error("Erreur lors de l'exécution de l'outil '{}': {}", toolName, e.getMessage(), e);
            return ToolResult.error("Erreur lors de l'exécution : " + e.getMessage());
        }
    }

    /**
     * Définitions JSON Schema des outils pour Gemini / OpenAI Function Calling.
     */
    public List<Map<String, Object>> getToolDefinitions() {
        return List.of(
            toolDef("get_daily_summary",
                "Calcule le bilan complet d'aujourd'hui : ventes du jour, vrai bénéfice net estimé, dépenses, crédits clients, dettes fournisseurs, alertes anti-vol et message WhatsApp prêt à envoyer.",
                Map.of(), List.of()),

            toolDef("get_client_debts",
                "Liste tous les clients qui doivent de l'argent (crédits clients / créances impayées / 'qui me doit combien ?') avec téléphone et montant exact dû en FCFA.",
                Map.of(), List.of()),

            toolDef("get_supplier_debts",
                "Liste tous les fournisseurs auxquels l'entreprise doit de l'argent (dettes fournisseurs / 'je dois combien à qui ?') avec téléphone et montant exact dû en FCFA.",
                Map.of(), List.of()),

            toolDef("create_sale",
                "Enregistre une VRAIE vente au comptoir ou à crédit dans Quantis-Stock (génère la facture validée, déduit le stock, enregistre la caisse et met à jour le solde crédit du client si vente à crédit ou partielle).",
                Map.of(
                    "product_name", propDef("string", "Nom du produit vendu (ex: Ciment Dangote, Huile Dinor)"),
                    "quantity", propDef("number", "Quantité vendue (ex: 5)"),
                    "payment_method", propDef("string", "Moyen de paiement : ESPECES, ORANGE_MONEY, WAVE, MOOV_MONEY, CARTE_BANCAIRE ou CREDIT"),
                    "amount_paid", propDef("number", "Montant réellement versé/encaissé en FCFA (ex: 10000 pour une avance, 0 pour crédit total ; omis = paiement intégral si non-crédit)"),
                    "client_name", propDef("string", "Nom du client (obligatoire si vente à crédit ou avance partielle)"),
                    "client_phone", propDef("string", "Téléphone du client si nouveau client à crédit (ex: +22670112233)"),
                    "unit_price", propDef("number", "Prix unitaire personnalisé en FCFA (optionnel, sinon prix catalogue)")
                ), List.of("product_name", "quantity")),

            toolDef("collect_client_credit",
                "Encaisse un règlement ou acompte sur le crédit d'un client débiteur (réduit sa dette et crédite la caisse).",
                Map.of(
                    "client_name", propDef("string", "Nom du client débiteur"),
                    "amount", propDef("number", "Montant encaissé en FCFA"),
                    "payment_method", propDef("string", "Moyen : ESPECES, ORANGE_MONEY, WAVE, MOOV_MONEY")
                ), List.of("client_name", "amount")),

            toolDef("record_expense",
                "Enregistre une dépense / sortie de caisse réelle (ex: carburant, transport, loyer, électricité, achat divers) dans le Journal de Caisse.",
                Map.of(
                    "amount", propDef("number", "Montant de la dépense en FCFA"),
                    "label", propDef("string", "Motif / libellé clair de la dépense (ex: Carburant livraison)"),
                    "category", propDef("string", "Catégorie (optionnel, ex: Transport, Loyer, Frais Généraux)")
                ), List.of("amount", "label")),

            toolDef("get_dashboard_kpis",
                "Récupère les KPIs généraux du mois : CA mensuel, dépenses, marge, alertes stock, ruptures, nombre de produits/clients/fournisseurs.",
                Map.of(), List.of()),

            toolDef("get_stock_alerts",
                "Liste les produits dont le stock est en dessous du seuil d'alerte.",
                Map.of(), List.of()),

            toolDef("get_stock_ruptures",
                "Liste les produits en rupture de stock (quantité <= 0).",
                Map.of(), List.of()),

            toolDef("search_products",
                "Recherche des produits par nom, SKU ou code-barres dans le catalogue de l'entreprise.",
                Map.of("query", propDef("string", "Terme de recherche (nom, SKU ou code-barres)")),
                List.of("query")),

            toolDef("get_product_details",
                "Récupère les détails complets d'un produit (prix, stock par dépôt) par son ID.",
                Map.of("product_id", propDef("integer", "ID du produit")),
                List.of("product_id")),

            toolDef("get_stock_by_product",
                "Affiche les niveaux de stock par dépôt pour un produit donné.",
                Map.of("product_id", propDef("integer", "ID du produit")),
                List.of("product_id")),

            toolDef("get_patrimoine",
                "Calcule la valeur totale du patrimoine net : Stock + Caisses + Créances clients - Dettes fournisseurs.",
                Map.of(), List.of()),

            toolDef("get_ventes_par_mois",
                "Récupère les ventes et dépenses par mois sur une année.",
                Map.of("year", propDef("integer", "Année (ex: 2026)")),
                List.of()),

            toolDef("create_product",
                "Crée un nouveau produit dans le catalogue de l'entreprise.",
                Map.of(
                    "nom", propDef("string", "Nom du produit"),
                    "sku", propDef("string", "Code SKU unique (optionnel, généré auto si omis)"),
                    "prix_achat", propDef("number", "Prix d'achat en FCFA"),
                    "prix_vente", propDef("number", "Prix de vente en FCFA"),
                    "seuil_alerte", propDef("integer", "Seuil d'alerte (défaut: 10)")
                ), List.of("nom", "prix_vente")),

            toolDef("stock_entry",
                "Enregistre une entrée de stock (réception de marchandises / réapprovisionnement).",
                Map.of(
                    "product_id", propDef("integer", "ID du produit"),
                    "quantity", propDef("number", "Quantité à ajouter"),
                    "depot_id", propDef("integer", "ID du dépôt (optionnel)"),
                    "comment", propDef("string", "Commentaire (optionnel)")
                ), List.of("product_id", "quantity")),

            toolDef("stock_exit",
                "Enregistre une sortie de stock simple (casse, perte, usage interne).",
                Map.of(
                    "product_id", propDef("integer", "ID du produit"),
                    "quantity", propDef("number", "Quantité à retirer"),
                    "depot_id", propDef("integer", "ID du dépôt (optionnel)"),
                    "comment", propDef("string", "Commentaire (optionnel)")
                ), List.of("product_id", "quantity")),

            toolDef("stock_adjustment",
                "Ajuste le stock d'un produit à une quantité précise après inventaire.",
                Map.of(
                    "product_id", propDef("integer", "ID du produit"),
                    "new_quantity", propDef("number", "Nouvelle quantité comptée"),
                    "depot_id", propDef("integer", "ID du dépôt (optionnel)"),
                    "comment", propDef("string", "Commentaire (optionnel)")
                ), List.of("product_id", "new_quantity")),

            toolDef("open_module",
                "Ouvre et affiche directement un onglet précis de l'application Quantis-Stock à l'écran de l'utilisateur (ex: quand il demande 'ouvre l'onglet factures', 'montre-moi les crédits', 'va dans la caisse', 'affiche le stock').",
                Map.of(
                    "module", propDef("string", "Identifiant de l'onglet à ouvrir : factures, credits, fournisseurs, caisse, stock, produits, clients, pos ou dashboard")
                ), List.of("module"))
        );
    }

    private ToolResult openModule(Map<String, Object> args) {
        String raw = getStringArg(args, "module", "dashboard").trim().toLowerCase();
        String normalized = switch (raw) {
            case "facture", "factures", "documents", "ventes", "vente" -> "factures";
            case "credit", "credits", "creances", "debiteurs", "débiteurs" -> "credits";
            case "fournisseur", "fournisseurs", "dettes" -> "fournisseurs";
            case "caisse", "compta", "comptabilite", "depenses", "dépenses" -> "caisse";
            case "stock", "stocks", "inventaire" -> "stock";
            case "produit", "produits", "articles", "catalogue" -> "produits";
            case "client", "clients" -> "clients";
            case "pos", "caisse_pos", "caisse pos" -> "pos";
            default -> "dashboard";
        };
        String label = switch (normalized) {
            case "factures" -> "Factures & Commandes";
            case "credits" -> "Crédits & Créances";
            case "fournisseurs" -> "Fournisseurs";
            case "caisse" -> "Caisse & Compta";
            case "stock" -> "Stock";
            case "produits" -> "Articles & Produits";
            case "clients" -> "Clients";
            case "pos" -> "Caisse POS";
            default -> "Tableau de bord";
        };
        return ToolResult.success("Onglet **" + label + "** ouvert à l'écran.", normalized);
    }

    // ═════════════════════════════════════════════════════════════════════════
    // NOUVEAUX OUTILS MÉTIER V2 (VENTES, CRÉDITS, DÉPENSES, FOURNISSEURS, BILAN)
    // ═════════════════════════════════════════════════════════════════════════

    private ToolResult getDailySummary(String userEmail) {
        Map<String, Object> b = featuresService.getDailyBrief(userEmail);
        StringBuilder sb = new StringBuilder("## 📊 Bilan du jour — " + b.get("entrepriseNom") + "\n\n");
        sb.append("| Indicateur | Valeur |\n");
        sb.append("|------------|-------:|\n");
        sb.append("| 💰 Ventes du jour | **").append(QuantisAssistantFeaturesService.fmtFcfa((BigDecimal) b.get("ventesJour"))).append(" FCFA** (").append(b.get("nbVentesJour")).append(") |\n");
        sb.append("| 📈 Bénéfice net estimé | **").append(QuantisAssistantFeaturesService.fmtFcfa((BigDecimal) b.get("beneficeNetEstime"))).append(" FCFA** |\n");
        sb.append("| 💵 Encaissements caisse | ").append(QuantisAssistantFeaturesService.fmtFcfa((BigDecimal) b.get("entreesCaisseJour"))).append(" FCFA |\n");
        sb.append("| 📉 Dépenses du jour | ").append(QuantisAssistantFeaturesService.fmtFcfa((BigDecimal) b.get("depensesJour"))).append(" FCFA |\n");
        sb.append("| 💳 Crédits clients dehors | ").append(QuantisAssistantFeaturesService.fmtFcfa((BigDecimal) b.get("creancesClients"))).append(" FCFA (").append(b.get("nbDebiteurs")).append(") |\n");
        sb.append("| 🏭 Dettes fournisseurs | ").append(QuantisAssistantFeaturesService.fmtFcfa((BigDecimal) b.get("dettesFournisseurs"))).append(" FCFA |\n");
        sb.append("| 📦 Ruptures / Alertes | ").append(b.get("rupturesStock")).append(" / ").append(b.get("alertesStock")).append(" |\n");

        int nbSensibles = ((Number) b.getOrDefault("nbAlertesSensibles", 0)).intValue();
        if (nbSensibles > 0) {
            sb.append("\n🚨 **").append(nbSensibles).append(" alerte(s) sensible(s) aujourd'hui** (annulation / écart détecté).");
        }
        return ToolResult.success(sb.toString(), "dashboard", Map.of(
                "whatsappMessage", b.get("whatsappMessage")
        ));
    }

    private ToolResult getClientDebts(String userEmail) {
        Long entId = resolveEntrepriseId(userEmail);
        List<Client> debiteurs = (!securityUtils.isSuperAdmin() && entId != null)
                ? clientRepository.findDebiteursByEntreprise(entId)
                : clientRepository.findDebiteurs();

        if (debiteurs.isEmpty()) {
            return ToolResult.success("✅ **Aucun crédit client en retard !** Tous vos clients sont à jour.", "credits");
        }

        BigDecimal total = BigDecimal.ZERO;
        StringBuilder sb = new StringBuilder("## 💳 Crédits clients à recouvrer (" + debiteurs.size() + " client(s))\n\n");
        sb.append("| Client | Téléphone | Reste dû |\n");
        sb.append("|--------|-----------|--------:|\n");
        for (Client c : debiteurs) {
            BigDecimal solde = c.getSoldeCredit() != null ? c.getSoldeCredit() : BigDecimal.ZERO;
            total = total.add(solde);
            sb.append("| **").append(c.getNom()).append("** | ")
              .append(c.getTelephone() != null ? c.getTelephone() : "-")
              .append(" | **").append(QuantisAssistantFeaturesService.fmtFcfa(solde)).append(" FCFA** |\n");
        }
        sb.append("\n**Total créances clients : ").append(QuantisAssistantFeaturesService.fmtFcfa(total)).append(" FCFA**");
        return ToolResult.success(sb.toString(), "credits");
    }

    private ToolResult getSupplierDebts(String userEmail) {
        Long entId = resolveEntrepriseId(userEmail);
        List<Fournisseur> crediteurs = (!securityUtils.isSuperAdmin() && entId != null)
                ? fournisseurRepository.findCrediteursByEntreprise(entId)
                : fournisseurRepository.findCrediteurs();

        if (crediteurs.isEmpty()) {
            return ToolResult.success("✅ **Aucune dette fournisseur en cours !** Vous ne devez rien actuellement.", "fournisseurs");
        }

        BigDecimal total = BigDecimal.ZERO;
        StringBuilder sb = new StringBuilder("## 🏭 Dettes fournisseurs (« Je dois combien à qui ? »)\n\n");
        sb.append("| Fournisseur | Téléphone | Montant dû |\n");
        sb.append("|-------------|-----------|----------:|\n");
        for (Fournisseur f : crediteurs) {
            BigDecimal dette = f.getSoldeDette() != null ? f.getSoldeDette() : BigDecimal.ZERO;
            total = total.add(dette);
            sb.append("| **").append(f.getNom()).append("** | ")
              .append(f.getTelephone() != null ? f.getTelephone() : "-")
              .append(" | **").append(QuantisAssistantFeaturesService.fmtFcfa(dette)).append(" FCFA** |\n");
        }
        sb.append("\n**Total dettes fournisseurs : ").append(QuantisAssistantFeaturesService.fmtFcfa(total)).append(" FCFA**");
        return ToolResult.success(sb.toString(), "fournisseurs");
    }

    private ToolResult createSale(Map<String, Object> args, String userEmail) {
        String productName = getStringArg(args, "product_name", "").trim();
        Long productId = getLongArg(args, "product_id", null);
        BigDecimal qty = getBigDecimalArg(args, "quantity", BigDecimal.ONE);
        if (qty == null || qty.compareTo(BigDecimal.ZERO) <= 0) qty = BigDecimal.ONE;

        Long entId = resolveEntrepriseId(userEmail);
        Produit produit = null;
        if (productId != null) {
            produit = produitRepository.findById(productId).orElse(null);
        }
        if (produit == null && !productName.isEmpty()) {
            produit = findTenantProduct(productName, entId);
        }
        if (produit == null) {
            return ToolResult.error("Je n'ai pas trouvé l'article « " + productName + " » dans votre catalogue. Vérifiez le nom ou créez d'abord l'article.");
        }

        BigDecimal unitPrice = getBigDecimalArg(args, "unit_price", null);
        if (unitPrice == null || unitPrice.compareTo(BigDecimal.ZERO) <= 0) {
            unitPrice = produit.getPrixVente() != null && produit.getPrixVente().compareTo(BigDecimal.ZERO) > 0
                    ? produit.getPrixVente()
                    : BigDecimal.valueOf(1000);
        }

        String payStr = getStringArg(args, "payment_method", "ESPECES").toUpperCase().trim();
        MoyenPaiement moyen = parseMoyenPaiement(payStr);

        BigDecimal estimatedTotalTtc = computeTotalTtc(produit, qty, unitPrice, userEmail);
        boolean hasAmountPaid = args.containsKey("amount_paid") && args.get("amount_paid") != null;
        BigDecimal amountPaid = hasAmountPaid
                ? getBigDecimalArg(args, "amount_paid", BigDecimal.ZERO)
                : (moyen == MoyenPaiement.CREDIT ? BigDecimal.ZERO : estimatedTotalTtc);

        // Si le client a versé une avance sur une vente dite "à crédit", utiliser ESPECES comme moyen d'encaissement de l'avance
        if (moyen == MoyenPaiement.CREDIT && amountPaid.compareTo(BigDecimal.ZERO) > 0) {
            moyen = MoyenPaiement.ESPECES;
        }

        boolean isCreditOrPartial = (moyen == MoyenPaiement.CREDIT) || (amountPaid.compareTo(estimatedTotalTtc) < 0);
        String clientName = getStringArg(args, "client_name", "").trim();
        String clientPhone = getStringArg(args, "client_phone", "").trim();

        Long clientId = null;
        String newClientNom = null;
        String newClientTel = null;

        if (!clientName.isEmpty()) {
            List<Client> matches = (entId != null)
                    ? clientRepository.findByEntrepriseIdAndNomContainingIgnoreCase(entId, clientName)
                    : clientRepository.findByNomContainingIgnoreCase(clientName);
            if (!matches.isEmpty()) {
                clientId = matches.get(0).getId();
            } else {
                newClientNom = clientName;
                newClientTel = clientPhone.isEmpty() ? null : clientPhone;
            }
        } else if (isCreditOrPartial) {
            return ToolResult.error("Pour une vente à crédit ou un paiement partiel, indiquez le **nom du client** (ex : *« Moussa a pris 5 sacs de ciment à crédit, avance 10 000 »*).");
        }

        Long depotId = getDefaultDepotId(userEmail);

        PosSaleRequest saleReq = PosSaleRequest.builder()
                .clientId(clientId)
                .nouveauClientNom(newClientNom)
                .nouveauClientTelephone(newClientTel)
                .depotId(depotId)
                .moyenPaiement(moyen)
                .montantPaye(amountPaid)
                .montantRecu(amountPaid)
                .notes("Enregistré par Quantis AI Vocal")
                .lignes(List.of(PosSaleRequest.LignePosRequest.builder()
                        .produitId(produit.getId())
                        .designation(produit.getNom())
                        .quantite(qty)
                        .prixUnitaire(unitPrice)
                        .build()))
                .build();

        PosSaleResponse resp = documentService.realiserVentePos(saleReq, userEmail);
        boolean hasCredit = resp.getSoldeRestant() != null && resp.getSoldeRestant().compareTo(BigDecimal.ZERO) > 0;
        String navModule = hasCredit ? "credits" : "factures";

        StringBuilder sb = new StringBuilder();
        sb.append(hasCredit ? "✅ **Vente à crédit enregistrée dans Quantis-Stock !**\n\n"
                            : "✅ **Vente encaissée et facturée !**\n\n");
        sb.append("| Détail | Valeur |\n");
        sb.append("|--------|-------:|\n");
        sb.append("| Facture | **").append(resp.getDocument().getNumero()).append("** |\n");
        sb.append("| Client | **").append(resp.getClientNom()).append("** |\n");
        sb.append("| Article | ").append(qty.stripTrailingZeros().toPlainString()).append(" × ").append(produit.getNom()).append(" |\n");
        sb.append("| Total TTC | **").append(QuantisAssistantFeaturesService.fmtFcfa(resp.getMontantTotal())).append(" FCFA** |\n");
        sb.append("| Encaissé | ").append(QuantisAssistantFeaturesService.fmtFcfa(resp.getMontantPaye())).append(" FCFA (").append(moyen.getLibelle()).append(") |\n");
        if (hasCredit) {
            sb.append("| Reste à crédit | **").append(QuantisAssistantFeaturesService.fmtFcfa(resp.getSoldeRestant())).append(" FCFA** |\n");
        }
        sb.append("\n📦 *Stock déduit, caisse et registre mis à jour automatiquement.*");

        return ToolResult.success(sb.toString(), navModule, Map.of(
                "documentNumero", resp.getDocument().getNumero(),
                "clientNom", resp.getClientNom() != null ? resp.getClientNom() : ""
        ));
    }

    private ToolResult collectClientCredit(Map<String, Object> args, String userEmail) {
        String clientName = getStringArg(args, "client_name", "").trim();
        BigDecimal amount = getBigDecimalArg(args, "amount", BigDecimal.ZERO);
        if (clientName.isEmpty() || amount == null || amount.compareTo(BigDecimal.ZERO) <= 0) {
            return ToolResult.error("Précisez le nom du client et le montant encaissé (ex: *« Moussa a payé 15 000 sur son crédit »*).");
        }

        Long entId = resolveEntrepriseId(userEmail);
        List<Client> matches = (entId != null)
                ? clientRepository.findByEntrepriseIdAndNomContainingIgnoreCase(entId, clientName)
                : clientRepository.findByNomContainingIgnoreCase(clientName);
        if (matches.isEmpty()) {
            return ToolResult.error("Aucun client trouvé pour « " + clientName + " ».");
        }
        Client client = matches.get(0);
        MoyenPaiement moyen = parseMoyenPaiement(getStringArg(args, "payment_method", "ESPECES").toUpperCase());
        if (moyen == MoyenPaiement.CREDIT) moyen = MoyenPaiement.ESPECES;

        ReglementClientRequest req = ReglementClientRequest.builder()
                .montant(amount)
                .moyen(moyen)
                .datePaiement(LocalDate.now())
                .notes("Encaissement via Quantis AI Vocal")
                .build();

        Map<String, Object> res = documentService.reglerCreanceClient(client.getId(), req, userEmail);
        BigDecimal nouveauSolde = (BigDecimal) res.getOrDefault("nouveauSolde", BigDecimal.ZERO);

        String sb = "✅ **Règlement client encaissé !**\n\n"
                + "- **Client** : " + res.get("clientNom") + "\n"
                + "- **Montant encaissé** : **" + QuantisAssistantFeaturesService.fmtFcfa(amount) + " FCFA** (" + moyen.getLibelle() + ")\n"
                + "- **Nouveau solde restant dû** : **" + QuantisAssistantFeaturesService.fmtFcfa(nouveauSolde) + " FCFA**\n\n"
                + "💵 *Caisse et fiche client mises à jour en direct.*";
        return ToolResult.success(sb, "credits");
    }

    private ToolResult recordExpense(Map<String, Object> args, String userEmail) {
        BigDecimal amount = getBigDecimalArg(args, "amount", BigDecimal.ZERO);
        String label = getStringArg(args, "label", "Dépense boutique").trim();
        String category = getStringArg(args, "category", "Dépenses").trim();
        if (amount == null || amount.compareTo(BigDecimal.ZERO) <= 0) {
            return ToolResult.error("Indiquez un montant valide en FCFA pour la dépense (ex: *« Dépense 5 000 carburant »*).");
        }

        MouvementCaisse mvt = MouvementCaisse.builder()
                .type(TypeCaisse.SORTIE)
                .montant(amount)
                .libelle(label)
                .categorie(category)
                .dateMouvement(LocalDate.now())
                .reference("DEP-AI-" + System.currentTimeMillis() % 100000)
                .build();

        MouvementCaisse saved = comptabiliteService.enregistrerMouvement(mvt, userEmail);

        String sb = "✅ **Dépense enregistrée dans le Journal de Caisse !**\n\n"
                + "- **Motif** : " + saved.getLibelle() + "\n"
                + "- **Montant sorti** : **-" + QuantisAssistantFeaturesService.fmtFcfa(saved.getMontant()) + " FCFA**\n"
                + "- **Catégorie** : " + (saved.getCategorie() != null ? saved.getCategorie() : "Dépenses") + "\n\n"
                + "📊 *Déduit automatiquement de votre session de caisse et du bénéfice du jour.*";
        return ToolResult.success(sb, "caisse");
    }

    // ═════════════════════════════════════════════════════════════════════════
    // OUTILS STOCK & CONSULTATION EXISTANTS (DURCIS MULTI-TENANT)
    // ═════════════════════════════════════════════════════════════════════════

    private ToolResult getDashboardKpis() {
        Map<String, Object> kpis = dashboardService.getKpis();
        return ToolResult.success(formatKpis(kpis), "dashboard");
    }

    private ToolResult getStockAlerts() {
        List<StockCourant> alertes = stockService.getAlertesBasses();
        if (alertes.isEmpty()) {
            return ToolResult.success("✅ Aucune alerte de stock bas. Tous les produits sont au-dessus de leur seuil.", "stock");
        }
        StringBuilder sb = new StringBuilder("⚠️ **Alertes de stock bas** (" + alertes.size() + " produit(s)) :\n\n");
        sb.append("| Produit | Stock | Seuil | Dépôt |\n");
        sb.append("|---------|:-----:|:-----:|-------|\n");
        for (StockCourant sc : alertes) {
            sb.append("| ").append(sc.getProduit().getNom())
              .append(" | ").append(sc.getQuantite())
              .append(" | ").append(sc.getProduit().getSeuilAlerte())
              .append(" | ").append(sc.getDepot() != null ? sc.getDepot().getNom() : "Principal")
              .append(" |\n");
        }
        return ToolResult.success(sb.toString(), "stock");
    }

    private ToolResult getStockRuptures() {
        List<StockCourant> ruptures = stockService.getRuptures();
        if (ruptures.isEmpty()) {
            return ToolResult.success("✅ Aucune rupture de stock. Tous les produits sont disponibles.", "stock");
        }
        StringBuilder sb = new StringBuilder("🚨 **Ruptures de stock** (" + ruptures.size() + " produit(s)) :\n\n");
        for (StockCourant sc : ruptures) {
            sb.append("- **").append(sc.getProduit().getNom()).append("** (")
              .append(sc.getProduit().getSku()).append(") — Dépôt : ")
              .append(sc.getDepot() != null ? sc.getDepot().getNom() : "Principal").append("\n");
        }
        return ToolResult.success(sb.toString(), "stock");
    }

    private ToolResult searchProducts(Map<String, Object> args, String userEmail) {
        String query = getStringArg(args, "query", "");
        if (query.isEmpty()) return ToolResult.error("Le terme de recherche est requis.");
        Long entId = resolveEntrepriseId(userEmail);

        Page<Produit> results = (!securityUtils.isSuperAdmin() && entId != null)
                ? produitRepository.searchByEntreprise(entId, query, PageRequest.of(0, 10))
                : produitService.search(query, PageRequest.of(0, 10));
        if (results.isEmpty()) {
            return ToolResult.success("Aucun produit trouvé pour « " + query + " ».", "produits");
        }

        StringBuilder sb = new StringBuilder("📦 **Résultats pour « " + query + " »** (" + results.getTotalElements() + ") :\n\n");
        sb.append("| ID | Produit | Prix Vente |\n");
        sb.append("|----|---------|----------:|\n");
        for (Produit p : results) {
            sb.append("| ").append(p.getId())
              .append(" | **").append(p.getNom()).append("**")
              .append(" | ").append(QuantisAssistantFeaturesService.fmtFcfa(p.getPrixVente())).append(" FCFA |\n");
        }
        return ToolResult.success(sb.toString(), "produits");
    }

    private ToolResult getProductDetails(Map<String, Object> args) {
        Long productId = getLongArg(args, "product_id", null);
        if (productId == null) return ToolResult.error("L'ID du produit est requis.");

        Produit p = produitService.findById(productId);
        List<StockCourant> stocks = stockService.getStockByProduit(productId);

        StringBuilder sb = new StringBuilder("## 📦 " + p.getNom() + "\n\n");
        sb.append("- **SKU** : ").append(p.getSku()).append("\n");
        sb.append("- **Prix d'achat** : ").append(QuantisAssistantFeaturesService.fmtFcfa(p.getPrixAchat())).append(" FCFA\n");
        sb.append("- **Prix de vente** : **").append(QuantisAssistantFeaturesService.fmtFcfa(p.getPrixVente())).append(" FCFA**\n");
        sb.append("- **Seuil d'alerte** : ").append(p.getSeuilAlerte()).append("\n");
        if (!stocks.isEmpty()) {
            sb.append("\n**Stock par dépôt :**\n");
            for (StockCourant sc : stocks) {
                sb.append("- ").append(sc.getDepot() != null ? sc.getDepot().getNom() : "Principal")
                  .append(" : **").append(sc.getQuantite()).append("**\n");
            }
        }
        return ToolResult.success(sb.toString(), "stock");
    }

    private ToolResult getStockByProduct(Map<String, Object> args) {
        Long productId = getLongArg(args, "product_id", null);
        if (productId == null) return ToolResult.error("L'ID du produit est requis.");

        List<StockCourant> stocks = stockService.getStockByProduit(productId);
        if (stocks.isEmpty()) {
            return ToolResult.success("Aucun stock enregistré pour ce produit.", "stock");
        }

        Produit p = stocks.get(0).getProduit();
        StringBuilder sb = new StringBuilder("📊 **Stock de " + p.getNom() + "** :\n\n");
        BigDecimal total = BigDecimal.ZERO;
        for (StockCourant sc : stocks) {
            sb.append("- **").append(sc.getDepot() != null ? sc.getDepot().getNom() : "Principal")
              .append("** : ").append(sc.getQuantite()).append(" unité(s)\n");
            total = total.add(sc.getQuantite());
        }
        sb.append("\n**Total tous dépôts** : **").append(total).append(" unité(s)**");
        return ToolResult.success(sb.toString(), "stock");
    }

    private ToolResult getPatrimoine() {
        Map<String, Object> p = dashboardService.getPatrimoine();
        StringBuilder sb = new StringBuilder("## 💰 Patrimoine Net de l'entreprise\n\n");
        sb.append("| Poste | Montant |\n");
        sb.append("|-------|--------:|\n");
        sb.append("| Valeur du stock | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(p.get("valeurStock")))).append(" FCFA |\n");
        sb.append("| Solde des caisses | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(p.get("soldeCaisses")))).append(" FCFA |\n");
        sb.append("| Créances clients | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(p.get("creancesClients")))).append(" FCFA |\n");
        sb.append("| Dettes fournisseurs | -").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(p.get("dettesFournisseurs")))).append(" FCFA |\n");
        sb.append("| **Patrimoine net** | **").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(p.get("patrimoineNet")))).append(" FCFA** |\n");
        return ToolResult.success(sb.toString(), "dashboard");
    }

    private ToolResult getVentesParMois(Map<String, Object> args) {
        int year = getIntArg(args, "year", LocalDate.now().getYear());
        List<Map<String, Object>> ventes = dashboardService.getVentesParMois(year);
        String[] moisNoms = {"Jan", "Fév", "Mar", "Avr", "Mai", "Juin", "Juil", "Août", "Sep", "Oct", "Nov", "Déc"};

        StringBuilder sb = new StringBuilder("## 📈 Ventes " + year + "\n\n");
        sb.append("| Mois | Entrées | Sorties | Marge |\n");
        sb.append("|------|--------:|--------:|------:|\n");
        for (Map<String, Object> v : ventes) {
            int moisIdx = ((Number) v.get("mois")).intValue() - 1;
            sb.append("| ").append(moisNoms[moisIdx])
              .append(" | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(v.get("entrees")))).append(" F")
              .append(" | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(v.get("sorties")))).append(" F")
              .append(" | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(v.get("marge")))).append(" F |\n");
        }
        return ToolResult.success(sb.toString(), "dashboard");
    }

    private ToolResult createProduct(Map<String, Object> args) {
        String nom = getStringArg(args, "nom", "").trim();
        if (nom.isEmpty()) return ToolResult.error("Le nom du produit est obligatoire.");
        String sku = getStringArg(args, "sku", "").trim();
        if (sku.isEmpty()) {
            String clean = nom.replaceAll("[^a-zA-Z0-9]", "").toUpperCase();
            if (clean.length() > 6) clean = clean.substring(0, 6);
            if (clean.isEmpty()) clean = "ART";
            sku = clean + "-" + (100 + new Random().nextInt(900));
        }

        ProduitRequest request = ProduitRequest.builder()
            .sku(sku)
            .nom(nom)
            .prixAchat(getBigDecimalArg(args, "prix_achat", BigDecimal.ZERO))
            .prixVente(getBigDecimalArg(args, "prix_vente", BigDecimal.valueOf(1000)))
            .description(getStringArg(args, "description", null))
            .seuilAlerte(getIntArg(args, "seuil_alerte", 10))
            .build();

        Produit p = produitService.create(request);
        return ToolResult.success("✅ Produit **" + p.getNom() + "** créé dans votre catalogue !\n" +
            "- **SKU** : " + p.getSku() + "\n" +
            "- **Prix de vente** : " + QuantisAssistantFeaturesService.fmtFcfa(p.getPrixVente()) + " FCFA", "produits");
    }

    private ToolResult stockEntry(Map<String, Object> args, String userEmail) {
        Long depotId = getLongArg(args, "depot_id", null);
        if (depotId == null) depotId = getDefaultDepotId(userEmail);

        MouvementRequest request = new MouvementRequest();
        request.setProduitId(getLongArg(args, "product_id", null));
        request.setQuantite(getBigDecimalArg(args, "quantity", null));
        request.setDepotDestId(depotId);
        request.setType(TypeMouvement.ENTREE);
        request.setMotif(MotifMouvement.ACHAT);
        request.setCommentaire(getStringArg(args, "comment", "Entrée via Quantis AI"));

        MouvementStock m = stockService.enregistrerMouvement(request, userEmail);
        Produit p = m.getProduit();
        return ToolResult.success("✅ **Entrée de stock enregistrée !** 📦\n\n" +
            "- **Produit** : " + p.getNom() + "\n" +
            "- **Quantité ajoutée** : **+" + m.getQuantite() + "**\n" +
            "- **Dépôt** : " + (m.getDepotDest() != null ? m.getDepotDest().getNom() : "Principal"), "stock");
    }

    private ToolResult stockExit(Map<String, Object> args, String userEmail) {
        Long depotId = getLongArg(args, "depot_id", null);
        if (depotId == null) depotId = getDefaultDepotId(userEmail);

        MouvementRequest request = new MouvementRequest();
        request.setProduitId(getLongArg(args, "product_id", null));
        request.setQuantite(getBigDecimalArg(args, "quantity", null));
        request.setDepotSourceId(depotId);
        request.setType(TypeMouvement.SORTIE);
        request.setMotif(MotifMouvement.VENTE);
        request.setCommentaire(getStringArg(args, "comment", "Sortie via Quantis AI"));
        request.setForcerSortie(true);

        MouvementStock m = stockService.enregistrerMouvement(request, userEmail);
        Produit p = m.getProduit();
        return ToolResult.success("✅ **Sortie de stock enregistrée !** 📉\n\n" +
            "- **Produit** : " + p.getNom() + "\n" +
            "- **Quantité retirée** : **-" + m.getQuantite() + "**\n" +
            "- **Dépôt** : " + (m.getDepotSource() != null ? m.getDepotSource().getNom() : "Principal"), "stock");
    }

    private ToolResult stockAdjustment(Map<String, Object> args, String userEmail) {
        Long depotId = getLongArg(args, "depot_id", null);
        if (depotId == null) depotId = getDefaultDepotId(userEmail);

        MouvementRequest request = new MouvementRequest();
        request.setProduitId(getLongArg(args, "product_id", null));
        request.setQuantite(getBigDecimalArg(args, "new_quantity", null));
        request.setDepotDestId(depotId);
        request.setDepotSourceId(depotId);
        request.setType(TypeMouvement.AJUSTEMENT);
        request.setMotif(MotifMouvement.INVENTAIRE);
        request.setCommentaire(getStringArg(args, "comment", "Ajustement via Quantis AI"));

        MouvementStock m = stockService.enregistrerMouvement(request, userEmail);
        Produit p = m.getProduit();
        return ToolResult.success("✅ **Stock ajusté avec succès !** ⚖️\n\n" +
            "- **Produit** : " + p.getNom() + "\n" +
            "- **Nouveau stock** : **" + m.getQuantite() + "** unité(s)\n" +
            "- **Dépôt** : " + (m.getDepotDest() != null ? m.getDepotDest().getNom() : "Principal"), "stock");
    }

    public BigDecimal computeTotalTtc(Produit produit, BigDecimal qty, BigDecimal customUnitPrice, String userEmail) {
        BigDecimal unitPrice = (customUnitPrice != null && customUnitPrice.compareTo(BigDecimal.ZERO) > 0)
                ? customUnitPrice
                : (produit.getPrixVente() != null && produit.getPrixVente().compareTo(BigDecimal.ZERO) > 0
                    ? produit.getPrixVente()
                    : BigDecimal.valueOf(1000));
        boolean tvaActive = true;
        try {
            Long entId = resolveEntrepriseId(userEmail);
            Entreprise ent = entId != null ? entrepriseRepository.findById(entId).orElse(null) : null;
            if (ent != null) {
                tvaActive = ent.isTvaActiveEffective();
            } else if (produit.getEntreprise() != null && org.hibernate.Hibernate.isInitialized(produit.getEntreprise())) {
                tvaActive = produit.getEntreprise().isTvaActiveEffective();
            }
        } catch (Exception e) {
            log.debug("Fallback TVA active (entreprise non chargée): {}", e.getMessage());
        }
        BigDecimal rate = (!tvaActive || produit.getTauxTva() == null) ? BigDecimal.ZERO : produit.getTauxTva();
        BigDecimal ht = unitPrice.multiply(qty).setScale(2, java.math.RoundingMode.HALF_UP);
        BigDecimal tva = ht.multiply(rate).divide(new BigDecimal("100"), 2, java.math.RoundingMode.HALF_UP);
        return ht.add(tva);
    }

    /**
     * Cherche si le nom d'un client existant de l'entreprise apparaît tel quel dans la phrase dictée.
     */
    public String findMatchingClientInText(String text, String userEmail) {
        if (text == null || text.isBlank()) return "";
        String normText = " " + stripAccents(text).replaceAll("[^a-z0-9\\s]", " ").replaceAll("\\s+", " ").trim() + " ";
        List<Client> clients = listSampleClients(userEmail, false, 100);
        String bestName = "";
        int bestLen = 0;
        for (Client c : clients) {
            if (c.getNom() == null || c.getNom().isBlank()) continue;
            String normClient = stripAccents(c.getNom()).replaceAll("[^a-z0-9\\s]", " ").replaceAll("\\s+", " ").trim();
            if (normClient.length() < 3) continue;
            if (normText.contains(" " + normClient + " ") && normClient.length() > bestLen) {
                bestLen = normClient.length();
                bestName = c.getNom();
                continue;
            }
            // Match sur les 2 premiers mots significatifs (ex: "Soma BTP" dans "Soma BTP & Construction SARL")
            String[] tokens = normClient.split("\\s+");
            if (tokens.length >= 2) {
                String twoWords = tokens[0] + " " + tokens[1];
                if (twoWords.length() >= 4 && normText.contains(" " + twoWords + " ") && twoWords.length() > bestLen) {
                    bestLen = twoWords.length();
                    bestName = c.getNom();
                }
            }
        }
        return bestName;
    }

    public List<Produit> listSampleProducts(String userEmail, int limit) {
        Long entId = resolveEntrepriseId(userEmail);
        List<Produit> all = (entId != null)
                ? produitRepository.findByEntrepriseIdAndActifTrue(entId)
                : produitRepository.findByActifTrue();
        if (all == null) return List.of();
        return all.stream().limit(limit).toList();
    }

    public List<Client> listSampleClients(String userEmail, boolean debtorsOnly, int limit) {
        Long entId = resolveEntrepriseId(userEmail);
        List<Client> list;
        if (debtorsOnly) {
            list = (!securityUtils.isSuperAdmin() && entId != null)
                    ? clientRepository.findDebiteursByEntreprise(entId)
                    : clientRepository.findDebiteurs();
        } else {
            Page<Client> page = (entId != null)
                    ? clientRepository.findByEntrepriseIdAndActifTrue(entId, PageRequest.of(0, limit))
                    : clientRepository.findByActifTrue(PageRequest.of(0, limit));
            list = page != null ? page.getContent() : List.of();
        }
        if (list == null) return List.of();
        return list.stream()
                .filter(c -> c.getNom() != null && !c.getNom().toLowerCase().contains("client divers"))
                .limit(limit)
                .toList();
    }

    public Produit findTenantProduct(String name, Long entId) {
        if (name == null || name.isBlank()) return null;
        String trimmed = name.trim();
        Page<Produit> found = (entId != null)
                ? produitRepository.searchByEntreprise(entId, trimmed, PageRequest.of(0, 5))
                : produitRepository.search(trimmed, PageRequest.of(0, 5));
        if (found != null && !found.isEmpty()) return found.getContent().get(0);

        // Recherche tolérante sans accents par mots-clés (ex: "huile vegetal" -> "Huile Végétale Dinor")
        String normQuery = stripAccents(trimmed).replaceAll("[^a-z0-9\\s]", " ").trim();
        String[] words = normQuery.split("\\s+");
        List<Produit> all = (entId != null)
                ? produitRepository.findByEntrepriseIdAndActifTrue(entId)
                : produitRepository.findByActifTrue();
        Produit best = null;
        int bestScore = 0;
        for (Produit p : all) {
            if (p.getNom() == null) continue;
            String pNorm = stripAccents(p.getNom());
            if (!normQuery.isEmpty() && pNorm.contains(normQuery)) {
                return p;
            }
            int score = 0;
            for (String w : words) {
                if (w.length() >= 3 && !Set.of(
                        "sacs", "sac", "cartons", "carton", "bidons", "bidon", "unites", "unite",
                        "boites", "boite", "pieces", "piece", "bouteilles", "bouteille", "litres", "litre",
                        "pour", "avec", "des", "les", "une", "vente", "vendre", "vendu", "pris", "faire", "veux"
                ).contains(w)) {
                    if (pNorm.contains(w)) score += (w.length() >= 5 ? 2 : 1);
                }
            }
            if (score > bestScore) {
                bestScore = score;
                best = p;
            }
        }
        return best;
    }

    private String stripAccents(String s) {
        if (s == null) return "";
        return java.text.Normalizer.normalize(s, java.text.Normalizer.Form.NFD)
                .replaceAll("\\p{M}", "")
                .toLowerCase();
    }

    public Produit findOrCreateProduct(String name, BigDecimal prixAchat, BigDecimal prixVente, String userEmail) {
        Long entId = resolveEntrepriseId(userEmail);
        Produit existing = findTenantProduct(name, entId);
        if (existing != null) return existing;

        String clean = name.replaceAll("[^a-zA-Z0-9]", "").toUpperCase();
        if (clean.length() > 6) clean = clean.substring(0, 6);
        if (clean.isEmpty()) clean = "ART";
        String sku = clean + "-" + (100 + new Random().nextInt(900));

        ProduitRequest req = ProduitRequest.builder()
            .nom(name)
            .sku(sku)
            .prixAchat(prixAchat != null ? prixAchat : BigDecimal.valueOf(500))
            .prixVente(prixVente != null ? prixVente : BigDecimal.valueOf(1000))
            .seuilAlerte(10)
            .build();
        return produitService.create(req);
    }

    public Long getDefaultDepotId(String userEmail) {
        Utilisateur user = userEmail != null ? utilisateurRepository.findByEmail(userEmail).orElse(null) : null;
        if (user != null && user.getDepot() != null) {
            return user.getDepot().getId();
        }
        Long entId = resolveEntrepriseId(userEmail);
        List<Depot> depots = entId != null
                ? depotRepository.findByEntrepriseIdAndEstActifTrue(entId)
                : depotRepository.findByEstActifTrue();
        return depots.stream().map(Depot::getId).findFirst().orElse(null);
    }

    public Long resolveEntrepriseId(String userEmail) {
        Long current = securityUtils.getCurrentEntrepriseId();
        if (current != null) return current;
        if (userEmail != null) {
            return utilisateurRepository.findByEmail(userEmail)
                    .map(u -> u.getEntreprise() != null ? u.getEntreprise().getId() : null)
                    .orElse(null);
        }
        return null;
    }

    // ═════════════════════════════════════════════════════════════════════════
    // UTILITAIRES
    // ═════════════════════════════════════════════════════════════════════════

    private MoyenPaiement parseMoyenPaiement(String raw) {
        if (raw == null) return MoyenPaiement.ESPECES;
        String s = raw.toUpperCase();
        if (s.contains("ORANGE") || s.equals("OM")) return MoyenPaiement.ORANGE_MONEY;
        if (s.contains("WAVE")) return MoyenPaiement.WAVE;
        if (s.contains("MOOV")) return MoyenPaiement.MOOV_MONEY;
        if (s.contains("CARTE") || s.contains("CB")) return MoyenPaiement.CARTE_BANCAIRE;
        if (s.contains("CREDIT") || s.contains("CRÉDIT")) return MoyenPaiement.CREDIT;
        if (s.contains("VIREMENT")) return MoyenPaiement.VIREMENT;
        if (s.contains("CHEQUE") || s.contains("CHÈQUE")) return MoyenPaiement.CHEQUE;
        return MoyenPaiement.ESPECES;
    }

    private BigDecimal toBd(Object val) {
        if (val instanceof BigDecimal b) return b;
        if (val instanceof Number n) return BigDecimal.valueOf(n.doubleValue());
        return BigDecimal.ZERO;
    }

    private String formatKpis(Map<String, Object> kpis) {
        StringBuilder sb = new StringBuilder("## 📊 Tableau de bord du mois\n\n");
        sb.append("| Indicateur | Valeur |\n");
        sb.append("|------------|-------:|\n");
        sb.append("| Produits | ").append(kpis.getOrDefault("totalProduits", 0)).append(" |\n");
        sb.append("| Clients | ").append(kpis.getOrDefault("totalClients", 0)).append(" |\n");
        sb.append("| Fournisseurs | ").append(kpis.getOrDefault("totalFournisseurs", 0)).append(" |\n");
        sb.append("| ⚠️ Alertes stock | ").append(kpis.getOrDefault("alertesStock", 0)).append(" |\n");
        sb.append("| 🚨 Ruptures | ").append(kpis.getOrDefault("rupturesStock", 0)).append(" |\n");
        sb.append("| 💰 CA du mois | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(kpis.get("caMois")))).append(" FCFA |\n");
        sb.append("| 📉 Dépenses du mois | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(kpis.get("depensesMois")))).append(" FCFA |\n");
        sb.append("| 📈 Marge du mois | ").append(QuantisAssistantFeaturesService.fmtFcfa(toBd(kpis.get("margeMois")))).append(" FCFA |\n");
        return sb.toString();
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> parseArgs(String argsJson) {
        if (argsJson == null || argsJson.isBlank()) return Map.of();
        try {
            return objectMapper.readValue(argsJson, new TypeReference<Map<String, Object>>() {});
        } catch (Exception e) {
            return Map.of();
        }
    }

    private String getStringArg(Map<String, Object> args, String key, String defaultValue) {
        Object val = args.get(key);
        return val != null ? val.toString() : defaultValue;
    }

    private Long getLongArg(Map<String, Object> args, String key, Long defaultValue) {
        Object val = args.get(key);
        if (val instanceof Number n) return n.longValue();
        if (val instanceof String s) { try { return Long.parseLong(s); } catch (Exception e) { return defaultValue; } }
        return defaultValue;
    }

    private int getIntArg(Map<String, Object> args, String key, int defaultValue) {
        Object val = args.get(key);
        if (val instanceof Number n) return n.intValue();
        if (val instanceof String s) { try { return Integer.parseInt(s); } catch (Exception e) { return defaultValue; } }
        return defaultValue;
    }

    private BigDecimal getBigDecimalArg(Map<String, Object> args, String key, BigDecimal defaultValue) {
        Object val = args.get(key);
        if (val instanceof Number n) return BigDecimal.valueOf(n.doubleValue());
        if (val instanceof String s) { try { return new BigDecimal(s.replaceAll("\\s+", "")); } catch (Exception e) { return defaultValue; } }
        return defaultValue;
    }

    private Map<String, Object> toolDef(String name, String description, Map<String, Map<String, String>> properties, List<String> required) {
        Map<String, Object> params = new LinkedHashMap<>();
        params.put("type", "object");
        params.put("properties", properties);
        if (required != null && !required.isEmpty()) {
            params.put("required", required);
        }
        return Map.of(
            "name", name,
            "description", description,
            "parameters", params
        );
    }

    private Map<String, String> propDef(String type, String description) {
        return Map.of("type", type, "description", description);
    }

    public record ToolResult(boolean success, String content, String navigateModule, Map<String, Object> metadata) {
        public static ToolResult success(String content) {
            return new ToolResult(true, content, null, Map.of());
        }
        public static ToolResult success(String content, String navigateModule) {
            return new ToolResult(true, content, navigateModule, Map.of());
        }
        public static ToolResult success(String content, String navigateModule, Map<String, Object> metadata) {
            return new ToolResult(true, content, navigateModule, metadata != null ? metadata : Map.of());
        }
        public static ToolResult error(String content) {
            return new ToolResult(false, content, null, Map.of());
        }
    }
}
