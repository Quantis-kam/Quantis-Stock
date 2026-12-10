package com.quantis.stock.ai;

import com.quantis.stock.ai.dto.ChatRequest;
import com.quantis.stock.ai.dto.ChatResponse;
import com.quantis.stock.dto.PosSaleRequest;
import com.quantis.stock.dto.PosSaleResponse;
import com.quantis.stock.model.*;
import com.quantis.stock.repository.*;
import com.quantis.stock.security.SecurityUtils;
import com.quantis.stock.service.*;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.springframework.data.domain.PageImpl;
import org.springframework.data.domain.Pageable;

import java.math.BigDecimal;
import java.util.List;
import java.util.Map;
import java.util.Optional;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.*;
import static org.mockito.Mockito.*;

@ExtendWith(MockitoExtension.class)
class QuantisAiV2Test {

    @Mock private DashboardService dashboardService;
    @Mock private StockService stockService;
    @Mock private ProduitService produitService;
    @Mock private DocumentService documentService;
    @Mock private ComptabiliteService comptabiliteService;
    @Mock private QuantisAssistantFeaturesService featuresService;
    @Mock private ProduitRepository produitRepository;
    @Mock private DepotRepository depotRepository;
    @Mock private ClientRepository clientRepository;
    @Mock private FournisseurRepository fournisseurRepository;
    @Mock private UtilisateurRepository utilisateurRepository;
    @Mock private EntrepriseRepository entrepriseRepository;
    @Mock private SecurityUtils securityUtils;

    private QuantisAiService aiService;

    @BeforeEach
    void setUp() {
        ObjectMapper mapper = new ObjectMapper();
        QuantisAiConfig cfg = new QuantisAiConfig();
        cfg.setEnabled(true);
        cfg.setProvider("gemini");
        cfg.setApiKey(""); // Force le moteur expert local déterministe V2

        QuantisPromptBuilder promptBuilder = new QuantisPromptBuilder(dashboardService);
        QuantisToolExecutor executor = new QuantisToolExecutor(
                dashboardService, stockService, produitService, documentService,
                comptabiliteService, featuresService, produitRepository, depotRepository,
                clientRepository, fournisseurRepository, utilisateurRepository, entrepriseRepository, securityUtils, mapper
        );
        aiService = new QuantisAiService(cfg, promptBuilder, executor, mapper);
    }

    @Test
    void testQuiMeDoitCombienRetourneDebiteursEtModuleCredits() {
        when(securityUtils.getCurrentEntrepriseId()).thenReturn(1L);
        when(securityUtils.isSuperAdmin()).thenReturn(false);
        Client c = Client.builder().id(10L).nom("Moussa Ouédraogo").telephone("+226 70 44 12 88").soldeCredit(BigDecimal.valueOf(14500)).build();
        when(clientRepository.findDebiteursByEntreprise(1L)).thenReturn(List.of(c));

        ChatRequest req = new ChatRequest();
        req.setMessage("Qui me doit combien aujourd'hui ?");
        ChatResponse resp = aiService.chat(req, "patron@test.bf");

        assertTrue(resp.getMessage().contains("Moussa Ouédraogo"));
        assertTrue(resp.getMessage().contains("14 500") || resp.getMessage().contains("14\u202f500"));
        assertEquals("credits", resp.getData().get("navigateModule"));
    }

    @Test
    void testJeDoisCombienAQuiRetourneFournisseurs() {
        when(securityUtils.getCurrentEntrepriseId()).thenReturn(1L);
        when(securityUtils.isSuperAdmin()).thenReturn(false);
        Fournisseur f = Fournisseur.builder().id(5L).nom("CIMAF Burkina").telephone("+226 25 38 40 50").soldeDette(BigDecimal.valueOf(350000)).build();
        when(fournisseurRepository.findCrediteursByEntreprise(1L)).thenReturn(List.of(f));

        ChatRequest req = new ChatRequest();
        req.setMessage("Je dois combien à quel fournisseur ?");
        ChatResponse resp = aiService.chat(req, "patron@test.bf");

        assertTrue(resp.getMessage().contains("CIMAF Burkina"));
        assertEquals("fournisseurs", resp.getData().get("navigateModule"));
    }

