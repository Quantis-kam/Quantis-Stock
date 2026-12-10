package com.quantis.stock.ai.dto;

import jakarta.validation.constraints.NotBlank;
import lombok.Data;

@Data
public class VoiceAudioRequest {
    @NotBlank(message = "L'audio encodé en base64 est requis")
    private String audioBase64;

    private String mimeType = "audio/webm";

    private String conversationId;
}

