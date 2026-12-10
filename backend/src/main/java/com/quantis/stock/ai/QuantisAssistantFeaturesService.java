package com.quantis.stock.ai;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.quantis.stock.ai.dto.FlashInventoryApplyRequest;
import com.quantis.stock.ai.dto.InvoiceScanApplyRequest;
import com.quantis.stock.ai.dto.InvoiceScanRequest;
import com.quantis.stock.dto.MouvementRequest;
import com.quantis.stock.dto.ProduitRequest;
import com.quantis.stock.exception.BusinessException;
import com.quantis.stock.model.*;
import com.quantis.stock.model.enums.MotifMouvement;
import com.quantis.stock.model.enums.StatutDocument;
import com.quantis.stock.model.enums.TypeCaisse;
import com.quantis.stock.model.enums.TypeDocument;
import com.quantis.stock.model.enums.TypeMouvement;
import com.quantis.stock.repository.*;
import com.quantis.stock.security.SecurityUtils;
import com.quantis.stock.service.AuditService;
import com.quantis.stock.service.ProduitService;
import com.quantis.stock.service.StockService;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.data.domain.Page;
import org.springframework.data.domain.PageRequest;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.text.DecimalFormat;
import java.text.DecimalFormatSymbols;
import java.time.Duration;
import java.time.LocalDate;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.*;

/**
 * Services métier avancés V2 de Quantis AI :
 * 1. Bilan du soir & message WhatsApp du Patron (Ventes, Bénéfice estimé, Alertes Anti-Vol)
 * 2. Inventaire Éclair 5 produits (contrôle rapide anti-coupage)
 * 3. Scanner IA de facture fournisseur (Gemini Vision + matching catalogue + entrée en stock)
 */
@Slf4j
@Service
@RequiredArgsConstructor
public class QuantisAssistantFeaturesService {

    private final QuantisAiConfig aiConfig;
    private final ObjectMapper objectMapper;
    private final SecurityUtils securityUtils;
    private final UtilisateurRepository utilisateurRepository;
    private final DocumentRepository documentRepository;
    private final MouvementCaisseRepository caisseRepository;
    private final ClientRepository clientRepository;
    private final FournisseurRepository fournisseurRepository;
    private final StockCourantRepository stockCourantRepository;
    private final DepotRepository depotRepository;
    private final ProduitRepository produitRepository;
    private final AuditLogRepository auditLogRepository;
    private final StockService stockService;
    private final ProduitService produitService;
    private final AuditService auditService;

    private final HttpClient httpClient = HttpClient.newBuilder()
            .connectTimeout(Duration.ofSeconds(15))
            .build();

    // ═════════════════════════════════════════════════════════════════════════
    // 1. BILAN DU JOUR & MESSAGE WHATSAPP DU PATRON
    // ═════════════════════════════════════════════════════════════════════════

