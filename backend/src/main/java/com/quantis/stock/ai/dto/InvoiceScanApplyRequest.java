package com.quantis.stock.ai.dto;

import jakarta.validation.constraints.NotEmpty;
import lombok.AllArgsConstructor;
import lombok.Data;
import lombok.NoArgsConstructor;

import java.math.BigDecimal;
import java.util.List;

/**
 * Requête de validation et d'application d'une facture fournisseur scannée :
 * crée les entrées de stock et met à jour optionnellement la dette fournisseur.
 */
@Data
@NoArgsConstructor
@AllArgsConstructor
public class InvoiceScanApplyRequest {

    private String fournisseurNom;
    private String fournisseurTelephone;
    private String numeroDocument;
    private Long depotId;
    private boolean enregistrerDette = true;

    @NotEmpty(message = "Au moins un article est requis")
    private List<ScannedLine> lignes;

    @Data
    @NoArgsConstructor
    @AllArgsConstructor
    public static class ScannedLine {
        private Long produitId;
        private String designation;
        private BigDecimal quantite;
        private BigDecimal prixAchat;
        private BigDecimal prixVente;
    }
}

