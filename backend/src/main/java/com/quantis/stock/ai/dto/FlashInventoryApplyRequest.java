package com.quantis.stock.ai.dto;

import jakarta.validation.constraints.NotEmpty;
import lombok.AllArgsConstructor;
import lombok.Data;
import lombok.NoArgsConstructor;

import java.math.BigDecimal;
import java.util.List;

/**
 * Requête de validation de l'Inventaire Éclair 5 produits (contrôle anti-coupage du soir).
 */
@Data
@NoArgsConstructor
@AllArgsConstructor
public class FlashInventoryApplyRequest {

    private Long depotId;

    @NotEmpty(message = "Au moins un article compté est requis")
    private List<CountedItem> items;

    @Data
    @NoArgsConstructor
    @AllArgsConstructor
    public static class CountedItem {
        private Long produitId;
        private BigDecimal quantitePhysique;
    }
}