    @Transactional(readOnly = true)
    public Map<String, Object> getDailyBrief(String userEmail) {
        Utilisateur user = utilisateurRepository.findByEmail(userEmail).orElse(null);
        Entreprise ent = resolveEntreprise(user);
        Long entId = ent != null ? ent.getId() : securityUtils.getCurrentEntrepriseId();
        boolean isSuperAdmin = securityUtils.isSuperAdmin();
        LocalDate today = LocalDate.now();

        // 1. Ventes validées du jour & calcul du bénéfice brut sur marchandises vendues
        List<Document> docsJour = (!isSuperAdmin && entId != null)
                ? documentRepository.findByEntrepriseIdAndDateDocumentBetweenAndStatut(entId, today, today, StatutDocument.VALIDE)
                : documentRepository.findByDateDocumentBetweenAndStatut(today, today, StatutDocument.VALIDE);

        BigDecimal ventesJour = BigDecimal.ZERO;
        BigDecimal margeBruteJour = BigDecimal.ZERO;
        int nbVentesJour = 0;

        for (Document d : docsJour) {
            if (d.getType() == TypeDocument.FACTURE) {
                nbVentesJour++;
                BigDecimal ttc = d.getTotalTtc() != null ? d.getTotalTtc() : BigDecimal.ZERO;
                ventesJour = ventesJour.add(ttc);

                if (d.getLignes() != null) {
                    for (LigneDocument l : d.getLignes()) {
                        BigDecimal q = l.getQuantite() != null ? l.getQuantite() : BigDecimal.ZERO;
                        BigDecimal pv = l.getPrixUnitaire() != null ? l.getPrixUnitaire() : BigDecimal.ZERO;
                        BigDecimal pa = (l.getProduit() != null && l.getProduit().getPrixAchat() != null)
                                ? l.getProduit().getPrixAchat()
                                : BigDecimal.ZERO;
                        // Si prixAchat non renseigné (=0), estimer une marge prudente de 20%
                        BigDecimal margeLigne = pa.compareTo(BigDecimal.ZERO) > 0
                                ? pv.subtract(pa).multiply(q)
                                : pv.multiply(q).multiply(new BigDecimal("0.20"));
                        margeBruteJour = margeBruteJour.add(margeLigne);
                    }
                }
            }
        }

        // 2. Encaissements & Dépenses de caisse du jour
        BigDecimal entreesCaisseJour = (!isSuperAdmin && entId != null)
                ? caisseRepository.sumByTypeAndPeriodeAndEntrepriseId(TypeCaisse.ENTREE, today, today, entId)
                : caisseRepository.sumByTypeAndPeriode(TypeCaisse.ENTREE, today, today);
        BigDecimal depensesJour = (!isSuperAdmin && entId != null)
                ? caisseRepository.sumByTypeAndPeriodeAndEntrepriseId(TypeCaisse.SORTIE, today, today, entId)
                : caisseRepository.sumByTypeAndPeriode(TypeCaisse.SORTIE, today, today);
        if (entreesCaisseJour == null) entreesCaisseJour = BigDecimal.ZERO;
        if (depensesJour == null) depensesJour = BigDecimal.ZERO;

        // Si des entrées caisse existent sans facture (ex: règlements directs), s'assurer de refléter l'activité
        BigDecimal beneficeNetEstime = margeBruteJour.subtract(depensesJour).setScale(0, RoundingMode.HALF_UP);

        // 3. Créances clients & Dettes fournisseurs
        BigDecimal creancesClients = (!isSuperAdmin && entId != null)
                ? clientRepository.sumSoldeCreditByEntreprise(entId)
                : clientRepository.sumSoldeCredit();
        if (creancesClients == null) creancesClients = BigDecimal.ZERO;

        List<Client> debiteurs = (!isSuperAdmin && entId != null)
                ? clientRepository.findDebiteursByEntreprise(entId)
                : clientRepository.findDebiteurs();

        BigDecimal dettesFournisseurs = (!isSuperAdmin && entId != null)
                ? fournisseurRepository.sumSoldeDetteByEntreprise(entId)
                : fournisseurRepository.sumSoldeDette();
        if (dettesFournisseurs == null) dettesFournisseurs = BigDecimal.ZERO;

        List<Fournisseur> crediteurs = (!isSuperAdmin && entId != null)
                ? fournisseurRepository.findCrediteursByEntreprise(entId)
                : fournisseurRepository.findCrediteurs();

        // 4. Alertes stock & ruptures
        List<StockCourant> alertesStock = (!isSuperAdmin && entId != null)
                ? stockCourantRepository.findAlertesBassesByEntrepriseId(entId)
                : stockCourantRepository.findAlertesBasses();
        List<StockCourant> rupturesStock = (!isSuperAdmin && entId != null)
                ? stockCourantRepository.findRupturesByEntrepriseId(entId)
                : stockCourantRepository.findRuptures();

        // 5. Détection Anti-Vol : annulations / suppressions du jour dans le Journal d'Audit
        Page<AuditLog> recentAudits = (!isSuperAdmin && entId != null)
                ? auditLogRepository.findByUtilisateurEntrepriseIdOrderByCreatedAtDesc(entId, PageRequest.of(0, 40))
                : auditLogRepository.findAllByOrderByCreatedAtDesc(PageRequest.of(0, 40));

        List<Map<String, Object>> alertesSensibles = new ArrayList<>();
        List<Map<String, Object>> dernieresActions = new ArrayList<>();
        ZoneId zone = ZoneId.systemDefault();

        for (AuditLog al : recentAudits.getContent()) {
            boolean isToday = al.getCreatedAt() != null
                    && al.getCreatedAt().atZone(zone).toLocalDate().equals(today);
            String actor = al.getUtilisateur() != null
                    ? (al.getUtilisateur().getPrenom() + " " + al.getUtilisateur().getNom()).trim()
                    : "Système";
            String timeStr = al.getCreatedAt() != null
                    ? al.getCreatedAt().atZone(zone).toLocalTime().format(DateTimeFormatter.ofPattern("HH:mm"))
                    : "";

            if (dernieresActions.size() < 6) {
                Map<String, Object> item = new LinkedHashMap<>();
                item.put("id", al.getId());
                item.put("action", al.getAction());
                item.put("entite", al.getEntite());
                item.put("details", al.getDetails() != null ? al.getDetails() : "");
                item.put("utilisateur", actor);
                item.put("heure", timeStr);
                dernieresActions.add(item);
            }

            if (isToday && al.getAction() != null) {
                String actUpper = al.getAction().toUpperCase();
                if (actUpper.contains("CANCEL") || actUpper.contains("DELETE") || actUpper.contains("ANNUL")
                        || (actUpper.contains("FLASH_INVENTORY") && al.getDetails() != null && al.getDetails().contains("Écart"))) {
                    Map<String, Object> a = new LinkedHashMap<>();
                    a.put("action", al.getAction());
                    a.put("entite", al.getEntite());
                    a.put("details", al.getDetails() != null ? al.getDetails() : "");
                    a.put("utilisateur", actor);
                    a.put("heure", timeStr);
                    alertesSensibles.add(a);
                }
            }
        }

        // 6. Construire le message WhatsApp du Patron (prêt à envoyer en 1 clic)
        String entNom = ent != null && ent.getNom() != null ? ent.getNom() : "Ma Boutique";
        String dateFr = today.format(DateTimeFormatter.ofPattern("dd/MM/yyyy"));
        StringBuilder wa = new StringBuilder();
        wa.append("📊 *BILAN DU JOUR — ").append(entNom).append("* (").append(dateFr).append(")\n\n");
        wa.append("💰 *Ventes du jour :* ").append(fmtFcfa(ventesJour)).append(" FCFA (").append(nbVentesJour).append(" vente(s))\n");
        wa.append("📈 *Bénéfice net estimé :* ").append(beneficeNetEstime.compareTo(BigDecimal.ZERO) >= 0 ? "+" : "")
          .append(fmtFcfa(beneficeNetEstime)).append(" FCFA\n");
        wa.append("💵 *Encaissements caisse :* ").append(fmtFcfa(entreesCaisseJour)).append(" FCFA\n");
        wa.append("📉 *Dépenses du jour :* ").append(fmtFcfa(depensesJour)).append(" FCFA\n\n");
        wa.append("💳 *Crédits clients à recouvrer :* ").append(fmtFcfa(creancesClients))
          .append(" FCFA (").append(debiteurs.size()).append(" client(s))\n");
        wa.append("🏭 *Dettes fournisseurs :* ").append(fmtFcfa(dettesFournisseurs))
          .append(" FCFA (").append(crediteurs.size()).append(" fournisseur(s))\n");
        wa.append("📦 *Stock :* ").append(rupturesStock.size()).append(" rupture(s), ")
          .append(alertesStock.size()).append(" alerte(s) seuil bas\n");
        if (!alertesSensibles.isEmpty()) {
            wa.append("\n🚨 *Alertes Anti-Coupage (").append(alertesSensibles.size()).append(") :*\n");
            for (int i = 0; i < Math.min(3, alertesSensibles.size()); i++) {
                Map<String, Object> al = alertesSensibles.get(i);
                wa.append("• [").append(al.get("heure")).append("] ").append(al.get("utilisateur"))
                  .append(" — ").append(al.get("details")).append("\n");
            }
        }
        wa.append("\n_Généré en direct par Quantis-Stock_");

        Map<String, Object> result = new LinkedHashMap<>();
        result.put("entrepriseNom", entNom);
        result.put("date", today.toString());
        result.put("ventesJour", ventesJour);
        result.put("nbVentesJour", nbVentesJour);
        result.put("margeBruteJour", margeBruteJour.setScale(0, RoundingMode.HALF_UP));
        result.put("beneficeNetEstime", beneficeNetEstime);
        result.put("entreesCaisseJour", entreesCaisseJour);
        result.put("depensesJour", depensesJour);
        result.put("creancesClients", creancesClients);
        result.put("nbDebiteurs", debiteurs.size());
        result.put("dettesFournisseurs", dettesFournisseurs);
        result.put("nbCrediteurs", crediteurs.size());
        result.put("alertesStock", alertesStock.size());
        result.put("rupturesStock", rupturesStock.size());
        result.put("nbAlertesSensibles", alertesSensibles.size());
        result.put("alertesSensibles", alertesSensibles);
        result.put("dernieresActions", dernieresActions);
        result.put("whatsappMessage", wa.toString());
        result.put("aiConfigured", aiConfig.getApiKey() != null && !aiConfig.getApiKey().isBlank());
        return result;
    }