    @Test
    void testDepenseVocaleEnregistreSortieCaisse() {
        when(comptabiliteService.enregistrerMouvement(any(MouvementCaisse.class), eq("patron@test.bf")))
                .thenAnswer(inv -> inv.getArgument(0));

        ChatRequest req = new ChatRequest();
        req.setMessage("Dépense 4 500 francs pour le carburant de livraison");
        ChatResponse resp = aiService.chat(req, "patron@test.bf");

        ArgumentCaptor<MouvementCaisse> cap = ArgumentCaptor.forClass(MouvementCaisse.class);
        verify(comptabiliteService).enregistrerMouvement(cap.capture(), eq("patron@test.bf"));
        assertEquals(0, cap.getValue().getMontant().compareTo(BigDecimal.valueOf(4500)));
        assertEquals("caisse", resp.getData().get("navigateModule"));
    }

    @Test
    void testVenteCreditVocaleAvecAvanceAppelleRealiserVentePos() {
        when(securityUtils.getCurrentEntrepriseId()).thenReturn(1L);
        Produit ciment = Produit.builder().id(3L).nom("Ciment Dangote 42.5R").prixVente(BigDecimal.valueOf(4900)).build();
        when(produitRepository.searchByEntreprise(eq(1L), anyString(), any(Pageable.class)))
                .thenReturn(new PageImpl<>(List.of(ciment)));
        when(clientRepository.findByEntrepriseIdAndNomContainingIgnoreCase(eq(1L), anyString()))
                .thenReturn(List.of());
        when(utilisateurRepository.findByEmail("patron@test.bf")).thenReturn(Optional.empty());
        Depot depot = Depot.builder().id(2L).nom("Principal").estActif(true).build();
        when(depotRepository.findByEntrepriseIdAndEstActifTrue(1L)).thenReturn(List.of(depot));

        Document doc = Document.builder().id(99L).numero("FAC-2026-00010").totalTtc(BigDecimal.valueOf(24500)).build();
        when(documentService.realiserVentePos(any(PosSaleRequest.class), eq("patron@test.bf")))
                .thenReturn(PosSaleResponse.builder()
                        .document(doc)
                        .clientNom("Moussa")
                        .montantTotal(BigDecimal.valueOf(24500))
                        .montantPaye(BigDecimal.valueOf(10000))
                        .soldeRestant(BigDecimal.valueOf(14500))
                        .build());

        ChatRequest req = new ChatRequest();
        req.setMessage("Moussa a pris 5 sacs de ciment à crédit, il a versé 10 000 d'avance");
        ChatResponse resp = aiService.chat(req, "patron@test.bf");

        ArgumentCaptor<PosSaleRequest> saleCap = ArgumentCaptor.forClass(PosSaleRequest.class);
        verify(documentService).realiserVentePos(saleCap.capture(), eq("patron@test.bf"));
        assertEquals(0, saleCap.getValue().getMontantPaye().compareTo(BigDecimal.valueOf(10000)));
        assertEquals("Moussa", saleCap.getValue().getNouveauClientNom());
        assertEquals(0, saleCap.getValue().getLignes().get(0).getQuantite().compareTo(BigDecimal.valueOf(5)));
        assertEquals("credits", resp.getData().get("navigateModule"));
        assertTrue(resp.getMessage().contains("FAC-2026-00010"));
    }

