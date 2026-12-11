package com.quantis.stock.ai;

import com.quantis.stock.ai.dto.ChatRequest;
import com.quantis.stock.ai.dto.ChatResponse;
import com.quantis.stock.ai.dto.FlashInventoryApplyRequest;
import com.quantis.stock.ai.dto.InvoiceScanApplyRequest;
import com.quantis.stock.ai.dto.InvoiceScanRequest;
import com.quantis.stock.ai.dto.VoiceAudioRequest;
import com.quantis.stock.ai.dto.VoiceTtsRequest;
import com.quantis.stock.dto.ApiResponse;
import jakarta.validation.Valid;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContext;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;

/**
 * Contrôleur REST V2 pour Quantis AI :
 * - POST /quantis/chat                 — Dialogue & actions vocales IA
 * - POST /quantis/chat-stream          — Streaming SSE temps réel (avec contexte sécurité propagé)
 * - DELETE /quantis/chat/{id}          — Effacer une conversation
 * - GET  /quantis/suggestions          — Suggestions terrain
 * - GET  /quantis/status               — Statut du moteur IA
 * - GET  /quantis/daily-brief          — Bilan du jour, bénéfice net estimé, alertes anti-vol & WhatsApp
 * - GET  /quantis/flash-inventory      — Tirage aléatoire 5 produits (Inventaire Éclair)
 * - POST /quantis/flash-inventory/apply — Applique l'inventaire éclair + génère alerte écart WhatsApp
 * - POST /quantis/scan-invoice         — Scanner IA d'une photo de facture fournisseur
 * - POST /quantis/scan-invoice/apply   — Applique les articles scannés en stock + dette fournisseur
 */
@Slf4j
@RestController
@RequestMapping("/quantis")
@RequiredArgsConstructor
public class QuantisAiController {

    private final QuantisAiService aiService;
    private final QuantisAssistantFeaturesService featuresService;
    private final QuantisAiConfig aiConfig;

    @PostMapping("/chat")
    public ResponseEntity<ChatResponse> chat(
            @Valid @RequestBody ChatRequest request,
            Authentication authentication) {
        String userEmail = authentication.getName();
        ChatResponse response = aiService.chat(request, userEmail);
        return ResponseEntity.ok(response);
    }

    /**
     * Endpoint vocal universel (Brave, Firefox, Safari iOS, Chrome, Edge) :
     * reçoit un clip audio micro en base64, le transcrit par Gemini Audio natif et exécute l'action.
     */
    @PostMapping("/voice-audio")
    public ResponseEntity<ChatResponse> voiceAudio(
            @Valid @RequestBody VoiceAudioRequest request,
            Authentication authentication) {
        String userEmail = authentication.getName();
        ChatResponse response = aiService.processVoiceAudio(request, userEmail);
        return ResponseEntity.ok(response);
    }

    /**
     * Synthèse vocale neurale naturelle (voix humaine fluide en français) :
     * retourne un audio WAV en base64 prêt à être lu sur Web/Mobile.
     */
    @PostMapping("/tts")
    public ResponseEntity<Map<String, String>> synthesizeSpeech(
            @Valid @RequestBody VoiceTtsRequest request) {
        Map<String, String> audio = aiService.synthesizeNaturalSpeech(request.getText(), request.getVoice());
        return ResponseEntity.ok(audio);
    }