    // ═════════════════════════════════════════════════════════════════════════
    // 2. INVENTAIRE ÉCLAIR 5 PRODUITS (ANTI-VOL EN 2 MINUTES)
    // ═════════════════════════════════════════════════════════════════════════

    @Transactional(readOnly = true)
    public Map<String, Object> getFlashInventory(String userEmail) {
        Utilisateur user = utilisateurRepository.findByEmail(userEmail).orElse(null);
        Entreprise ent = resolveEntreprise(user);
        Long entId = ent != null ? ent.getId() : securityUtils.getCurrentEntrepriseId();
        boolean isSuperAdmin = securityUtils.isSuperAdmin();

        Depot depot = resolveDepot(user, entId, null);
        List<StockCourant> stocks = (depot != null)
                ? stockCourantRepository.findByDepotId(depot.getId())
                : ((!isSuperAdmin && entId != null)
                    ? stockCourantRepository.findByEntrepriseId(entId)
                    : stockCourantRepository.findAll());

        // Filtrer les produits actifs, privilégier ceux qui ont un stock > 0 puis mélanger aléatoirement
        List<StockCourant> actifs = new ArrayList<>(stocks.stream()
                .filter(sc -> sc.getProduit() != null && Boolean.TRUE.equals(sc.getProduit().getActif()))
                .toList());

        List<StockCourant> positifs = new ArrayList<>(actifs.stream()
                .filter(sc -> sc.getQuantite() != null && sc.getQuantite().compareTo(BigDecimal.ZERO) > 0)
                .toList());

        List<StockCourant> pool = positifs.size() >= 5 ? positifs : actifs;
        Collections.shuffle(pool);

        List<Map<String, Object>> items = new ArrayList<>();
        Set<Long> seenProduitIds = new HashSet<>();
        for (StockCourant sc : pool) {
            if (items.size() >= 5) break;
            if (!seenProduitIds.add(sc.getProduit().getId())) continue;
            Produit p = sc.getProduit();
            Map<String, Object> row = new LinkedHashMap<>();
            row.put("produitId", p.getId());
            row.put("nom", p.getNom());
            row.put("sku", p.getSku());
            row.put("quantiteTheorique", sc.getQuantite() != null ? sc.getQuantite() : BigDecimal.ZERO);
            row.put("prixAchat", p.getPrixAchat() != null ? p.getPrixAchat() : BigDecimal.ZERO);
            row.put("prixVente", p.getPrixVente() != null ? p.getPrixVente() : BigDecimal.ZERO);
            items.add(row);
        }

        // Si le dépôt n'a pas encore de StockCourant, compléter depuis le catalogue de l'entreprise
        if (items.size() < 5) {
            List<Produit> prods = (!isSuperAdmin && entId != null)
                    ? new ArrayList<>(produitRepository.findByEntrepriseIdAndActifTrue(entId))
                    : new ArrayList<>(produitRepository.findByActifTrue());
            Collections.shuffle(prods);
            for (Produit p : prods) {
                if (items.size() >= 5) break;
                if (!seenProduitIds.add(p.getId())) continue;
                Map<String, Object> row = new LinkedHashMap<>();
                row.put("produitId", p.getId());
                row.put("nom", p.getNom());
                row.put("sku", p.getSku());
                row.put("quantiteTheorique", BigDecimal.ZERO);
                row.put("prixAchat", p.getPrixAchat() != null ? p.getPrixAchat() : BigDecimal.ZERO);
                row.put("prixVente", p.getPrixVente() != null ? p.getPrixVente() : BigDecimal.ZERO);
                items.add(row);
            }
        }

        Map<String, Object> out = new LinkedHashMap<>();
        out.put("depotId", depot != null ? depot.getId() : null);
        out.put("depotNom", depot != null ? depot.getNom() : "Dépôt Principal");
        out.put("items", items);
        return out;
    }