    @Test
    void testBilanDuJourRetourneWhatsappMessage() {
        when(featuresService.getDailyBrief("patron@test.bf")).thenReturn(Map.ofEntries(
                Map.entry("entrepriseNom", "Quincaillerie Faso"),
                Map.entry("ventesJour", BigDecimal.valueOf(450000)),
                Map.entry("nbVentesJour", 12),
                Map.entry("beneficeNetEstime", BigDecimal.valueOf(92000)),
                Map.entry("entreesCaisseJour", BigDecimal.valueOf(410000)),
                Map.entry("depensesJour", BigDecimal.valueOf(15000)),
                Map.entry("creancesClients", BigDecimal.valueOf(150000)),
                Map.entry("nbDebiteurs", 2),
                Map.entry("dettesFournisseurs", BigDecimal.valueOf(350000)),
                Map.entry("rupturesStock", 1),
                Map.entry("alertesStock", 3),
                Map.entry("nbAlertesSensibles", 1),
                Map.entry("whatsappMessage", "📊 *BILAN DU JOUR*")
        ));

        ChatRequest req = new ChatRequest();
        req.setMessage("Combien j'ai gagné aujourd'hui ?");
        ChatResponse resp = aiService.chat(req, "patron@test.bf");

        assertTrue(resp.getMessage().contains("Quincaillerie Faso"));
        assertEquals("📊 *BILAN DU JOUR*", resp.getData().get("whatsappMessage"));
        assertEquals("dashboard", resp.getData().get("navigateModule"));
    }

    @Test
    void testVenteGuideeMultiToursHuileVegetaleEspecesSansClientObligatoire() {
        when(securityUtils.getCurrentEntrepriseId()).thenReturn(1L);
        Entreprise ent = Entreprise.builder().id(1L).nom("Quantis Supermarché").tvaActive(true).build();
        Produit huile = Produit.builder()
                .id(7L)
                .nom("Huile Végétale Dinor 5L")
                .prixVente(BigDecimal.valueOf(5000))
                .tauxTva(BigDecimal.valueOf(18))
                .entreprise(ent)
                .build();
        when(produitRepository.findByEntrepriseIdAndActifTrue(1L)).thenReturn(List.of(huile));
        when(produitRepository.searchByEntreprise(eq(1L), anyString(), any(Pageable.class)))
                .thenReturn(new PageImpl<>(List.of())); // Force recherche tolérante sans accent ("huile vegetal")
        when(utilisateurRepository.findByEmail("patron@test.bf")).thenReturn(Optional.empty());
        Depot depot = Depot.builder().id(2L).nom("Principal").estActif(true).build();
        when(depotRepository.findByEntrepriseIdAndEstActifTrue(1L)).thenReturn(List.of(depot));

        // 3 × 5000 HT + 18% TVA = 17 700 TTC
        Document doc = Document.builder().id(101L).numero("FAC-2026-00011").totalTtc(BigDecimal.valueOf(17700)).build();
        when(documentService.realiserVentePos(any(PosSaleRequest.class), eq("patron@test.bf")))
                .thenReturn(PosSaleResponse.builder()
                        .document(doc)
                        .clientNom("Client Divers / Comptoir")
                        .montantTotal(BigDecimal.valueOf(17700))
                        .montantPaye(BigDecimal.valueOf(17700))
                        .soldeRestant(BigDecimal.ZERO)
                        .build());

        String convId = "conv-huile-1";

        // Tour 1 : "Fais une vente" -> Quantis demande quel produit
        ChatRequest t1 = new ChatRequest();
        t1.setConversationId(convId);
        t1.setMessage("Fais une vente");
        ChatResponse r1 = aiService.chat(t1, "patron@test.bf");
        assertEquals(Boolean.TRUE, r1.getData().get("awaitingReply"));
        assertTrue(r1.getMessage().toLowerCase().contains("quel produit"));

        // Tour 2 : "De l'huile vegetal" (sans accent!) -> Quantis reconnaît le produit et demande la quantité
        ChatRequest t2 = new ChatRequest();
        t2.setConversationId(convId);
        t2.setMessage("De l'huile vegetal");
        ChatResponse r2 = aiService.chat(t2, "patron@test.bf");
        assertEquals(Boolean.TRUE, r2.getData().get("awaitingReply"));
        assertTrue(r2.getMessage().contains("Huile Végétale Dinor 5L"));
        assertTrue(r2.getMessage().toLowerCase().contains("combien"));

        // Tour 3 : "trois" -> Quantis calcule le total TTC et demande le mode de paiement
        ChatRequest t3 = new ChatRequest();
        t3.setConversationId(convId);
        t3.setMessage("trois");
        ChatResponse r3 = aiService.chat(t3, "patron@test.bf");
        assertEquals(Boolean.TRUE, r3.getData().get("awaitingReply"));
        assertTrue(r3.getMessage().contains("17 700") || r3.getMessage().contains("17\u202f700"));

        // Tour 4 : "Espèces" -> Quantis exécute immédiatement avec montantPaye == 17 700 TTC (pas de blocage client!)
        ChatRequest t4 = new ChatRequest();
        t4.setConversationId(convId);
        t4.setMessage("💵 Espèces (Comptoir)");
        ChatResponse r4 = aiService.chat(t4, "patron@test.bf");
        ArgumentCaptor<PosSaleRequest> cap = ArgumentCaptor.forClass(PosSaleRequest.class);
        verify(documentService).realiserVentePos(cap.capture(), eq("patron@test.bf"));
        assertEquals(0, cap.getValue().getMontantPaye().compareTo(BigDecimal.valueOf(17700)));
        assertEquals(0, cap.getValue().getLignes().get(0).getQuantite().compareTo(BigDecimal.valueOf(3)));
        assertEquals("factures", r4.getData().get("navigateModule"));
        assertEquals(Boolean.TRUE, r4.getData().get("autoNavigate"));
        assertNotEquals(Boolean.TRUE, r4.getData().get("awaitingReply"));
    }