    @PostMapping(value = "/chat-stream", produces = MediaType.TEXT_EVENT_STREAM_VALUE)
    public SseEmitter chatStream(
            @Valid @RequestBody ChatRequest request,
            Authentication authentication) {

        String userEmail = authentication.getName();
        SecurityContext capturedContext = SecurityContextHolder.getContext();
        SseEmitter emitter = new SseEmitter(60_000L);

        CompletableFuture.runAsync(() -> {
            SecurityContextHolder.setContext(capturedContext);
            try {
                emitter.send(SseEmitter.event()
                        .name("step")
                        .data(Map.of("step", "thinking", "label", "Quantis analyse votre demande...", "icon", "")));

                String msg = request.getMessage().toLowerCase();
                if (msg.contains("crédit") || msg.contains("credit") || msg.contains("doit") || msg.contains("débiteur")) {
                    emitter.send(SseEmitter.event()
                            .name("step")
                            .data(Map.of("step", "tool_call", "label", "Vérification des créances et comptes...", "icon", "")));
                } else if (msg.contains("dépense") || msg.contains("depense") || msg.contains("caisse") || msg.contains("carburant")) {
                    emitter.send(SseEmitter.event()
                            .name("step")
                            .data(Map.of("step", "tool_call", "label", "Mise à jour du Journal de Caisse...", "icon", "")));
                } else if (msg.contains("vendu") || msg.contains("vente") || msg.contains("a pris")) {
                    emitter.send(SseEmitter.event()
                            .name("step")
                            .data(Map.of("step", "tool_call", "label", "Enregistrement vente, facture & stock...", "icon", "")));
                } else if (msg.contains("stock") || msg.contains("rupture") || msg.contains("ajoute")) {
                    emitter.send(SseEmitter.event()
                            .name("step")
                            .data(Map.of("step", "tool_call", "label", "Synchronisation de votre stock...", "icon", "")));
                } else {
                    emitter.send(SseEmitter.event()
                            .name("step")
                            .data(Map.of("step", "tool_call", "label", "Consultation en direct de vos données...", "icon", "")));
                }

                ChatResponse response = aiService.chat(request, userEmail);

                boolean awaitingReply = response.getData() != null
                        && Boolean.TRUE.equals(response.getData().get("awaitingReply"));
                emitter.send(SseEmitter.event()
                        .name("step")
                        .data(Map.of(
                                "step", "tool_result",
                                "label", awaitingReply ? "Question posée pour finaliser..." : "Action terminée avec succès",
                                "icon", ""
                        )));
                emitter.send(SseEmitter.event()
                        .name("complete")
                        .data(response));
                emitter.complete();
            } catch (Exception e) {
                log.error("Erreur streaming SSE Quantis: {}", e.getMessage(), e);
                try {
                    emitter.send(SseEmitter.event()
                            .name("error")
                            .data(Map.of("error", e.getMessage() != null ? e.getMessage() : "Erreur serveur")));
                } catch (Exception ignored) {}
                emitter.completeWithError(e);
            } finally {
                SecurityContextHolder.clearContext();
            }
        });

        return emitter;
    }

    @DeleteMapping("/chat/{conversationId}")
    public ResponseEntity<Map<String, String>> clearConversation(@PathVariable String conversationId) {
        aiService.clearConversation(conversationId);
        return ResponseEntity.ok(Map.of("status", "cleared", "conversationId", conversationId));
    }

    @GetMapping("/suggestions")
    public ResponseEntity<List<String>> getSuggestions() {
        return ResponseEntity.ok(List.of(
            "Qui me doit combien ?",
            "Je dois combien à qui ?",
            "Combien j'ai gagné aujourd'hui ?",
            "Dépense 5 000 carburant",
            "Produits en rupture de stock",
            "Valeur de mon patrimoine net"
        ));
    }

    @GetMapping("/status")
    public ResponseEntity<Map<String, Object>> getStatus() {
        return ResponseEntity.ok(Map.of(
            "enabled", aiConfig.isEnabled(),
            "provider", aiConfig.getProvider(),
            "model", aiConfig.getModel(),
            "assistantName", aiConfig.getAssistantName(),
            "hasApiKey", aiConfig.getApiKey() != null && !aiConfig.getApiKey().isBlank()
        ));
    }

    // ═════════════════════════════════════════════════════════════════════════
    // NOUVEAUX ENDPOINTS V2 : BILAN PATRON, INVENTAIRE ÉCLAIR, SCAN FACTURE
    // ═════════════════════════════════════════════════════════════════════════

    @GetMapping("/daily-brief")
    public ResponseEntity<ApiResponse<Map<String, Object>>> getDailyBrief(Authentication authentication) {
        return ResponseEntity.ok(ApiResponse.success(featuresService.getDailyBrief(authentication.getName())));
    }

    @GetMapping("/flash-inventory")
    public ResponseEntity<ApiResponse<Map<String, Object>>> getFlashInventory(Authentication authentication) {
        return ResponseEntity.ok(ApiResponse.success(featuresService.getFlashInventory(authentication.getName())));
    }

    @PostMapping("/flash-inventory/apply")
    public ResponseEntity<ApiResponse<Map<String, Object>>> applyFlashInventory(
            @Valid @RequestBody FlashInventoryApplyRequest request,
            Authentication authentication) {
        return ResponseEntity.ok(ApiResponse.success(
                "Inventaire éclair enregistré",
                featuresService.applyFlashInventory(request, authentication.getName())));
    }

    @PostMapping("/scan-invoice")
    public ResponseEntity<ApiResponse<Map<String, Object>>> scanInvoice(
            @Valid @RequestBody InvoiceScanRequest request,
            Authentication authentication) {
        return ResponseEntity.ok(ApiResponse.success(featuresService.scanSupplierInvoice(request, authentication.getName())));
    }

    @PostMapping("/scan-invoice/apply")
    public ResponseEntity<ApiResponse<Map<String, Object>>> applyScannedInvoice(
            @Valid @RequestBody InvoiceScanApplyRequest request,
            Authentication authentication) {
        return ResponseEntity.ok(ApiResponse.success(
                "Facture fournisseur intégrée au stock",
                featuresService.applyScannedInvoice(request, authentication.getName())));
    }
}
