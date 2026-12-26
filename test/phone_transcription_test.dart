// Quando a trascrivere e' il telefono succede per una di due ragioni: o il PC
// non puo' usare la GPU (il client se ne accorge da quello che il demone
// dichiara nella configurazione), o l'utente lo ha scelto dalle impostazioni —
// per esempio per lasciare la VRAM libera per un LLM. In entrambi i casi il
// telefono puo' farlo solo se il riconoscitore e' davvero disponibile, e la
// raccolta del testo usa lo stesso riconoscitore della frase di attivazione:
// qui si verifica che funzioni anche con l'attivazione spenta (il default).
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler_platform_interface/permission_handler_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'package:record_and_paste/screens/home_screen.dart';
import 'package:record_and_paste/services/settings_service.dart';
import 'package:record_and_paste/services/steno_client.dart';
import 'package:record_and_paste/services/wake_word_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('il client si accorge dell\'assenza della GPU', () {
    test('con la GPU il PC trascrive da se\'', () {
      final client = StenoClient();
      expect(client.modelDevice, 'cuda');
      expect(client.pcTranscriptionIsSlow, isFalse);
    });

    test('senza GPU la trascrizione del PC e\' considerata lenta', () {
      final client = StenoClient();
      client.modelDevice = 'cpu';
      expect(client.pcTranscriptionIsSlow, isTrue);
    });
  });

  group('la scelta dell\'utente', () {
    test('con la GPU libera il telefono trascrive solo se scelto', () {
      expect(
        phoneTranscriptionWanted(
          pcTranscriptionIsSlow: false,
          chosenByUser: false,
          recognizerUnavailable: false,
        ),
        isFalse,
      );
      expect(
        phoneTranscriptionWanted(
          pcTranscriptionIsSlow: false,
          chosenByUser: true,
          recognizerUnavailable: false,
        ),
        isTrue,
      );
    });

    test('senza GPU la scelta non serve piu\'', () {
      expect(
        phoneTranscriptionWanted(
          pcTranscriptionIsSlow: true,
          chosenByUser: false,
          recognizerUnavailable: false,
        ),
        isTrue,
      );
    });

    test('senza riconoscitore sul telefono la dettatura resta al PC', () {
      // permesso negato o riconoscitore non disponibile: la scelta dell'utente
      // non puo' essere soddisfatta, e la dettatura non deve restare ferma
      expect(
        phoneTranscriptionWanted(
          pcTranscriptionIsSlow: true,
          chosenByUser: true,
          recognizerUnavailable: true,
        ),
        isFalse,
      );
    });
  });

  test('la preferenza e\' del singolo telefono e disattiva di default',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final service = SettingsService();
    expect(await service.loadPhoneTranscription(), isFalse);
    await service.savePhoneTranscription(true);
    expect(await service.loadPhoneTranscription(), isTrue);
  });

  group('la raccolta del testo con l\'attivazione spenta', () {
    late _FakeSpeech speech;

    setUp(() {
      // il test e' sul riconoscimento, non sul dialogo dei permessi: il
      // consenso al microfono viene sempre concesso
      PermissionHandlerPlatform.instance = _AlwaysGranted();
      speech = _FakeSpeech();
    });

    test('il telefono trascrive anche senza attivazione vocale', () async {
      final service = WakeWordService(speech: speech);
      service.tailDelay = const Duration(milliseconds: 50);
      addTearDown(service.dispose);

      // l'attivazione e' spenta (il default): il riconoscitore ascolta solo
      // per la dettatura
      await service.startCollecting();
      expect(service.collecting, isTrue);

      speech.emit('ciao come stai');
      expect(service.collectedText, 'ciao come stai');

      final text = await service.stopCollecting();
      expect(text, 'ciao come stai');
      expect(service.collecting, isFalse);
    });

    test('il testo sentito prima della chiusura della sessione non si perde',
        () async {
      // Android chiude la sessione da solo a meta' di una dettatura lunga:
      // quello che e' stato sentito va messo da parte, altrimenti la
      // riapertura lo farebbe ripartire da zero
      final service = WakeWordService(speech: speech);
      service.tailDelay = const Duration(milliseconds: 50);
      addTearDown(service.dispose);

      await service.startCollecting();
      speech.emit('prima parte');
      speech.emitStatus('done');
      speech.emit('seconda parte');

      expect(service.collectedText, 'prima parte seconda parte');
      expect(
        await service.stopCollecting(),
        'prima parte seconda parte',
      );
    });

    test('una sessione morta in silenzio viene riaperta', () async {
      // Il riconoscitore di Android a volte muore senza lasciare tracce:
      // nessun errore, nessuno stato. Senza il watchdog la dettatura resterebbe
      // ferma alla prima parola per i dieci minuti della sessione (vedi
      // _collectSilenceLimit): qui la soglia e' accorciata per il test.
      final service = WakeWordService(speech: speech);
      service.collectSilenceLimit = const Duration(milliseconds: 200);
      service.tailDelay = const Duration(milliseconds: 50);
      addTearDown(service.dispose);

      await service.startCollecting();
      speech.emit('prima parola');
      expect(service.collectedText, 'prima parola');

      // silenzio: il watchdog chiude la sessione e ne riapre una (watchdog +
      // i due secondi di _restartDelay)
      await Future.delayed(const Duration(milliseconds: 2600));

      speech.emit('seconda parte');
      expect(service.collectedText, 'prima parola seconda parte');
      expect(
        await service.stopCollecting(),
        'prima parola seconda parte',
      );
    });

    test('l\'ultima parola detta prima dello stop non viene tagliata',
        () async {
      // I parziali arrivano in ritardo rispetto a quello che si dice: l'ultima
      // parola pronunciata subito prima del tocco compare solo nel risultato
      // finale, che il riconoscitore consegna poco dopo lo stop. La chiusura
      // della raccolta deve aspettarselo (vedi [_stopGrace]), altrimenti il
      // testo consegnato al PC resta senza l'ultima parola.
      final service = WakeWordService(speech: speech);
      service.tailDelay = const Duration(milliseconds: 50);
      service.stopGrace = const Duration(milliseconds: 400);
      addTearDown(service.dispose);
      // qui il finale che arriva dopo lo stop e' quello "vero", con l'ultima
      // parola: non coincide con l'ultimo parziale
      speech.emitFinalOnStop = false;

      await service.startCollecting();
      speech.emit('prova a mandare un');

      // il tocco sullo stop arriva mentre il riconoscitore sta ancora
      // processando: il finale vero arriva dopo, in ritardo
      final future = service.stopCollecting();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      speech.emitFinal('prova a mandare un messaggio');

      expect(await future, 'prova a mandare un messaggio');
    });

    test('le ultime parole dette prima dello stop arrivano nella coda',
        () async {
      // L'utente tocca stop appena finite di parlare: le ultime parole non
      // sono ancora arrivate come parziali (il riconoscitore le consegna in
      // ritardo) e dopo lo stop nativo non ne manda nessuna altra. L'attesa
      // della coda tiene viva la sessione il tempo che serve per sentirle.
      final service = WakeWordService(speech: speech);
      service.tailDelay = const Duration(milliseconds: 300);
      service.stopGrace = const Duration(milliseconds: 400);
      addTearDown(service.dispose);
      speech.emitFinalOnStop = false;

      await service.startCollecting();
      speech.emit('prova a mandare un');

      final future = service.stopCollecting();
      // la parola finale arriva come parziale durante l'attesa della coda
      await Future<void>.delayed(const Duration(milliseconds: 100));
      speech.emit('prova a mandare un messaggio');

      expect(await future, 'prova a mandare un messaggio');
    });

    test('il finale senza parole nuove non duplica quello che c\'e\' gia\'',
        () async {
      // Il riconoscitore chiude la sessione da solo in mezzo alla dettatura:
      // l'ultimo parziale viene messo da parte, e il finale sintetizzato che
      // segue riporta le stesse parole — non va affiancato, altrimenti
      // quell'ultima frase compare due volte nel testo consegnato.
      final service = WakeWordService(speech: speech);
      addTearDown(service.dispose);

      await service.startCollecting();
      speech.emit('ultima frase');
      speech.emitStatus('notListening'); // la sessione muore: il parziale
      // resta da parte
      speech.emitFinal('ultima frase'); // lo stesso testo, come parziale

      expect(service.collectedText, 'ultima frase');
    });
  });

  group('la raccolta si chiude solo se il PC non la sta accogliendo', () {
    const grace = Duration(seconds: 5);
    final now = DateTime(2026, 12, 26, 12, 0, 0);

    bool closes({
      required bool recording,
      required bool started,
      required bool disconnected,
      Duration? tappedAgo,
    }) =>
        phoneDictationShouldClose(
          recording: recording,
          started: started,
          disconnected: disconnected,
          tappedAt: tappedAgo == null ? null : now.subtract(tappedAgo),
          grace: grace,
          now: now,
        );

    test('i messaggi vecchi prima del "recording" non la chiudono', () {
      // fra la pressione del pulsante e il "recording" che torna indietro
      // arrivano ancora i messaggi della dettatura precedente: chiudersi al
      // primo perderebbe quello che il riconoscitore ha gia' sentito
      expect(closes(
        recording: false,
        started: false,
        disconnected: false,
        tappedAgo: const Duration(seconds: 1),
      ), isFalse);
    });

    test('con la dettatura aperta sul PC si resta in ascolto', () {
      expect(closes(
        recording: true,
        started: false,
        disconnected: false,
        tappedAgo: const Duration(seconds: 1),
      ), isFalse);
    });

    test('il PC ha chiuso la dettatura: la raccolta si chiude', () {
      expect(closes(
        recording: false,
        started: true,
        disconnected: false,
        tappedAgo: const Duration(seconds: 1),
      ), isTrue);
    });

    test('connessione caduta: il testo non ha nessuna destinazione', () {
      expect(closes(
        recording: false,
        started: false,
        disconnected: true,
        tappedAgo: const Duration(milliseconds: 100),
      ), isTrue);
    });

    test('la grace scaduta senza "recording": il comando e\' stato ignorato',
        () {
      expect(closes(
        recording: false,
        started: false,
        disconnected: false,
        tappedAgo: const Duration(seconds: 4),
      ), isFalse);
      expect(closes(
        recording: false,
        started: false,
        disconnected: false,
        tappedAgo: const Duration(seconds: 6),
      ), isTrue);
    });
  });
}