    @Test
    void testVenteCreditGuideeDemandeClientEtAvanceAvantExecution() {
        when(securityUtils.getCurrentEntrepriseId()).thenReturn(1L);
        Entreprise ent = Entreprise.builder().id(1L).nom("Quincaillerie Faso").tvaActive(false).build();
        Produit huile = Produit.builder().id(7L).nom("Huile Végétale 5L").prixVente(BigDecimal.valueOf(6000)).tauxTva(BigDecimal.ZERO).entreprise(ent).build();
        when(produitRepository.searchByEntreprise(eq(1L), anyString(), any(Pageable.class)))
                .thenReturn(new PageImpl<>(List.of(huile)));
        when(clientRepository.findByEntrepriseIdAndActifTrue(eq(1L), any(Pageable.class)))
                .thenReturn(new PageImpl<>(List.of()));
        when(clientRepository.findByEntrepriseIdAndNomContainingIgnoreCase(eq(1L), anyString()))
                .thenReturn(List.of());
        when(utilisateurRepository.findByEmail("patron@test.bf")).thenReturn(Optional.empty());
        Depot depot = Depot.builder().id(2L).nom("Principal").estActif(true).build();
        when(depotRepository.findByEntrepriseIdAndEstActifTrue(1L)).thenReturn(List.of(depot));

        Document doc = Document.builder().id(102L).numero("FAC-2026-00012").totalTtc(BigDecimal.valueOf(12000)).build();
        when(documentService.realiserVentePos(any(PosSaleRequest.class), eq("patron@test.bf")))
                .thenReturn(PosSaleResponse.builder()
                        .document(doc)
                        .clientNom("Issa")
                        .montantTotal(BigDecimal.valueOf(12000))
                        .montantPaye(BigDecimal.valueOf(4000))
                        .soldeRestant(BigDecimal.valueOf(8000))
                        .build());

        String convId = "conv-credit-guide";
        // Tour 1 : "Vente de 2 huile végétale à crédit" -> manque client !
        ChatRequest t1 = new ChatRequest();
        t1.setConversationId(convId);
        t1.setMessage("Vente de 2 huile végétale à crédit");
        ChatResponse r1 = aiService.chat(t1, "patron@test.bf");
        assertEquals(Boolean.TRUE, r1.getData().get("awaitingReply"));
        assertTrue(r1.getMessage().toLowerCase().contains("client"));

        // Tour 2 : "Issa" -> manque avance !
        ChatRequest t2 = new ChatRequest();
        t2.setConversationId(convId);
        t2.setMessage("Issa");
        ChatResponse r2 = aiService.chat(t2, "patron@test.bf");
        assertEquals(Boolean.TRUE, r2.getData().get("awaitingReply"));
        assertTrue(r2.getMessage().toLowerCase().contains("avance"));

        // Tour 3 : "4 000" -> exécute la vente à crédit !
        ChatRequest t3 = new ChatRequest();
        t3.setConversationId(convId);
        t3.setMessage("4 000");
        ChatResponse r3 = aiService.chat(t3, "patron@test.bf");
        ArgumentCaptor<PosSaleRequest> cap = ArgumentCaptor.forClass(PosSaleRequest.class);
        verify(documentService).realiserVentePos(cap.capture(), eq("patron@test.bf"));
        assertEquals("Issa", cap.getValue().getNouveauClientNom());
        assertEquals(0, cap.getValue().getMontantPaye().compareTo(BigDecimal.valueOf(4000)));
        assertEquals("credits", r3.getData().get("navigateModule"));
    }