    @Transactional
    public Map<String, Object> applyFlashInventory(FlashInventoryApplyRequest req, String userEmail) {
        Utilisateur user = utilisateurRepository.findByEmail(userEmail).orElse(null);
        Entreprise ent = resolveEntreprise(user);
        Long entId = ent != null ? ent.getId() : securityUtils.getCurrentEntrepriseId();
        Depot depot = resolveDepot(user, entId, req.getDepotId());
        if (depot == null) {
            throw new BusinessException("Aucun dépôt actif trouvé pour enregistrer l'inventaire éclair.");
        }

        List<Map<String, Object>> ecarts = new ArrayList<>();
        BigDecimal impactFinancierTotal = BigDecimal.ZERO;
        int nbConformes = 0;

        for (FlashInventoryApplyRequest.CountedItem item : req.getItems()) {
            if (item.getProduitId() == null || item.getQuantitePhysique() == null) continue;
            Produit produit = produitRepository.findById(item.getProduitId()).orElse(null);
            if (produit == null) continue;
            if (!securityUtils.isSuperAdmin() && entId != null && produit.getEntreprise() != null
                    && !produit.getEntreprise().getId().equals(entId)) {
                continue;
            }

            BigDecimal theo = stockCourantRepository
                    .findByProduitIdAndVarianteIsNullAndDepotId(produit.getId(), depot.getId())
                    .map(StockCourant::getQuantite)
                    .orElse(BigDecimal.ZERO);
            BigDecimal phys = item.getQuantitePhysique().max(BigDecimal.ZERO);
            BigDecimal diff = phys.subtract(theo);

            if (diff.compareTo(BigDecimal.ZERO) == 0) {
                nbConformes++;
                continue;
            }

            BigDecimal coutUnit = (produit.getPrixAchat() != null && produit.getPrixAchat().compareTo(BigDecimal.ZERO) > 0)
                    ? produit.getPrixAchat()
                    : (produit.getPrixVente() != null ? produit.getPrixVente() : BigDecimal.ZERO);
            BigDecimal impact = diff.multiply(coutUnit);
            impactFinancierTotal = impactFinancierTotal.add(impact);

            MouvementRequest mvt = MouvementRequest.builder()
                    .produitId(produit.getId())
                    .depotSourceId(depot.getId())
                    .depotDestId(depot.getId())
                    .type(TypeMouvement.AJUSTEMENT)
                    .motif(MotifMouvement.INVENTAIRE)
                    .quantite(phys)
                    .commentaire("Inventaire Éclair 5 produits : théorique " + theo + " → physique " + phys)
                    .build();
            stockService.enregistrerMouvement(mvt, userEmail);

            Map<String, Object> e = new LinkedHashMap<>();
            e.put("produitId", produit.getId());
            e.put("nom", produit.getNom());
            e.put("theorique", theo);
            e.put("physique", phys);
            e.put("ecart", diff);
            e.put("impactFcfa", impact.setScale(0, RoundingMode.HALF_UP));
            ecarts.add(e);
        }

        String entNom = ent != null && ent.getNom() != null ? ent.getNom() : "Ma Boutique";
        StringBuilder wa = new StringBuilder();
        if (ecarts.isEmpty()) {
            wa.append("✅ *INVENTAIRE ÉCLAIR — ").append(entNom).append("*\n")
              .append("Contrôle rapide (").append(depot.getNom()).append(") : ")
              .append(nbConformes).append(" article(s) 100 % conformes ce soir !");
            auditService.logAction("FLASH_INVENTORY", "Stock", depot.getId(),
                    "Inventaire éclair conforme (" + nbConformes + " articles vérifiés)");
        } else {
            wa.append("🚨 *ALERTE INVENTAIRE ÉCLAIR — ").append(entNom).append("*\n")
              .append("Dépôt : ").append(depot.getNom()).append("\n")
              .append("Écarts détectés : *").append(ecarts.size()).append(" article(s)*\n")
              .append("Impact financier : *").append(fmtFcfa(impactFinancierTotal)).append(" FCFA*\n\n");
            for (Map<String, Object> e : ecarts) {
                wa.append("• ").append(e.get("nom")).append(" : ")
                  .append(e.get("physique")).append(" comptés (attendus : ").append(e.get("theorique"))
                  .append(") → ").append(e.get("ecart")).append(" (").append(fmtFcfa((BigDecimal) e.get("impactFcfa"))).append(" F)\n");
            }
            wa.append("\n_Contrôle anti-coupage Quantis-Stock_");
            auditService.logAction("FLASH_INVENTORY", "Stock", depot.getId(),
                    "Écart détecté (" + ecarts.size() + " article(s), " + fmtFcfa(impactFinancierTotal) + " FCFA)");
        }

        Map<String, Object> res = new LinkedHashMap<>();
        res.put("depotNom", depot.getNom());
        res.put("nbConformes", nbConformes);
        res.put("nbEcarts", ecarts.size());
        res.put("ecarts", ecarts);
        res.put("impactFinancierTotal", impactFinancierTotal.setScale(0, RoundingMode.HALF_UP));
        res.put("whatsappAlertMessage", wa.toString());
        return res;
    }

