package com.quantis.stock.ai.dto;

import jakarta.validation.constraints.NotBlank;
import lombok.AllArgsConstructor;
import lombok.Data;
import lombok.NoArgsConstructor;

/**
 * Requête de scan IA d'une photo de facture ou bon de livraison fournisseur.
 */
@Data
@NoArgsConstructor
@AllArgsConstructor
public class InvoiceScanRequest {

    @NotBlank(message = "L'image en base64 est obligatoire")
    private String imageBase64;

    private String mimeType = "image/jpeg";
}