    @Test
    void testDepenseGuideeDemandeMontantPuisMotifEtAnnulation() {
        when(comptabiliteService.enregistrerMouvement(any(MouvementCaisse.class), eq("patron@test.bf")))
                .thenAnswer(inv -> inv.getArgument(0));

        String convId = "conv-depense";
        ChatRequest t1 = new ChatRequest();
        t1.setConversationId(convId);
        t1.setMessage("Enregistre une dépense");
        ChatResponse r1 = aiService.chat(t1, "patron@test.bf");
        assertEquals(Boolean.TRUE, r1.getData().get("awaitingReply"));
        assertTrue(r1.getMessage().toLowerCase().contains("montant"));

        ChatRequest t2 = new ChatRequest();
        t2.setConversationId(convId);
        t2.setMessage("3 500");
        ChatResponse r2 = aiService.chat(t2, "patron@test.bf");
        assertEquals(Boolean.TRUE, r2.getData().get("awaitingReply"));
        assertTrue(r2.getMessage().toLowerCase().contains("motif"));

        ChatRequest t3 = new ChatRequest();
        t3.setConversationId(convId);
        t3.setMessage("Transport marchandises");
        ChatResponse r3 = aiService.chat(t3, "patron@test.bf");
        verify(comptabiliteService).enregistrerMouvement(any(MouvementCaisse.class), eq("patron@test.bf"));
        assertEquals("caisse", r3.getData().get("navigateModule"));

        // Test annulation propre
        ChatRequest t4 = new ChatRequest();
        t4.setConversationId(convId);
        t4.setMessage("Fais une vente");
        aiService.chat(t4, "patron@test.bf");

        ChatRequest t5 = new ChatRequest();
        t5.setConversationId(convId);
        t5.setMessage("❌ Annuler");
        ChatResponse r5 = aiService.chat(t5, "patron@test.bf");
        assertTrue(r5.getMessage().toLowerCase().contains("annul"));
        assertNull(r5.getData());
    }