    // ═════════════════════════════════════════════════════════════════════════
    // 3. SCANNER IA DE FACTURE FOURNISSEUR (GEMINI VISION + APPLY)
    // ═════════════════════════════════════════════════════════════════════════

    @Transactional(readOnly = true)
    public Map<String, Object> scanSupplierInvoice(InvoiceScanRequest req, String userEmail) {
        Utilisateur user = utilisateurRepository.findByEmail(userEmail).orElse(null);
        Entreprise ent = resolveEntreprise(user);
        Long entId = ent != null ? ent.getId() : securityUtils.getCurrentEntrepriseId();
        boolean isSuperAdmin = securityUtils.isSuperAdmin();

        List<Produit> catalogue = (!isSuperAdmin && entId != null)
                ? produitRepository.findByEntrepriseIdAndActifTrue(entId)
                : produitRepository.findByActifTrue();

        if (aiConfig.getApiKey() == null || aiConfig.getApiKey().isBlank()) {
            Map<String, Object> fallback = new LinkedHashMap<>();
            fallback.put("aiConfigured", false);
            fallback.put("fournisseurNom", "");
            fallback.put("numeroDocument", "");
            fallback.put("lignes", List.of());
            fallback.put("message", "La clé API Gemini (QUANTIS_AI_API_KEY) n'est pas encore renseignée sur le serveur. Vous pouvez quand même ajouter vos articles ci-dessous pour une entrée rapide en stock + dette fournisseur.");
            return fallback;
        }

        try {
            String cleanBase64 = req.getImageBase64().trim();
            if (cleanBase64.contains(",")) {
                cleanBase64 = cleanBase64.substring(cleanBase64.indexOf(",") + 1);
            }
            String mime = (req.getMimeType() != null && !req.getMimeType().isBlank()) ? req.getMimeType() : "image/jpeg";

            String prompt = """
                    Tu es un assistant comptable expert pour les commerces d'Afrique de l'Ouest (FCFA).
                    Analyse cette image de facture, reçu ou bon de livraison fournisseur et extrais STRICTEMENT un objet JSON valide (sans markdown ```json, uniquement du JSON brut) au format suivant :
                    {
                      "fournisseurNom": "Nom du fournisseur si visible, sinon chaîne vide",
                      "fournisseurTelephone": "Téléphone si visible, sinon chaîne vide",
                      "numeroDocument": "Numéro de facture/BL si visible, sinon chaîne vide",
                      "lignes": [
                        {
                          "designation": "Nom clair de l'article",
                          "quantite": 10,
                          "prixAchat": 4500
                        }
                      ]
                    }
                    Règles :
                    - "prixAchat" doit être le prix UNITAIRE en FCFA (nombre pur sans espace ni devise). Si seul le total de ligne est visible, divise par la quantité.
                    - Si une ligne est illisible, ignore-la.
                    - Réponds UNIQUEMENT par l'objet JSON.
                    """;

            String url = "https://generativelanguage.googleapis.com/v1beta/models/"
                    + aiConfig.getModel() + ":generateContent";

            ObjectNode body = objectMapper.createObjectNode();
            ArrayNode contents = objectMapper.createArrayNode();
            ObjectNode content = objectMapper.createObjectNode();
            content.put("role", "user");
            ArrayNode parts = objectMapper.createArrayNode();

            ObjectNode textPart = objectMapper.createObjectNode();
            textPart.put("text", prompt);
            parts.add(textPart);

            ObjectNode imgPart = objectMapper.createObjectNode();
            ObjectNode inlineData = objectMapper.createObjectNode();
            inlineData.put("mime_type", mime);
            inlineData.put("data", cleanBase64);
            imgPart.set("inline_data", inlineData);
            parts.add(imgPart);

            content.set("parts", parts);
            contents.add(content);
            body.set("contents", contents);

            ObjectNode genCfg = objectMapper.createObjectNode();
            genCfg.put("temperature", 0.1);
            genCfg.put("maxOutputTokens", 2048);
            body.set("generationConfig", genCfg);

            HttpRequest httpReq = HttpRequest.newBuilder()
                    .uri(URI.create(url))
                    .header("Content-Type", "application/json")
                    .header("x-goog-api-key", aiConfig.getApiKey())
                    .timeout(Duration.ofSeconds(45))
                    .POST(HttpRequest.BodyPublishers.ofString(body.toString()))
                    .build();

            HttpResponse<String> resp = httpClient.send(httpReq, HttpResponse.BodyHandlers.ofString());
            if (resp.statusCode() >= 400) {
                log.error("Gemini Vision HTTP {}: {}", resp.statusCode(), resp.body());
                throw new BusinessException("Le service d'analyse photo IA a retourné une erreur (" + resp.statusCode() + ").");
            }

            JsonNode root = objectMapper.readTree(resp.body());
            String rawText = root.path("candidates").path(0).path("content").path("parts").path(0).path("text").asText("");
            String jsonText = extractJsonObject(rawText);
            JsonNode extracted = objectMapper.readTree(jsonText);

            List<Map<String, Object>> matchedLines = new ArrayList<>();
            JsonNode lignesNode = extracted.path("lignes");
            if (lignesNode.isArray()) {
                for (JsonNode ln : lignesNode) {
                    String designation = ln.path("designation").asText("").trim();
                    if (designation.isEmpty()) continue;
                    BigDecimal qte = BigDecimal.valueOf(ln.path("quantite").asDouble(1.0));
                    if (qte.compareTo(BigDecimal.ZERO) <= 0) qte = BigDecimal.ONE;
                    BigDecimal pa = BigDecimal.valueOf(ln.path("prixAchat").asDouble(0.0)).setScale(0, RoundingMode.HALF_UP);

                    Produit match = findBestProductMatch(designation, catalogue);
                    Map<String, Object> row = new LinkedHashMap<>();
                    row.put("designation", match != null ? match.getNom() : designation);
                    row.put("quantite", qte);
                    row.put("prixAchat", pa.compareTo(BigDecimal.ZERO) > 0 ? pa : (match != null && match.getPrixAchat() != null ? match.getPrixAchat() : BigDecimal.ZERO));
                    row.put("prixVente", match != null && match.getPrixVente() != null ? match.getPrixVente() : pa.multiply(new BigDecimal("1.20")).setScale(0, RoundingMode.HALF_UP));
                    row.put("produitId", match != null ? match.getId() : null);
                    row.put("matched", match != null);
                    matchedLines.add(row);
                }
            }

            Map<String, Object> out = new LinkedHashMap<>();
            out.put("aiConfigured", true);
            out.put("fournisseurNom", extracted.path("fournisseurNom").asText("").trim());
            out.put("fournisseurTelephone", extracted.path("fournisseurTelephone").asText("").trim());
            out.put("numeroDocument", extracted.path("numeroDocument").asText("").trim());
            out.put("lignes", matchedLines);
            out.put("message", matchedLines.isEmpty()
                    ? "Aucun article lisible détecté sur cette image. Essayez avec une photo plus nette ou complétez les lignes ci-dessous."
                    : matchedLines.size() + " article(s) détecté(s) automatiquement ! Vérifiez puis validez en 1 clic.");
            return out;
        } catch (BusinessException be) {
            throw be;
        } catch (Exception e) {
            log.error("Erreur scanSupplierInvoice: {}", e.getMessage(), e);
            throw new BusinessException("Impossible d'analyser cette photo pour le moment : " + e.getMessage());
        }
    }

