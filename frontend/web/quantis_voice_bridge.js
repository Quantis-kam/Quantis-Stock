/**
 * Quantis Voice Bridge v3 — Jarvis Ultra-Responsive Mode
 * 
 * Corrections & Optimisations majeures :
 * 1. Déblocage automatique de l'AudioContext dès le premier clic/touche utilisateur
 * 2. ClapDetector calibré pour les pièces réelles (détection par ratio d'énergie + fenêtre 1000ms)
 * 3. Finalisation automatique du transcript : si silence (1.5s) ou clic "Valider", le texte partiel est IMMÉDIATEMENT soumis
 * 4. Chime audio de réveil (bip sci-fi discret) pour confirmation sonore immédiate
 * 5. Tolérance de silence et auto-restart robuste
 */
(function() {
  'use strict';

  // ═══════════════════════════════════════════
  // AUDIO FEEDBACK (CHIMES JARVIS)
  // ═══════════════════════════════════════════
  const SoundFx = {
    playWakeChime: function(audioCtx) {
      if (!audioCtx || audioCtx.state !== 'running') return;
      try {
        const now = audioCtx.currentTime;
        const osc1 = audioCtx.createOscillator();
        const osc2 = audioCtx.createOscillator();
        const gain = audioCtx.createGain();

        osc1.type = 'sine';
        osc1.frequency.setValueAtTime(587.33, now); // D5
        osc1.frequency.exponentialRampToValueAtTime(880, now + 0.12); // A5

        osc2.type = 'sine';
        osc2.frequency.setValueAtTime(880, now + 0.12);
        osc2.frequency.exponentialRampToValueAtTime(1174.66, now + 0.24); // D6

        gain.gain.setValueAtTime(0.12, now);
        gain.gain.exponentialRampToValueAtTime(0.001, now + 0.35);

        osc1.connect(gain);
        osc2.connect(gain);
        gain.connect(audioCtx.destination);

        osc1.start(now);
        osc1.stop(now + 0.12);
        osc2.start(now + 0.12);
        osc2.stop(now + 0.35);
      } catch (_) {}
    }
  };

  // ═══════════════════════════════════════════
  // CLAP DETECTOR — Détection de double clap réaliste
  // ═══════════════════════════════════════════
  const ClapDetector = {
    audioContext: null,
    analyser: null,
    stream: null,
    isRunning: false,
    
    // Paramètres acoustiques adaptés aux micros et pièces réelles
    MIN_THRESHOLD: 0.12,       // Seuil minimal absolu
    CLAP_MAX_DURATION: 320,    // Durée max d'un clap incluant réverbération (ms)
    DOUBLE_CLAP_WINDOW: 1000,  // Intervalle max entre 2 claps (1 seconde)
    COOLDOWN: 1500,            // Pause anti-rebond après activation
    
    _lastClapTime: 0,
    _clapCount: 0,
    _lastActivation: 0,
    _rafId: null,
    _isClapPhase: false,
    _clapStartTime: 0,
    _ambientNoiseLevel: 0.03,
    
    start: function(onWakeUp) {
      const self = this;
      if (self._unsupported) return Promise.resolve();
      self._onWakeUp = onWakeUp;
      if (self.isRunning && self.audioContext) {
        if (self.audioContext.state === 'suspended') {
          self.audioContext.resume();
        }
        return Promise.resolve();
      }

      if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
        self._unsupported = true;
        console.warn('[ClapDetector] getUserMedia non supporté');
        return Promise.resolve();
      }

      return navigator.mediaDevices.getUserMedia({ audio: true, video: false })
        .then(function(stream) {
          self.stream = stream;
          const AC = window.AudioContext || window.webkitAudioContext;
          self.audioContext = new AC();
          const source = self.audioContext.createMediaStreamSource(stream);
          self.analyser = self.audioContext.createAnalyser();
          self.analyser.fftSize = 512;
          self.analyser.smoothingTimeConstant = 0.2;
          source.connect(self.analyser);
          
          self.isRunning = true;
          self._detect();
          console.log('[ClapDetector] Surveillance active. AudioContext state:', self.audioContext.state);
        })
        .catch(function(err) {
          if (!self._warned) {
            self._warned = true;
            console.log('[ClapDetector] Statut micro:', err.message);
          }
        });
    },
    
    pause: function() {
      this.isRunning = false;
      if (this._rafId) {
        cancelAnimationFrame(this._rafId);
        this._rafId = null;
      }
    },
    
    resume: function() {
      if (!this.analyser || !this.audioContext) return;
      if (this.audioContext.state === 'suspended') {
        this.audioContext.resume();
      }
      this.isRunning = true;
      this._clapCount = 0;
      this._detect();
    },
    
    _detect: function() {
      const self = this;
      if (!self.isRunning || !self.analyser) return;
      
      const bufferLength = self.analyser.frequencyBinCount;
      const dataArray = new Float32Array(bufferLength);
      
      function loop() {
        if (!self.isRunning) return;
        
        self.analyser.getFloatTimeDomainData(dataArray);
        
        // Calculer le pic d'amplitude et la moyenne du signal
        let peak = 0;
        let sum = 0;
        for (let i = 0; i < bufferLength; i++) {
          const v = Math.abs(dataArray[i]);
          if (v > peak) peak = v;
          sum += v;
        }
        const avg = sum / bufferLength;
        // Mise à jour lente du bruit ambiant
        self._ambientNoiseLevel = self._ambientNoiseLevel * 0.95 + avg * 0.05;

        // Rapport d'énergie instantanée (pic / moyenne) pour détecter le claquement sec
        const energyRatio = avg > 0.005 ? (peak / avg) : (peak / 0.005);
        const now = performance.now();
        
        // Un clap produit un pic > 0.12 avec une impulsion soudaine (energyRatio > 2.5)
        if (peak > 0.12 && energyRatio > 2.2 && !self._isClapPhase) {
          self._isClapPhase = true;
          self._clapStartTime = now;
          
          const timeSinceLastClap = now - self._lastClapTime;
          self._lastClapTime = now;
          
          if (self._clapCount === 0) {
            self._clapCount = 1;
            console.log('[ClapDetector] 👏 Premier clap détecté (peak=' + peak.toFixed(2) + '). En attente du 2ème...');
          } else if (timeSinceLastClap < self.DOUBLE_CLAP_WINDOW && timeSinceLastClap > 100) {
            // DOUBLE CLAP CONFIRMÉ !
            const timeSinceActivation = now - self._lastActivation;
            if (timeSinceActivation > self.COOLDOWN) {
              self._lastActivation = now;
              self._clapCount = 0;
              console.log('[ClapDetector] 👏👏 Double clap confirmé ! Wake-up Quantis !');
              SoundFx.playWakeChime(self.audioContext);
              if (self._onWakeUp) self._onWakeUp();
            }
          }
          
          setTimeout(function() {
            if (now === self._lastClapTime) {
              self._clapCount = 0;
            }
          }, self.DOUBLE_CLAP_WINDOW + 100);
        } else if (self._isClapPhase && (now - self._clapStartTime > 100)) {
          // Relâchement après 100ms de période réfractaire
          self._isClapPhase = false;
        }
        
        self._rafId = requestAnimationFrame(loop);
      }
      
      loop();
    }
  };

  // ═══════════════════════════════════════════
  // AUDIO ANALYSER — Niveau pour le visualiseur
  // ═══════════════════════════════════════════
  const AudioAnalyser = {
    analyser: null,
    _rafId: null,
    isRunning: false,
    
    start: function(audioContext, stream, onLevel) {
      if (this.isRunning) return;
      try {
        const source = audioContext.createMediaStreamSource(stream);
        this.analyser = audioContext.createAnalyser();
        this.analyser.fftSize = 256;
        source.connect(this.analyser);
        this.isRunning = true;
        this._onLevel = onLevel;
        this._loop();
      } catch (_) {}
    },
    
    stop: function() {
      this.isRunning = false;
      if (this._rafId) {
        cancelAnimationFrame(this._rafId);
        this._rafId = null;
      }
    },
    
    _loop: function() {
      const self = this;
      if (!self.isRunning || !self.analyser) return;
      
      const dataArray = new Uint8Array(self.analyser.frequencyBinCount);
      self.analyser.getByteFrequencyData(dataArray);
      let sum = 0;
      for (let i = 0; i < dataArray.length; i++) sum += dataArray[i];
      const normalized = Math.min(1.0, (sum / dataArray.length) / 100.0);
      if (self._onLevel) self._onLevel(normalized);
      
      self._rafId = requestAnimationFrame(function() { self._loop(); });
    }
  };

  // ═══════════════════════════════════════════
  // VOICE RECOGNIZER — STT ultra-réactif
  // ═══════════════════════════════════════════
  const VoiceRecognizer = {
    recognition: null,
    isListening: false,
    _autoRestart: false,
    _silenceTimer: null,
    _idleTimer: null,
    _currentAccumulatedText: '',
    SILENCE_TIMEOUT: 1800,  // 1.8s de silence après avoir parlé -> validation auto !
    IDLE_TIMEOUT: 12000,    // 12s sans aucune parole -> mise en veille douce du micro
    
    start: function(lang, callbacks) {
      const self = this;
      if (self.isListening) self.stop();
      
      const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
      if (!SR) {
        if (callbacks.onError) callbacks.onError('SpeechRecognition non supporté');
        return;
      }
      
      self._callbacks = callbacks;
      self._currentAccumulatedText = '';
      self.recognition = new SR();
      self.recognition.lang = lang || 'fr-FR';
      self.recognition.continuous = true;
      self.recognition.interimResults = true;
      self.recognition.maxAlternatives = 1;
      self._autoRestart = true;
      
      self.recognition.onstart = function() {
        self.isListening = true;
        self._startIdleTimer();
        if (callbacks.onListenStart) callbacks.onListenStart();

        // Détection Brave : avertir l'utilisateur si aucun résultat ne parvient à cause du blocage Brave
        const isBrave = (navigator.brave && typeof navigator.brave.isBrave === 'function') || 
                        navigator.userAgent.includes('Brave');
        if (isBrave) {
          setTimeout(function() {
            if (self.isListening && !self._currentAccumulatedText) {
              console.warn('[VoiceRecognizer] Brave bloque la reconnaissance vocale Google par défaut.');
              if (callbacks.onPartialTranscript) {
                callbacks.onPartialTranscript("⚠️ Brave bloque la voix Google : Activez l'option dans brave://settings/privacy ou utilisez Google Chrome.");
              }
            }
          }, 3500);
        }
      };
      
      self.recognition.onresult = function(event) {
        let interim = '';
        let finalChunk = '';
        
        for (let i = event.resultIndex; i < event.results.length; ++i) {
          const transcript = event.results[i][0].transcript;
          if (event.results[i].isFinal) {
            finalChunk += transcript + ' ';
          } else {
            interim += transcript;
          }
        }
        
        if (finalChunk.trim().length > 0) {
          self._currentAccumulatedText = (self._currentAccumulatedText + ' ' + finalChunk).trim();
        }
        
        const fullCurrentText = (self._currentAccumulatedText + ' ' + interim).trim();
        
        if (fullCurrentText.length > 0) {
          self._clearIdleTimer();
          if (callbacks.onPartialTranscript) {
            callbacks.onPartialTranscript(fullCurrentText);
          }
          // Armer le timer de silence automatique
          self._resetSilenceTimer(fullCurrentText);
        }
      };
      
      self.recognition.onerror = function(event) {
        console.warn('[VoiceRecognizer] Event error:', event.error);
        if (event.error === 'no-speech' || event.error === 'aborted') {
          return;
        }
        // Stopper la boucle de redémarrage auto sur erreur fatale (permission micro refusée, réseau, etc.)
        self._autoRestart = false;
        self.isListening = false;
        self._clearSilenceTimer();
        if (callbacks.onError) callbacks.onError(event.error);
      };
      
      self.recognition.onend = function() {
        console.log('[VoiceRecognizer] Session terminée. autoRestart=', self._autoRestart, 'isListening=', self.isListening);
        if (self._autoRestart && self.isListening) {
          // Attendre 150ms que Chrome libère l'interface audio avant de redémarrer
          setTimeout(function() {
            if (self._autoRestart && self.isListening) {
              try {
                self.recognition.start();
                console.log('[VoiceRecognizer] Auto-restart actif réussi.');
              } catch (e) {
                console.log('[VoiceRecognizer] Nouvelle instance après coupure...');
                try {
                  self.start(lang, callbacks);
                } catch(e2) {
                  console.warn('[VoiceRecognizer] Échec start instance:', e2);
                }
              }
            }
          }, 150);
          return;
        }
        self._flushFinal();
        self.isListening = false;
        self._clearSilenceTimer();
        if (callbacks.onListenEnd) callbacks.onListenEnd();
      };
      
      try {
        self.recognition.start();
      } catch(err) {
        console.error('[VoiceRecognizer] Erreur démarrage:', err);
        if (callbacks.onError) callbacks.onError(err.toString());
      }
    },
    
    _flushFinal: function() {
      const self = this;
      if (self._currentAccumulatedText && self._currentAccumulatedText.trim().length > 0) {
        const textToSubmit = self._currentAccumulatedText.trim();
        self._currentAccumulatedText = '';
        if (self._callbacks && self._callbacks.onFinalTranscript) {
          console.log('[VoiceRecognizer] Envoi transcription finale:', textToSubmit);
          self._callbacks.onFinalTranscript(textToSubmit);
        }
      }
    },
    
    stop: function() {
      this._autoRestart = false;
      this._clearSilenceTimer();
      this._clearIdleTimer();
      this._flushFinal();
      if (this.recognition) {
        try { this.recognition.stop(); } catch(e) {}
      }
      this.isListening = false;
    },

    _startIdleTimer: function() {
      const self = this;
      self._clearIdleTimer();
      self._idleTimer = setTimeout(function() {
        if (self.isListening && !self._currentAccumulatedText) {
          console.log('[VoiceRecognizer] Aucune parole depuis 12s -> mise en veille.');
          self._autoRestart = false;
          self.stop();
          if (window.QuantisVoice && window.QuantisVoice.listeners && window.QuantisVoice.listeners.onSilenceTimeout) {
            window.QuantisVoice.listeners.onSilenceTimeout();
          }
        }
      }, self.IDLE_TIMEOUT);
    },

    _clearIdleTimer: function() {
      if (this._idleTimer) {
        clearTimeout(this._idleTimer);
        this._idleTimer = null;
      }
    },
    
    _resetSilenceTimer: function(currentText) {
      const self = this;
      self._clearSilenceTimer();
      self._silenceTimer = setTimeout(function() {
        if (currentText && currentText.trim().length > 0) {
          console.log('[VoiceRecognizer] Silence détecté après parole. Validation automatique de :', currentText);
          self._currentAccumulatedText = currentText;
          self._flushFinal();
          self.stop();
        }
      }, self.SILENCE_TIMEOUT);
    },
    
    _clearSilenceTimer: function() {
      if (this._silenceTimer) {
        clearTimeout(this._silenceTimer);
        this._silenceTimer = null;
      }
    }
  };

  // ═══════════════════════════════════════════
  // VOICE SYNTH — Synthèse vocale fluide
  // ═══════════════════════════════════════════
  const VoiceSynth = {
    currentUtterance: null,
    isSpeaking: false,
    _selectedVoice: null,
    
    init: function() {
      const self = this;
      if (!('speechSynthesis' in window)) return;
      
      function loadVoices() {
        const voices = window.speechSynthesis.getVoices();
        if (voices.length > 0) {
          // Priorité 1: Henri (voix masculine française naturelle recommandée)
          self._selectedVoice = voices.find(function(v) {
            return v.lang.startsWith('fr') && v.name.toLowerCase().includes('henri');
          }) || 
          // Priorité 2: Voix Natural ou Online française
          voices.find(function(v) {
            return v.lang.startsWith('fr') && (v.name.includes('Natural') || v.name.includes('Online'));
          }) ||
          // Priorité 3: Voix Google français ou Thomas
          voices.find(function(v) {
            return v.lang.startsWith('fr') && (v.name.includes('Google') || v.name.includes('Thomas'));
          }) || 
          // Priorité 4: Toute voix française
          voices.find(function(v) { return v.lang.startsWith('fr'); });

          if (self._selectedVoice) {
            console.log('[VoiceSynth] Voix française active :', self._selectedVoice.name);
          }
        }
      }
      
      loadVoices();
      if (window.speechSynthesis.onvoiceschanged !== undefined) {
        window.speechSynthesis.onvoiceschanged = loadVoices;
      }
    },
    
    speak: function(text, callbacks) {
      const self = this;
      if (!('speechSynthesis' in window)) {
        if (callbacks && callbacks.onEnd) callbacks.onEnd();
        return;
      }

      // Couper immédiatement le micro avant de parler pour éviter l'écho des haut-parleurs !
      if (VoiceRecognizer.isListening) {
        VoiceRecognizer.stop();
      }
      AudioAnalyser.stop();

      try {
        if (window.speechSynthesis.paused) {
          window.speechSynthesis.resume();
        }
      } catch(_) {}

      if (self._watchdogTimer) {
        clearTimeout(self._watchdogTimer);
        self._watchdogTimer = null;
      }
      if (self._pollInterval) {
        clearInterval(self._pollInterval);
        self._pollInterval = null;
      }
      if (self._endDelayTimer) {
        clearTimeout(self._endDelayTimer);
        self._endDelayTimer = null;
      }

      window.speechSynthesis.cancel();
      if (!text || text.trim() === '') {
        if (callbacks && callbacks.onEnd) callbacks.onEnd();
        return;
      }

      let clean = text
        .replace(/[*#_`~>|]/g, ' ')
        .replace(/\[([^\]]+)\]\([^\)]+\)/g, '$1')
        .replace(/[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}]/gu, ' ')
        .replace(/(\d{1,3}(?:[\s\u00A0\u202F]\d{3})+)(?:[.,]00)?\s*(?:F\s*CFA|FCFA|XOF|F\b)/gi, function(_, num) {
          return num.replace(/[\s\u00A0\u202F]/g, '') + ' francs CFA';
        })
        .replace(/(\d{1,3}(?:[\s\u00A0\u202F]\d{3})+)/g, function(num) {
          return num.replace(/[\s\u00A0\u202F]/g, '');
        })
        .replace(/\b(?:F\s*CFA|FCFA|XOF)\b/gi, 'francs CFA')
        .replace(/\n+/g, '. ')
        .replace(/\s+/g, ' ')
        .trim();

      const utterance = new SpeechSynthesisUtterance(clean);
      utterance.lang = 'fr-FR';
      utterance.rate = 1.08;
      utterance.pitch = 1.0;

      if (self._selectedVoice) {
        utterance.voice = self._selectedVoice;
      }

      let startedNotified = false;
      let endedNotified = false;
      function notifyStart() {
        if (startedNotified) return;
        startedNotified = true;
        self.isSpeaking = true;
        if (callbacks && callbacks.onStart) callbacks.onStart();
      }
      function notifyEnd() {
        if (endedNotified) return;
        endedNotified = true;
        if (self._watchdogTimer) {
          clearTimeout(self._watchdogTimer);
          self._watchdogTimer = null;
        }
        if (self._pollInterval) {
          clearInterval(self._pollInterval);
          self._pollInterval = null;
        }
        // Garde anti-écho de 450ms pour laisser le son des haut-parleurs s'éteindre complètement
        self._endDelayTimer = setTimeout(function() {
          self.isSpeaking = false;
          if (callbacks && callbacks.onEnd) callbacks.onEnd();
        }, 450);
      }

      utterance.onstart = notifyStart;

      utterance.onboundary = function(event) {
        if (event.name === 'word' && callbacks && callbacks.onWord) {
          const word = clean.substring(event.charIndex, event.charIndex + (event.charLength || 6));
          callbacks.onWord(word, event.charIndex, clean.length);
        }
      };

      utterance.onend = notifyEnd;
      utterance.onerror = notifyEnd;

      // Signaler immédiatement l'état speaking pour bloquer tout redémarrage prématuré du micro
      const startedAt = Date.now();
      notifyStart();
      self.currentUtterance = utterance;
      window.speechSynthesis.speak(utterance);

      // Polling fiable toutes les 250ms : garantit que onSpeakEnd se déclenche TOUJOURS
      // même sur Chrome Linux/Android quand utterance.onend est parfois omis par le navigateur !
      self._pollInterval = setInterval(function() {
        if (endedNotified) {
          clearInterval(self._pollInterval);
          self._pollInterval = null;
          return;
        }
        const elapsed = Date.now() - startedAt;
        if (elapsed > 700 && !window.speechSynthesis.speaking && !window.speechSynthesis.pending) {
          notifyEnd();
        }
      }, 250);

      // Watchdog max de sécurité
      const maxDurationMs = Math.min(22000, Math.max(3500, clean.length * 85));
      self._watchdogTimer = setTimeout(function() {
        if (!endedNotified) {
          try { window.speechSynthesis.cancel(); } catch(_) {}
          notifyEnd();
        }
      }, maxDurationMs);
    },

    stop: function() {
      this.isSpeaking = false;
      if (this._watchdogTimer) {
        clearTimeout(this._watchdogTimer);
        this._watchdogTimer = null;
      }
      if (this._pollInterval) {
        clearInterval(this._pollInterval);
        this._pollInterval = null;
      }
      if (this._endDelayTimer) {
        clearTimeout(this._endDelayTimer);
        this._endDelayTimer = null;
      }
      if ('speechSynthesis' in window) {
        window.speechSynthesis.cancel();
      }
    }
  };

  // ═══════════════════════════════════════════
  // AUDIO RECORDER FALLBACK (Brave, Firefox, Safari iOS, Edge & secours réseau Chrome)
  // Enregistre l'audio micro via MediaRecorder + détection silence (VAD)
  // et envoie l'audio directement à Gemini Audio natif !
  // ═══════════════════════════════════════════
  const AudioRecorderFallback = {
    mediaRecorder: null,
    chunks: [],
    isRecording: false,
    _startedAt: 0,
    _hasSpeech: false,
    _speechFrames: 0,
    _ambientFloor: 0.025,
    _silenceSince: 0,
    _idleTimer: null,
    _mimeType: 'audio/webm',
    _discardOnStop: false,

    isAvailable: function() {
      return typeof MediaRecorder !== 'undefined' &&
             !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
    },

    _pickMimeType: function() {
      const candidates = [
        'audio/webm;codecs=opus',
        'audio/webm',
        'audio/mp4',
        'audio/ogg;codecs=opus',
        'audio/ogg'
      ];
      for (let i = 0; i < candidates.length; i++) {
        try {
          if (MediaRecorder.isTypeSupported(candidates[i])) return candidates[i];
        } catch (_) {}
      }
      return '';
    },

    // Convertit un Blob WebM/Opus/MP4 en WAV PCM 16 kHz mono universel (en-tête RIFF propre 100 % garanti pour Gemini Audio)
    _encodeMonoWav16k: function(audioBuffer) {
      const targetRate = 16000;
      const srcRate = audioBuffer.sampleRate;
      const numChannels = audioBuffer.numberOfChannels;
      const srcLen = audioBuffer.length;
      const ratio = srcRate / targetRate;
      const outLen = Math.max(1, Math.floor(srcLen / ratio));
      const mono = new Float32Array(outLen);

      for (let i = 0; i < outLen; i++) {
        const start = Math.floor(i * ratio);
        const end = Math.min(srcLen, Math.floor((i + 1) * ratio));
        let sum = 0;
        let count = 0;
        for (let c = 0; c < numChannels; c++) {
          const chData = audioBuffer.getChannelData(c);
          for (let j = start; j < end; j++) {
            sum += chData[j];
            count++;
          }
        }
        mono[i] = count > 0 ? (sum / count) : 0;
      }

      const dataSize = outLen * 2;
      const buffer = new ArrayBuffer(44 + dataSize);
      const view = new DataView(buffer);
      function writeStr(offset, str) {
        for (let i = 0; i < str.length; i++) view.setUint8(offset + i, str.charCodeAt(i));
      }
      writeStr(0, 'RIFF');
      view.setUint32(4, 36 + dataSize, true);
      writeStr(8, 'WAVE');
      writeStr(12, 'fmt ');
      view.setUint32(16, 16, true);
      view.setUint16(20, 1, true); // PCM
      view.setUint16(22, 1, true); // Mono
      view.setUint32(24, targetRate, true);
      view.setUint32(28, targetRate * 2, true);
      view.setUint16(32, 2, true);
      view.setUint16(34, 16, true);
      writeStr(36, 'data');
      view.setUint32(40, dataSize, true);

      let offset = 44;
      for (let i = 0; i < outLen; i++) {
        const s = Math.max(-1, Math.min(1, mono[i]));
        view.setInt16(offset, s < 0 ? s * 0x8000 : s * 0x7FFF, true);
        offset += 2;
      }
      return new Blob([buffer], { type: 'audio/wav' });
    },

    _blobToBase64: function(blob, mime, onDone) {
      const reader = new FileReader();
      reader.onloadend = function() {
        const result = typeof reader.result === 'string' ? reader.result : '';
        const idx = result.indexOf(',');
        const base64 = idx >= 0 ? result.substring(idx + 1) : result;
        if (base64) onDone(base64, mime);
      };
      reader.readAsDataURL(blob);
    },

    start: function(stream, callbacks) {
      const self = this;
      if (self.isRecording) self.stop(true);
      self.chunks = [];
      self._hasSpeech = false;
      self._speechFrames = 0;
      self._ambientFloor = 0.025;
      self._silenceSince = 0;
      self._discardOnStop = false;
      self._startedAt = Date.now();

      try {
        const mime = self._pickMimeType();
        self._mimeType = mime || 'audio/webm';
        self.mediaRecorder = mime
          ? new MediaRecorder(stream, { mimeType: mime })
          : new MediaRecorder(stream);

        self.mediaRecorder.ondataavailable = function(e) {
          if (e.data && e.data.size > 0) {
            self.chunks.push(e.data);
          }
        };

        self.mediaRecorder.onstop = function() {
          self.isRecording = false;
          self._clearIdleTimer();
          AudioAnalyser.stop();
          const duration = Date.now() - self._startedAt;
          const chunksCopy = self.chunks.slice();
          self.chunks = [];
          const shouldDiscard = self._discardOnStop;
          self._discardOnStop = false;

          if (callbacks.onListenEnd) callbacks.onListenEnd();

          if (shouldDiscard || chunksCopy.length === 0 || duration < 400) {
            return;
          }

          const rawBlob = new Blob(chunksCopy, { type: self._mimeType || 'audio/webm' });
          if (rawBlob.size < 600) return;

          const cleanFallbackMime = (self._mimeType || 'audio/webm').split(';')[0].trim();

          // Convertir en WAV PCM 16 kHz propre (évite les en-têtes EBML incomplets de MediaRecorder Brave/Chromium)
          const AC = window.AudioContext || window.webkitAudioContext;
          if (AC && rawBlob.arrayBuffer) {
            rawBlob.arrayBuffer().then(function(arrBuf) {
              const ctx = ClapDetector.audioContext || new AC();
              return ctx.decodeAudioData(arrBuf.slice(0));
            }).then(function(audioBuf) {
              const wavBlob = self._encodeMonoWav16k(audioBuf);
              self._blobToBase64(wavBlob, 'audio/wav', function(b64, m) {
                if (callbacks.onAudioCaptured) callbacks.onAudioCaptured(b64, m);
              });
            }).catch(function(decodeErr) {
              console.warn('[AudioRecorderFallback] Fallback brut après decodeAudioData:', decodeErr);
              self._blobToBase64(rawBlob, cleanFallbackMime, function(b64, m) {
                if (callbacks.onAudioCaptured) callbacks.onAudioCaptured(b64, m);
              });
            });
          } else {
            self._blobToBase64(rawBlob, cleanFallbackMime, function(b64, m) {
              if (callbacks.onAudioCaptured) callbacks.onAudioCaptured(b64, m);
            });
          }
        };

        self.mediaRecorder.start(250);
        self.isRecording = true;
        if (callbacks.onListenStart) callbacks.onListenStart();
        if (callbacks.onPartialTranscript) {
          callbacks.onPartialTranscript('🎙️ Parlez — pause 2s ou cliquez Stop pour envoyer');
        }

        // Timeout 12s si aucune parole détectée
        self._clearIdleTimer();
        self._idleTimer = setTimeout(function() {
          if (self.isRecording && !self._hasSpeech) {
            console.log('[AudioRecorderFallback] Aucune parole depuis 12s -> veille.');
            self._discardOnStop = true;
            self.stop(true);
            if (window.QuantisVoice && window.QuantisVoice.listeners && window.QuantisVoice.listeners.onSilenceTimeout) {
              window.QuantisVoice.listeners.onSilenceTimeout();
            }
          }
        }, 12000);
      } catch (err) {
        self.isRecording = false;
        if (callbacks.onError) callbacks.onError(err.toString());
      }
    },

    onAudioLevel: function(level, callbacks) {
      if (!this.isRecording) return;
      const now = Date.now();
      const elapsed = now - this._startedAt;

      // Calibration bruit ambiant pendant les 300 premières ms
      if (elapsed < 300) {
        this._ambientFloor = this._ambientFloor * 0.7 + level * 0.3;
        return;
      }

      const speechThreshold = Math.max(0.048, this._ambientFloor * 1.85);
      if (level > speechThreshold) {
        this._speechFrames++;
        if (!this._hasSpeech && this._speechFrames >= 4) {
          this._hasSpeech = true;
          this._clearIdleTimer();
          if (callbacks && callbacks.onPartialTranscript) {
            callbacks.onPartialTranscript('🎙️ Je vous entends…');
          }
        }
        this._silenceSince = 0;
      } else if (this._hasSpeech) {
        if (this._silenceSince === 0) {
          this._silenceSince = now;
        } else if (now - this._silenceSince >= 1800 && elapsed >= 1000) {
          console.log('[AudioRecorderFallback] Fin de phrase détectée -> envoi WAV 16kHz à Gemini.');
          this.stop(false);
        }
      } else {
        this._speechFrames = Math.max(0, this._speechFrames - 1);
      }
    },

    stop: function(discard) {
      this._clearIdleTimer();
      if (discard) this._discardOnStop = true;
      if (this.mediaRecorder && this.mediaRecorder.state !== 'inactive') {
        try { this.mediaRecorder.stop(); } catch (_) {}
      }
      this.isRecording = false;
    },

    _clearIdleTimer: function() {
      if (this._idleTimer) {
        clearTimeout(this._idleTimer);
        this._idleTimer = null;
      }
    }
  };

  // ═══════════════════════════════════════════
  // QUANTIS VOICE BRIDGE — API window.QuantisVoice
  // ═══════════════════════════════════════════
  window.QuantisVoice = {
    mode: 'standby',
    _preferAudioFallback: false,
    _activeFallbackMode: false,
    clapDetector: ClapDetector,
    recognizer: VoiceRecognizer,
    recorderFallback: AudioRecorderFallback,
    synth: VoiceSynth,
    audioAnalyser: AudioAnalyser,

    listeners: {
      onWakeUp: null,
      onPartialTranscript: null,
      onFinalTranscript: null,
      onAudioCaptured: null,
      onAudioLevel: null,
      onListenStart: null,
      onListenEnd: null,
      onSpeakStart: null,
      onSpeakEnd: null,
      onSpeakWord: null,
      onSilenceTimeout: null,
      onError: null
    },

    _shouldUseAudioFallback: function() {
      if (this._preferAudioFallback) return true;
      const hasSR = ('SpeechRecognition' in window || 'webkitSpeechRecognition' in window);
      if (!hasSR) return true;
      // Brave bloque l'API SpeechRecognition de Google -> utiliser directement Gemini Audio !
      const isBrave = (navigator.brave && typeof navigator.brave.isBrave === 'function') ||
                      (navigator.userAgent && navigator.userAgent.indexOf('Brave') !== -1);
      return isBrave;
    },

    initJarvis: function() {
      // Écoute de réveil (double clap) désactivée pour ne jamais solliciter le micro automatiquement.
      VoiceSynth.init();
      return true;
    },

    _startAudioFallbackFlow: function() {
      const self = this;
      self._activeFallbackMode = true;
      if (!AudioRecorderFallback.isAvailable()) {
        if (self.listeners.onError) self.listeners.onError('SpeechRecognition non supporté');
        return;
      }

      const fallbackCallbacks = {
        onListenStart: function() {
          if (self.listeners.onListenStart) self.listeners.onListenStart();
        },
        onPartialTranscript: function(text) {
          if (self.listeners.onPartialTranscript) self.listeners.onPartialTranscript(text);
        },
        onAudioCaptured: function(base64, mimeType) {
          if (self.listeners.onAudioCaptured) self.listeners.onAudioCaptured(base64, mimeType);
        },
        onListenEnd: function() {
          if (self.listeners.onListenEnd) self.listeners.onListenEnd();
        },
        onError: function(err) {
          if (self.listeners.onError) self.listeners.onError(err);
        }
      };

      function startWithStream(stream) {
        const AC = window.AudioContext || window.webkitAudioContext;
        if (!ClapDetector.audioContext) ClapDetector.audioContext = new AC();
        if (ClapDetector.audioContext.state === 'suspended') {
          ClapDetector.audioContext.resume();
        }
        ClapDetector.stream = stream;
        AudioAnalyser.start(ClapDetector.audioContext, stream, function(level) {
          if (self.listeners.onAudioLevel) self.listeners.onAudioLevel(level);
          AudioRecorderFallback.onAudioLevel(level, fallbackCallbacks);
        });
        AudioRecorderFallback.start(stream, fallbackCallbacks);
      }

      if (ClapDetector.stream && ClapDetector.stream.active) {
        startWithStream(ClapDetector.stream);
      } else {
        navigator.mediaDevices.getUserMedia({ audio: true })
          .then(startWithStream)
          .catch(function(err) {
            if (self.listeners.onError) self.listeners.onError(err && err.name ? err.name : 'not-allowed');
          });
      }
    },

    startListening: function(lang) {
      const self = this;
      // Toujours couper la synthèse vocale avant d'ouvrir le micro (zéro écho haut-parleur !)
      if (VoiceSynth.isSpeaking) {
        VoiceSynth.stop();
      }
      self.mode = 'active';
      ClapDetector.pause();

      // Mode Universel Gemini Audio (Brave, Firefox, Safari iOS, ou après erreur réseau Chrome)
      if (self._shouldUseAudioFallback()) {
        self._startAudioFallbackFlow();
        return;
      }

      self._activeFallbackMode = false;

      if (ClapDetector.audioContext && ClapDetector.audioContext.state === 'suspended') {
        ClapDetector.audioContext.resume();
      }
      if (ClapDetector.audioContext) {
        SoundFx.playWakeChime(ClapDetector.audioContext);
      }

      function hookAnalyser(ctx, stream) {
        AudioAnalyser.start(ctx, stream, function(level) {
          if (self.listeners.onAudioLevel) self.listeners.onAudioLevel(level);
        });
      }

      if (ClapDetector.audioContext && ClapDetector.stream && ClapDetector.stream.active) {
        hookAnalyser(ClapDetector.audioContext, ClapDetector.stream);
      } else if (navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
        navigator.mediaDevices.getUserMedia({ audio: true }).then(function(stream) {
          const AC = window.AudioContext || window.webkitAudioContext;
          if (!ClapDetector.audioContext) ClapDetector.audioContext = new AC();
          ClapDetector.stream = stream;
          hookAnalyser(ClapDetector.audioContext, stream);
        }).catch(function(_) {});
      }

      VoiceRecognizer.start(lang || 'fr-FR', {
        onListenStart: function() {
          if (self.listeners.onListenStart) self.listeners.onListenStart();
        },
        onPartialTranscript: function(text) {
          if (self.listeners.onPartialTranscript) self.listeners.onPartialTranscript(text);
        },
        onFinalTranscript: function(text) {
          if (self.listeners.onFinalTranscript) self.listeners.onFinalTranscript(text);
        },
        onListenEnd: function() {
          if (!self._activeFallbackMode && self.listeners.onListenEnd) {
            self.listeners.onListenEnd();
          }
        },
        onError: function(err) {
          // Si Google SpeechRecognition échoue (Brave, réseau, service bloqué),
          // basculer SILENCIEUSEMENT et immédiatement vers Gemini Audio natif !
          if ((err === 'network' || err === 'service-not-allowed' || err === 'SpeechRecognition non supporté') &&
              AudioRecorderFallback.isAvailable()) {
            console.log('[QuantisVoice] Bascule transparente vers MediaRecorder + Gemini Audio (' + err + ')');
            self._preferAudioFallback = true;
            VoiceRecognizer.stop();
            self._startAudioFallbackFlow();
            return;
          }
          if (self.listeners.onError) self.listeners.onError(err);
        }
      });
    },

    stopListening: function() {
      if (this._activeFallbackMode || AudioRecorderFallback.isRecording) {
        AudioRecorderFallback.stop(false);
      }
      VoiceRecognizer.stop();
      AudioAnalyser.stop();
      this.mode = 'standby';
      ClapDetector.resume();
    },
    
    speak: function(text) {
      const self = this;
      self.mode = 'speaking';
      
      VoiceSynth.speak(text, {
        onStart: function() {
          if (self.listeners.onSpeakStart) self.listeners.onSpeakStart();
        },
        onWord: function(word, charIndex, totalLength) {
          if (self.listeners.onSpeakWord) self.listeners.onSpeakWord(word, charIndex, totalLength);
        },
        onEnd: function() {
          self.mode = 'standby';
          if (self.listeners.onSpeakEnd) self.listeners.onSpeakEnd();
          ClapDetector.resume();
        }
      });
    },
    
    stopSpeaking: function() {
      VoiceSynth.stop();
      this.mode = 'standby';
      ClapDetector.resume();
    },
    
    isSupported: function() {
      const hasSpeech = 'SpeechRecognition' in window || 'webkitSpeechRecognition' in window;
      const hasRecorder = AudioRecorderFallback.isAvailable();
      const hasMic = !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
      return (hasSpeech || hasRecorder) && hasMic;
    },
    
    init: function() { return this.isSupported(); }
  };

  // Écoute automatique en arrière-plan désactivée (pas de demande micro au clic/touche).
  if (typeof window !== 'undefined') {
    window.addEventListener('load', function() {
      window.QuantisVoice.synth.init();
    });
  }
})();
