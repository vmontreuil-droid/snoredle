import Foundation
import SwiftData
import Combine
import UIKit
import AVFoundation

/// Stuurt één nacht aan: microfoon, snurkepisodes, clips, watch, tikjes, opslag.
@MainActor
final class SessionManager: ObservableObject {
    static let shared = SessionManager()
    enum State: Equatable { case idle, waiting(until: Date), recording, finishing }

    @Published private(set) var state: State = .idle
    @Published private(set) var current: SleepSession?
    @Published private(set) var liveDecibel: Double = 0
    @Published private(set) var liveSnoreProbability: Double = 0
    @Published private(set) var isSnoring = false
    @Published private(set) var eventCount = 0
    @Published var lastError: String?
    /// Nacht die nog liep toen de app onverwacht stopte: kan hervat worden.
    @Published var interrupted: SleepSession?
    @Published private(set) var pausedUntil: Date?
    private var pauseStart: Date?
    private var resumeTask: Task<Void, Never>?

    private let settings = AppSettings.shared
    private let hub = WearableHub.shared
    private let detector = SnoreDetector()
    private let clips = ClipRecorder()
    private var context: ModelContext?
    private var bag = Set<AnyCancellable>()
    private var delayTask: Task<Void, Never>?
    /// Waakhond: komt er geen audio meer binnen, dan de microfoon herstarten.
    private var micWatchdog: Timer?
    private var watchdogTicks = 0

    // Episode-toestand
    private var snoreStreak = 0
    private var lastSnoreFrame: Date?
    private var episodeStart: Date?
    private var episodePeak = 0.0
    private var episodeConfidence: [Double] = []
    private var episodeClip: String?
    private var episodeNudged = false
    private var episodeSkipLogged = false
    /// Aantal geluiden/tikjes in deze snurkperiode (voor luider worden).
    private var episodeNudges = 0
    /// Onrust via de microfoon (voor slim wekken zonder watch).
    private var restlessStreak = 0
    private var lastNudge: Date = .distantPast
    private var clipsThisNight = 0

    // Achtergrondniveau (voortschrijdend 10e percentiel)
    private var recentDb: [Double] = []
    private var noiseFloor = 30.0

    // Minuut-aggregatie
    private var minuteDb: [Double] = []
    private var minuteSnore: [Double] = []
    private var minuteStart = Date()

    // Ademstop-heuristiek
    private var silentSince: Date?

    private var knownPosition: SleepPosition = .unknown
    private var positionAt = Date.distantPast
    /// Houding is maar geldig als de watch ze recent doorgaf (die stuurt minstens om de 5 min).
    private var currentPosition: SleepPosition {
        Date().timeIntervalSince(positionAt) < 12 * 60 ? knownPosition : .unknown
    }

    // Uit bed (toilet / slaapwandelen)
    private var recentSteps: [(Date, Int)] = []
    private var uprightNow = false
    private var outStart: Date?
    private var outLastActive = Date.distantPast
    private var outSteps = 0
    private var outAlerted = false

    // Andere nachtgeluiden
    private struct SoundTrack { var start: Date; var last: Date; var conf: [Double]; var clip: String? }
    private var soundTracks: [NightSoundKind: SoundTrack] = [:]
    @Published private(set) var nightSoundCount = 0