/// Un riconoscitore che non ha bisogno di Android: [listen] cattura il
/// callback e [emit] consegna risultati finti come se li avesse riconosciuti
/// il sistema.
class _FakeSpeech extends SpeechToText {
  _FakeSpeech() : super.withMethodChannel();

  SpeechResultListener? _onResult;
  SpeechStatusListener? _onStatus;
  // come il riconoscitore vero: la sessione risulta "viva" finche' non viene
  // chiusa, e la verifica d'avvio (700 ms dopo listen) si fida di questo
  bool _fakeListening = false;
  // l'ultimo risultato parziale consegnato: dopo lo stop il riconoscitore
  // vero ne consegna un finale (riportando quello stesso testo, o piu'), e
  // qui stop() lo fa subito al suo posto
  String? _lastWords;
  // se false, stop() non consegna il finale: serve ai test in cui il
  // risultato finale (con parole nuove) arriva dopo lo stop, in ritardo
  bool emitFinalOnStop = true;

  @override
  bool get isListening => _fakeListening;

  void emit(String words) {
    _lastWords = words;
    _onResult?.call(
      SpeechRecognitionResult(
        [SpeechRecognitionWords(words, null, -1)],
        0,
      ),
    );
  }

  /// Un risultato finale, come li consegna il riconoscitore vero dopo
  /// l'ultimo parziale: puo' riportare le stesse parole o anche piu'.
  void emitFinal(String words) {
    _lastWords = words;
    _onResult?.call(
      SpeechRecognitionResult(
        [SpeechRecognitionWords(words, null, -1)],
        2, // ResultType.finalResult.value
      ),
    );
  }