    @Transactional
    public Map<String, Object> applyScannedInvoice(InvoiceScanApplyRequest req, String userEmail) {
        Utilisateur user = utilisateurRepository.findByEmail(userEmail).orElse(null);
        Entreprise ent = resolveEntreprise(user);
        Long entId = ent != null ? ent.getId() : securityUtils.getCurrentEntrepriseId();
        Depot depot = resolveDepot(user, entId, req.getDepotId());
        if (depot == null) {
            throw new BusinessException("Aucun dépôt actif trouvé pour réceptionner la marchandise.");
        }

        BigDecimal totalFacture = BigDecimal.ZERO;
        int nbArticlesAjoutes = 0;
        int nbProduitsCrees = 0;
        List<String> resumes = new ArrayList<>();

        for (InvoiceScanApplyRequest.ScannedLine line : req.getLignes()) {
            if (line.getDesignation() == null || line.getDesignation().isBlank()) continue;
            BigDecimal qte = line.getQuantite() != null ? line.getQuantite() : BigDecimal.ZERO;
            if (qte.compareTo(BigDecimal.ZERO) <= 0) continue;

            Produit produit = null;
            if (line.getProduitId() != null) {
                produit = produitRepository.findById(line.getProduitId()).orElse(null);
                if (produit != null && !securityUtils.isSuperAdmin() && entId != null
                        && produit.getEntreprise() != null && !produit.getEntreprise().getId().equals(entId)) {
                    produit = null;
                }
            }

            BigDecimal prixAchat = line.getPrixAchat() != null ? line.getPrixAchat() : BigDecimal.ZERO;
            BigDecimal prixVente = (line.getPrixVente() != null && line.getPrixVente().compareTo(BigDecimal.ZERO) > 0)
                    ? line.getPrixVente()
                    : (prixAchat.compareTo(BigDecimal.ZERO) > 0
                        ? prixAchat.multiply(new BigDecimal("1.20")).setScale(0, RoundingMode.HALF_UP)
                        : BigDecimal.valueOf(1000));

            if (produit == null) {
                // Chercher dans le catalogue du tenant avant de créer
                List<Produit> found = (entId != null)
                        ? produitRepository.searchByEntreprise(entId, line.getDesignation().trim(), PageRequest.of(0, 3)).getContent()
                        : produitRepository.search(line.getDesignation().trim(), PageRequest.of(0, 3)).getContent();
                if (!found.isEmpty()) {
                    produit = found.get(0);
                } else {
                    String clean = line.getDesignation().replaceAll("[^a-zA-Z0-9]", "").toUpperCase();
                    if (clean.length() > 6) clean = clean.substring(0, 6);
                    if (clean.isEmpty()) clean = "ART";
                    String sku = clean + "-" + (100 + new Random().nextInt(900));
                    produit = produitService.create(ProduitRequest.builder()
                            .nom(line.getDesignation().trim())
                            .sku(sku)
                            .prixAchat(prixAchat)
                            .prixVente(prixVente)
                            .seuilAlerte(5)
                            .build());
                    nbProduitsCrees++;
                }
            }

            String refDoc = (req.getNumeroDocument() != null && !req.getNumeroDocument().isBlank())
                    ? req.getNumeroDocument().trim()
                    : "SCAN-" + LocalDate.now();
            MouvementRequest mvt = MouvementRequest.builder()
                    .produitId(produit.getId())
                    .depotDestId(depot.getId())
                    .type(TypeMouvement.ENTREE)
                    .motif(MotifMouvement.ACHAT)
                    .quantite(qte)
                    .reference(refDoc)
                    .commentaire("Scan Facture Fournisseur "
                            + (req.getFournisseurNom() != null && !req.getFournisseurNom().isBlank() ? req.getFournisseurNom() : ""))
                    .build();
            stockService.enregistrerMouvement(mvt, userEmail);

            totalFacture = totalFacture.add(prixAchat.multiply(qte));
            nbArticlesAjoutes++;
            resumes.add("+" + qte.stripTrailingZeros().toPlainString() + " " + produit.getNom());
        }

        Fournisseur fournisseurMaj = null;
        if (req.isEnregistrerDette() && req.getFournisseurNom() != null && !req.getFournisseurNom().isBlank()
                && totalFacture.compareTo(BigDecimal.ZERO) > 0) {
            String fNom = req.getFournisseurNom().trim();
            List<Fournisseur> matches = (entId != null)
                    ? fournisseurRepository.searchByEntreprise(entId, fNom, PageRequest.of(0, 3)).getContent()
                    : fournisseurRepository.search(fNom, PageRequest.of(0, 3)).getContent();
            if (!matches.isEmpty()) {
                fournisseurMaj = matches.get(0);
            } else {
                fournisseurMaj = Fournisseur.builder()
                        .entreprise(ent)
                        .nom(fNom)
                        .telephone(req.getFournisseurTelephone() != null && !req.getFournisseurTelephone().isBlank()
                                ? req.getFournisseurTelephone().trim() : null)
                        .soldeDette(BigDecimal.ZERO)
                        .actif(true)
                        .build();
            }
            BigDecimal prevDette = fournisseurMaj.getSoldeDette() != null ? fournisseurMaj.getSoldeDette() : BigDecimal.ZERO;
            fournisseurMaj.setSoldeDette(prevDette.add(totalFacture));
            fournisseurMaj = fournisseurRepository.save(fournisseurMaj);
        }

        auditService.logAction("SCAN_INVOICE", "Stock", depot.getId(),
                "Scan facture fournisseur (" + nbArticlesAjoutes + " ligne(s), " + fmtFcfa(totalFacture) + " FCFA)"
                        + (fournisseurMaj != null ? " — Dette " + fournisseurMaj.getNom() : ""));

        Map<String, Object> out = new LinkedHashMap<>();
        out.put("nbArticlesAjoutes", nbArticlesAjoutes);
        out.put("nbProduitsCrees", nbProduitsCrees);
        out.put("totalFacture", totalFacture.setScale(0, RoundingMode.HALF_UP));
        out.put("depotNom", depot.getNom());
        out.put("fournisseurNom", fournisseurMaj != null ? fournisseurMaj.getNom() : null);
        out.put("nouvelleDetteFournisseur", fournisseurMaj != null ? fournisseurMaj.getSoldeDette() : null);
        out.put("resumes", resumes);
        return out;
    }