    init() {
        detector.delegate = self
        let clips = self.clips          // audiothread: niet via MainActor-self gaan
        detector.onBuffer = { buffer, _ in clips.append(buffer) }
        detector.onRestart = { [weak self] msg in
            DiagLog.shared.log("microfoon", msg)
            Task { @MainActor in self?.closeEpisode(at: .now); self?.clips.reset() }
        }
        hub.events
            .sink { [weak self] source, event in self?.handleWearable(event, source: source) }
            .store(in: &bag)
        // Levenscyclus loggen: zo zien we achteraf waarom een nacht stopte.
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                DiagLog.shared.logNow("app", "WORDT AFGESLOTEN (weggeveegd of door iOS) · nacht liep: \(self?.current != nil)")
                try? self?.context?.save()
            }
        }
        nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            DiagLog.shared.log("app", "geheugenwaarschuwing van iOS")
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                DiagLog.shared.log("app", "naar achtergrond · nacht loopt: \(self?.current != nil) · audio actief: \(AVAudioSession.sharedInstance().isOtherAudioPlaying ? "andere app speelt" : "ok")")
                try? self?.context?.save()      // tussentijds bewaren
            }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            DiagLog.shared.log("app", "naar voorgrond")
        }

        AlarmService.shared.onDismissed = { [weak self] in
            Task { @MainActor in await self?.stop() }
        }
        AlarmService.shared.onAlarmStarted = { [weak self] in
            Task { @MainActor in self?.alarmStarted() }
        }
        context = AppData.container.mainContext
        recoverUnfinishedNights()
    }

    /// Werd de app 's nachts afgesloten (geheugen, update, herstart), dan blijft er een nacht zonder
    /// einde over. Die sluiten we af op het laatste meetpunt, zodat hij in je lijst verschijnt.
    private func recoverUnfinishedNights() {
        guard let ctx = context,
              let open = try? ctx.fetch(FetchDescriptor<SleepSession>(predicate: #Predicate<SleepSession> { $0.end == nil })) else { return }
        for s in open where s.id != current?.id {
            DiagLog.shared.log("nacht", "⚠️ nacht van \(s.start.formatted(date: .omitted, time: .shortened)) liep nog bij het opstarten → app was onverwacht gestopt")
            // Recente nacht (< 14 u): bewaren om verder te meten, gebruiker en watch verwittigen.
            if Date().timeIntervalSince(s.start) < 14 * 3600, interrupted == nil {
                interrupted = s
                AppleWatchProvider.interruptedNight = true
                NotificationService.shared.notify(
                    title: "Snoredle is gestopt",
                    body: "Je meting van \(s.start.formatted(date: .omitted, time: .shortened)) werd onderbroken. Tik om verder te meten.")
                continue
            }
            let lastSample = s.loudness.map(\.at).max() ?? s.events.map(\.end).max() ?? s.start
            if lastSample.timeIntervalSince(s.start) < 600 { ctx.delete(s); continue }   // te kort, weg ermee
            s.end = lastSample
            s.note = s.note.isEmpty ? "Meting werd onderbroken (app afgesloten)." : s.note
            SnoreAnalysis.summarize(s)
        }
        try? ctx.save()
    }

    // MARK: Bediening van buitenaf (watch, Siri, Opdrachten)

    func handle(_ command: WatchCommand) {
        switch command {
        case .start: startFromShortcut()
        case .stop: Task { await stop() }
        case .pause(let m): pause(minutes: m)
        case .resume: resume()
        }
    }

    /// Start met de middelen van de vorige keer (die gebruik je meestal meerdere nachten).
    func startFromShortcut() {
        guard state == .idle else { return }
        let raw = UserDefaults.standard.string(forKey: "lastRemedies") ?? ""
        let remedies = raw.split(separator: ",").compactMap { Remedy(rawValue: String($0)) }
        start(factors: [], remedies: remedies)
        if state == .idle {
            NotificationService.shared.notify(title: "Snoredle kon niet starten",
                                              body: "Open Snoredle op je iPhone om de nacht te starten.")
        }
    }

    // MARK: Pauze

    var isPaused: Bool { pausedUntil != nil }

    /// Privémoment: even niets opnemen of meten.
    func pause(minutes: Int) {
        guard current != nil, state != .idle else { return }
        closeEpisode(at: .now)
        for kind in Array(soundTracks.keys) { closeSound(kind) }
        clips.endClip()
        if pauseStart == nil { pauseStart = .now }
        DiagLog.shared.log("nacht", "pauze \(minutes) min")
        let until = Date().addingTimeInterval(Double(minutes * 60))
        pausedUntil = until
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(minutes * 60)))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.resume() }
        }
        broadcastState()
    }

    func resume() {
        resumeTask?.cancel()
        if let ps = pauseStart, let s = current {
            s.pausesRaw += [ps.timeIntervalSince1970, Date().timeIntervalSince1970]
        }
        pauseStart = nil
        pausedUntil = nil
        broadcastState()
    }

    func broadcastState() {
        hub.sendState(recording: state != .idle, pausedUntil: pausedUntil)
    }

    func attach(_ context: ModelContext) { self.context = context }

    // MARK: Start / stop

    func start(factors: [SleepFactor], remedies: [Remedy]) {
        guard state == .idle, let context else { return }
        if AVAudioApplication.shared.recordPermission == .denied {
            lastError = "Snoredle heeft geen toegang tot de microfoon. Zet het aan in Instellingen › Apps › Snoredle."
            return
        }
        lastError = nil
        let session = SleepSession()
        session.factorsRaw = factors.map(\.rawValue)
        session.remediesRaw = remedies.map(\.rawValue)
        session.wearableName = hub.active.map(\.name).joined(separator: ", ")
        context.insert(session)
        begin(session, resuming: false)
    }

    /// Een nacht die onverwacht stopte (app afgesloten) verder meten in dezelfde sessie.
    func resumeInterrupted() {
        guard state == .idle, let s = interrupted else { return }
        if AVAudioApplication.shared.recordPermission == .denied {
            lastError = "Snoredle heeft geen toegang tot de microfoon."; return
        }
        interrupted = nil
        AppleWatchProvider.interruptedNight = false
        // Het gat telt als pauze: geen slaap- of snurkcijfers voor die periode.
        let lastSample = [s.loudness.map(\.at).max(), s.events.map(\.end).max(), s.positions.map(\.at).max()]
            .compactMap { $0 }.max() ?? s.start
        if Date().timeIntervalSince(lastSample) > 60 {
            s.pausesRaw += [lastSample.timeIntervalSince1970, Date().timeIntervalSince1970]
        }
        DiagLog.shared.log("nacht", "HERVAT na onderbreking (gat van \(Int(Date().timeIntervalSince(lastSample) / 60)) min telt als pauze)")
        begin(s, resuming: true)
    }

    /// Onderbroken nacht niet hervatten maar afsluiten.
    func closeInterrupted() {
        guard let s = interrupted, let ctx = context else { return }
        interrupted = nil
        AppleWatchProvider.interruptedNight = false
        let lastSample = s.loudness.map(\.at).max() ?? s.events.map(\.end).max() ?? s.start
        s.end = max(lastSample, s.start.addingTimeInterval(60))
        s.note = s.note.isEmpty ? "Meting werd onderbroken (app afgesloten)." : s.note
        SnoreAnalysis.summarize(s)
        try? ctx.save()
        WidgetBridge.publish(context: ctx)
    }

    private func begin(_ session: SleepSession, resuming: Bool) {
        guard let context else { return }
        current = session
        resetEpisode(); clipsThisNight = 0; eventCount = session.events.count
        // Niets van de vorige nacht meenemen.
        knownPosition = .unknown; positionAt = .distantPast
        lastNudge = .distantPast; episodeNudges = 0; silentSince = nil; restlessStreak = 0; lastSnoreFrame = nil
        soundTracks = [:]; nightSoundCount = session.nightSounds.count
        recentSteps = []; uprightNow = false; outStart = nil; outSteps = 0; outAlerted = false
        // Minuut-teller opnieuw starten, anders krijgt het eerste meetpunt een oud tijdstip.
        minuteDb = []; minuteSnore = []; minuteStart = .now
        recentDb = []; noiseFloor = 30
        UIApplication.shared.isIdleTimerDisabled = false   // scherm mag uit; audio loopt door

        // Eerst de nieuwe status klaarzetten, dan pas de watch starten (anders leest die een oude "gestopt").
        hub.sendState(recording: true, pausedUntil: nil)
        hub.start(id: session.id, settings: settings.watchSettings)

        detector.calibrationOffset = settings.calibrationOffset
        do { try detector.start() } catch {
            lastError = "Microfoon kon niet starten: \(error.localizedDescription)"
            DiagLog.shared.log("nacht", "microfoon start mislukt: \(error.localizedDescription)")
            hub.stop(id: session.id)
            if resuming { interrupted = session } else { context.delete(session) }
            current = nil; broadcastState(); return
        }

        micWatchdog?.invalidate()
        micWatchdog = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.current != nil, self.state != .finishing else { return }
                let quiet = Date().timeIntervalSince(self.detector.lastBufferAt)
                if quiet > 20 { self.detector.restart(reason: "\(Int(quiet)) s geen audio") }
                // Elke 10 min: geheugen en of de microfoon nog loopt, in het logboek.
                self.watchdogTicks += 1
                if self.watchdogTicks % 30 == 1 {
                    DiagLog.shared.log("app", "geheugen \(DiagLog.memoryMB) MB · audio \(quiet < 5 ? "loopt" : "STIL \(Int(quiet)) s") · snurkperiodes \(self.eventCount)")
                }
            }
        }

        Task { await AlarmService.shared.arm() }
        pausedUntil = nil; pauseStart = nil
        if !resuming { DiagLog.shared.resetCounters() }
        DiagLog.shared.log("nacht", "microfoon: \(detector.inputDescription)")
        DiagLog.shared.log("nacht", "geluid bij snurken: \(NudgeSound(rawValue: settings.nudgeSoundRaw)?.label ?? "?") op \(Int(settings.nudgeSoundVolume * 100))% · mediavolume iPhone \(Int(NudgeSoundPlayer.systemVolume * 100))%")
        DiagLog.shared.log("nacht", "START · watch actief: \(hub.active.map(\.name)) · tikjes \(settings.nudgeEnabled ? "aan" : "uit") (alleen rug: \(settings.nudgeOnlyOnBack), na \(Int(settings.nudgeAfterSeconds)) s, eerste \(settings.nudgeQuietFirstMinutes) min niet) · volgende wekker: \(AlarmService.shared.nextItem.map { "\($0.0.timeText) slim=\($0.0.smart)" } ?? "geen")")
        defer { broadcastState() }
        LiveActivityService.shared.start(session: session, alarm: nil)

        let delay = resuming ? 0 : TimeInterval(settings.startDelayMinutes * 60)
        if delay > 0 {
            let until = Date().addingTimeInterval(delay)
            state = .waiting(until: until)
            delayTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                await MainActor.run { if case .waiting = self?.state { self?.state = .recording } }
            }
        } else {
            state = .recording
        }
    }

    func stop() async {
        // Niet twee keer tegelijk stoppen (bv. wekker gaat af én wordt meteen uitgezet).
        guard let session = current, state != .finishing else { return }
        if isPaused { resume() }
        DiagLog.shared.log("nacht", "STOP · \(DiagLog.shared.summary) · episodes \(eventCount)")
        state = .finishing
        delayTask?.cancel()
        alarmStopTask?.cancel(); alarmStopTask = nil
        closeEpisode(at: .now)
        for kind in Array(soundTracks.keys) { closeSound(kind) }
        closeOutOfBed(force: true)
        flushMinute()
        micWatchdog?.invalidate(); micWatchdog = nil
        SilentKeepAlive.shared.stop()      // eerst: anders kan de audiosessie niet uit
        detector.stop()
        AlarmService.shared.disarm()
        SleepSoundController.shared.stop(fade: 0.5)
        hub.stop(id: session.id)
        session.end = .now

        // Gezondheid is niet leesbaar als de iPhone vergrendeld is (bv. stop door de wekker);
        // en de watch zet slaapfasen er pas na het ontwaken in. Dan later aanvullen (backfillHealth).
        if settings.useHealthKit, UIApplication.shared.isProtectedDataAvailable {
            await syncHealth(session)
        }
        session.alarmNote = AlarmService.shared.lastWakeReason
        SnoreAnalysis.summarize(session)
        session.syncedAt = nil
        try? context?.save()
        LiveActivityService.shared.end(score: session.snoreScore)
        if let ctx = context { WidgetBridge.publish(context: ctx); NotificationService.shared.refreshWeekly(context: ctx) }
        // Nacht meteen naar het portaal (als de gebruiker dat aanzette).
        if let ctx = context { Task { await SyncService.shared.syncPending(context: ctx) } }

        let favorites = Set((try? context?.fetch(FetchDescriptor<SnoreEvent>(predicate: #Predicate<SnoreEvent> { $0.isFavorite })))?
            .compactMap(\.clipFileName) ?? [])
        ClipRecorder.purge(olderThan: settings.keepClipsDays, keeping: favorites)

        current = nil
        state = .idle
        broadcastState()
    }

    /// De wekker gaat: microfoon meteen vrijgeven (wekkergeluid krijgt voorrang), watch blijft trillen.
    /// De nacht sluit af als je de wekker uitzet, of hoogstens 10 min later.
    private var alarmStopTask: Task<Void, Never>?
    private func alarmStarted() {
        guard current != nil, state != .finishing else { return }
        DiagLog.shared.log("nacht", "wekker gaat → microfoon vrijgegeven, nacht sluit af bij uitzetten (of na 10 min)")
        closeEpisode(at: .now)
        for kind in Array(soundTracks.keys) { closeSound(kind) }
        flushMinute()
        micWatchdog?.invalidate(); micWatchdog = nil
        detector.releaseMicrophone()
        SilentKeepAlive.shared.start()
        SleepSoundController.shared.stop(fade: 0.5)
        alarmStopTask?.cancel()
        alarmStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled else { return }
            await self?.stop()
        }
    }

    /// Haalt Gezondheid-gegevens op voor één nacht (één keer, of opnieuw als er nog geen slaapfasen waren).
    private func syncHealth(_ session: SleepSession) async {
        let end = session.end ?? .now
        let hk = HealthKitService.shared
        if !session.healthSynced {
            // Eerst als klaar markeren: hangt of stopt dit, dan nooit elke opstart opnieuw proberen.
            session.healthSynced = true
            try? context?.save()
            // Een watch meet 's nachts duizenden hartslagen. Eén waarde per minuut (gemiddelde) is genoeg,
            // minuten die de watch al live doorgaf overslaan, en alles in één keer toevoegen (niet één per één).
            let liveMinutes = Set(session.vitals.filter { $0.kind == .heartRate }.map { Int($0.at.timeIntervalSince1970 / 60) })
            var buckets: [String: (kind: VitalKind, sum: Double, n: Int, at: Date)] = [:]
            for (kind, value, at, _) in await hk.vitals(from: session.start, to: end) {
                let minute = Int(at.timeIntervalSince1970 / 60)
                if kind == .heartRate, liveMinutes.contains(minute) { continue }
                let key = "\(kind.rawValue)-\(minute)"
                if let b = buckets[key] { buckets[key] = (kind, b.sum + value, b.n + 1, b.at) }
                else { buckets[key] = (kind, value, 1, at) }
            }
            let new = buckets.values.sorted { $0.at < $1.at }.map { VitalSample(at: $0.at, kind: $0.kind, value: $0.sum / Double($0.n)) }
            if !new.isEmpty { session.vitals += new }
            DiagLog.shared.log("gezondheid", "\(new.count) metingen uit Gezondheid toegevoegd")
            await hk.saveSleep(start: session.start, end: end)
        }
        // Echte slaapfasen (niet enkel "in bed") komen soms pas later: dan opnieuw ophalen en vervangen.
        if !session.stages.contains(where: { $0.stage != .inBed }) {
            let fetched = await hk.stages(from: session.start.addingTimeInterval(-1800), to: end.addingTimeInterval(1800))
            if fetched.contains(where: { $0.0 != .inBed }) {
                // Eerst een kopie nemen: niet verwijderen terwijl we door dezelfde lijst lopen (crash).
                let old = Array(session.stages)
                session.stages = fetched.map { SleepStageSample(start: $0.1, end: $0.2, stage: $0.0) }
                for o in old { context?.delete(o) }
            } else if session.stages.isEmpty, !fetched.isEmpty {
                session.stages = fetched.map { SleepStageSample(start: $0.1, end: $0.2, stage: $0.0) }
            }
        }
    }

    /// Bij het openen van de app: recente nachten aanvullen met Gezondheid.
    private var backfilling = false
    func backfillHealth() async {
        // Nooit twee keer tegelijk (de app kan snel na elkaar actief worden).
        guard !backfilling, settings.useHealthKit, state == .idle, let ctx = context,
              UIApplication.shared.isProtectedDataAvailable else { return }
        backfilling = true
        defer { backfilling = false }
        let since = Date().addingTimeInterval(-48 * 3600)
        let recent = (try? ctx.fetch(FetchDescriptor<SleepSession>(predicate: #Predicate<SleepSession> { $0.start > since }))) ?? []
        var changed = false
        for s in recent where s.end != nil && (!s.healthSynced || !s.stages.contains(where: { $0.stage != .inBed })) {
            let before = (s.vitals.count, s.stages.count, s.healthSynced)
            await syncHealth(s)
            if (s.vitals.count, s.stages.count, s.healthSynced) != before { changed = true }
        }
        if changed { try? ctx.save(); DiagLog.shared.log("gezondheid", "nachten aangevuld met Gezondheid") }
    }

    /// Automatisch stoppen op het ingestelde uur.
    func checkAutoStop() {
        guard state == .recording, settings.autoStopHour > 0, let s = current else { return }
        let hour = Calendar.current.component(.hour, from: .now)
        if hour == settings.autoStopHour, Date().timeIntervalSince(s.start) > 3 * 3600 {
            Task { await stop() }
        }
    }

    // MARK: Frames verwerken

    fileprivate func process(_ f: AudioFrame) {
        if let until = pausedUntil {
            if f.at >= until { resume() } else { liveDecibel = 0; liveSnoreProbability = 0; return }
        }
        liveDecibel = f.decibel
        liveSnoreProbability = f.snoreConfidence
        updateNoiseFloor(f.decibel)
        minuteDb.append(f.decibel); minuteSnore.append(f.snoreConfidence)
        if f.at.timeIntervalSince(minuteStart) >= 60 { flushMinute() }
        guard state == .recording else { return }
        checkAutoStop()
        // Tijdens slaapgeluiden niet meten: de microfoon hoort dan vooral de speaker.
        // Maar nooit langer dan een uur (bij "Nooit" zou anders de hele nacht niet gemeten worden).
        if SleepSoundController.shared.isPlaying, SleepSoundController.shared.playingFor < 3600 { return }
        // Ons eigen geluid (belletje, stem "Draai je even om") niet als praten/geluid in je slaap tellen.
        let ownSound = f.at.timeIntervalSince(lastNudge) < 12
        if settings.detectNightSounds, !ownSound { trackNightSounds(f) }

        let interfering = settings.ignoreSpeech && (f.otherSounds["speech"] ?? 0) > f.snoreConfidence
        let loudEnough = f.decibel > noiseFloor + 3
        let snoring = f.snoreConfidence >= settings.snoreThreshold && loudEnough && !interfering

        // Slim wekken zonder watch: woelen/ritselen (luid, maar geen snurken of praten) telt als beweging.
        if !hub.watchLive {
            let restless = f.at.timeIntervalSince(lastNudge) > 10 && f.decibel > noiseFloor + 10 && f.snoreConfidence < 0.3 && (f.otherSounds["speech"] ?? 0) < 0.5
            restlessStreak = restless ? restlessStreak + 1 : 0
            if restlessStreak >= 3 {
                restlessStreak = 0
                AlarmService.shared.signal(movement: settings.smartWakeMovementThreshold, source: "geluid (woelen, +\(Int(f.decibel - noiseFloor)) dB)")
            }
        }

        trackBreathingPause(f, snoring: snoring)

        if snoring {
            snoreStreak += 1
            lastSnoreFrame = f.at
            if episodeStart == nil, snoreStreak >= 2 { openEpisode(at: f.at) }
            if episodeStart != nil {
                episodePeak = max(episodePeak, f.decibel)
                episodeConfidence.append(f.snoreConfidence)
                maybeNudge(now: f.at)
            }
        } else {
            snoreStreak = 0
            if episodeStart != nil, let last = lastSnoreFrame, f.at.timeIntervalSince(last) > 6 {
                closeEpisode(at: last)
            }
        }
    }

    private func openEpisode(at t: Date) {
        // Loopt er nog een praat-fragment? Eerst afsluiten.
        if soundTracks.values.contains(where: { $0.clip != nil }) { clips.endClip()
            for k in soundTracks.keys { soundTracks[k]?.clip = nil } }
        episodeStart = t.addingTimeInterval(-1.5)
        episodePeak = 0; episodeConfidence = []; episodeNudged = false; episodeSkipLogged = false
        isSnoring = true
        LiveActivityService.shared.update(snoreEvents: eventCount, isSnoring: true,
                                          position: currentPosition, nightSounds: nightSoundCount)
        if settings.saveClips, clipsThisNight < settings.maxClipsPerNight, let fmt = detector.format {
            episodeClip = clips.beginClip(format: fmt)
            if episodeClip != nil { clipsThisNight += 1 }
        }
    }

    private func closeEpisode(at end: Date) {
        guard let start = episodeStart, let session = current else { resetEpisode(); return }
        clips.endClip()
        // Korte tikjes (<4 s) negeren — vaak een kuch of omdraaien.
        if end.timeIntervalSince(start) >= 4 {
            let conf = episodeConfidence.isEmpty ? 0 : episodeConfidence.reduce(0, +) / Double(episodeConfidence.count)
            let e = SnoreEvent(start: start, end: end,
                               intensity: SnoreAnalysis.intensity(peak: episodePeak, noiseFloor: noiseFloor),
                               peakDecibel: episodePeak, confidence: conf,
                               position: currentPosition, clipFileName: episodeClip)
            e.wasNudged = episodeNudged
            session.events.append(e)
            eventCount += 1
            LiveActivityService.shared.update(snoreEvents: eventCount, isSnoring: false,
                                              position: currentPosition, nightSounds: nightSoundCount)
        } else if let clip = episodeClip {
            try? FileManager.default.removeItem(at: ClipRecorder.url(for: clip))
            clipsThisNight -= 1
        }
        resetEpisode()
    }

    private func resetEpisode() {
        episodeStart = nil; episodeClip = nil; episodePeak = 0
        episodeConfidence = []; snoreStreak = 0; isSnoring = false
    }

    // MARK: Nachtgeluiden

    private func trackNightSounds(_ f: AudioFrame) {
        for kind in NightSoundKind.allCases {
            let conf = kind.classifierLabels.compactMap { f.otherSounds[$0] }.max() ?? 0
            if conf >= 0.6, f.snoreConfidence < conf {
                if var t = soundTracks[kind] {
                    t.last = f.at; t.conf.append(conf); soundTracks[kind] = t
                } else {
                    var clip: String?
                    if kind != .gasp, settings.saveTalkClips, episodeStart == nil,
                       !soundTracks.values.contains(where: { $0.clip != nil }),
                       clipsThisNight < settings.maxClipsPerNight, let fmt = detector.format {
                        clip = clips.beginClip(format: fmt)
                        if clip != nil { clipsThisNight += 1 }
                    }
                    soundTracks[kind] = SoundTrack(start: f.at.addingTimeInterval(-1), last: f.at, conf: [conf], clip: clip)
                }
            } else if let t = soundTracks[kind], f.at.timeIntervalSince(t.last) > 3 {
                closeSound(kind)
            }
        }
    }

    private func closeSound(_ kind: NightSoundKind) {
        guard let t = soundTracks.removeValue(forKey: kind), let session = current else { return }
        if t.clip != nil { clips.endClip() }
        let duration = t.last.timeIntervalSince(t.start)
        // Eén kuch of nies telt; praten pas vanaf 2 s.
        if duration >= (kind == .talking ? 2 : 0.5) {
            let conf = t.conf.reduce(0, +) / Double(t.conf.count)
            session.nightSounds.append(NightSoundEvent(start: t.start, end: t.last.addingTimeInterval(1),
                                                       kind: kind, confidence: conf, clipFileName: t.clip))
            nightSoundCount += 1
        } else if let c = t.clip {
            try? FileManager.default.removeItem(at: ClipRecorder.url(for: c))
            clipsThisNight -= 1
        }
    }

    /// Snurken → stilte ≥ drempel → snurken gaat verder: mogelijke ademstop. GEEN diagnose.
    /// Los van de snurkperiodes, want die worden na 6 s stilte al afgesloten.
    private func trackBreathingPause(_ f: AudioFrame, snoring: Bool) {
        guard settings.pauseDetection, let session = current else { return }
        if snoring {
            if let q = silentSince {
                let gap = f.at.timeIntervalSince(q)
                if gap >= settings.pauseThresholdSeconds && gap <= 90 {
                    session.possibleApneaEvents += 1
                    DiagLog.shared.log("adem", "mogelijke ademstop: \(Int(gap)) s stil tussen snurken (#\(session.possibleApneaEvents))")
                }
            }
            silentSince = nil
        } else if f.decibel < noiseFloor + 2 {
            // Stilte telt alleen als ze vlak na snurken begint.
            if silentSince == nil, let last = lastSnoreFrame, f.at.timeIntervalSince(last) < 3 { silentSince = f.at }
        } else if f.snoreConfidence < 0.2 {
            silentSince = nil           // ander geluid (bewegen, praten): geen stilte
        }
        if let q = silentSince, f.at.timeIntervalSince(q) > 90 { silentSince = nil }   // gewoon stil geworden
    }

    private func maybeNudge(now: Date) {
        let soundOn = settings.nudgeSoundRaw != NudgeSound.none.rawValue
        guard settings.nudgeEnabled || soundOn, let start = episodeStart, let session = current else { return }
        guard now.timeIntervalSince(start) >= settings.nudgeAfterSeconds else { return }
        guard now.timeIntervalSince(lastNudge) >= settings.nudgeCooldownMinutes * 60 else { return }
        // Waarom niet? Eén keer per episode noteren.
        func skip(_ reason: String) {
            if !episodeSkipLogged { DiagLog.shared.log("tikje", "niet gevraagd: \(reason)"); episodeSkipLogged = true }
        }
        let watchOn = settings.nudgeEnabled && hub.hasHaptics
        guard watchOn || soundOn else { return skip("geen watch actief en geen geluid gekozen") }
        guard now.timeIntervalSince(session.start) > Double(settings.nudgeQuietFirstMinutes * 60) else { return skip("eerste \(settings.nudgeQuietFirstMinutes) min") }
        if settings.nudgeOnlyOnBack, currentPosition != .back, currentPosition != .unknown { return skip("houding \(currentPosition.label)") }
        if watchOn { hub.nudge(settings.nudgeIntensity) }
        // Luider worden zolang je blijft snurken (ook als het geluid zelf de snurkperiode even onderbreekt).
        if now.timeIntervalSince(lastNudge) > settings.nudgeCooldownMinutes * 60 + 180 { episodeNudges = 0 }
        if soundOn {
            let before = detector.lastDecibel
            let r = NudgeSoundPlayer.shared.play(level: episodeNudges)
            DiagLog.shared.log("tikje", "geluid (niveau \(episodeNudges + 1)): \(r)")
            // Controle: hoort de microfoon onze piep echt? (iOS kan "gelukt" melden zonder geluid.)
            Task { @MainActor [weak self] in
                var peak = 0.0, playing = false
                for _ in 0..<10 {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard let self else { return }
                    peak = max(peak, self.detector.lastDecibel)
                    playing = playing || NudgeSoundPlayer.shared.isPlaying
                }
                DiagLog.shared.log("tikje", "controle: speelt \(playing ? "ja" : "NEE") · microfoon \(Int(before)) → \(Int(peak)) dB\(peak - before < 6 ? " ⚠︎ piep NIET gehoord" : " ✓")")
            }
            if !r.hasPrefix("FOUT") { episodeNudged = true }     // telt mee als "gewekt" in het rapport
        }
        episodeNudges += 1
        DiagLog.shared.nudgeRequested("houding \(currentPosition.label), snurkt \(Int(now.timeIntervalSince(start))) s")
        lastNudge = now
    }

    /// De watch heeft echt getikt.
    private func nudgeDelivered() {
        DiagLog.shared.nudgeDelivered()
        if episodeStart != nil { episodeNudged = true }
        else if let last = current?.events.max(by: { $0.start < $1.start }) { last.wasNudged = true }
    }

    private func updateNoiseFloor(_ db: Double) {
        recentDb.append(db)
        if recentDb.count > 600 { recentDb.removeFirst(recentDb.count - 600) }   // ± 5 min
        if recentDb.count % 20 == 0 {
            let sorted = recentDb.sorted()
            noiseFloor = sorted[Int(Double(sorted.count) * 0.1)]
        }
    }

    private func flushMinute() {
        defer { minuteDb = []; minuteSnore = []; minuteStart = .now }
        guard let session = current, !minuteDb.isEmpty, state != .idle else { return }
        let db = minuteDb.reduce(0, +) / Double(minuteDb.count)
        let sn = minuteSnore.max() ?? 0
        session.loudness.append(LoudnessSample(at: minuteStart, decibel: db, snoreProbability: sn))
        if session.loudness.count % 15 == 0 { try? context?.save() }   // tussentijds bewaren
    }

    // MARK: Uit bed

    private func evaluateOutOfBed(at now: Date) {
        guard settings.trackOutOfBed, state == .recording, !isPaused, let session = current else { return }
        recentSteps.removeAll { now.timeIntervalSince($0.0) > 30 }
        let steps30 = recentSteps.map(\.1).reduce(0, +)
        let isUp = (uprightNow && steps30 >= 2) || steps30 >= 6

        if isUp {
            if outStart == nil {
                outStart = now; outSteps = 0; outAlerted = false
                DiagLog.shared.log("uitbed", "opgestaan (\(steps30) stappen, rechtop: \(uprightNow))")
            }
            outLastActive = now
            outSteps += recentSteps.last.map { $0.0 == now ? $0.1 : 0 } ?? 0
            // Slaapwandelmodus: na x seconden op, niet in het eerste halfuur.
            if settings.sleepwalkMode, !outAlerted, let s = outStart,
               now.timeIntervalSince(s) >= settings.sleepwalkAfterSeconds,
               now.timeIntervalSince(session.start) > 30 * 60 {
                outAlerted = true
                DiagLog.shared.log("uitbed", "SLAAPWANDELALARM")
                Task { await AlarmService.shared.sleepwalkAlert(loud: settings.sleepwalkLoudAlarm) }
            }
        } else {
            closeOutOfBed(force: false, now: now)
        }
    }

    /// Terug in bed: 90 s geen stappen en niet meer rechtop.
    private func closeOutOfBed(force: Bool, now: Date = .now) {
        guard let s = outStart, let session = current else { return }
        guard force || (now.timeIntervalSince(outLastActive) > 90 && !uprightNow) else { return }
        let end = outLastActive
        if end.timeIntervalSince(s) >= 30 || outSteps >= 10 || outAlerted {
            session.outOfBed.append(OutOfBedEvent(start: s, end: max(end, s.addingTimeInterval(30)), steps: outSteps, alerted: outAlerted))
            DiagLog.shared.log("uitbed", "terug in bed na \(Int(end.timeIntervalSince(s))) s, \(outSteps) stappen")
        }
        outStart = nil; outSteps = 0
    }

    // MARK: Wearables

    private func handleWearable(_ e: WearableEvent, source: String) {
        guard let session = current else { return }
        // Gebufferde gegevens van een vórige nacht (komen binnen als de watch opnieuw verbindt)
        // horen niet bij deze nacht. Stappen/rechtop/beweging zijn alleen "live" bruikbaar.
        let stamp: Date? = {
            switch e {
            case .position(let p): p.at
            case .vital(_, _, let at), .steps(_, let at), .upright(_, let at): at
            default: nil
            }
        }()
        if let t = stamp {
            if t < session.start.addingTimeInterval(-60) { return }
            switch e {
            case .steps, .upright, .vital(.movement, _, _):
                if Date().timeIntervalSince(t) > 120 { return }      // te oud voor uit-bed/slim wekken
            default: break
            }
        }
        switch e {
        case .position(let p):
            if p.position != currentPosition, p.at >= positionAt {
                LiveActivityService.shared.update(snoreEvents: eventCount, isSnoring: isSnoring,
                                                  position: p.position, nightSounds: nightSoundCount)
            }
            // Late (gebufferde) metingen niet als "nu" laten gelden.
            if p.at >= positionAt { knownPosition = p.position; positionAt = p.at }
            session.positions.append(PositionSample(at: p.at, position: p.position,
                                                    confidence: p.confidence, source: source))
        case .nudgeDelivered:
            nudgeDelivered()
        case .steps(let n, let at):
            recentSteps.append((at, n))
            evaluateOutOfBed(at: at)
        case .upright(let up, let at):
            uprightNow = up
            evaluateOutOfBed(at: at)
        case .vital(let kind, let v, let at):
            session.vitals.append(VitalSample(at: at, kind: kind, value: v))
            if kind == .movement {
                AlarmService.shared.signal(movement: v, at: at)
                SleepSoundController.shared.noteMovement(v)
            }
        default: break
        }
    }
}

extension SessionManager: SnoreDetectorDelegate {
    nonisolated func detector(_ d: SnoreDetector, didProduce frame: AudioFrame) {
        Task { @MainActor in self.process(frame) }
    }
    nonisolated func detector(_ d: SnoreDetector, didFail error: Error) {
        Task { @MainActor in self.lastError = error.localizedDescription }
    }
}