  void emitStatus(String status) => _onStatus?.call(status);

  // I parametri dichiarati senza tipo dal riconoscitore vero (debugLogging,
  // cancelOnError e soci) sono `dynamic`: l'override deve accettarli tutti
  // ugualmente, quindi restano senza tipo qui.
  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) async {
    _onStatus = onStatus;
    return true;
  }

  @override
  Future<void> listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    cancelOnError = false,
    partialResults = true,
    onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    _onResult = onResult;
    _fakeListening = true;
  }

  @override
  Future<void> stop() async {
    // La sequenza del riconoscitore vero dopo lo stop: prima "notListening",
    // poi il risultato finale (qui subito, invece che poche centinaia di
    // millisecondi dopo), e solo alla fine "done" — il finale arriva prima
    // dello stato.
    _fakeListening = false;
    emitStatus('notListening');
    if (emitFinalOnStop && _lastWords != null) emitFinal(_lastWords!);
    emitStatus('done');
  }

  @override
  Future<void> cancel() async {
    _fakeListening = false;
  }
}

/// Il consenso al microfono viene sempre concesso.
class _AlwaysGranted extends PermissionHandlerPlatform {
  @override
  Future<Map<Permission, PermissionStatus>> requestPermissions(
    List<Permission> permissions,
  ) async {
    return {
      for (final permission in permissions) permission: PermissionStatus.granted,
    };
  }
}