    @Test
    void testClientMinusculeDicteeVocaleEstBienComprisEtSansBruit() {
        when(securityUtils.getCurrentEntrepriseId()).thenReturn(1L);
        Entreprise ent = Entreprise.builder().id(1L).nom("Quantis Supermarché").tvaActive(false).build();
        when(entrepriseRepository.findById(1L)).thenReturn(Optional.of(ent));
        Produit huile = Produit.builder().id(3L).nom("Huile Végétale Dinor 5L").prixVente(BigDecimal.valueOf(5000)).tauxTva(BigDecimal.ZERO).build();
        when(produitRepository.searchByEntreprise(eq(1L), anyString(), any(Pageable.class)))
                .thenReturn(new PageImpl<>(List.of(huile)));
        when(clientRepository.findByEntrepriseIdAndActifTrue(eq(1L), any(Pageable.class)))
                .thenReturn(new PageImpl<>(List.of()));
        when(clientRepository.findByEntrepriseIdAndNomContainingIgnoreCase(eq(1L), anyString()))
                .thenReturn(List.of());
        when(utilisateurRepository.findByEmail("patron@test.bf")).thenReturn(Optional.empty());
        Depot depot = Depot.builder().id(2L).nom("Principal").estActif(true).build();
        when(depotRepository.findByEntrepriseIdAndEstActifTrue(1L)).thenReturn(List.of(depot));

        Document doc = Document.builder().id(103L).numero("FAC-2026-00013").totalTtc(BigDecimal.valueOf(15000)).build();
        when(documentService.realiserVentePos(any(PosSaleRequest.class), eq("patron@test.bf")))
                .thenReturn(PosSaleResponse.builder()
                        .document(doc)
                        .clientNom("Moussa")
                        .montantTotal(BigDecimal.valueOf(15000))
                        .montantPaye(BigDecimal.valueOf(15000))
                        .soldeRestant(BigDecimal.ZERO)
                        .build());

        // Dictée 100% en minuscules comme Chrome Web Speech API :
        ChatRequest req = new ChatRequest();
        req.setConversationId("conv-moussa-lower");
        req.setMessage("fais une vente de 3 huile végétale pour moussa par orange money");
        ChatResponse resp = aiService.chat(req, "patron@test.bf");

        ArgumentCaptor<PosSaleRequest> cap = ArgumentCaptor.forClass(PosSaleRequest.class);
        verify(documentService).realiserVentePos(cap.capture(), eq("patron@test.bf"));
        assertEquals("Moussa", cap.getValue().getNouveauClientNom());
        assertEquals(0, cap.getValue().getLignes().get(0).getQuantite().compareTo(BigDecimal.valueOf(3)));
        assertEquals(com.quantis.stock.model.enums.MoyenPaiement.ORANGE_MONEY, cap.getValue().getMoyenPaiement());
        assertEquals(Boolean.TRUE, resp.getData().get("autoNavigate"));
        assertNotEquals(Boolean.TRUE, resp.getData().get("awaitingReply"));

        // Vérifier aussi que du bruit TTS ("donné son nom" / "secrétaire est") n'est JAMAIS enregistré comme client !
        ChatRequest noise1 = new ChatRequest();
        noise1.setConversationId("conv-noise");
        noise1.setMessage("vente de 2 huile végétale à crédit");
        ChatResponse rn1 = aiService.chat(noise1, "patron@test.bf");
        assertEquals(Boolean.TRUE, rn1.getData().get("awaitingReply"));

        ChatRequest noise2 = new ChatRequest();
        noise2.setConversationId("conv-noise");
        noise2.setMessage("donné son nom");
        ChatResponse rn2 = aiService.chat(noise2, "patron@test.bf");
        // Doit redemander le client, JAMAIS accepter "donné son nom" !
        assertEquals(Boolean.TRUE, rn2.getData().get("awaitingReply"));
        assertTrue(rn2.getMessage().toLowerCase().contains("client"));

        ChatRequest okClient = new ChatRequest();
        okClient.setConversationId("conv-noise");
        okClient.setMessage("le client s'appelle moussa, avance 5000");
        ChatResponse rn3 = aiService.chat(okClient, "patron@test.bf");
        assertNotEquals(Boolean.TRUE, rn3.getData().get("awaitingReply"));
        verify(documentService, times(2)).realiserVentePos(cap.capture(), eq("patron@test.bf"));
        assertEquals("Moussa", cap.getValue().getNouveauClientNom());
        assertEquals(0, cap.getValue().getMontantPaye().compareTo(BigDecimal.valueOf(5000)));
        assertEquals(Boolean.TRUE, rn3.getData().get("autoNavigate"));
    }

    @Test
    void testOuvrirOngletFacturesDeclencheRedirectionAutomatique() {
        ChatRequest req = new ChatRequest();
        req.setConversationId("conv-open-tab");
        req.setMessage("tu peux ouvrir l'onglet facture je vais voir");
        ChatResponse resp = aiService.chat(req, "patron@test.bf");

        assertEquals("factures", resp.getData().get("navigateModule"));
        assertEquals(Boolean.TRUE, resp.getData().get("autoNavigate"));
        assertEquals(Boolean.FALSE, resp.getData().get("awaitingReply"));
    }
}
