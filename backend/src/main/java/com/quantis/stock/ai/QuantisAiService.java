package com.quantis.stock.ai;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.quantis.stock.ai.dto.ChatRequest;
import com.quantis.stock.ai.dto.ChatResponse;
import com.quantis.stock.ai.dto.VoiceAudioRequest;
import com.quantis.stock.model.Client;
import com.quantis.stock.model.Produit;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.time.Instant;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Service principal V2 de Quantis AI (Secrétaire Vocal Proactif & Copilote métier).
 *
 * Fonctionne en mode hybride :
 * - Mode Cloud LLM (Gemini 2.5 Flash / OpenAI / Ollama) avec Function Calling complet sur 18 outils réels
 * - Mode Expert Local conversationnel multi-tours (100 % fonctionnel même sans clé API) :
 *   collecte proactivement les informations manquantes par questions naturelles (produit, quantité,
 *   mode de paiement, client, avance, motif de dépense...) avant d'exécuter dans les vrais registres.
 */
@Slf4j
@Service
@RequiredArgsConstructor
public class QuantisAiService {

    private final QuantisAiConfig config;
    private final QuantisPromptBuilder promptBuilder;
    private final QuantisToolExecutor toolExecutor;
    private final ObjectMapper objectMapper;

    private final Map<String, List<Map<String, String>>> conversationHistory = new ConcurrentHashMap<>();
    private final Map<String, PendingAction> pendingActions = new ConcurrentHashMap<>();
    private final Map<String, Map<String, String>> ttsCache = Collections.synchronizedMap(
            new LinkedHashMap<>(64, 0.75f, true) {
                @Override
                protected boolean removeEldestEntry(Map.Entry<String, Map<String, String>> eldest) {
                    return size() > 50;
                }
            }
    );

    private final HttpClient httpClient = HttpClient.newBuilder()
            .connectTimeout(Duration.ofSeconds(12))
            .build();

    private enum PendingType {
        CREATE_SALE,
        COLLECT_CREDIT,
        RECORD_EXPENSE,
        STOCK_ENTRY,
        STOCK_EXIT,
        STOCK_ADJUSTMENT,
        CREATE_PRODUCT
    }

    private static class PendingAction {
        final PendingType type;
        String expectingSlot;
        Long productId;
        String productName;
        BigDecimal unitPrice;
        BigDecimal quantity;
        String paymentMethod;
        BigDecimal amountPaid;
        boolean advanceExplicitlySet;
        String clientName;
        String clientPhone;
        BigDecimal amount;
        String label;
        String category;
        BigDecimal salePrice;

        PendingAction(PendingType type) {
            this.type = type;
        }

        String shortSummary() {
            return switch (type) {
                case CREATE_SALE -> {
                    String p = productName != null ? productName : "Produit ?";
                    String q = quantity != null ? quantity.stripTrailingZeros().toPlainString() + " x " : "";
                    String pay = paymentMethod != null ? prettyPay(paymentMethod) : "Paiement ?";
                    String cl = (clientName != null && !clientName.isBlank()) ? " • " + clientName : "";
                    yield "Vente : " + q + p + " • " + pay + cl;
                }
                case COLLECT_CREDIT -> {
                    String cl = clientName != null ? clientName : "Client ?";
                    String mt = amount != null ? QuantisAssistantFeaturesService.fmtFcfa(amount) + " F" : "Montant ?";
                    yield "Encaissement crédit : " + cl + " • " + mt;
                }
                case RECORD_EXPENSE -> {
                    String mt = amount != null ? QuantisAssistantFeaturesService.fmtFcfa(amount) + " F" : "Montant ?";
                    String lb = (label != null && !label.isBlank()) ? label : "Motif ?";
                    yield "Dépense : " + mt + " • " + lb;
                }
                case STOCK_ENTRY -> "Entrée stock : " + (productName != null ? productName : "Produit ?")
                        + " • " + (quantity != null ? "+" + quantity.stripTrailingZeros().toPlainString() : "Qté ?");
                case STOCK_EXIT -> "Sortie stock : " + (productName != null ? productName : "Produit ?")
                        + " • " + (quantity != null ? "-" + quantity.stripTrailingZeros().toPlainString() : "Qté ?");
                case STOCK_ADJUSTMENT -> "Inventaire : " + (productName != null ? productName : "Produit ?")
                        + " • " + (quantity != null ? quantity.stripTrailingZeros().toPlainString() : "Qté ?");
                case CREATE_PRODUCT -> "Nouvel article : " + (productName != null ? productName : "Nom ?")
                        + " • " + (salePrice != null ? QuantisAssistantFeaturesService.fmtFcfa(salePrice) + " F" : "Prix ?");
            };
        }

        private static String prettyPay(String code) {
            return switch (code) {
                case "ORANGE_MONEY" -> "Orange Money";
                case "WAVE" -> "Wave";
                case "MOOV_MONEY" -> "Moov Money";
                case "CARTE_BANCAIRE" -> "Carte";
                case "CREDIT" -> "À crédit";
                default -> "Espèces";
            };
        }
    }

    public ChatResponse chat(ChatRequest request, String userEmail) {
        if (!config.isEnabled()) {
            return ChatResponse.builder()
                    .message("L'assistant Quantis est désactivé dans la configuration.")
                    .type(ChatResponse.ResponseType.ERROR)
                    .build();
        }

        String conversationId = request.getConversationId();
        if (conversationId == null || conversationId.isBlank()) {
            conversationId = UUID.randomUUID().toString();
        }

        List<ChatResponse.ExecutedAction> executedActions = new ArrayList<>();
        Map<String, Object> responseData = new LinkedHashMap<>();

        log.info("Quantis AI reçu [conv={}][user={}]: '{}'", conversationId, userEmail, request.getMessage());

        try {
            List<Map<String, String>> history = conversationHistory.computeIfAbsent(
                    conversationId, k -> new ArrayList<>());
            history.add(Map.of("role", "user", "content", request.getMessage()));

            if (history.size() > config.getMaxHistoryMessages()) {
                history = new ArrayList<>(history.subList(
                        history.size() - config.getMaxHistoryMessages(), history.size()));
                conversationHistory.put(conversationId, history);
            }

            String response;
            String userNorm = normalize(request.getMessage());
            boolean userClosing = isEndOfConversationPhrase(userNorm);

            if (userClosing && pendingActions.get(conversationId) == null) {
                responseData.put("endConversation", true);
                responseData.put("awaitingReply", false);
                response = "Avec plaisir ! Je coupe le micro. Cliquez sur Parler à Quantis dès que vous avez besoin de moi.";
            } else if (isCloudWithoutKey()) {
                response = handleSmartLocalEngine(conversationId, request.getMessage(), userEmail, executedActions, responseData);
            } else {
                try {
                    response = callLlmWithTools(history, userEmail, executedActions, responseData);
                } catch (Exception llmEx) {
                    log.warn("Appel LLM échoué ({}), bascule transparente sur moteur local V2", llmEx.getMessage());
                    response = handleSmartLocalEngine(conversationId, request.getMessage(), userEmail, executedActions, responseData);
                }
            }

            history.add(Map.of("role", "assistant", "content", response));

            // Déclencher la redirection visuelle en direct vers l'onglet concerné dès qu'un outil métier cible a réussi
            // (même si Gemini conclut poliment par « Avez-vous besoin d'autre chose ? » !)
            ChatResponse.ExecutedAction lastTargetAction = null;
            for (int idx = executedActions.size() - 1; idx >= 0; idx--) {
                ChatResponse.ExecutedAction act = executedActions.get(idx);
                if (act.isSuccess() && act.getResult() != null && !act.getResult().isBlank()
                        && !"search_products".equals(act.getDescription())) {
                    lastTargetAction = act;
                    break;
                }
            }
            if (lastTargetAction != null) {
                responseData.put("navigateModule", lastTargetAction.getResult());
                responseData.put("autoNavigate", true);
                responseData.put("proofTitle", lastTargetAction.getName());
                responseData.put("awaitingReply", false);
            } else {
                boolean awaiting = Boolean.TRUE.equals(responseData.get("awaitingReply"));
                Object navMod = responseData.get("navigateModule");
                if (!awaiting && navMod != null && !navMod.toString().isBlank() && !executedActions.isEmpty()) {
                    ChatResponse.ExecutedAction lastOk = null;
                    for (int idx = executedActions.size() - 1; idx >= 0; idx--) {
                        if (executedActions.get(idx).isSuccess()) {
                            lastOk = executedActions.get(idx);
                            break;
                        }
                    }
                    if (lastOk != null) {
                        responseData.put("autoNavigate", true);
                        responseData.put("proofTitle", lastOk.getName());
                    }
                }
            }

            @SuppressWarnings("unchecked")
            List<String> dynamicReplies = (List<String>) responseData.remove("_quickReplies");
            List<String> suggestions = (dynamicReplies != null && !dynamicReplies.isEmpty())
                    ? dynamicReplies
                    : generateSuggestions(request.getMessage(), responseData);

            return ChatResponse.builder()
                    .message(response)
                    .conversationId(conversationId)
                    .timestamp(Instant.now())
                    .type(executedActions.isEmpty() ? ChatResponse.ResponseType.TEXT : ChatResponse.ResponseType.ACTION_RESULT)
                    .actions(executedActions.isEmpty() ? null : executedActions)
                    .data(responseData.isEmpty() ? null : responseData)
                    .suggestions(suggestions)
                    .build();

        } catch (Exception e) {
            log.error("Erreur Quantis AI: {}", e.getMessage(), e);
            return ChatResponse.builder()
                    .message("Désolé, une erreur est survenue : " + e.getMessage())
                    .conversationId(conversationId)
                    .type(ChatResponse.ResponseType.ERROR)
                    .build();
        }
    }

    private boolean isCloudWithoutKey() {
        return ("gemini".equalsIgnoreCase(config.getProvider()) || "openai".equalsIgnoreCase(config.getProvider()))
                && cleanApiKey().isBlank();
    }

    private String cleanApiKey() {
        if (config.getApiKey() == null) return "";
        String k = config.getApiKey().trim();
        if ((k.startsWith("\"") && k.endsWith("\"")) || (k.startsWith("'") && k.endsWith("'"))) {
            k = k.substring(1, k.length() - 1).trim();
        }
        return k;
    }

    private String resolveGeminiModel() {
        String configured = config.getModel() != null ? config.getModel().trim() : "";
        if (configured.toLowerCase().startsWith("gemini-")) {
            return configured;
        }
        return "gemini-3.5-flash-lite";
    }

    // ═════════════════════════════════════════════════════════════════════════
    // MOTEUR EXPERT LOCAL CONVERSATIONNEL V2 (MULTI-TOURS PROACTIF)
    // ═════════════════════════════════════════════════════════════════════════