    // ═════════════════════════════════════════════════════════════════════════
    // HELPERS
    // ═════════════════════════════════════════════════════════════════════════

    private Entreprise resolveEntreprise(Utilisateur user) {
        if (user != null && user.getEntreprise() != null) return user.getEntreprise();
        return securityUtils.getCurrentEntreprise().orElse(null);
    }

    private Depot resolveDepot(Utilisateur user, Long entId, Long requestedDepotId) {
        if (requestedDepotId != null) {
            return depotRepository.findById(requestedDepotId).orElse(null);
        }
        if (user != null && user.getDepot() != null) {
            return user.getDepot();
        }
        List<Depot> depots = entId != null
                ? depotRepository.findByEntrepriseIdAndEstActifTrue(entId)
                : depotRepository.findByEstActifTrue();
        return depots.stream().findFirst().orElse(null);
    }

    private Produit findBestProductMatch(String designation, List<Produit> catalogue) {
        String norm = normalize(designation);
        if (norm.isEmpty()) return null;
        String[] tokens = norm.split("\\s+");

        Produit best = null;
        int bestScore = 0;
        for (Produit p : catalogue) {
            if (p.getNom() == null) continue;
            String pNorm = normalize(p.getNom());
            if (pNorm.equals(norm)) return p;
            if (pNorm.contains(norm) || norm.contains(pNorm)) {
                return p;
            }
            int score = 0;
            for (String tok : tokens) {
                if (tok.length() >= 3 && pNorm.contains(tok)) score++;
            }
            if (score > bestScore && score >= 1) {
                bestScore = score;
                best = p;
            }
        }
        return best;
    }

    private String normalize(String s) {
        if (s == null) return "";
        return java.text.Normalizer.normalize(s, java.text.Normalizer.Form.NFD)
                .replaceAll("\\p{M}", "")
                .toLowerCase()
                .replaceAll("[^a-z0-9\\s]", " ")
                .trim();
    }

    private String extractJsonObject(String raw) {
        String s = raw.trim();
        int start = s.indexOf('{');
        int end = s.lastIndexOf('}');
        if (start >= 0 && end > start) {
            return s.substring(start, end + 1);
        }
        return "{}";
    }

    public static String fmtFcfa(BigDecimal amount) {
        if (amount == null) return "0";
        DecimalFormatSymbols sym = new DecimalFormatSymbols(Locale.FRENCH);
        sym.setGroupingSeparator(' ');
        DecimalFormat df = new DecimalFormat("#,##0", sym);
        return df.format(amount.setScale(0, RoundingMode.HALF_UP));
    }
}

