package com.quantis.stock.ai.dto;

import jakarta.validation.constraints.NotBlank;
import lombok.Data;

@Data
public class VoiceTtsRequest {
    @NotBlank(message = "Le texte à synthétiser est requis")
    private String text;

    /** Voix neurale souhaitée (ex: Aoede, Orus, Charon, Kore). Par défaut : Aoede. */
    private String voice = "Aoede";
}