    private String handleSmartLocalEngine(
            String conversationId,
            String userMessage,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {

        String raw = userMessage == null ? "" : userMessage.trim();
        String norm = normalize(raw);

        // 0. GESTION D'UNE OPÉRATION GUIDÉE EN COURS (SLOT-FILLING MULTI-TOURS)
        PendingAction existing = pendingActions.get(conversationId);
        if (existing != null) {
            if (isCancellation(norm)) {
                pendingActions.remove(conversationId);
                return "D'accord, j'ai annulé l'opération en cours. Que puis-je faire d'autre pour vous ?";
            }
            if (isUnrelatedReadQuery(norm)) {
                pendingActions.remove(conversationId);
            } else {
                absorbReplyIntoPending(existing, raw, norm, userEmail);
                return advancePendingAction(conversationId, existing, userEmail, actions, data);
            }
        }

        // 1. CONSULTATIONS DIRECTES PRIORITAIRES
        if ((norm.contains("qui me doit") || norm.contains("debiteur") || norm.contains("creance")
                || (norm.contains("credit") && (norm.contains("liste") || norm.contains("voir") || norm.contains("oublie") || norm.contains("client") || norm.contains("combien"))))
                && !looksLikeSale(norm) && !looksLikeCreditCollection(norm)) {
            return runLocalTool("get_client_debts", "{}", "Créances clients", userEmail, actions, data);
        }

        if (norm.contains("je dois combien") || norm.contains("dois a qui") || norm.contains("dois a quel")
                || norm.contains("dette fournisseur") || norm.contains("dettes fournisseur")
                || (norm.contains("fournisseur") && (norm.contains("dois") || norm.contains("dette") || norm.contains("combien") || norm.contains("payer")))) {
            return runLocalTool("get_supplier_debts", "{}", "Dettes fournisseurs", userEmail, actions, data);
        }

        if (norm.contains("bilan du jour") || norm.contains("bilan du soir") || norm.contains("resume du jour")
                || norm.contains("gagne aujourd") || norm.contains("benefice") || norm.contains("vendu aujourd")
                || (norm.contains("aujourd") && (norm.contains("vente") || norm.contains("caisse") || norm.contains("chiffre")))) {
            return runLocalTool("get_daily_summary", "{}", "Bilan du jour", userEmail, actions, data);
        }

        // 1bis. NAVIGATION DIRECTE ("ouvre l'onglet factures", "montre les crédits", "va sur la caisse")
        if (norm.contains("ouvre") || norm.contains("ouvrir") || norm.contains("onglet") || norm.contains("affiche") || norm.contains("montre") || norm.contains("va dans") || norm.contains("va sur")) {
            String target = null;
            if (norm.contains("facture") || norm.contains("document")) target = "factures";
            else if (norm.contains("credit") || norm.contains("debiteur") || norm.contains("creance")) target = "credits";
            else if (norm.contains("fournisseur")) target = "fournisseurs";
            else if (norm.contains("caisse") || norm.contains("compta")) target = "caisse";
            else if (norm.contains("stock")) target = "stock";
            else if (norm.contains("produit") || norm.contains("article") || norm.contains("catalogue")) target = "produits";
            else if (norm.contains("client")) target = "clients";
            else if (norm.contains("tableau de bord") || norm.contains("accueil")) target = "dashboard";
            if (target != null && !looksLikeSale(norm) && !looksLikeExpense(norm)) {
                return runLocalTool("open_module", toJson(Map.of("module", target)), "Navigation directe", userEmail, actions, data);
            }
        }

        // 2. DÉPENSE DE CAISSE (GUIDÉE OU DIRECTE)
        if (looksLikeExpense(norm)) {
            PendingAction pa = new PendingAction(PendingType.RECORD_EXPENSE);
            extractExpenseSlots(pa, raw, norm, true);
            pendingActions.put(conversationId, pa);
            return advancePendingAction(conversationId, pa, userEmail, actions, data);
        }

        // 3. ENCAISSEMENT / RÈGLEMENT DE CRÉDIT CLIENT (GUIDÉ OU DIRECT)
        if (looksLikeCreditCollection(norm)) {
            PendingAction pa = new PendingAction(PendingType.COLLECT_CREDIT);
            extractCreditCollectionSlots(pa, raw, norm, userEmail);
            pendingActions.put(conversationId, pa);
            return advancePendingAction(conversationId, pa, userEmail, actions, data);
        }

        // 4. VENTE COMPTANT / MOBILE MONEY / À CRÉDIT (GUIDÉE OU DIRECTE)
        if (looksLikeSale(norm)) {
            PendingAction pa = new PendingAction(PendingType.CREATE_SALE);
            extractSaleSlotsFromInitialMessage(pa, raw, norm, userEmail);
            pendingActions.put(conversationId, pa);
            return advancePendingAction(conversationId, pa, userEmail, actions, data);
        }

        // 5. ENTRÉE DE STOCK / RÉAPPROVISIONNEMENT (GUIDÉE OU DIRECTE)
        if (norm.contains("reapprovisionnement") || norm.contains("entree") || norm.contains("approvisionnement")
                || norm.contains("reception") || (norm.contains("ajoute") && norm.contains("stock"))) {
            PendingAction pa = new PendingAction(PendingType.STOCK_ENTRY);
            extractStockSlots(pa, raw, norm, userEmail, true);
            pendingActions.put(conversationId, pa);
            return advancePendingAction(conversationId, pa, userEmail, actions, data);
        }

        // 6. SORTIE DE STOCK SIMPLE (GUIDÉE OU DIRECTE)
        if (norm.contains("sortie") || norm.contains("retire") || norm.contains("retrait")) {
            PendingAction pa = new PendingAction(PendingType.STOCK_EXIT);
            extractStockSlots(pa, raw, norm, userEmail, true);
            pendingActions.put(conversationId, pa);
            return advancePendingAction(conversationId, pa, userEmail, actions, data);
        }

        // 7. AJUSTEMENT / INVENTAIRE (GUIDÉ OU DIRECT)
        if (norm.contains("ajust") || norm.contains("inventaire") || norm.contains("regularise")) {
            PendingAction pa = new PendingAction(PendingType.STOCK_ADJUSTMENT);
            extractStockSlots(pa, raw, norm, userEmail, true);
            pendingActions.put(conversationId, pa);
            return advancePendingAction(conversationId, pa, userEmail, actions, data);
        }

        // 8. CRÉATION DE PRODUIT (GUIDÉE OU DIRECTE)
        if ((norm.contains("creer") || norm.contains("nouveau produit") || norm.contains("ajoute produit")) && !norm.contains("stock")) {
            PendingAction pa = new PendingAction(PendingType.CREATE_PRODUCT);
            String candidate = extractProductNameForCatalog(raw);
            if (!candidate.isBlank()) pa.productName = candidate;
            BigDecimal price = extractPriceAfterKeyword(raw);
            if (price != null && price.compareTo(BigDecimal.ZERO) > 0) pa.salePrice = price;
            pendingActions.put(conversationId, pa);
            return advancePendingAction(conversationId, pa, userEmail, actions, data);
        }

        // 9. AUTRES CONSULTATIONS DIRECTES
        if (norm.contains("bonjour") || norm.contains("salut") || norm.contains("bonsoir") || norm.contains("hello")) {
            return "Bonjour ! Je suis **Quantis**, votre secrétaire vocal de boutique.\n\n"
                 + "Dites-moi simplement ce que vous voulez faire — par exemple **« Fais une vente »**, **« Enregistre une dépense »**, **« Qui me doit combien ? »** ou **« Bilan du jour »** — et je vous guiderai pas à pas.";
        }
        if (norm.contains("rupture")) {
            return runLocalTool("get_stock_ruptures", "{}", "Ruptures de stock", userEmail, actions, data);
        }
        if (norm.contains("alerte") || norm.contains("stock bas") || norm.contains("seuil")) {
            return runLocalTool("get_stock_alerts", "{}", "Alertes stock bas", userEmail, actions, data);
        }
        if (norm.contains("patrimoine") || norm.contains("valeur")) {
            return runLocalTool("get_patrimoine", "{}", "Patrimoine net", userEmail, actions, data);
        }
        if (norm.contains("mois") || norm.contains("annee") || norm.contains("chiffre d'affaires")) {
            return runLocalTool("get_ventes_par_mois", "{}", "Ventes mensuelles", userEmail, actions, data);
        }
        if (norm.contains("stock") || norm.contains("il reste") || norm.contains("il me reste") || norm.contains("combien de") || norm.contains("disponible")) {
            Long entId = toolExecutor.resolveEntrepriseId(userEmail);
            String cleanedStockQuery = raw
                    .replaceAll("(?i)\\b(?:quel|quelle|est|le|la|les|l['’]|du|de|des|d['’]|mon|notre|stock|actuel|actuelle|disponible|combien|il|me|reste|en|pour|sur|y|a|t|au|depot|dépôt)\\b", " ")
                    .replaceAll("[?!.,;]+", " ")
                    .replaceAll("\\s+", " ")
                    .trim();
            if (cleanedStockQuery.length() >= 2) {
                Produit foundProd = toolExecutor.findTenantProduct(cleanedStockQuery, entId);
                if (foundProd != null) {
                    return runLocalTool("get_stock_by_product", toJson(Map.of("product_id", foundProd.getId())),
                            "Stock article", userEmail, actions, data);
                }
            }
        }
        if (norm.contains("stock") || norm.contains("comment va") || norm.contains("tableau de bord") || norm.contains("kpi")) {
            return runLocalTool("get_daily_summary", "{}", "Bilan du jour", userEmail, actions, data);
        }
        if (norm.contains("produit") || norm.contains("catalogue") || norm.contains("recherche") || norm.contains("article") || norm.contains("prix")) {
            String query = raw.toLowerCase().replaceAll("(?i)(recherche|trouve|cherche|prix|du|de|des|les|le|la|un|produit|produits|catalogue|article)", "").trim();
            if (query.length() >= 2) {
                return runLocalTool("search_products", toJson(Map.of("query", query)), "Recherche catalogue", userEmail, actions, data);
            }
        }

        // Fallback : Bilan du jour + exemples concrets
        String summary = runLocalTool("get_daily_summary", "{}", "Bilan du jour", userEmail, actions, data);
        return summary + "\n\n*Vous pouvez aussi me dire simplement :* **« Fais une vente »**, **« Enregistre une dépense »**, ou **« Qui me doit combien ? »**.";
    }

    // ─── MACHINE À ÉTATS PROACTIVE (POSE LES QUESTIONS POUR CHAQUE CHAMP MANQUANT) ───

    private String advancePendingAction(
            String conversationId,
            PendingAction pa,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {

        return switch (pa.type) {
            case CREATE_SALE -> advanceSale(conversationId, pa, userEmail, actions, data);
            case COLLECT_CREDIT -> advanceCreditCollection(conversationId, pa, userEmail, actions, data);
            case RECORD_EXPENSE -> advanceExpense(conversationId, pa, userEmail, actions, data);
            case STOCK_ENTRY, STOCK_EXIT, STOCK_ADJUSTMENT -> advanceStockMove(conversationId, pa, userEmail, actions, data);
            case CREATE_PRODUCT -> advanceCreateProduct(conversationId, pa, userEmail, actions, data);
        };
    }

    private String advanceSale(
            String conversationId,
            PendingAction pa,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {

        Long entId = toolExecutor.resolveEntrepriseId(userEmail);

        // 1. Résoudre le produit dans le vrai catalogue
        Produit matchedProduct = null;
        if (pa.productId != null) {
            matchedProduct = toolExecutor.findTenantProduct(pa.productName, entId);
        } else if (pa.productName != null && !pa.productName.isBlank()) {
            matchedProduct = toolExecutor.findTenantProduct(pa.productName, entId);
            if (matchedProduct != null) {
                pa.productId = matchedProduct.getId();
                pa.productName = matchedProduct.getNom();
                pa.unitPrice = matchedProduct.getPrixVente();
            } else {
                String tried = pa.productName;
                pa.productName = null;
                List<Produit> samples = toolExecutor.listSampleProducts(userEmail, 4);
                List<String> replies = new ArrayList<>();
                for (Produit s : samples) replies.add(s.getNom());
                replies.add("Annuler");
                markAwaiting(pa, "product", data, replies);
                if (!samples.isEmpty()) {
                    String names = String.join(", ", samples.stream().map(Produit::getNom).toList());
                    return "Je n'ai pas trouvé **« " + tried + " »** dans votre catalogue. "
                            + "Quel produit souhaitez-vous vendre ? *(Exemples disponibles : " + names + ")*";
                }
                return "Je n'ai pas trouvé **« " + tried + " »** dans votre catalogue. Quel est le nom exact du produit à vendre ?";
            }
        }

        if (pa.productId == null) {
            List<Produit> samples = toolExecutor.listSampleProducts(userEmail, 4);
            List<String> replies = new ArrayList<>();
            for (Produit s : samples) replies.add(s.getNom());
            replies.add("Annuler");
            markAwaiting(pa, "product", data, replies);
            return "Avec plaisir ! **Quel produit** souhaitez-vous vendre ? *(Vous pouvez aussi préciser la quantité tout de suite.)*";
        }

        // 2. Quantité manquante ?
        if (pa.quantity == null || pa.quantity.compareTo(BigDecimal.ZERO) <= 0) {
            BigDecimal unitTtc = matchedProduct != null
                    ? toolExecutor.computeTotalTtc(matchedProduct, BigDecimal.ONE, pa.unitPrice, userEmail)
                    : (pa.unitPrice != null ? pa.unitPrice : BigDecimal.ZERO);
            markAwaiting(pa, "quantity", data, List.of("1", "2", "5", "10", "Annuler"));
            String priceHint = unitTtc.compareTo(BigDecimal.ZERO) > 0
                    ? " (" + QuantisAssistantFeaturesService.fmtFcfa(unitTtc) + " FCFA/unité)"
                    : "";
            return "C'est noté : **" + pa.productName + "**" + priceHint + ". **Combien d'unités** voulez-vous vendre ?";
        }

        BigDecimal totalTtc = matchedProduct != null
                ? toolExecutor.computeTotalTtc(matchedProduct, pa.quantity, pa.unitPrice, userEmail)
                : (pa.unitPrice != null ? pa.unitPrice.multiply(pa.quantity) : BigDecimal.ZERO);
        String qtyStr = pa.quantity.stripTrailingZeros().toPlainString();
        String totalStr = QuantisAssistantFeaturesService.fmtFcfa(totalTtc);

        // 3. Mode de paiement manquant ?
        if (pa.paymentMethod == null || pa.paymentMethod.isBlank()) {
            markAwaiting(pa, "payment", data, List.of(
                    "Espèces (Comptoir)",
                    "Orange Money",
                    "Wave",
                    "À crédit",
                    "Annuler"
            ));
            return "Parfait : **" + qtyStr + " × " + pa.productName + "** pour un total de **" + totalStr + " FCFA**. "
                    + "Comment le client règle-t-il : **Espèces**, **Orange Money**, **Wave** ou **À crédit** ? "
                    + "*(Vous pouvez aussi donner son nom si besoin.)*";
        }

        boolean isCreditOrPartial = "CREDIT".equals(pa.paymentMethod)
                || (pa.amountPaid != null && totalTtc.compareTo(BigDecimal.ZERO) > 0 && pa.amountPaid.compareTo(totalTtc) < 0);

        // 4. Si vente à crédit / partielle : client obligatoire → le demander poliment !
        if (isCreditOrPartial && (pa.clientName == null || pa.clientName.isBlank())) {
            List<Client> clients = toolExecutor.listSampleClients(userEmail, false, 3);
            List<String> replies = new ArrayList<>();
            for (Client c : clients) replies.add(c.getNom());
            replies.add("Annuler");
            markAwaiting(pa, "client", data, replies);
            return "D'accord pour une vente **à crédit** de **" + totalStr + " FCFA**. "
                    + "**À quel client** (nom, et numéro si nouveau) dois-je enregistrer ce crédit ? "
                    + "*(Vous pouvez aussi préciser s'il verse une avance.)*";
        }

        // 5. Si vente à crédit et l'avance n'a pas encore été précisée → la demander !
        if ("CREDIT".equals(pa.paymentMethod) && !pa.advanceExplicitlySet) {
            List<String> replies = new ArrayList<>();
            replies.add("0 F (Crédit total)");
            if (totalTtc.compareTo(BigDecimal.valueOf(2000)) >= 0) {
                BigDecimal half = roundTo500(totalTtc.divide(BigDecimal.valueOf(2), 0, RoundingMode.HALF_UP));
                BigDecimal quarter = roundTo500(totalTtc.divide(BigDecimal.valueOf(4), 0, RoundingMode.HALF_UP));
                if (quarter.compareTo(BigDecimal.ZERO) > 0 && quarter.compareTo(totalTtc) < 0) {
                    replies.add(QuantisAssistantFeaturesService.fmtFcfa(quarter) + " F");
                }
                if (half.compareTo(quarter) > 0 && half.compareTo(totalTtc) < 0) {
                    replies.add(QuantisAssistantFeaturesService.fmtFcfa(half) + " F");
                }
            }
            replies.add("Annuler");
            markAwaiting(pa, "advance", data, replies);
            return "Noté pour **" + pa.clientName + "** (total : **" + totalStr + " FCFA**). "
                    + "**Quelle somme verse-t-il en avance** aujourd'hui ? *(Dites « 0 » ou « aucune » pour un crédit total.)*";
        }

        // 6. Tout est complet → exécuter la vraie vente dans Quantis-Stock !
        pendingActions.remove(conversationId);
        Map<String, Object> args = new LinkedHashMap<>();
        args.put("product_id", pa.productId);
        args.put("product_name", pa.productName);
        args.put("quantity", pa.quantity);
        args.put("payment_method", pa.paymentMethod);
        if (pa.amountPaid != null) {
            args.put("amount_paid", pa.amountPaid);
        } else if ("CREDIT".equals(pa.paymentMethod)) {
            args.put("amount_paid", BigDecimal.ZERO);
        }
        if (pa.clientName != null && !pa.clientName.isBlank()) {
            args.put("client_name", pa.clientName);
        }
        if (pa.clientPhone != null && !pa.clientPhone.isBlank()) {
            args.put("client_phone", pa.clientPhone);
        }
        return runLocalTool("create_sale", toJson(args), "Vente / Facturation", userEmail, actions, data);
    }

    private String advanceCreditCollection(
            String conversationId,
            PendingAction pa,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {

        if (pa.clientName == null || pa.clientName.isBlank()) {
            List<Client> debtors = toolExecutor.listSampleClients(userEmail, true, 4);
            List<String> replies = new ArrayList<>();
            for (Client c : debtors) replies.add(c.getNom());
            replies.add("Annuler");
            markAwaiting(pa, "client", data, replies);
            if (!debtors.isEmpty()) {
                String listStr = String.join(", ", debtors.stream()
                        .map(c -> c.getNom() + " (" + QuantisAssistantFeaturesService.fmtFcfa(c.getSoldeCredit()) + " F)")
                        .toList());
                return "Quel **client** vous règle son crédit aujourd'hui ? *(Débiteurs actuels : " + listStr + ")*";
            }
            return "Quel **client** vous règle un crédit aujourd'hui ?";
        }

        if (pa.amount == null || pa.amount.compareTo(BigDecimal.ZERO) <= 0) {
            markAwaiting(pa, "amount", data, List.of("5 000 F", "10 000 F", "25 000 F", "50 000 F", "Annuler"));
            return "Combien **" + pa.clientName + "** vous verse-t-il aujourd'hui (en FCFA) ?";
        }

        pendingActions.remove(conversationId);
        Map<String, Object> args = new LinkedHashMap<>();
        args.put("client_name", pa.clientName);
        args.put("amount", pa.amount);
        args.put("payment_method", pa.paymentMethod != null ? pa.paymentMethod : "ESPECES");
        return runLocalTool("collect_client_credit", toJson(args), "Encaissement crédit", userEmail, actions, data);
    }

    private String advanceExpense(
            String conversationId,
            PendingAction pa,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {

        if (pa.amount == null || pa.amount.compareTo(BigDecimal.ZERO) <= 0) {
            markAwaiting(pa, "amount", data, List.of("2 000 F", "5 000 F", "10 000 F", "25 000 F", "Annuler"));
            String labelPart = (pa.label != null && !pa.label.isBlank()) ? " pour **" + pa.label + "**" : "";
            return "D'accord ! De quel **montant en FCFA** est cette dépense" + labelPart + " ?";
        }

        if (pa.label == null || pa.label.isBlank()) {
            markAwaiting(pa, "label", data, List.of("Carburant", "Transport", "Fournitures", "Loyer", "Annuler"));
            return "Noté : **" + QuantisAssistantFeaturesService.fmtFcfa(pa.amount) + " FCFA**. Pour quel **motif** avez-vous effectué cette dépense ?";
        }

        pendingActions.remove(conversationId);
        Map<String, Object> args = Map.of(
                "amount", pa.amount,
                "label", pa.label,
                "category", pa.category != null ? pa.category : guessExpenseCategory(normalize(pa.label))
        );
        return runLocalTool("record_expense", toJson(args), "Sortie de caisse", userEmail, actions, data);
    }

    private String advanceStockMove(
            String conversationId,
            PendingAction pa,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {

        Long entId = toolExecutor.resolveEntrepriseId(userEmail);
        if (pa.productId == null && pa.productName != null && !pa.productName.isBlank()) {
            Produit matched = toolExecutor.findTenantProduct(pa.productName, entId);
            if (matched != null) {
                pa.productId = matched.getId();
                pa.productName = matched.getNom();
            }
        }

        if (pa.productId == null && (pa.productName == null || pa.productName.isBlank())) {
            List<Produit> samples = toolExecutor.listSampleProducts(userEmail, 4);
            List<String> replies = new ArrayList<>();
            for (Produit s : samples) replies.add(s.getNom());
            replies.add("Annuler");
            markAwaiting(pa, "product", data, replies);
            String actionLabel = switch (pa.type) {
                case STOCK_ENTRY -> "l'entrée de stock";
                case STOCK_EXIT -> "la sortie de stock";
                default -> "l'ajustement d'inventaire";
            };
            return "Sur **quel produit** voulez-vous effectuer " + actionLabel + " ?";
        }

        if (pa.quantity == null || (pa.type != PendingType.STOCK_ADJUSTMENT && pa.quantity.compareTo(BigDecimal.ZERO) <= 0)) {
            markAwaiting(pa, "quantity", data, List.of("5", "10", "20", "50", "Annuler"));
            String qQuestion = pa.type == PendingType.STOCK_ADJUSTMENT
                    ? "Quelle est la **nouvelle quantité réelle** en stock pour **" + pa.productName + "** ?"
                    : "Quelle **quantité** pour **" + pa.productName + "** ?";
            return qQuestion;
        }

        pendingActions.remove(conversationId);
        Long prodId = pa.productId;
        if (prodId == null) {
            Produit created = toolExecutor.findOrCreateProduct(pa.productName, BigDecimal.valueOf(500), BigDecimal.valueOf(1000), userEmail);
            prodId = created.getId();
        }
        return switch (pa.type) {
            case STOCK_ENTRY -> runLocalTool("stock_entry", toJson(Map.of(
                    "product_id", prodId, "quantity", pa.quantity, "comment", "Réapprovisionnement via Quantis AI")),
                    "Entrée de stock", userEmail, actions, data);
            case STOCK_EXIT -> runLocalTool("stock_exit", toJson(Map.of(
                    "product_id", prodId, "quantity", pa.quantity, "comment", "Sortie via Quantis AI")),
                    "Sortie de stock", userEmail, actions, data);
            default -> runLocalTool("stock_adjustment", toJson(Map.of(
                    "product_id", prodId, "new_quantity", pa.quantity)),
                    "Ajustement stock", userEmail, actions, data);
        };
    }

    private String advanceCreateProduct(
            String conversationId,
            PendingAction pa,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {

        if (pa.productName == null || pa.productName.isBlank()) {
            markAwaiting(pa, "product", data, List.of("Annuler"));
            return "Quel est le **nom** du nouveau produit à ajouter au catalogue ?";
        }
        if (pa.salePrice == null || pa.salePrice.compareTo(BigDecimal.ZERO) <= 0) {
            markAwaiting(pa, "price", data, List.of("1 000 F", "2 500 F", "5 000 F", "10 000 F", "Annuler"));
            return "Noté : **" + pa.productName + "**. Quel est son **prix de vente** en FCFA ?";
        }

        pendingActions.remove(conversationId);
        return runLocalTool("create_product", toJson(Map.of(
                "nom", pa.productName,
                "prix_vente", pa.salePrice
        )), "Création article", userEmail, actions, data);
    }

    private void markAwaiting(PendingAction pa, String slot, Map<String, Object> data, List<String> quickReplies) {
        pa.expectingSlot = slot;
        data.put("awaitingReply", true);
        data.put("pendingAction", pa.type.name());
        data.put("pendingSummary", pa.shortSummary());
        data.put("_quickReplies", quickReplies);
    }

    // ─── ABSORPTION DES RÉPONSES UTILISATEUR DANS L'OPÉRATION EN COURS ───

    private void absorbReplyIntoPending(PendingAction pa, String raw, String norm, String userEmail) {
        String slot = pa.expectingSlot != null ? pa.expectingSlot : "";

        // Extraire téléphone si présent dans n'importe quelle réponse
        Matcher phoneM = Pattern.compile("(?:\\+?226\\s*)?([567][0-9](?:[\\s-]?[0-9]{2}){3})").matcher(raw);
        if (phoneM.find()) {
            pa.clientPhone = phoneM.group(0).trim();
        }

        // Extraire moyen de paiement si mentionné explicitement dans la réponse
        String detectedPay = detectExplicitPaymentMethod(norm);
        if (detectedPay != null) {
            pa.paymentMethod = detectedPay;
        }

        // Extraire une avance explicite ("avance 5 000", "il a versé 2 000")
        BigDecimal explicitAdv = extractAdvanceAmount(raw);
        if (explicitAdv != null) {
            pa.amountPaid = explicitAdv;
            pa.advanceExplicitlySet = true;
            if (pa.paymentMethod == null) pa.paymentMethod = "CREDIT";
        }

        switch (slot) {
            case "product" -> {
                if (pa.type == PendingType.CREATE_PRODUCT) {
                    BigDecimal price = extractPriceAfterKeyword(raw);
                    if (price != null) pa.salePrice = price;
                    String cleaned = raw.replaceAll("(?i)(?:[aà]|prix|co[uû]te|vaut)\\s+[0-9][0-9\\s.,]*.*$", "")
                            .replaceAll("(?i)^(?:c'est|le|la|les|du|de\\s+la|de\\s+l['’]|des|un|une)\\s+", "")
                            .trim();
                    if (cleaned.length() >= 2) pa.productName = capitalize(cleaned);
                } else {
                    BigDecimal q = extractQuantityWithFrenchWords(raw, false);
                    if (q != null) pa.quantity = q;
                    String prodCandidate = cleanProductCandidate(raw);
                    if (!prodCandidate.isBlank()) {
                        pa.productName = prodCandidate;
                        pa.productId = null;
                    }
                    String cl = resolveClientName(raw, userEmail);
                    if (!cl.isBlank()) pa.clientName = cl;
                }
            }
            case "quantity" -> {
                BigDecimal q = extractQuantityWithFrenchWords(raw, true);
                if (q != null) {
                    pa.quantity = q;
                } else if (pa.type == PendingType.STOCK_ADJUSTMENT && (norm.equals("0") || norm.contains("zero"))) {
                    pa.quantity = BigDecimal.ZERO;
                }
                String cl = resolveClientName(raw, userEmail);
                if (!cl.isBlank()) pa.clientName = cl;
            }
            case "payment" -> {
                if (pa.paymentMethod == null) {
                    if (norm.contains("comptant") || norm.contains("cash") || norm.contains("espece") || norm.contains("liquide")) {
                        pa.paymentMethod = "ESPECES";
                    } else if (norm.contains("credit") || norm.contains("dette") || norm.contains("plus tard")) {
                        pa.paymentMethod = "CREDIT";
                    }
                }
                String cl = resolveClientName(raw, userEmail);
                if (!cl.isBlank()) pa.clientName = cl;
            }
            case "client" -> {
                String cl = toolExecutor.findMatchingClientInText(raw, userEmail);
                if (cl.isBlank()) {
                    cl = cleanDirectClientReply(raw);
                }
                if (!cl.isBlank()) pa.clientName = cl;
                if (norm.contains("aucune avance") || norm.contains("sans avance") || norm.contains("credit total") || norm.contains("0 f")) {
                    pa.amountPaid = BigDecimal.ZERO;
                    pa.advanceExplicitlySet = true;
                }
            }
            case "advance" -> {
                if (norm.equals("0") || norm.startsWith("0 ") || norm.contains("zero") || norm.contains("aucun")
                        || norm.contains("rien") || norm.contains("non") || norm.contains("sans avance")
                        || norm.contains("credit total") || norm.contains("pas d'avance") || norm.contains("pas davance")) {
                    pa.amountPaid = BigDecimal.ZERO;
                    pa.advanceExplicitlySet = true;
                } else {
                    BigDecimal amt = extractFirstAmount(replaceFrenchNumbers(raw));
                    if (amt != null && amt.compareTo(BigDecimal.ZERO) >= 0) {
                        pa.amountPaid = amt;
                        pa.advanceExplicitlySet = true;
                    }
                }
            }
            case "amount" -> {
                BigDecimal amt = extractFirstAmount(replaceFrenchNumbers(raw));
                if (amt != null && amt.compareTo(BigDecimal.ZERO) > 0) {
                    pa.amount = amt;
                }
                if (pa.type == PendingType.RECORD_EXPENSE && (pa.label == null || pa.label.isBlank())) {
                    String maybeLabel = extractExpenseLabelStrict(raw);
                    if (!maybeLabel.isBlank()) {
                        pa.label = maybeLabel;
                        pa.category = guessExpenseCategory(norm);
                    }
                }
            }
            case "label" -> {
                String cleaned = raw.replaceAll("(?i)^(?:pour|c'est\\s+pour|motif|le|la|les|du|de\\s+la|des)\\s+", "").trim();
                if (cleaned.length() >= 2) {
                    pa.label = capitalize(cleaned);
                    pa.category = guessExpenseCategory(norm);
                }
            }
            case "price" -> {
                BigDecimal price = extractFirstAmount(replaceFrenchNumbers(raw));
                if (price != null && price.compareTo(BigDecimal.ZERO) > 0) {
                    pa.salePrice = price;
                }
            }
        }
    }

    private void extractSaleSlotsFromInitialMessage(PendingAction pa, String original, String norm, String userEmail) {
        // 1. Quantité explicite uniquement (ne pas forcer 1 si l'utilisateur n'a pas dit de chiffre !)
        pa.quantity = extractSaleQuantityExplicit(original);

        // 2. Client explicite (match client existant + extraction vocale tolérante aux minuscules)
        String clientName = resolveClientName(original, userEmail);
        if (!clientName.isBlank()) pa.clientName = clientName;

        // 3. Téléphone éventuel
        Matcher phoneM = Pattern.compile("(?:\\+?226\\s*)?([567][0-9](?:[\\s-]?[0-9]{2}){3})").matcher(original);
        if (phoneM.find()) pa.clientPhone = phoneM.group(0).trim();

        // 4. Avance explicite
        BigDecimal adv = extractAdvanceAmount(original);
        if (adv != null) {
            pa.amountPaid = adv;
            pa.advanceExplicitlySet = true;
        }

        // 5. Mode de paiement explicite uniquement (sinon on le demandera !)
        String pay = detectExplicitPaymentMethod(norm);
        if (pay != null) {
            pa.paymentMethod = pay;
        } else if (adv != null) {
            pa.paymentMethod = "CREDIT";
        }

        // 6. Candidat produit
        String productCandidate = extractSaleProductCandidate(original);
        if (productCandidate.length() >= 2) {
            pa.productName = productCandidate;
        }
    }

    private void extractExpenseSlots(PendingAction pa, String original, String norm, boolean initial) {
        BigDecimal amt = extractFirstAmount(replaceFrenchNumbers(original));
        if (amt != null && amt.compareTo(BigDecimal.ZERO) > 0) {
            pa.amount = amt;
        }
        String label = extractExpenseLabelStrict(original);
        if (!label.isBlank()) {
            pa.label = label;
            pa.category = guessExpenseCategory(norm);
        }
    }

    private void extractCreditCollectionSlots(PendingAction pa, String original, String norm, String userEmail) {
        BigDecimal amt = extractFirstAmount(replaceFrenchNumbers(original));
        if (amt != null && amt.compareTo(BigDecimal.ZERO) > 0) {
            pa.amount = amt;
        }
        String cl = resolveClientName(original, userEmail);
        if (!cl.isBlank()) pa.clientName = cl;
        String pay = detectExplicitPaymentMethod(norm);
        if (pay != null && !"CREDIT".equals(pay)) {
            pa.paymentMethod = pay;
        }
    }

    private void extractStockSlots(PendingAction pa, String original, String norm, String userEmail, boolean initial) {
        BigDecimal qty = extractQuantityWithFrenchWords(original, false);
        if (qty != null) pa.quantity = qty;
        String prod = extractProductNameForStock(original);
        if (!prod.isBlank()) pa.productName = prod;
    }

    private boolean isCancellation(String norm) {
        return norm.equals("annule") || norm.equals("annuler") || norm.contains("annuler")
                || norm.equals("stop") || norm.contains("laisse tomber") || norm.equals("non rien")
                || norm.equals("quitter") || norm.equals("abandonne") || norm.equals("abandonner");
    }

    private boolean isUnrelatedReadQuery(String norm) {
        return norm.contains("qui me doit") || norm.contains("je dois combien") || norm.contains("dois a qui")
                || norm.contains("bilan du jour") || norm.contains("gagne aujourd") || norm.contains("rupture")
                || norm.contains("patrimoine");
    }

    private String runLocalTool(
            String toolName,
            String argsJson,
            String label,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {
        QuantisToolExecutor.ToolResult res = toolExecutor.execute(toolName, argsJson, userEmail);
        recordToolMeta(toolName, label, res, actions, data);
        return res.content();
    }

    private void recordToolMeta(
            String toolName,
            String label,
            QuantisToolExecutor.ToolResult res,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) {
        actions.add(ChatResponse.ExecutedAction.builder()
                .name(label)
                .description(toolName)
                .success(res.success())
                .result(res.navigateModule())
                .build());
        if (res.navigateModule() != null && !res.navigateModule().isBlank()) {
            data.put("navigateModule", res.navigateModule());
        }
        if (res.metadata() != null && !res.metadata().isEmpty()) {
            data.putAll(res.metadata());
        }
    }

    // ─── PARSERS FRANÇAIS TERRAIN BURKINA ───

    private boolean looksLikeExpense(String norm) {
        return norm.contains("depense") || norm.contains("carburant") || norm.contains("essence")
                || norm.contains("transport") || norm.contains("loyer") || norm.contains("electricite")
                || norm.contains("sonabel") || norm.contains("onea") || norm.contains("salaire")
                || (norm.contains("paye") && !norm.contains("credit") && !norm.contains("client") && !norm.contains("pris") && !norm.contains("vendu"));
    }

    private boolean looksLikeCreditCollection(String norm) {
        return (norm.contains("encaisse") || norm.contains("rembourse") || norm.contains("regle") || norm.contains("verse") || norm.contains("paye"))
                && (norm.contains("credit") || norm.contains("creance") || norm.contains("dette") || norm.contains("acompte") || norm.contains("solde"))
                && !norm.contains("a pris") && !norm.contains("vendu") && !norm.contains("vente");
    }

    private boolean looksLikeSale(String norm) {
        return norm.contains("a pris") || norm.contains("vendu") || norm.contains("vendre")
                || norm.equals("vente") || norm.startsWith("vente ") || norm.contains("une vente")
                || norm.contains("nouvelle vente") || norm.contains("faire vente") || norm.contains("fais vente")
                || (norm.contains("a achete") && !norm.contains("fournisseur"));
    }

    private BigDecimal extractSaleQuantityExplicit(String original) {
        String prepared = replaceFrenchNumbers(original);
        Matcher qm = Pattern.compile("(?i)(?:pris|vendu|vendre|vente(?:\\s+de)?|achet[eé])\\s+(?:de\\s+)?([0-9]+(?:[.,][0-9]+)?)\\b").matcher(prepared);
        if (qm.find()) {
            return new BigDecimal(qm.group(1).replace(",", "."));
        }
        Matcher unitM = Pattern.compile("(?i)\\b([0-9]+(?:[.,][0-9]+)?)\\s*(?:sacs?|cartons?|bidons?|bo[iî]tes?|barres?|paquets?|unit[eé]s?|pi[eè]ces?|bouteilles?|litres?|kg)\\b").matcher(prepared);
        if (unitM.find()) {
            return new BigDecimal(unitM.group(1).replace(",", "."));
        }
        return null;
    }

    private BigDecimal extractQuantityWithFrenchWords(String text, boolean allowStandaloneOne) {
        String prepared = allowStandaloneOne ? replaceFrenchNumbersIncludingStandaloneOne(text) : replaceFrenchNumbers(text);
        Matcher unitM = Pattern.compile("(?i)\\b([0-9]+(?:[.,][0-9]+)?)\\s*(?:sacs?|cartons?|bidons?|bo[iî]tes?|barres?|paquets?|unit[eé]s?|pi[eè]ces?|bouteilles?|litres?|kg)?\\b").matcher(prepared);
        while (unitM.find()) {
            try {
                BigDecimal bd = new BigDecimal(unitM.group(1).replace(",", "."));
                // Éviter de confondre un téléphone (8 chiffres) ou une avance (> 500) avec une quantité si "avance" est devant
                if (bd.compareTo(BigDecimal.ZERO) > 0 && bd.compareTo(BigDecimal.valueOf(100000)) < 0) {
                    return bd;
                }
            } catch (Exception ignored) {}
        }
        return null;
    }

    private BigDecimal extractAdvanceAmount(String original) {
        Matcher advM = Pattern.compile("(?i)(?:avance|vers[eé]|donn[eé]|acompte|pay[eé])\\s+(?:de\\s+)?([0-9][0-9\\s]{1,10})").matcher(replaceFrenchNumbers(original));
        if (advM.find()) {
            String digits = advM.group(1).replaceAll("\\s+", "");
            if (!digits.isEmpty()) {
                try { return new BigDecimal(digits); } catch (Exception ignored) {}
            }
        }
        return null;
    }

    private String extractSaleProductCandidate(String original) {
        String cand = original;
        // Retirer le préambule ("Fais une vente de", "Je veux faire une vente de", "Moussa a pris 5")
        cand = cand.replaceAll("(?i)^.*?(?:a\\s+pris|vendu|vendre|nouvelle\\s+vente|une\\s+vente|faire\\s+vente|fais\\s+vente|vente|a\\s+achet[eé])\\s*", "");
        // Retirer articles / prépositions en tête ("de l'", "de la", "du", "d'", "des", "de")
        cand = cand.replaceAll("(?i)^(?:de\\s+l['’]|de\\s+la\\s+|du\\s+|des\\s+|d['’]|de\\s+|le\\s+|la\\s+|les\\s+)?", "");
        // Retirer quantité éventuelle en tête
        cand = cand.replaceAll("(?i)^(?:[0-9]+(?:[.,][0-9]+)?|un|une|deux|trois|quatre|cinq|six|sept|huit|neuf|dix)\\s+", "");
        // Retirer les unités en tête ("sacs de", "bidons d'")
        cand = cand.replaceAll("(?i)^(?:sacs?|cartons?|bidons?|bo[iî]tes?|barres?|paquets?|unit[eé]s?|pi[eè]ces?|bouteilles?|litres?)\\s+(?:de\\s+l['’]|de\\s+la\\s+|du\\s+|des\\s+|de\\s+|d['’])?", "");
        // Couper à partir des clauses paiement / client / avance
        cand = cand.replaceAll("(?i)(?:\\s+[aà]\\s+cr[eé]dit|\\s+(?:pour|au\\s+nom\\s+de|chez|le\\s+client|client)\\s+|\\s+[aà]\\s+(?:monsieur|madame|m\\.?|mme\\.?|client|[A-ZÀ-Ý])|\\s+pay[eé]|\\s+par\\s+|\\s+en\\s+esp[eè]ces|\\s+orange\\s+money|\\s+wave\\b|\\s+moov|\\s+esp[eè]ces|\\s+comptant|\\s+cash\\b|\\s+avance|\\s+vers[eé]|\\s+donn[eé]|,|;).*$", "").trim();
        cand = cand.replaceAll("[.?!]+$", "").trim();
        if (Set.of("un produit", "produit", "un article", "article", "quelque chose", "svp", "merci").contains(cand.toLowerCase())) {
            return "";
        }
        return cand;
    }

    private String cleanProductCandidate(String raw) {
        String cand = raw
                .replaceAll("(?i)^(?:c'est|je\\s+veux|je\\s+voudrais|fais\\s+une\\s+vente|vends|vendre)\\s+", "")
                .replaceAll("(?i)^(?:de\\s+l['’]|de\\s+la\\s+|du\\s+|des\\s+|d['’]|de\\s+|le\\s+|la\\s+|les\\s+)", "")
                .replaceAll("(?i)^(?:[0-9]+(?:[.,][0-9]+)?|un|une|deux|trois|quatre|cinq|six|sept|huit|neuf|dix)\\s+", "")
                .replaceAll("(?i)^(?:sacs?|cartons?|bidons?|bo[iî]tes?|barres?|paquets?|unit[eé]s?|pi[eè]ces?|bouteilles?|litres?)\\s+(?:de\\s+l['’]|de\\s+la\\s+|du\\s+|des\\s+|de\\s+|d['’])?", "")
                .replaceAll("(?i)(?:\\s+[aà]\\s+cr[eé]dit|\\s+pour\\s+|\\s+en\\s+esp[eè]ces|\\s+orange\\s+money|\\s+wave\\b|\\s+esp[eè]ces|\\s+avance|\\s+vers[eé]|,|;).*$", "")
                .replaceAll("[.?!]+$", "")
                .trim();
        return cand;
    }

    private static final Set<String> CLIENT_STOP_WORDS = Set.of(
            "le", "la", "les", "un", "une", "des", "du", "de", "d", "l", "au", "aux", "en", "par", "avec", "sans", "sur", "dans",
            "ce", "cet", "cette", "ces", "mon", "ma", "mes", "ton", "ta", "tes", "son", "sa", "ses", "votre", "notre", "leur", "leurs",
            "je", "j", "tu", "il", "elle", "on", "nous", "vous", "ils", "elles", "qui", "que", "quoi", "dont", "c", "s",
            "est", "sont", "suis", "ete", "etre", "avoir", "a", "ont", "ai", "as", "et", "ou", "mais", "donc", "car", "ni",
            "pas", "ne", "plus", "aussi", "bien", "tres", "tout", "tous", "toute", "toutes", "rien", "aucun", "aucune",
            "faire", "fais", "fait", "veux", "voudrais", "vendre", "vendu", "vend", "vends", "vente", "nouvelle",
            "acheter", "achete", "pris", "prendre", "payer", "paye", "paie", "regle", "regler", "rembourse", "rembourser",
            "donner", "donne", "verser", "verse", "encaisser", "encaisse", "enregistrer", "enregistre", "mettre", "mets",
            "nom", "prenom", "client", "clients", "secretaire", "quantis", "appel", "appelle", "sappelle", "besoin", "merci", "svp",
            "credit", "espece", "especes", "comptant", "comptoir", "cash", "liquide", "orange", "money", "wave", "moov", "carte",
            "avance", "acompte", "solde", "dette", "creance", "total", "montant", "somme", "prix", "franc", "francs", "fcfa", "f",
            "oui", "non", "ok", "daccord", "bonjour", "salut", "bonsoir", "annule", "annuler", "stop",
            "huile", "vegetale", "vegetal", "dinor", "ciment", "dangote", "fer", "beton", "brouette", "riz", "sucre",
            "sac", "sacs", "bidon", "bidons", "carton", "cartons", "unite", "unites", "piece", "pieces", "boite", "boites",
            "stock", "caisse", "produit", "produits", "article", "articles", "depense", "carburant", "transport", "loyer", "livraison"
    );

    private String resolveClientName(String text, String userEmail) {
        if (text == null || text.isBlank()) return "";
        String existingMatch = toolExecutor.findMatchingClientInText(text, userEmail);
        if (!existingMatch.isBlank()) return existingMatch;
        return extractClientName(text);
    }

    private String sanitizeClientCandidate(String rawCand) {
        if (rawCand == null || rawCand.isBlank()) return "";
        String cut = rawCand
                .replaceAll("(?:\\+?226\\s*)?[567][0-9](?:[\\s-]?[0-9]{2}){3}", " ")
                .replaceAll("(?i)\\b(?:par|en|avec|sans|[aà]\\s+cr[eé]dit|cr[eé]dit|esp[eè]ces?|comptant|comptoir|cash|orange\\s+money|wave|moov|carte|avance|vers[eé]|donn[eé]|pay[eé]|r[eé]gl[eé]|a\\s+pris|a\\s+pay[eé]|a\\s+vers[eé]|a\\s+achet[eé]|il\\s+|elle\\s+|qui\\s+|pour\\s+[0-9]|un\\s+total|total|fcfa|francs?)\\b.*$", "")
                .replaceAll("[0-9.,;!?()\\[\\]«»\"']+", " ")
                .trim();
        if (cut.isBlank()) return "";

        String[] words = cut.split("\\s+");
        List<String> kept = new ArrayList<>();
        for (String w : words) {
            String wn = normalize(w).replaceAll("[^a-z]", "");
            if (wn.length() < 2) continue;
            if (CLIENT_STOP_WORDS.contains(wn)) {
                if (!kept.isEmpty()) break; // Arrêter dès qu'on retombe sur un mot-outil après le nom
                continue;
            }
            kept.add(w);
            if (kept.size() >= 3) break;
        }
        if (kept.isEmpty()) return "";
        return capitalizePreservingAcronyms(String.join(" ", kept));
    }

    private String cleanDirectClientReply(String raw) {
        if (raw == null || raw.isBlank()) return "";
        String stripped = raw
                .replaceAll("(?i)^(?:c'est\\s+pour|c'est|le\\s+client\\s+s'appelle|client\\s+s'appelle|il\\s+s'appelle|elle\\s+s'appelle|au\\s+nom\\s+du\\s+client|au\\s+nom\\s+de|nom\\s+du\\s+client|pour\\s+le\\s+client|le\\s+client|client|pour|chez|monsieur|madame|m\\.?|mme\\.?|[aà])\\s+", "")
                .trim();
        return sanitizeClientCandidate(stripped);
    }

    private String extractClientName(String text) {
        if (text == null || text.isBlank()) return "";

        // 1. Introduction explicite du nom (marche même tout en minuscules ! ex: "le client s'appelle moussa", "client moussa", "au nom de moussa")
        Matcher mExplicit = Pattern.compile("(?i)(?:(?:le\\s+)?client\\s+s'appelle|s'appelle|au\\s+nom\\s+(?:du\\s+client\\s+|de\\s+)|nom\\s+du\\s+client\\s*(?:est\\s+|:?\\s*)|le\\s+client\\s+(?:est\\s+)?|pour\\s+le\\s+client\\s+|\\bclient\\s+|\\bmonsieur\\s+|\\bmadame\\s+|\\bmme\\.?\\s+|\\bchez\\s+)([a-zà-ÿA-ZÀ-Ý\\-]+(?:\\s+[a-zà-ÿA-ZÀ-Ý\\-]+){0,3})").matcher(text);
        if (mExplicit.find()) {
            String cand = sanitizeClientCandidate(mExplicit.group(1));
            if (!cand.isBlank()) return cand;
        }

        // 2. Sujet en début de phrase (marche aussi en minuscules ! ex: "moussa a pris 5 sacs de ciment")
        Matcher mSubject = Pattern.compile("(?i)^\\s*(?:le\\s+client\\s+|client\\s+|monsieur\\s+|madame\\s+|m\\.?\\s+|mme\\.?\\s+)?([a-zà-ÿA-ZÀ-Ý\\-]+(?:\\s+[a-zà-ÿA-ZÀ-Ý\\-]+){0,2})\\s+(?:a\\s+pris|a\\s+pay[eé]|a\\s+vers[eé]|a\\s+r[eé]gl[eé]|a\\s+rembours[eé]|a\\s+achet[eé])").matcher(text);
        if (mSubject.find()) {
            String cand = sanitizeClientCandidate(mSubject.group(1));
            if (!cand.isBlank()) return cand;
        }

        // 3. Clause "... pour moussa" / "... à moussa" / "... de la part de moussa"
        Matcher mPrep = Pattern.compile("(?i)(?:\\bpour\\s+|\\bde\\s+la\\s+part\\s+de\\s+|\\b[aà]\\s+)([a-zà-ÿA-ZÀ-Ý\\-]+(?:\\s+[a-zà-ÿA-ZÀ-Ý\\-]+){0,2})").matcher(text);
        while (mPrep.find()) {
            String cand = sanitizeClientCandidate(mPrep.group(1));
            if (!cand.isBlank()) return cand;
        }
        return "";
    }

    private String capitalizePreservingAcronyms(String s) {
        if (s == null || s.isBlank()) return "";
        String[] parts = s.trim().split("\\s+");
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < parts.length; i++) {
            if (i > 0) sb.append(" ");
            String p = parts[i];
            if (p.length() >= 2 && p.equals(p.toUpperCase()) && !p.equals(p.toLowerCase())) {
                sb.append(p);
            } else {
                sb.append(capitalize(p.toLowerCase()));
            }
        }
        return sb.toString();
    }

    private String detectExplicitPaymentMethod(String norm) {
        if (norm.contains("orange money") || norm.contains(" om ") || norm.endsWith(" om")) return "ORANGE_MONEY";
        if (norm.contains("wave")) return "WAVE";
        if (norm.contains("moov")) return "MOOV_MONEY";
        if (norm.contains("carte")) return "CARTE_BANCAIRE";
        if (norm.contains("credit")) return "CREDIT";
        if (norm.contains("espece") || norm.contains("comptant") || norm.contains("cash") || norm.contains("liquide")) return "ESPECES";
        return null;
    }

    private BigDecimal extractFirstAmount(String text) {
        Matcher m = Pattern.compile("([0-9]{1,3}(?:[\\s.,][0-9]{3})+|[0-9]{3,9})").matcher(text);
        if (m.find()) {
            String clean = m.group(1).replaceAll("[\\s.,]", "");
            try {
                return new BigDecimal(clean);
            } catch (Exception ignored) {}
        }
        Matcher small = Pattern.compile("\\b([0-9]+(?:[.,][0-9]+)?)\\b").matcher(text);
        if (small.find()) {
            try { return new BigDecimal(small.group(1).replace(",", ".")); } catch (Exception ignored) {}
        }
        return null;
    }

    private BigDecimal extractPriceAfterKeyword(String text) {
        Matcher m = Pattern.compile("(?i)(?:[aà]|prix|co[uû]te|vaut)\\s+([0-9][0-9\\s]{1,9})").matcher(replaceFrenchNumbers(text));
        if (m.find()) {
            try { return new BigDecimal(m.group(1).replaceAll("\\s+", "")); } catch (Exception ignored) {}
        }
        return null;
    }

    private String extractExpenseLabelStrict(String text) {
        String clean = text
                .replaceAll("(?i)^.*?(?:d[eé]pense|pay[eé]|sortie(?:\\s+de\\s+caisse)?|frais)\\s*", "")
                .replaceAll("(?i)[0-9][0-9\\s.,]*\\s*(?:f\\s*cfa|fcfa|francs?\\s*cfa|francs?|f\\b)?", "")
                .trim()
                .replaceAll("(?i)^(?:pour|de|du|des|en)\\s+", "")
                .replaceAll("(?i)^(?:le|la|les|l['’]|un|une|du|des)\\s+", "")
                .replaceAll("[.?!]+$", "")
                .trim();
        if (clean.length() < 2 || Set.of("caisse", "boutique", "jour", "aujourd'hui", "svp").contains(clean.toLowerCase())) {
            return "";
        }
        return capitalize(clean);
    }

    private String guessExpenseCategory(String norm) {
        if (norm.contains("carburant") || norm.contains("essence") || norm.contains("transport") || norm.contains("livraison")) return "Transport & Carburant";
        if (norm.contains("loyer")) return "Loyer";
        if (norm.contains("sonabel") || norm.contains("electricite") || norm.contains("onea") || norm.contains("eau")) return "Eau & Électricité";
        if (norm.contains("salaire") || norm.contains("employe")) return "Salaires";
        return "Frais Généraux";
    }

    private String extractProductNameForStock(String text) {
        String clean = text
                .replaceAll("(?i)^.*?(?:ajoute|r[eé]approvisionnement|approvisionnement|r[eé]ception|entr[eé]e|sortie|retire|retrait|ajustement|ajuste|inventaire|r[eé]gularise)\\s*(?:de\\s+stock|en\\s+stock|du\\s+stock|stock)?\\s*", "")
                .replaceAll("(?i)[,;]?\\s*(?:quantit[eé]|avec|pour|au|prix).*$", "")
                .replaceAll("(?i)\\b[0-9]+(?:[.,][0-9]+)?\\s*(?:unit[eé]s?|sacs?|cartons?|bidons?|pi[eè]ces?)?\\b", "")
                .replaceAll("(?i)^(?:de\\s+l['’]|de\\s+la|du|des|d['’]|de|le|la|les|un|une)\\s+", "")
                .replaceAll("(?i)\\b(?:en\\s+stock|du\\s+stock|stock|produit|article)\\b", "")
                .replaceAll("[.?!]+$", "")
                .trim();
        return clean.length() >= 2 ? clean : "";
    }

    private String extractProductNameForCatalog(String text) {
        String clean = text
                .replaceAll("(?i)^.*?(?:cr[eé]er|nouveau\\s+produit|ajoute\\s+produit)\\s*(?:un\\s+)?(?:nouveau\\s+)?(?:produit|article)?\\s*", "")
                .replaceAll("(?i)(?:[aà]|prix|co[uû]te|vaut)\\s+[0-9].*$", "")
                .replaceAll("[.?!]+$", "")
                .trim();
        return clean.length() >= 2 ? capitalize(clean) : "";
    }

    private String replaceFrenchNumbers(String text) {
        if (text == null) return "";
        return text
                .replaceAll("(?i)\\bdeux\\b", "2")
                .replaceAll("(?i)\\btrois\\b", "3")
                .replaceAll("(?i)\\bquatre\\b", "4")
                .replaceAll("(?i)\\bcinq\\b", "5")
                .replaceAll("(?i)\\bsix\\b", "6")
                .replaceAll("(?i)\\bsept\\b", "7")
                .replaceAll("(?i)\\bhuit\\b", "8")
                .replaceAll("(?i)\\bneuf\\b", "9")
                .replaceAll("(?i)\\bdix\\b", "10")
                .replaceAll("(?i)\\bonze\\b", "11")
                .replaceAll("(?i)\\bdouze\\b", "12")
                .replaceAll("(?i)\\bquinze\\b", "15")
                .replaceAll("(?i)\\bvingt\\b", "20")
                .replaceAll("(?i)\\btrente\\b", "30")
                .replaceAll("(?i)\\bquarante\\b", "40")
                .replaceAll("(?i)\\bcinquante\\b", "50")
                .replaceAll("(?i)\\bcent\\b", "100")
                .replaceAll("(?i)\\b(?:un|une)\\s+(?=(?:sac|carton|bidon|bo[iî]te|barre|paquet|unit[eé]|pi[eè]ce|bouteille|litre|kg)\\b)", "1 ");
    }

    private String replaceFrenchNumbersIncludingStandaloneOne(String text) {
        String s = replaceFrenchNumbers(text);
        if (s.trim().equalsIgnoreCase("un") || s.trim().equalsIgnoreCase("une")) return "1";
        return s.replaceAll("(?i)\\b(?:un|une)\\b", "1");
    }

    private BigDecimal roundTo500(BigDecimal value) {
        if (value == null) return BigDecimal.ZERO;
        BigDecimal step = BigDecimal.valueOf(500);
        return value.divide(step, 0, RoundingMode.HALF_UP).multiply(step);
    }

    private String capitalize(String s) {
        if (s == null || s.isEmpty()) return "";
        return Character.toUpperCase(s.charAt(0)) + s.substring(1);
    }

    private String capitalizeWords(String s) {
        if (s == null || s.isBlank()) return "";
        String[] parts = s.trim().split("\\s+");
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < parts.length; i++) {
            if (i > 0) sb.append(" ");
            sb.append(capitalize(parts[i]));
        }
        return sb.toString();
    }

    private String normalize(String s) {
        if (s == null) return "";
        return java.text.Normalizer.normalize(s, java.text.Normalizer.Form.NFD)
                .replaceAll("\\p{M}", "")
                .toLowerCase();
    }

    private String toJson(Object obj) {
        try { return objectMapper.writeValueAsString(obj); } catch (Exception e) { return "{}"; }
    }

    // ═════════════════════════════════════════════════════════════════════════
    // APPEL LLM AVEC FUNCTION CALLING (GEMINI 2.5 FLASH / OPENAI / OLLAMA)
    // ═════════════════════════════════════════════════════════════════════════

    private String callLlmWithTools(
            List<Map<String, String>> history,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) throws Exception {

        String shopSnapshot = buildShopSnapshotForPrompt(userEmail);
        String systemPrompt = promptBuilder.buildSystemPrompt(shopSnapshot);
        String apiKey = cleanApiKey();
        boolean isGeminiKey = !apiKey.isBlank() && (apiKey.startsWith("AQ.") || apiKey.startsWith("AIza"));
        if ("gemini".equalsIgnoreCase(config.getProvider()) || isGeminiKey) {
            return callGeminiWithTools(systemPrompt, history, userEmail, actions, data);
        }

        int maxIterations = 5;

        for (int i = 0; i < maxIterations; i++) {
            String responseJson = switch (config.getProvider().toLowerCase()) {
                case "ollama" -> callOllama(systemPrompt, history);
                case "openjarvis" -> callOpenJarvis(systemPrompt, history);
                case "openai" -> callOpenAI(systemPrompt, history);
                default -> throw new IllegalArgumentException("Provider inconnu: " + config.getProvider());
            };

            JsonNode root = objectMapper.readTree(responseJson);
            List<ToolCallInfo> toolCalls = extractToolCalls(root);

            if (toolCalls.isEmpty()) {
                String reply = extractTextResponse(root);
                if (reply.contains("?")) {
                    data.put("awaitingReply", true);
                }
                return reply;
            }

            for (ToolCallInfo tc : toolCalls) {
                QuantisToolExecutor.ToolResult result = toolExecutor.execute(tc.name, tc.arguments, userEmail);
                recordToolMeta(tc.name, humanToolLabel(tc.name), result, actions, data);

                history.add(Map.of("role", "assistant", "content", "[Appel outil: " + tc.name + "]"));
                history.add(Map.of("role", "user", "content", "Résultat de l'outil " + tc.name + " :\n" + result.content()));
            }
        }

        return "J'ai terminé les opérations demandées. Consultez vos registres pour vérifier les détails.";
    }

    private boolean isEndOfConversationPhrase(String norm) {
        if (norm == null || norm.isBlank()) return false;
        String clean = norm.replaceAll("[.,!?]+", "").trim();
        if (clean.length() > 45) return false;
        return Set.of(
                "merci", "merci beaucoup", "merci quantis", "merci cantis", "c'est bon", "c est bon",
                "c'est bon merci", "c est bon merci", "c'est tout", "c est tout", "c'est tout merci",
                "non merci", "non c'est bon", "non rien", "rien d'autre", "rien d autre", "pas besoin",
                "au revoir", "a bientot", "a tout a l'heure", "bonne journee", "bonne soiree",
                "termine", "c'est fini", "stop", "ferme", "coupe le micro", "ca va merci", "d'accord merci", "ok merci", "bye"
        ).contains(clean)
                || clean.startsWith("au revoir")
                || clean.startsWith("coupe le micro")
                || clean.startsWith("non merci");
    }

    private String buildShopSnapshotForPrompt(String userEmail) {
        StringBuilder sb = new StringBuilder();
        try {
            List<Produit> products = toolExecutor.listSampleProducts(userEmail, 25);
            if (!products.isEmpty()) {
                sb.append("Articles connus dans cette boutique (utilise ces noms/IDs exacts même si le commerçant abrège ou prononce approximativement) :\n");
                for (Produit p : products) {
                    sb.append("- [ID ").append(p.getId()).append("] ").append(p.getNom());
                    if (p.getPrixVente() != null) {
                        sb.append(" (").append(QuantisAssistantFeaturesService.fmtFcfa(p.getPrixVente())).append(" F)");
                    }
                    sb.append("\n");
                }
            }
            List<Client> clients = toolExecutor.listSampleClients(userEmail, false, 15);
            if (!clients.isEmpty()) {
                sb.append("Clients connus dans cette boutique :\n");
                for (Client c : clients) {
                    sb.append("- ").append(c.getNom());
                    if (c.getSoldeCredit() != null && c.getSoldeCredit().compareTo(BigDecimal.ZERO) > 0) {
                        sb.append(" [doit ").append(QuantisAssistantFeaturesService.fmtFcfa(c.getSoldeCredit())).append(" F]");
                    }
                    sb.append("\n");
                }
            }
        } catch (Exception e) {
            log.debug("Snapshot boutique ignoré: {}", e.getMessage());
        }
        return sb.toString();
    }

    private String humanToolLabel(String toolName) {
        return switch (toolName) {
            case "create_sale" -> "Vente / Facturation";
            case "collect_client_credit" -> "Encaissement crédit";
            case "record_expense" -> "Sortie de caisse";
            case "get_client_debts" -> "Créances clients";
            case "get_supplier_debts" -> "Dettes fournisseurs";
            case "get_daily_summary" -> "Bilan du jour";
            case "stock_entry" -> "Entrée de stock";
            case "stock_exit" -> "Sortie de stock";
            case "stock_adjustment" -> "Ajustement inventaire";
            case "create_product" -> "Création article";
            case "open_module" -> "Ouverture d'onglet";
            default -> toolName;
        };
    }

    // ─── GEMINI 2.5 FLASH NATIVE FUNCTION CALLING (ULTRA-RAPIDE & CONFORME v1beta) ───

    private String callGeminiWithTools(
            String systemPrompt,
            List<Map<String, String>> history,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) throws Exception {
        return callGeminiWithTools(systemPrompt, history, null, null, userEmail, actions, data);
    }

    private String callGeminiWithTools(
            String systemPrompt,
            List<Map<String, String>> history,
            String audioBase64,
            String audioMimeType,
            String userEmail,
            List<ChatResponse.ExecutedAction> actions,
            Map<String, Object> data) throws Exception {

        String activeModel = resolveGeminiModel();
        String apiKey = cleanApiKey();
        String url = "https://generativelanguage.googleapis.com/v1beta/models/"
                + activeModel + ":generateContent";

        ArrayNode contents = objectMapper.createArrayNode();
        for (Map<String, String> msg : history) {
            ObjectNode content = objectMapper.createObjectNode();
            content.put("role", "assistant".equals(msg.get("role")) ? "model" : "user");
            ObjectNode part = objectMapper.createObjectNode();
            part.put("text", msg.get("content"));
            content.set("parts", objectMapper.createArrayNode().add(part));
            contents.add(content);
        }

        // Tour multimodal direct (audio -> outils + réponse en 1 seul appel au lieu de 2 !)
        if (audioBase64 != null && !audioBase64.isBlank()) {
            ObjectNode audioTurn = objectMapper.createObjectNode();
            audioTurn.put("role", "user");
            ArrayNode audioParts = objectMapper.createArrayNode();

            ObjectNode promptPart = objectMapper.createObjectNode();
            promptPart.put("text",
                    "Écoute cette commande vocale directe du commerçant en français (contexte boutique Burkina Faso : "
                    + "Quantis, FCFA, Orange Money, Wave, Moov Money, SONABEL, ONEA). "
                    + "Si l'audio ne contient aucune parole intelligible (silence ou bruit de fond uniquement), réponds EXACTEMENT : SILENCE. "
                    + "Si le commerçant dit merci, c'est bon, au revoir ou demande de couper le micro (hors opération en cours), "
                    + "réponds poliment et ajoute exactement [FIN_CONVERSATION] à la toute fin. "
                    + "Sinon, agis immédiatement avec l'outil adapté ou pose ta question courte, sans aucun emoji.");
            audioParts.add(promptPart);

            ObjectNode inlinePart = objectMapper.createObjectNode();
            ObjectNode inlineData = objectMapper.createObjectNode();
            inlineData.put("mime_type", audioMimeType != null ? audioMimeType : "audio/wav");
            inlineData.put("data", audioBase64);
            inlinePart.set("inline_data", inlineData);
            audioParts.add(inlinePart);

            audioTurn.set("parts", audioParts);
            contents.add(audioTurn);
        }

        ArrayNode toolsArray = buildGeminiToolsArray();

        for (int iter = 0; iter < 5; iter++) {
            ObjectNode body = objectMapper.createObjectNode();

            ObjectNode systemInstruction = objectMapper.createObjectNode();
            ObjectNode systemPart = objectMapper.createObjectNode();
            systemPart.put("text", systemPrompt);
            systemInstruction.set("parts", objectMapper.createArrayNode().add(systemPart));
            body.set("system_instruction", systemInstruction);
            body.set("contents", contents);
            body.set("tools", toolsArray);

            ObjectNode genConfig = objectMapper.createObjectNode();
            genConfig.put("temperature", config.getTemperature());
            genConfig.put("maxOutputTokens", Math.min(config.getMaxTokens(), 1024));
            // Réduire le thinking au minimum pour une latence vocale ultra-rapide (< 2s)
            if (activeModel.toLowerCase().startsWith("gemini-3")) {
                ObjectNode thinkingCfg = objectMapper.createObjectNode();
                thinkingCfg.put("thinkingLevel", "MINIMAL");
                genConfig.set("thinkingConfig", thinkingCfg);
            } else if (activeModel.toLowerCase().startsWith("gemini-2.5-flash")) {
                ObjectNode thinkingCfg = objectMapper.createObjectNode();
                thinkingCfg.put("thinkingBudget", 0);
                genConfig.set("thinkingConfig", thinkingCfg);
            }
            body.set("generationConfig", genConfig);

            String responseJson;
            try {
                responseJson = httpPostWithHeader(url, body.toString(), "x-goog-api-key", apiKey);
            } catch (RuntimeException ex) {
                // Bascule automatique de résilience si pic 503/429 ou modèle obsolète 404
                if (ex.getMessage() != null && (ex.getMessage().contains("503") || ex.getMessage().contains("429") || ex.getMessage().contains("404"))
                        && !"gemini-3-flash-preview".equals(activeModel)) {
                    log.warn("Gemini {} indisponible ({}), bascule sur gemini-3-flash-preview", activeModel, ex.getMessage());
                    activeModel = "gemini-3-flash-preview";
                    url = "https://generativelanguage.googleapis.com/v1beta/models/" + activeModel + ":generateContent";
                    responseJson = httpPostWithHeader(url, body.toString(), "x-goog-api-key", apiKey);
                } else {
                    throw ex;
                }
            }
            JsonNode root = objectMapper.readTree(responseJson);
            if (!root.path("error").isMissingNode()) {
                throw new RuntimeException("Erreur Gemini: " + root.path("error"));
            }

            List<ToolCallInfo> toolCalls = extractToolCalls(root);
            if (toolCalls.isEmpty()) {
                log.info("🤖 Gemini ({}) réponse conversationnelle prête ({} outil(s) exécuté(s))", activeModel, actions.size());
                String reply = extractTextResponse(root);
                // Ne marquer awaitingReply que si AUCUN outil métier final n'a déjà réussi dans ce tour
                boolean hasFinalAction = actions.stream().anyMatch(
                        a -> a.isSuccess() && !"search_products".equals(a.getDescription()));
                if (!hasFinalAction && reply.contains("?")) {
                    data.put("awaitingReply", true);
                }
                return reply;
            }

            // Conserver exactement la réponse model (y compris functionCall / thoughtSignature)
            JsonNode modelContent = root.path("candidates").path(0).path("content");
            if (!modelContent.isMissingNode() && modelContent.isObject()) {
                contents.add(modelContent.deepCopy());
            }

            // Exécuter chaque outil et renvoyer une vraie functionResponse Gemini
            ObjectNode fnRespTurn = objectMapper.createObjectNode();
            fnRespTurn.put("role", "user");
            ArrayNode fnRespParts = objectMapper.createArrayNode();

            for (ToolCallInfo tc : toolCalls) {
                QuantisToolExecutor.ToolResult result = toolExecutor.execute(tc.name, tc.arguments, userEmail);
                recordToolMeta(tc.name, humanToolLabel(tc.name), result, actions, data);

                ObjectNode fnRespWrapper = objectMapper.createObjectNode();
                ObjectNode fnResp = objectMapper.createObjectNode();
                if (tc.id != null && !tc.id.isBlank()) {
                    fnResp.put("id", tc.id);
                }
                fnResp.put("name", tc.name);
                ObjectNode respPayload = objectMapper.createObjectNode();
                respPayload.put("success", result.success());
                respPayload.put("result", result.content());
                if (result.navigateModule() != null) {
                    respPayload.put("module", result.navigateModule());
                }
                fnResp.set("response", respPayload);
                fnRespWrapper.set("functionResponse", fnResp);
                fnRespParts.add(fnRespWrapper);
            }

            fnRespTurn.set("parts", fnRespParts);
            contents.add(fnRespTurn);
        }

        return "J'ai terminé les opérations demandées. Consultez vos registres pour vérifier les détails.";
    }

    private ArrayNode buildGeminiToolsArray() {
        ArrayNode toolsArray = objectMapper.createArrayNode();
        ObjectNode toolsObj = objectMapper.createObjectNode();
        ArrayNode funcDeclarations = objectMapper.createArrayNode();
        for (Map<String, Object> toolDef : toolExecutor.getToolDefinitions()) {
            ObjectNode decl = objectMapper.createObjectNode();
            decl.put("name", String.valueOf(toolDef.get("name")));
            decl.put("description", String.valueOf(toolDef.get("description")));
            Object paramsObj = toolDef.get("parameters");
            if (paramsObj instanceof Map<?, ?> paramsMap) {
                Object propsObj = paramsMap.get("properties");
                // Gemini v1beta rejette HTTP 400 si parameters.properties est vide !
                if (propsObj instanceof Map<?, ?> propsMap && !propsMap.isEmpty()) {
                    decl.set("parameters", objectMapper.valueToTree(paramsMap));
                }
            }
            funcDeclarations.add(decl);
        }
        toolsObj.set("function_declarations", funcDeclarations);
        toolsArray.add(toolsObj);
        return toolsArray;
    }

    // ─── PROVIDERS HTTP ───

    private String callOpenAI(String systemPrompt, List<Map<String, String>> history) throws Exception {
        String url = "https://api.openai.com/v1/chat/completions";
        ObjectNode body = buildOpenAiCompatibleBody(config.getModel(), systemPrompt, history);

        HttpRequest request = HttpRequest.newBuilder()
                .uri(URI.create(url))
                .header("Content-Type", "application/json")
                .header("Authorization", "Bearer " + config.getApiKey())
                .timeout(Duration.ofSeconds(config.getTimeoutSeconds()))
                .POST(HttpRequest.BodyPublishers.ofString(body.toString()))
                .build();

        HttpResponse<String> response = httpClient.send(request, HttpResponse.BodyHandlers.ofString());
        if (response.statusCode() >= 400) {
            throw new RuntimeException("OpenAI HTTP " + response.statusCode());
        }
        return response.body();
    }

    private String callOllama(String systemPrompt, List<Map<String, String>> history) throws Exception {
        String url = config.getOllamaHost() + "/api/chat";
        ObjectNode body = buildOpenAiCompatibleBody(config.getOllamaModel(), systemPrompt, history);
        body.put("stream", false);
        return httpPost(url, body.toString());
    }

    private String callOpenJarvis(String systemPrompt, List<Map<String, String>> history) throws Exception {
        String url = config.getOpenjarvisHost() + "/v1/chat/completions";
        ObjectNode body = buildOpenAiCompatibleBody(config.getOpenjarvisModel(), systemPrompt, history);
        return httpPost(url, body.toString());
    }

    private ObjectNode buildOpenAiCompatibleBody(String model, String systemPrompt, List<Map<String, String>> history) {
        ObjectNode body = objectMapper.createObjectNode();
        body.put("model", model);
        body.put("temperature", config.getTemperature());

        ArrayNode messages = objectMapper.createArrayNode();
        ObjectNode sysMsg = objectMapper.createObjectNode();
        sysMsg.put("role", "system");
        sysMsg.put("content", systemPrompt);
        messages.add(sysMsg);

        for (Map<String, String> msg : history) {
            ObjectNode m = objectMapper.createObjectNode();
            m.put("role", msg.get("role"));
            m.put("content", msg.get("content"));
            messages.add(m);
        }
        body.set("messages", messages);

        ArrayNode tools = objectMapper.createArrayNode();
        for (Map<String, Object> toolDef : toolExecutor.getToolDefinitions()) {
            ObjectNode wrapper = objectMapper.createObjectNode();
            wrapper.put("type", "function");
            wrapper.set("function", objectMapper.valueToTree(toolDef));
            tools.add(wrapper);
        }
        body.set("tools", tools);
        return body;
    }

    private record ToolCallInfo(String id, String name, String arguments) {}

    private List<ToolCallInfo> extractToolCalls(JsonNode root) {
        List<ToolCallInfo> calls = new ArrayList<>();
        JsonNode candidates = root.path("candidates");
        if (candidates.isArray() && !candidates.isEmpty()) {
            JsonNode parts = candidates.get(0).path("content").path("parts");
            if (parts.isArray()) {
                for (JsonNode part : parts) {
                    if (part.has("functionCall")) {
                        JsonNode fc = part.get("functionCall");
                        calls.add(new ToolCallInfo(
                                fc.has("id") ? fc.get("id").asText() : null,
                                fc.get("name").asText(),
                                fc.has("args") ? fc.get("args").toString() : "{}"
                        ));
                    }
                }
            }
        }
        JsonNode choices = root.path("choices");
        if (choices.isArray() && !choices.isEmpty()) {
            JsonNode toolCalls = choices.get(0).path("message").path("tool_calls");
            if (toolCalls.isArray()) {
                for (JsonNode tc : toolCalls) {
                    JsonNode func = tc.path("function");
                    calls.add(new ToolCallInfo(
                            tc.has("id") ? tc.get("id").asText() : null,
                            func.get("name").asText(),
                            func.has("arguments") ? func.get("arguments").asText() : "{}"
                    ));
                }
            }
        }
        JsonNode ollamaToolCalls = root.path("message").path("tool_calls");
        if (ollamaToolCalls.isArray()) {
            for (JsonNode tc : ollamaToolCalls) {
                JsonNode func = tc.path("function");
                calls.add(new ToolCallInfo(
                        null,
                        func.get("name").asText(),
                        func.has("arguments") ? func.get("arguments").toString() : "{}"
                ));
            }
        }
        return calls;
    }

    private String extractTextResponse(JsonNode root) {
        String text = null;
        JsonNode candidates = root.path("candidates");
        if (candidates.isArray() && !candidates.isEmpty()) {
            JsonNode parts = candidates.get(0).path("content").path("parts");
            if (parts.isArray()) {
                StringBuilder sb = new StringBuilder();
                for (JsonNode p : parts) {
                    if (p.has("text")) sb.append(p.get("text").asText());
                }
                if (!sb.isEmpty()) text = sb.toString();
            }
        }
        if (text == null) {
            JsonNode choices = root.path("choices");
            if (choices.isArray() && !choices.isEmpty()) {
                JsonNode content = choices.get(0).path("message").path("content");
                if (!content.isMissingNode() && !content.isNull()) text = content.asText();
            }
        }
        if (text == null) {
            JsonNode ollamaContent = root.path("message").path("content");
            if (!ollamaContent.isMissingNode() && !ollamaContent.isNull()) text = ollamaContent.asText();
        }
        if (!root.path("error").isMissingNode()) {
            throw new RuntimeException("Erreur API LLM: " + root.path("error"));
        }
        if (text != null && !text.isBlank()) {
            return stripEmojis(text.replaceAll("(?s)<think>.*?</think>", "")).trim();
        }
        return "Je n'ai pas pu générer de réponse. Pouvez-vous reformuler ?";
    }

    private String stripEmojis(String input) {
        if (input == null || input.isEmpty()) return "";
        return input
                .replaceAll("[\\x{1F300}-\\x{1FAFF}\\x{2600}-\\x{27BF}\\x{FE0F}\\x{23F0}-\\x{23FF}\\x{200D}]", "")
                .replaceAll(" {2,}", " ");
    }

    private List<String> generateSuggestions(String userMessage, Map<String, Object> data) {
        String nav = data.get("navigateModule") != null ? data.get("navigateModule").toString() : "";
        if ("credits".equals(nav)) {
            return List.of("Je dois combien à qui ?", "Bilan du jour", "Dépense 5 000 transport");
        }
        if ("fournisseurs".equals(nav)) {
            return List.of("Qui me doit combien ?", "Produits en rupture", "Bilan du jour");
        }
        return List.of(
            "Faire une vente",
            "Qui me doit combien ?",
            "Enregistrer une dépense",
            "Bilan du jour"
        );
    }

    public void clearConversation(String conversationId) {
        conversationHistory.remove(conversationId);
        pendingActions.remove(conversationId);
    }

    /**
     * Mode Vocal Universel Haute Vitesse (1 seul appel multimodal direct : Audio -> Outils -> Réponse) :
     * Supprime l'aller-retour supplémentaire de transcription et divise le temps de réponse par 2.5 !
     */
    public ChatResponse processVoiceAudio(VoiceAudioRequest request, String userEmail) {
        String conversationId = request.getConversationId();
        if (conversationId == null || conversationId.isBlank()) {
            conversationId = UUID.randomUUID().toString();
        }
        String apiKey = cleanApiKey();
        if (apiKey.isBlank()) {
            return ChatResponse.builder()
                    .message("Le service vocal Quantis n'est pas encore configuré sur le serveur.")
                    .conversationId(conversationId)
                    .timestamp(Instant.now())
                    .type(ChatResponse.ResponseType.ERROR)
                    .build();
        }

        List<ChatResponse.ExecutedAction> executedActions = new ArrayList<>();
        Map<String, Object> responseData = new LinkedHashMap<>();

        try {
            String rawB64 = request.getAudioBase64().trim();
            int commaIdx = rawB64.indexOf(',');
            if (rawB64.startsWith("data:") && commaIdx > 0) {
                rawB64 = rawB64.substring(commaIdx + 1).trim();
            }

            String cleanMime = (request.getMimeType() != null && !request.getMimeType().isBlank())
                    ? request.getMimeType().split(";")[0].trim().toLowerCase()
                    : "audio/wav";
            if (!cleanMime.startsWith("audio/")) {
                cleanMime = "audio/wav";
            }

            List<Map<String, String>> history = conversationHistory.computeIfAbsent(
                    conversationId, k -> new ArrayList<>());
            if (history.size() > config.getMaxHistoryMessages()) {
                history = new ArrayList<>(history.subList(
                        history.size() - config.getMaxHistoryMessages(), history.size()));
                conversationHistory.put(conversationId, history);
            }

            String shopSnapshot = buildShopSnapshotForPrompt(userEmail);
            String systemPrompt = promptBuilder.buildSystemPrompt(shopSnapshot);

            // Appel multimodal DIRECT en 1 seul round-trip (zéro double latence)
            String reply = callGeminiWithTools(
                    systemPrompt, history, rawB64, cleanMime, userEmail, executedActions, responseData);

            String normReply = reply == null ? "" : reply.replaceAll("[.!?,;:\\s]+$", "").trim();
            if (executedActions.isEmpty() && (normReply.isBlank()
                    || "SILENCE".equalsIgnoreCase(normReply)
                    || "VIDE".equalsIgnoreCase(normReply))) {
                return ChatResponse.builder()
                        .message("Je n'ai pas entendu de parole claire. Parlez un peu plus près du micro ou réessayez.")
                        .conversationId(conversationId)
                        .timestamp(Instant.now())
                        .type(ChatResponse.ResponseType.TEXT)
                        .data(Map.of("awaitingReply", true, "transcript", ""))
                        .build();
            }

            if (reply != null && reply.contains("[FIN_CONVERSATION]")) {
                reply = reply.replace("[FIN_CONVERSATION]", "").trim();
                responseData.put("endConversation", true);
                responseData.put("awaitingReply", false);
            }

            history.add(Map.of("role", "user", "content", "[Commande vocale]"));
            history.add(Map.of("role", "assistant", "content", reply != null ? reply : ""));

            // Déclencher la redirection visuelle en direct vers l'onglet concerné dès qu'un outil métier cible a réussi
            ChatResponse.ExecutedAction lastTargetAction = null;
            for (int idx = executedActions.size() - 1; idx >= 0; idx--) {
                ChatResponse.ExecutedAction act = executedActions.get(idx);
                if (act.isSuccess() && act.getResult() != null && !act.getResult().isBlank()
                        && !"search_products".equals(act.getDescription())) {
                    lastTargetAction = act;
                    break;
                }
            }
            if (lastTargetAction != null) {
                responseData.put("navigateModule", lastTargetAction.getResult());
                responseData.put("autoNavigate", true);
                responseData.put("proofTitle", lastTargetAction.getName());
                responseData.put("awaitingReply", false);
            } else {
                boolean awaiting = Boolean.TRUE.equals(responseData.get("awaitingReply"));
                Object navMod = responseData.get("navigateModule");
                if (!awaiting && navMod != null && !navMod.toString().isBlank() && !executedActions.isEmpty()) {
                    ChatResponse.ExecutedAction lastOk = null;
                    for (int idx = executedActions.size() - 1; idx >= 0; idx--) {
                        if (executedActions.get(idx).isSuccess()) {
                            lastOk = executedActions.get(idx);
                            break;
                        }
                    }
                    if (lastOk != null) {
                        responseData.put("autoNavigate", true);
                        responseData.put("proofTitle", lastOk.getName());
                    }
                }
            }

            List<String> suggestions = generateSuggestions("", responseData);

            return ChatResponse.builder()
                    .message(reply)
                    .conversationId(conversationId)
                    .timestamp(Instant.now())
                    .type(executedActions.isEmpty() ? ChatResponse.ResponseType.TEXT : ChatResponse.ResponseType.ACTION_RESULT)
                    .actions(executedActions.isEmpty() ? null : executedActions)
                    .data(responseData.isEmpty() ? null : responseData)
                    .suggestions(suggestions)
                    .build();
        } catch (Exception e) {
            log.error("Erreur traitement audio vocal direct: {}", e.getMessage(), e);
            String errMsg = e.getMessage() != null ? e.getMessage() : "";
            String userFriendly;
            if (errMsg.contains("HTTP 401") || errMsg.contains("HTTP 403") || errMsg.contains("API_KEY")) {
                userFriendly = "Clé du service vocal IA refusée. Vérifiez la configuration serveur.";
            } else if (errMsg.contains("HTTP 429")) {
                userFriendly = "Service vocal momentanément saturé. Réessayez dans quelques secondes.";
            } else if (errMsg.contains("HTTP 400")) {
                userFriendly = "Transcription audio impossible. Parlez un peu plus près du micro ou réessayez.";
            } else {
                userFriendly = "Désolé, je n'ai pas pu transcrire l'audio. Réessayez ou tapez votre demande.";
            }
            return ChatResponse.builder()
                    .message(userFriendly)
                    .conversationId(conversationId)
                    .timestamp(Instant.now())
                    .type(ChatResponse.ResponseType.ERROR)
                    .build();
        }
    }

    private String transcribeAudioWithGemini(String base64Audio, String mimeType, String apiKey) throws Exception {
        String activeModel = resolveGeminiModel();
        String url = "https://generativelanguage.googleapis.com/v1beta/models/"
                + activeModel + ":generateContent";

        ObjectNode body = objectMapper.createObjectNode();
        ArrayNode contents = objectMapper.createArrayNode();
        ObjectNode userTurn = objectMapper.createObjectNode();
        userTurn.put("role", "user");
        ArrayNode parts = objectMapper.createArrayNode();

        ObjectNode textPart = objectMapper.createObjectNode();
        textPart.put("text",
                "Transcris fidèlement en français ce que dit ce commerçant au Burkina Faso (contexte boutique : "
                + "Quantis, FCFA, Orange Money, Wave, Moov Money, SONABEL, ONEA, ventes, crédits, dépenses, stock). "
                + "Si l'audio ne contient aucune parole intelligible (silence ou bruit de fond uniquement), réponds exactement : VIDE. "
                + "Sinon retourne UNIQUEMENT la phrase prononcée en français, sans guillemets, sans préfixe ni explication.");
        parts.add(textPart);

        ObjectNode audioPart = objectMapper.createObjectNode();
        ObjectNode inlineData = objectMapper.createObjectNode();
        inlineData.put("mime_type", mimeType);
        inlineData.put("data", base64Audio);
        audioPart.set("inline_data", inlineData);
        parts.add(audioPart);

        userTurn.set("parts", parts);
        contents.add(userTurn);
        body.set("contents", contents);

        ObjectNode genConfig = objectMapper.createObjectNode();
        genConfig.put("temperature", 0.0);
        genConfig.put("maxOutputTokens", 256);
        body.set("generationConfig", genConfig);

        String responseJson;
        try {
            responseJson = httpPostWithHeader(url, body.toString(), "x-goog-api-key", apiKey);
        } catch (RuntimeException ex) {
            if (ex.getMessage() != null && (ex.getMessage().contains("503") || ex.getMessage().contains("500") || ex.getMessage().contains("429") || ex.getMessage().contains("404"))
                    && !"gemini-3-flash-preview".equals(activeModel)) {
                url = "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-flash-preview:generateContent";
                responseJson = httpPostWithHeader(url, body.toString(), "x-goog-api-key", apiKey);
            } else {
                throw ex;
            }
        }

        JsonNode root = objectMapper.readTree(responseJson);
        String text = extractTextResponse(root);
        if (text == null) return "";
        return text.replaceAll("^[\"«»'\\s]+|[\"«»'\\s]+$", "").trim();
    }

    /**
     * Synthèse vocale neurale naturelle en français via Gemini Flash Lite TTS.
     * Retourne un Map { audioBase64, mimeType } (audio/wav), ou vide si indisponible
     * afin que le client bascule de façon transparente sur la voix navigateur.
     */
    public Map<String, String> synthesizeNaturalSpeech(String rawText, String requestedVoice) {
        String apiKey = cleanApiKey();
        if (apiKey.isBlank() || rawText == null || rawText.isBlank()) {
            return Map.of();
        }

        String spoken = prepareTextForNaturalTts(rawText);
        if (spoken.isBlank()) {
            return Map.of();
        }

        String voice = (requestedVoice != null && !requestedVoice.isBlank()
                && requestedVoice.matches("[A-Za-z]{2,24}"))
                ? requestedVoice.trim()
                : "Aoede";

        String cacheKey = voice + "|" + spoken;
        Map<String, String> cached = ttsCache.get(cacheKey);
        if (cached != null) {
            return cached;
        }

        ObjectNode body = objectMapper.createObjectNode();
        ArrayNode contents = objectMapper.createArrayNode();
        ObjectNode userTurn = objectMapper.createObjectNode();
        ArrayNode parts = objectMapper.createArrayNode();
        ObjectNode textPart = objectMapper.createObjectNode();
        textPart.put("text", spoken);
        parts.add(textPart);
        userTurn.set("parts", parts);
        contents.add(userTurn);
        body.set("contents", contents);

        ObjectNode genConfig = objectMapper.createObjectNode();
        ArrayNode modalities = objectMapper.createArrayNode();
        modalities.add("AUDIO");
        genConfig.set("responseModalities", modalities);

        ObjectNode speechConfig = objectMapper.createObjectNode();
        ObjectNode voiceConfig = objectMapper.createObjectNode();
        ObjectNode prebuilt = objectMapper.createObjectNode();
        prebuilt.put("voiceName", voice);
        voiceConfig.set("prebuiltVoiceConfig", prebuilt);
        speechConfig.set("voiceConfig", voiceConfig);
        genConfig.set("speechConfig", speechConfig);
        body.set("generationConfig", genConfig);

        String[] ttsModels = new String[] {
                "gemini-3.8-flash-lite-tts",
                "gemini-3.8-flash-tts"
        };

        for (String model : ttsModels) {
            try {
                String url = "https://generativelanguage.googleapis.com/v1beta/models/" + model + ":generateContent";
                HttpRequest req = HttpRequest.newBuilder()
                        .uri(URI.create(url))
                        .header("Content-Type", "application/json")
                        .header("x-goog-api-key", apiKey)
                        .timeout(Duration.ofSeconds(14))
                        .POST(HttpRequest.BodyPublishers.ofString(body.toString()))
                        .build();
                HttpResponse<String> resp = httpClient.send(req, HttpResponse.BodyHandlers.ofString());
                if (resp.statusCode() >= 400) {
                    log.warn("TTS {} indisponible (HTTP {})", model, resp.statusCode());
                    continue;
                }

                JsonNode root = objectMapper.readTree(resp.body());
                JsonNode resParts = root.path("candidates").path(0).path("content").path("parts");
                if (resParts.isArray()) {
                    for (JsonNode p : resParts) {
                        JsonNode inline = p.path("inlineData");
                        if (!inline.isMissingNode() && inline.has("data")) {
                            String audioB64 = inline.path("data").asText("");
                            String mime = inline.path("mimeType").asText("audio/wav");
                            if (!audioB64.isBlank()) {
                                // Si le modèle renvoie du PCM brut L16, l'envelopper proprement en WAV 24 kHz mono
                                if (mime.toLowerCase().contains("l16") || mime.toLowerCase().contains("pcm")) {
                                    byte[] pcm = Base64.getDecoder().decode(audioB64);
                                    audioB64 = Base64.getEncoder().encodeToString(wrapPcm16AsWav(pcm, 24000));
                                    mime = "audio/wav";
                                }
                                Map<String, String> out = Map.of(
                                        "audioBase64", audioB64,
                                        "mimeType", mime
                                );
                                ttsCache.put(cacheKey, out);
                                return out;
                            }
                        }
                    }
                }
            } catch (Exception ex) {
                log.warn("Erreur TTS {}: {}", model, ex.getMessage());
            }
        }
        return Map.of();
    }

    private String prepareTextForNaturalTts(String raw) {
        String clean = stripEmojis(raw)
                .replaceAll("[*_#`~>|]", " ")
                .replaceAll("\\[([^\\]]+)\\]\\([^)]+\\)", "$1")
                .replaceAll("\\s+", " ")
                .trim();
        if (clean.length() <= 420) {
            return clean;
        }
        String cut = clean.substring(0, 420);
        int lastPunct = Math.max(cut.lastIndexOf('.'), Math.max(cut.lastIndexOf('!'), cut.lastIndexOf('?')));
        if (lastPunct >= 120) {
            return cut.substring(0, lastPunct + 1).trim();
        }
        return cut.trim();
    }

    private byte[] wrapPcm16AsWav(byte[] pcmData, int sampleRate) {
        int dataSize = pcmData.length;
        int totalSize = 36 + dataSize;
        byte[] wav = new byte[44 + dataSize];
        wav[0] = 'R'; wav[1] = 'I'; wav[2] = 'F'; wav[3] = 'F';
        writeIntLE(wav, 4, totalSize);
        wav[8] = 'W'; wav[9] = 'A'; wav[10] = 'V'; wav[11] = 'E';
        wav[12] = 'f'; wav[13] = 'm'; wav[14] = 't'; wav[15] = ' ';
        writeIntLE(wav, 16, 16);
        writeShortLE(wav, 20, 1); // PCM
        writeShortLE(wav, 22, 1); // Mono
        writeIntLE(wav, 24, sampleRate);
        writeIntLE(wav, 28, sampleRate * 2);
        writeShortLE(wav, 32, 2);
        writeShortLE(wav, 34, 16);
        wav[36] = 'd'; wav[37] = 'a'; wav[38] = 't'; wav[39] = 'a';
        writeIntLE(wav, 40, dataSize);
        System.arraycopy(pcmData, 0, wav, 44, dataSize);
        return wav;
    }

    private void writeIntLE(byte[] buf, int offset, int val) {
        buf[offset] = (byte) (val & 0xFF);
        buf[offset + 1] = (byte) ((val >> 8) & 0xFF);
        buf[offset + 2] = (byte) ((val >> 16) & 0xFF);
        buf[offset + 3] = (byte) ((val >> 24) & 0xFF);
    }

    private void writeShortLE(byte[] buf, int offset, int val) {
        buf[offset] = (byte) (val & 0xFF);
        buf[offset + 1] = (byte) ((val >> 8) & 0xFF);
    }

    private String httpPost(String url, String jsonBody) throws Exception {
        return httpPostWithHeader(url, jsonBody, null, null);
    }

    private String httpPostWithHeader(String url, String jsonBody, String headerName, String headerValue) throws Exception {
        HttpRequest.Builder builder = HttpRequest.newBuilder()
                .uri(URI.create(url))
                .header("Content-Type", "application/json")
                .timeout(Duration.ofSeconds(config.getTimeoutSeconds()))
                .POST(HttpRequest.BodyPublishers.ofString(jsonBody));
        if (headerName != null && headerValue != null) {
            builder.header(headerName, headerValue);
        }
        HttpResponse<String> response = httpClient.send(builder.build(), HttpResponse.BodyHandlers.ofString());
        if (response.statusCode() >= 400) {
            log.error("Erreur HTTP {} de l'API LLM: {}", response.statusCode(), response.body());
            throw new RuntimeException("Erreur API LLM (HTTP " + response.statusCode() + ")");
        }
        return response.body();
    }
}
