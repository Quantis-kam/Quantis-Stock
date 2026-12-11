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
    SILENCE_TIMEOUT: 1150,  // 1.15s de silence après avoir parlé -> validation auto rapide
    IDLE_TIMEOUT: 12000,    // 12s sans aucune parole -> mise en veille douce du micro
    
    start: function(lang, callbacks) {
      const self = this;
      if (self.isListening) self.stop();
      
      const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
      if (!SR) {
        if (callbacks.onError) callbacks.onError('SpeechRecognition non supporté');
        return;
      }
      
      const isAndroid = /Android/i.test(navigator.userAgent || '');
      self._callbacks = callbacks;
      self._currentAccumulatedText = '';
      self.recognition = new SR();
      self.recognition.lang = lang || 'fr-FR';
      // Sur Android Chrome, continuous=false évite la duplication des mots et libère proprement le micro
      self.recognition.continuous = !isAndroid;
      self.recognition.interimResults = true;
      self.recognition.maxAlternatives = 1;
      self._autoRestart = !isAndroid;
      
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
                callbacks.onPartialTranscript("Reconnaissance vocale bloquee par ce navigateur.");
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
    _audioEl: null,
    _activeBlobUrl: null,
    _audioUnlocked: false,

    // Déverrouille un élément <audio> unique pendant le clic/tap utilisateur
    // (indispensable sur Android Chrome, Brave Mobile et Safari iOS pour lire la voix neurale après un appel réseau).
    unlockAudio: function() {
      if (this._audioUnlocked) return;
      try {
        if (!this._audioEl) {
          this._audioEl = new Audio();
          this._audioEl.preload = 'auto';
        }
        // WAV silencieux minimal de 44 octets
        this._audioEl.src = 'data:audio/wav;base64,UklGRigAAABXQVZFZm10IBIAAAABAAEARKwAAIhYAQACABAAAABkYXRhAgAAAAEA';
        this._audioEl.volume = 0.01;
        const p = this._audioEl.play();
        if (p && typeof p.then === 'function') {
          p.then(function() {
            try {
              VoiceSynth._audioEl.pause();
              VoiceSynth._audioEl.currentTime = 0;
              VoiceSynth._audioEl.volume = 1.0;
              VoiceSynth._audioUnlocked = true;
            } catch (_) {}
          }).catch(function(_) {});
        }
      } catch (_) {}
    },
    
    init: function() {
      const self = this;
      if (!('speechSynthesis' in window)) return;
      
      function loadVoices() {
        const voices = window.speechSynthesis.getVoices();
        if (voices.length > 0) {
          // Priorité 1: Voix neurales naturelles françaises (Vivienne, Denise, Henri, Remy, Amélie)
          self._selectedVoice = voices.find(function(v) {
            const n = v.name.toLowerCase();
            return v.lang.startsWith('fr') && (n.includes('vivienne') || n.includes('denise') || n.includes('henri') || n.includes('remy') || n.includes('amélie') || n.includes('amelie'));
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
            console.log('[VoiceSynth] Voix française de secours active :', self._selectedVoice.name);
          }
        }
      }
      
      loadVoices();
      if (window.speechSynthesis.onvoiceschanged !== undefined) {
        window.speechSynthesis.onvoiceschanged = loadVoices;
      }
    },

    _stopNeuralAudio: function() {
      if (this._audioEl) {
        try {
          this._audioEl.onended = null;
          this._audioEl.onerror = null;
          this._audioEl.pause();
          this._audioEl.currentTime = 0;
        } catch (_) {}
      }
      if (this._activeBlobUrl) {
        try { URL.revokeObjectURL(this._activeBlobUrl); } catch (_) {}
        this._activeBlobUrl = null;
      }
    },

    // Lit un clip audio WAV neural renvoyé par le serveur (voix humaine naturelle)
    // avec bascule automatique sur speechSynthesis si le navigateur refuse la lecture.
    playAudio: function(base64Audio, mimeType, fallbackText, callbacks) {
      const self = this;

      if (VoiceRecognizer.isListening) VoiceRecognizer.stop();
      if (AudioRecorderFallback.isRecording) AudioRecorderFallback.stop(true);
      AudioAnalyser.stop();

      self.stop();

      if (!base64Audio) {
        if (fallbackText) {
          self.speak(fallbackText, callbacks);
        } else if (callbacks && callbacks.onEnd) {
          callbacks.onEnd();
        }
        return;
      }

      try {
        const binary = window.atob(base64Audio);
        const len = binary.length;
        const bytes = new Uint8Array(len);
        for (let i = 0; i < len; i++) bytes[i] = binary.charCodeAt(i);
        const blob = new Blob([bytes], { type: mimeType || 'audio/wav' });
        const blobUrl = URL.createObjectURL(blob);
        self._activeBlobUrl = blobUrl;

        if (!self._audioEl) {
          self._audioEl = new Audio();
        }
        const audio = self._audioEl;
        audio.volume = 1.0;
        audio.src = blobUrl;

        let ended = false;
        function finish() {
          if (ended) return;
          ended = true;
          if (self._watchdogTimer) {
            clearTimeout(self._watchdogTimer);
            self._watchdogTimer = null;
          }
          self._stopNeuralAudio();
          // Garde anti-écho 450ms après la fin de la voix neurale
          self._endDelayTimer = setTimeout(function() {
            self.isSpeaking = false;
            if (callbacks && callbacks.onEnd) callbacks.onEnd();
          }, 450);
        }

        function fallbackNow(reason) {
          if (ended) return;
          ended = true;
          console.warn('[VoiceSynth] Bascule speechSynthesis après erreur audio neural:', reason);
          if (self._watchdogTimer) {
            clearTimeout(self._watchdogTimer);
            self._watchdogTimer = null;
          }
          self._stopNeuralAudio();
          self.isSpeaking = false;
          if (fallbackText) {
            self.speak(fallbackText, callbacks);
          } else if (callbacks && callbacks.onEnd) {
            callbacks.onEnd();
          }
        }

        audio.onended = finish;
        audio.onerror = function() { fallbackNow('audio.onerror'); };

        self.isSpeaking = true;
        if (callbacks && callbacks.onStart) callbacks.onStart();

        self._watchdogTimer = setTimeout(function() {
          finish();
        }, 35000);

        const playPromise = audio.play();
        if (playPromise && typeof playPromise.catch === 'function') {
          playPromise.catch(function(err) {
            fallbackNow(err && err.name ? err.name : err);
          });
        }
      } catch (err) {
        self._stopNeuralAudio();
        self.isSpeaking = false;
        if (fallbackText) {
          self.speak(fallbackText, callbacks);
        } else if (callbacks && callbacks.onEnd) {
          callbacks.onEnd();
        }
      }
    },
    
    speak: function(text, callbacks) {
      const self = this;
      self._stopNeuralAudio();
      if (!('speechSynthesis' in window)) {
        if (callbacks && callbacks.onEnd) callbacks.onEnd();
        return;
      }

      // Couper immédiatement le micro avant de parler pour éviter l'écho des haut-parleurs !
      if (VoiceRecognizer.isListening) {
        VoiceRecognizer.stop();
      }
      if (AudioRecorderFallback.isRecording) {
        AudioRecorderFallback.stop(true);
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
      utterance.rate = 1.0;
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
      this._stopNeuralAudio();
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
  // Capture PCM synchrone directe via AudioContext -> WAV 16 kHz mono -> base64 synchrone.
  // Zéro MediaRecorder, zéro decodeAudioData, zéro FileReader -> impossible de figer !
  // ═══════════════════════════════════════════
  const AudioRecorderFallback = {
    isRecording: false,
    _pcmChunks: [],
    _sampleRate: 48000,
    _sourceNode: null,
    _processorNode: null,
    _muteGain: null,
    _callbacks: null,
    _startedAt: 0,
    _hasSpeech: false,
    _speechFrames: 0,
    _ambientFloor: 0.015,
    _silenceSince: 0,
    _idleTimer: null,
    _maxTimer: null,

    isAvailable: function() {
      const AC = window.AudioContext || window.webkitAudioContext;
      return !!AC && !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
    },

    // Coupe les silences début/fin et encode directement en WAV 8 kHz mono 16-bit ultra-léger (~3x plus petit sur 4G)
    _encodeChunksToWavBase64: function(chunks, srcRate) {
      let totalLen = 0;
      for (let i = 0; i < chunks.length; i++) totalLen += chunks[i].length;
      if (totalLen === 0) return '';

      const merged = new Float32Array(totalLen);
      let pos = 0;
      for (let i = 0; i < chunks.length; i++) {
        merged.set(chunks[i], pos);
        pos += chunks[i].length;
      }

      // Découpe intelligente des silences au début et à la fin (avec marge de 200ms avant / 220ms après)
      const trimAmp = 0.014;
      let startIdx = 0;
      let endIdx = totalLen;
      for (let i = 0; i < totalLen; i += 64) {
        if (Math.abs(merged[i]) > trimAmp) {
          startIdx = Math.max(0, i - Math.floor(srcRate * 0.20));
          break;
        }
      }
      for (let i = totalLen - 1; i >= startIdx; i -= 64) {
        if (Math.abs(merged[i]) > trimAmp) {
          endIdx = Math.min(totalLen, i + Math.floor(srcRate * 0.22));
          break;
        }
      }
      const trimmedLen = Math.max(1, endIdx - startIdx);

      // 8 kHz bande vocale téléphonique : parfaitement intelligible et 2x plus rapide à uploader/décoder
      const targetRate = 8000;
      const ratio = srcRate / targetRate;
      const outLen = Math.max(1, Math.floor(trimmedLen / ratio));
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
        const s0 = startIdx + Math.floor(i * ratio);
        const s1 = Math.min(endIdx, Math.max(s0 + 1, startIdx + Math.floor((i + 1) * ratio)));
        let sum = 0;
        for (let j = s0; j < s1; j++) sum += merged[j];
        const sample = Math.max(-1, Math.min(1, sum / (s1 - s0)));
        view.setInt16(offset, sample < 0 ? sample * 0x8000 : sample * 0x7FFF, true);
        offset += 2;
      }

      // Conversion base64 synchrone par tranches (aucun FileReader asynchrone)
      const bytes = new Uint8Array(buffer);
      let binary = '';
      const chunkSize = 0x2000;
      for (let i = 0; i < bytes.length; i += chunkSize) {
        const slice = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
        binary += String.fromCharCode.apply(null, slice);
      }
      return window.btoa(binary);
    },

    _teardownNodes: function() {
      this._clearTimers();
      try { if (this._processorNode) { this._processorNode.onaudioprocess = null; this._processorNode.disconnect(); } } catch (_) {}
      try { if (this._sourceNode) this._sourceNode.disconnect(); } catch (_) {}
      try { if (this._muteGain) this._muteGain.disconnect(); } catch (_) {}
      this._processorNode = null;
      this._sourceNode = null;
      this._muteGain = null;
    },

    start: function(audioContext, stream, callbacks) {
      const self = this;
      if (self.isRecording) self.stop(true);
      self._pcmChunks = [];
      self._sampleRate = audioContext.sampleRate || 48000;
      self._callbacks = callbacks;
      self._hasSpeech = false;
      self._speechFrames = 0;
      self._ambientFloor = 0.015;
      self._silenceSince = 0;
      self._startedAt = Date.now();

      try {
        if (audioContext.state === 'suspended') {
          audioContext.resume().catch(function(_) {});
        }
        const source = audioContext.createMediaStreamSource(stream);
        const processor = audioContext.createScriptProcessor(4096, 1, 1);
        const muteGain = audioContext.createGain();
        muteGain.gain.value = 0;

        processor.onaudioprocess = function(event) {
          if (!self.isRecording) return;
          const input = event.inputBuffer.getChannelData(0);
          const copy = new Float32Array(input.length);
          copy.set(input);
          self._pcmChunks.push(copy);

          // Calcul RMS instantané pour le visualiseur et la détection de parole (VAD)
          let sumSq = 0;
          for (let i = 0; i < copy.length; i++) sumSq += copy[i] * copy[i];
          const rms = Math.sqrt(sumSq / copy.length);
          const normalizedLevel = Math.min(1.0, rms * 6.5);

          if (callbacks.onAudioLevel) callbacks.onAudioLevel(normalizedLevel);
          self._handleVad(rms);
        };

        source.connect(processor);
        processor.connect(muteGain);
        muteGain.connect(audioContext.destination);

        self._sourceNode = source;
        self._processorNode = processor;
        self._muteGain = muteGain;
        self.isRecording = true;

        if (callbacks.onListenStart) callbacks.onListenStart();
        if (callbacks.onPartialTranscript) {
          callbacks.onPartialTranscript('Parlez, puis faites une pause ou cliquez Stop');
        }

        // Timeout 12s si aucune parole détectée
        self._idleTimer = setTimeout(function() {
          if (self.isRecording && !self._hasSpeech) {
            console.log('[AudioRecorderFallback] Aucune parole depuis 12s -> veille.');
            self.stop(true);
            if (window.QuantisVoice && window.QuantisVoice.listeners && window.QuantisVoice.listeners.onSilenceTimeout) {
              window.QuantisVoice.listeners.onSilenceTimeout();
            }
          }
        }, 12000);

        // Plafond 22s pour garder un clip WAV léger et réactif
        self._maxTimer = setTimeout(function() {
          if (self.isRecording) {
            console.log('[AudioRecorderFallback] Durée max atteinte -> envoi WAV.');
            self.stop(false);
          }
        }, 22000);
      } catch (err) {
        self.isRecording = false;
        self._teardownNodes();
        if (callbacks.onError) callbacks.onError(err && err.name ? err.name : err.toString());
      }
    },

    _handleVad: function(rms) {
      if (!this.isRecording) return;
      const now = Date.now();
      const elapsed = now - this._startedAt;

      if (elapsed < 350) {
        this._ambientFloor = this._ambientFloor * 0.7 + rms * 0.3;
        return;
      }

      const threshold = Math.max(0.012, this._ambientFloor * 2.1);
      if (rms > threshold) {
        this._speechFrames++;
        if (!this._hasSpeech && this._speechFrames >= 2) {
          this._hasSpeech = true;
          if (this._idleTimer) {
            clearTimeout(this._idleTimer);
            this._idleTimer = null;
          }
          if (this._callbacks && this._callbacks.onPartialTranscript) {
            this._callbacks.onPartialTranscript('Je vous entends...');
          }
        }
        this._silenceSince = 0;
      } else if (this._hasSpeech) {
        if (this._silenceSince === 0) {
          this._silenceSince = now;
        } else if (now - this._silenceSince >= 950 && elapsed >= 700) {
          console.log('[AudioRecorderFallback] Fin de phrase détectée -> envoi WAV 8kHz rapide.');
          this.stop(false);
        }
      } else {
        this._speechFrames = Math.max(0, this._speechFrames - 1);
      }
    },

    stop: function(discard) {
      if (!this.isRecording) {
        this._teardownNodes();
        return;
      }
      this.isRecording = false;
      this._teardownNodes();

      const callbacks = this._callbacks;
      const chunksCopy = this._pcmChunks.slice();
      this._pcmChunks = [];
      const durationMs = Date.now() - this._startedAt;

      if (discard) {
        if (callbacks && callbacks.onListenEnd) callbacks.onListenEnd();
        return;
      }

      if (chunksCopy.length === 0 || durationMs < 350) {
        if (callbacks && callbacks.onListenEnd) callbacks.onListenEnd();
        if (callbacks && callbacks.onError) {
          callbacks.onError('Audio trop court — parlez un peu plus longtemps avant de couper.');
        }
        return;
      }

      try {
        const base64Wav = this._encodeChunksToWavBase64(chunksCopy, this._sampleRate);
        if (!base64Wav) {
          if (callbacks && callbacks.onListenEnd) callbacks.onListenEnd();
          if (callbacks && callbacks.onError) {
            callbacks.onError('Aucun son capté par le micro. Vérifiez votre microphone.');
          }
          return;
        }
        console.log('[AudioRecorderFallback] WAV 16kHz prêt (' + Math.round(base64Wav.length / 1024) + ' Ko base64) -> envoi.');
        if (callbacks && callbacks.onPartialTranscript) {
          callbacks.onPartialTranscript('Transcription en cours...');
        }
        // Envoyer AVANT onListenEnd pour passer directement en mode processing sans flasher "Reprise du micro"
        if (callbacks && callbacks.onAudioCaptured) {
          callbacks.onAudioCaptured(base64Wav, 'audio/wav');
        }
        if (callbacks && callbacks.onListenEnd) {
          callbacks.onListenEnd();
        }
      } catch (err) {
        console.error('[AudioRecorderFallback] Erreur encodage WAV:', err);
        if (callbacks && callbacks.onListenEnd) callbacks.onListenEnd();
        if (callbacks && callbacks.onError) {
          callbacks.onError('Erreur capture audio : ' + (err.message || err.toString()));
        }
      }
    },

    _clearTimers: function() {
      if (this._idleTimer) { clearTimeout(this._idleTimer); this._idleTimer = null; }
      if (this._maxTimer) { clearTimeout(this._maxTimer); this._maxTimer = null; }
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
        onAudioLevel: function(level) {
          if (self.listeners.onAudioLevel) self.listeners.onAudioLevel(level);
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
          ClapDetector.audioContext.resume().catch(function(_) {});
        }
        ClapDetector.stream = stream;
        AudioRecorderFallback.start(ClapDetector.audioContext, stream, fallbackCallbacks);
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
      // Déverrouiller la lecture audio neurale dès le geste clic/tap (mobile Android/iOS)
      VoiceSynth.unlockAudio();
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

      // IMPORTANT (Android Chrome / Mobile) : ne PAS appeler getUserMedia() en parallèle de SpeechRecognition !
      // Android verrouille le micro sur une seule source : getUserMedia bloquerait SpeechRecognition.
      if (self._srPulseTimer) {
        clearInterval(self._srPulseTimer);
        self._srPulseTimer = null;
      }

      VoiceRecognizer.start(lang || 'fr-FR', {
        onListenStart: function() {
          if (self._srPulseTimer) clearInterval(self._srPulseTimer);
          self._srPulseTimer = setInterval(function() {
            if (VoiceRecognizer.isListening && self.listeners.onAudioLevel) {
              self.listeners.onAudioLevel(0.18 + Math.random() * 0.28);
            }
          }, 160);
          if (self.listeners.onListenStart) self.listeners.onListenStart();
        },
        onPartialTranscript: function(text) {
          if (self.listeners.onAudioLevel) self.listeners.onAudioLevel(0.75);
          if (self.listeners.onPartialTranscript) self.listeners.onPartialTranscript(text);
        },
        onFinalTranscript: function(text) {
          if (self.listeners.onFinalTranscript) self.listeners.onFinalTranscript(text);
        },
        onListenEnd: function() {
          if (self._srPulseTimer) {
            clearInterval(self._srPulseTimer);
            self._srPulseTimer = null;
          }
          if (!self._activeFallbackMode && self.listeners.onListenEnd) {
            self.listeners.onListenEnd();
          }
        },
        onError: function(err) {
          if (self._srPulseTimer) {
            clearInterval(self._srPulseTimer);
            self._srPulseTimer = null;
          }
          // Si Google SpeechRecognition échoue (Brave, réseau, service bloqué),
          // basculer SILENCIEUSEMENT et immédiatement vers PCM WAV + Gemini Audio natif !
          if ((err === 'network' || err === 'service-not-allowed' || err === 'SpeechRecognition non supporté') &&
              AudioRecorderFallback.isAvailable()) {
            console.log('[QuantisVoice] Bascule transparente vers PCM WAV + Gemini Audio (' + err + ')');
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
      if (this._srPulseTimer) {
        clearInterval(this._srPulseTimer);
        this._srPulseTimer = null;
      }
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

    playAudio: function(base64Audio, mimeType, fallbackText) {
      const self = this;
      self.mode = 'speaking';

      VoiceSynth.playAudio(base64Audio, mimeType, fallbackText || '', {
        onStart: function() {
          if (self.listeners.onSpeakStart) self.listeners.onSpeakStart();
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
