import AppKit
import Foundation
import Metal
import ScreenCaptureKit

enum EngineState { case starting, waiting, paused, preparing, detecting, native, running, protected, noPermission, error }

struct EngineStatus: Equatable {
    var state: EngineState
    var program = ""
    var srcW = 0, srcH = 0, outW = 0, outH = 0
    var detected = false
    var gpuMs = 0.0, fps = 0.0
    var slow = false // karta gubi klatki
    var compare = false
    var message = ""
    var gpu = ""
}

/// Pilnuje filmów na pełnym ekranie i na bieżąco je poprawia. Cała praca dzieje się w jednej kolejce;
/// główny wątek tylko podaje jej stan okien i odbiera zmiany stanu.
final class UpscaleEngine {
    static let strips = 8, stripW = 16
    private static let blackLimit = 5 // tyle czarnych próbek z rzędu (ok. 1,5 s) oznacza film chroniony
    private static let missLimit = 6  // tyle wyraźnych klatek bez śladu rozciągania oznacza obraz w rozdzielczości ekranu
    /// Dla filmu już rozpoznanego granica jest wyższa: ziarno i napisy nie mogą wyłączyć go w połowie.
    private static let missLimitDetected = 12

    private let queue = DispatchQueue(label: "Ostrzej.silnik", qos: .userInteractive)
    private var settings: Settings
    private var gpu: Gpu?
    private var session: Session?
    private var ignored: CGWindowID = 0 // okno, dla którego użytkownik wyłączył poprawianie
    private var forced: CGWindowID = 0  // okno włączone ręcznie, także spoza listy programów
    private var lostChoice = 0          // ile razy z rzędu wybrane okno było na ekranie, ale nie na pełnym
    private var compare = false, redraw = false, toggleRequested = false, warm = false
    private var permitted = false
    private var nextPermissionCheck: UInt64 = 0
    private var failures = 0
    private var retryAt: UInt64 = 0, lastStart: UInt64 = 0
    private var reported = EngineStatus(state: .starting)
    private var timer: Timer?

    /// Wołane w głównym wątku.
    var onStatus: ((EngineStatus) -> Void)?
    private(set) var status = EngineStatus(state: .starting)

    /// Klatka z ScreenCaptureKit. Licznik użycia nie pozwala systemowi jej nadpisać, dopóki obiekt żyje.
    private final class HeldFrame {
        let surface: IOSurfaceRef
        init(_ surface: IOSurfaceRef) { self.surface = surface; IOSurfaceIncrementUseCount(surface) }
        deinit { IOSurfaceDecrementUseCount(surface) }
    }

    /// Wszystko, co żyje tak długo, jak trwa jeden film.
    private final class Session {
        let target: FullscreenWindow
        let overlay: Overlay
        var capture: ScreenCapture?
        var pipeline: Pipeline
        let staging: MTLTexture
        var pending: HeldFrame?      // najnowsza klatka, która czeka, aż karta skończy poprzednie
        var wanted: PipelineConfig   // tor, który ma działać; budowany w tle, jeśli różni się od obecnego
        var building = false
        var probePending = false, detecting = false, hasFrame = false, isDetected = false
        var probed = false // co najmniej jedna próbka sprawdzona: wiadomo, czy obraz nie jest czarny
        var native = false // obraz jest w rozdzielczości ekranu, nie ma czego cofać
        var sameDetections = 0, blackCount = 0, frames = 0, dropped = 0, inFlight = 0
        var frameSerial = 0, probedSerial = 0 // ta sama klatka nie może dwa razy potwierdzić rozdzielczości
        var detectionEpoch = 0       // zmiana ustawień unieważnia wykrywanie w toku
        var changed = 0              // ile razy z rzędu okno miało inny ekran albo rozmiar
        var misses = 0     // kolejne wyraźne klatki bez śladu rozciągania
        var candidate: Detected? // ostatni wynik, jeszcze niepotwierdzony
        var detected: Detected?  // potwierdzony dwoma zgodnymi wynikami
        var nextProbe: UInt64 = 0, nextDetection: UInt64 = 0, fpsSince = UpscaleEngine.now()
        var fps = 0.0, gpuMs = 0.0, slow = false

        init(target: FullscreenWindow, overlay: Overlay, pipeline: Pipeline, staging: MTLTexture) {
            self.target = target; self.overlay = overlay; self.pipeline = pipeline; self.staging = staging
            wanted = pipeline.config
        }

        func dispose() {
            capture?.stop()
            capture = nil
            pending = nil
            overlay.close()
        }
    }

    init(_ settings: Settings) { self.settings = settings }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    // ---------------------------------------------------------------- sterowanie z głównego wątku

    func start() {
        let t = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            let snap = Screens.snapshot()
            self?.queue.async { self?.tick(snap) }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        t.fire()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        queue.async { self.cleanup() }
    }

    func reconfigure(_ new: Settings) {
        queue.async {
            let old = self.settings
            self.settings = new
            self.guarded {
                guard let s = self.session else { self.warm = self.warm && old.mode == new.mode && old.quality == new.quality; return }
                if old.sourceHeight != new.sourceHeight {
                    // Detektor szuka teraz czego innego, więc zaczyna od nowa.
                    s.detectionEpoch += 1
                    s.detecting = false; s.isDetected = false; s.native = false
                    s.candidate = nil; s.sameDetections = 0; s.misses = 0; s.nextProbe = 0; s.nextDetection = 0; s.probedSerial = -1
                }
                self.rebuild(s)
            }
        }
    }

    func toggle() { queue.async { self.toggleRequested = true } }

    func toggleCompare() { queue.async { self.compare.toggle(); self.redraw = true } }

    // ---------------------------------------------------------------- pętla

    private func report(_ s: EngineStatus) {
        var s = s
        s.gpu = gpu?.name ?? ""
        s.compare = compare
        if s == reported { return }
        reported = s
        DispatchQueue.main.async {
            self.status = s
            self.onStatus?(s)
        }
    }

    private func guarded(_ body: () throws -> Void) {
        do { try body() } catch {
            Log.write("\(error)")
            let began = lastStart
            cleanup()
            permitted = false // błąd mógł wynikać z odebranej zgody
            nextPermissionCheck = 0
            report(EngineStatus(state: .error, message: "\(error)"))
            // Po błędzie próbujemy ponownie, ale coraz rzadziej.
            failures = Self.now() - began > 60_000 ? 0 : min(failures + 1, 5)
            retryAt = Self.now() + 250 * UInt64(1 << failures)
        }
    }

    private func cleanup() {
        session?.dispose()
        session = nil
        gpu = nil
        warm = false
    }

    private func tick(_ snap: ScreenSnapshot) {
        if Self.now() < retryAt { return }
        guarded {
            // Pytanie o zgodę trwa kilkanaście milisekund, więc raz uzyskanej nie sprawdzamy ponownie:
            // jej odebranie kończy się błędem przechwytywania, a ten zeruje `permitted`.
            if !permitted && Self.now() >= nextPermissionCheck {
                nextPermissionCheck = Self.now() + 2000
                permitted = CGPreflightScreenCaptureAccess()
            }
            guard permitted else { report(EngineStatus(state: .noPermission)); return }
            if gpu == nil { gpu = try Gpu(); lastStart = Self.now() }
            if !warm && session == nil { try warmup() }
            if toggleRequested { toggleRequested = false; doToggle(snap) }
            try watch(snap)
            // Próbki pobieramy też z nieruchomego obrazu: system nie przysyła wtedy nowych klatek.
            if let s = session, s.hasFrame, redraw || probeDue(s) { try render(s, nil) }
        }
    }

    /// Kompiluje sieci zawczasu, żeby start filmu nie trwał kilku sekund.
    private func warmup() throws {
        warm = true
        let nets = Pipeline.nets(settings.mode, settings.quality)
        if nets.isEmpty { return }
        report(EngineStatus(state: .preparing))
        try Pipeline.compile(gpu!, try nets.flatMap { try Anime4K.load($0) })
    }

    // ---------------------------------------------------------------- wykrywanie filmu

    private func watch(_ snap: ScreenSnapshot) throws {
        forgetChoice(snap)
        if let s = session {
            // Gdy użytkownik kliknie program na innym monitorze, okno pod wcięciem przestaje być `confirmed`,
            // dlatego trwającej sesji wystarcza to samo okno w tym samym miejscu.
            let found = snap.fullscreen.first { $0.windowID == s.target.windowID && ($0.confirmed || $0.bounds == s.target.bounds) }
            if let found, settings.auto || found.windowID == forced {
                s.changed = found.samePlace(as: s.target) ? 0 : s.changed + 1
                // Dwa zgodne odczyty: w trakcie zmiany rozdzielczości pojedynczy bywa przejściowy.
                if s.changed < 2 {
                    updateOverlay(s)
                    publishRunning(s)
                    return
                }
                stopSession("okno zmieniło ekran albo rozdzielczość")
            } else {
                stopSession(found == nil ? "okno wyszło z pełnego ekranu" : "wyłączono automatyczne włączanie")
            }
        }

        if let fg = snap.frontmost, fg.windowID != ignored {
            let listed = settings.programs.contains { $0.caseInsensitiveCompare(fg.program) == .orderedSame || $0.caseInsensitiveCompare(fg.bundleID) == .orderedSame }
            if fg.windowID == forced || (listed && settings.auto) {
                try startSession(fg)
                return
            }
        }
        report(EngineStatus(state: ignored != 0 || !settings.auto ? .paused : .waiting))
    }

    /// Wybór ze skrótu obowiązuje, dopóki okno jest na pełnym ekranie, także na niewidocznym teraz pulpicie.
    private func forgetChoice(_ snap: ScreenSnapshot) {
        let id = forced != 0 ? forced : ignored
        if id == 0 || snap.fullscreen.contains(where: { $0.windowID == id }) { lostChoice = 0; return }
        if snap.onScreen.contains(id) {
            // Podczas animacji przełączania pulpitów okno bywa przez chwilę przesunięte.
            lostChoice += 1
            if lostChoice < 7 { return }
        } else if Screens.exists(id) { lostChoice = 0; return }
        lostChoice = 0
        forced = 0
        ignored = 0
    }

    private func doToggle(_ snap: ScreenSnapshot) {
        if let s = session {
            // Program sam wstrzymał się z nakładką: skrót ją włącza, a dopiero następny wyłącza.
            if !approved(s) { forced = s.target.windowID; redraw = true; return }
            ignored = s.target.windowID
            forced = 0
            stopSession("wyłączone skrótem")
            return
        }
        guard let fg = snap.frontmost else { return }
        ignored = 0
        forced = fg.windowID
    }

    // ---------------------------------------------------------------- kiedy pokazać nakładkę

    /// Przeglądarka na pełnym ekranie to nie zawsze film, a tekst strony potraktowany jak rozciągnięty film się rozpada.
    /// Dlatego nakładka czeka na rozpoznanie filmu, chyba że użytkownik zdecydował sam albo nie zakładamy rozciągnięcia.
    private func approved(_ s: Session) -> Bool {
        s.isDetected || s.target.windowID == forced || settings.sourceHeight > 0 || assumedScale(s.target) <= 1.001
    }

    private func wantsOverlay(_ s: Session) -> Bool {
        if s.blackCount >= Self.blackLimit || !approved(s) { return false }
        // Ukrytej nie pokazujemy na czarnym obrazie ani na torze, który zaraz zostanie wymieniony.
        return s.overlay.visible || (s.probed && s.blackCount == 0 && !s.building)
    }

    private func updateOverlay(_ s: Session) {
        let wants = wantsOverlay(s)
        if !wants { s.overlay.hide() }
        else if !s.overlay.visible { redraw = true } // pokaże się razem ze świeżą klatką
    }

    private func stopSession(_ reason: String) {
        guard let s = session else { return }
        Log.write("Koniec: \(reason). Ostatnio \(String(format: "%.1f", s.fps)) kl./s, \(String(format: "%.1f", s.gpuMs)) ms na klatkę.")
        s.dispose()
        session = nil
    }

    private func startSession(_ target: FullscreenWindow) throws {
        let gpu = self.gpu!
        let w = target.pixelW, h = target.pixelH
        report(EngineStatus(state: .preparing, program: target.program, outW: w, outH: h))

        let cfg = makeConfig(target, nil)
        Log.write("Start: \(target.program), \(cfg)")
        let pipeline = try Pipeline(gpu, cfg)
        let staging = try gpu.texture(Self.strips * Self.stripW, h, .bgra8Unorm, usage: .shaderRead, shared: true)
        let overlay = try Overlay(gpu, displayID: target.displayID, w: w, h: h)
        let s = Session(target: target, overlay: overlay, pipeline: pipeline, staging: staging)
        do {
            s.capture = try ScreenCapture(displayID: target.displayID, w: w, h: h, excludeWindow: overlay.windowID, queue: queue,
                onFrame: { [weak self, weak s] surface in
                    guard let self, let s, self.session === s else { return }
                    self.guarded { try self.frame(s, surface) }
                },
                onStop: { [weak self, weak s] error in
                    self?.queue.async {
                        guard let self, let s, self.session === s else { return }
                        let e = error as NSError
                        if e.domain == SCStreamErrorDomain && e.code == SCStreamError.Code.userStopped.rawValue {
                            // Użytkownik zatrzymał nagrywanie z menu systemu. Nie wolno włączyć go z powrotem.
                            self.ignored = s.target.windowID
                            self.forced = 0
                            self.stopSession("użytkownik zatrzymał nagrywanie ekranu")
                            return
                        }
                        self.guarded { throw GpuError("System przerwał przechwytywanie: \(e.localizedDescription)") }
                    }
                })
        } catch { overlay.close(); throw error }
        session = s
    }

    /// Skala filmu 16:9 o podanej wysokości, który wypełnia ekran (bez wcięcia) na szerokość albo na wysokość.
    private func fitScale(_ t: FullscreenWindow, _ height: Int) -> Double {
        max(1, min(Double(t.pixelH - t.topInset) / Double(height), Double(t.pixelW) / (Double(height) * 16 / 9)))
    }

    private func assumedScale(_ t: FullscreenWindow) -> Double { fitScale(t, 1080) }

    /// Rozdzielczość źródła: z wykrycia, a zanim się uda — z ustawień albo rozsądne założenie (film FHD).
    /// Przy wysokości wybranej ręcznie detektor sprawdza tylko ją, więc skala i położenie też pochodzą z obrazu.
    private func makeConfig(_ t: FullscreenWindow, _ d: Detected?, native: Bool = false) -> PipelineConfig {
        let guess = settings.sourceHeight > 0 ? fitScale(t, settings.sourceHeight) : native ? 1 : assumedScale(t)
        let scale = max(1, d?.scale ?? guess)
        return PipelineConfig(screenW: t.pixelW, screenH: t.pixelH, scale: scale, shiftY: d?.shiftY ?? (scale > 1.001 ? Double(t.topInset) / 2 : 0),
                              kernel: d?.kernel ?? .Bilinear, mode: settings.mode, quality: settings.quality)
    }

    /// Dopasowuje tor do ustawień i wykrytego filmu. Nowy powstaje w tle, bo pierwsza kompilacja sieci trwa
    /// do dwóch sekund, a ta kolejka musi w tym czasie obsługiwać film i skróty.
    private func rebuild(_ s: Session) {
        redraw = true
        s.wanted = makeConfig(s.target, s.isDetected ? s.detected : nil, native: s.native)
        if s.building || s.wanted == s.pipeline.config { return }
        s.building = true
        let cfg = s.wanted, gpu = self.gpu!
        Log.write("Nowy tor: \(cfg)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak s] in
            let built = Result { try Pipeline(gpu, cfg) }
            self?.queue.async {
                guard let self, let s, self.session === s else { return }
                s.building = false
                self.guarded {
                    let next = try built.get()
                    // Ustawienia zmieniły się w trakcie budowania: ten tor jest już nieaktualny.
                    if cfg != s.wanted { self.rebuild(s); return }
                    guard let cmd = gpu.queue.makeCommandBuffer() else { throw GpuError("Brak bufora poleceń") }
                    Gpu.copy(cmd, from: s.pipeline.input, w: cfg.screenW, h: cfg.screenH, to: next.input)
                    cmd.commit()
                    s.pipeline = next
                    self.redraw = true
                }
            }
        }
    }

    // ---------------------------------------------------------------- jedna klatka

    private func frame(_ s: Session, _ surface: IOSurfaceRef) throws {
        let c = s.pipeline.config
        guard IOSurfaceGetWidth(surface) == c.screenW, IOSurfaceGetHeight(surface) == c.screenH else { return }
        try render(s, HeldFrame(surface))
    }

    private func settled(_ s: Session) -> Bool { s.isDetected || s.native || s.misses >= Self.missLimit }

    private func probeDue(_ s: Session) -> Bool {
        if s.probePending || s.detecting || Self.now() < s.nextProbe { return false }
        return s.frameSerial != s.probedSerial || (s.blackCount > 0 && s.blackCount < Self.blackLimit)
    }

    /// Przelicza i pokazuje klatkę. Bez `frame` pracuje na ostatniej (np. po zmianie ustawień przy zatrzymanym filmie).
    private func render(_ s: Session, _ frame: HeldFrame?) throws {
        let gpu = self.gpu!
        if s.inFlight >= 2 {
            // Karta nie nadąża. Najnowsza klatka czeka na swoją kolej, starsza czekająca przepada:
            // po pauzie system nic już nie przyśle, więc ostatniej nie wolno zgubić.
            if let frame {
                if s.pending != nil { s.dropped += 1 }
                s.pending = frame
            }
            return
        }
        guard let cmd = gpu.queue.makeCommandBuffer() else { throw GpuError("Brak bufora poleceń") }
        let input = s.pipeline.input
        if let frame {
            guard let tex = gpu.wrap(frame.surface) else { throw GpuError("Nie da się odczytać klatki") }
            cmd.addCompletedHandler { _ in withExtendedLifetime(frame) {} }
            Gpu.copy(cmd, from: tex, w: input.width, h: input.height, to: input)
            s.hasFrame = true
            s.frameSerial += 1
        }
        redraw = false

        let probing = probeDue(s), newContent = s.frameSerial != s.probedSerial
        if probing {
            // Czerń sprawdzamy co sekundę, bo to tylko kopia pasków. Droższe rozpoznawanie ma własny, rzadszy rytm.
            s.nextProbe = Self.now() + (s.blackCount > 0 ? 250 : settled(s) ? 1000 : 500)
            for i in 0..<Self.strips {
                Gpu.copy(cmd, from: input, x: Self.stripX(i, input.width), w: Self.stripW, h: input.height, to: s.staging, dx: i * Self.stripW)
            }
            s.probePending = true
            s.probedSerial = s.frameSerial
        }

        // Pod ukrytą nakładką sieć nie pracuje: wystarczają próbki.
        var drawn = false
        if wantsOverlay(s) {
            s.pipeline.encode(cmd)
            if let drawable = s.overlay.nextDrawable() {
                try Pipeline.compose(gpu, cmd, image: s.pipeline.result, original: input, target: drawable.texture,
                                     sharpen: Float(settings.sharpen) / 100, split: compare ? 0.5 : 0)
                cmd.present(drawable)
                drawn = true
                if frame != nil { s.frames += 1 }
            } else { redraw = true }
        }
        s.inFlight += 1
        cmd.addCompletedHandler { [weak self, weak s] cmd in
            let ms = (cmd.gpuEndTime - cmd.gpuStartTime) * 1000
            let failed = cmd.error
            self?.queue.async {
                guard let self, let s else { return }
                s.inFlight -= 1
                guard self.session === s else { return }
                self.guarded {
                    if let failed { throw GpuError("Karta zgłosiła błąd: \(failed.localizedDescription)") }
                    if probing { self.probed(s, newContent) }
                    if drawn {
                        s.gpuMs = ms
                        if self.wantsOverlay(s) { s.overlay.show() }
                    }
                    if let next = s.pending {
                        s.pending = nil
                        try self.render(s, next)
                    }
                }
            }
        }
        cmd.commit()

        let sec = Double(Self.now() - s.fpsSince) / 1000
        if sec >= 2 { countFps(s, sec) }
    }

    private func countFps(_ s: Session, _ sec: Double) {
        s.fps = Double(s.frames) / sec
        s.slow = s.dropped * 10 > s.frames + s.dropped // ponad 10% klatek przepada
        s.frames = 0
        s.dropped = 0
        s.fpsSince = Self.now()
    }

    /// Kilka pionowych pasków obrazu: rozpoznaje rozdzielczość filmu i czarny obraz DRM.
    private func probed(_ s: Session, _ newContent: Bool) {
        s.probePending = false
        let px = Gpu.read(s.staging)
        checkProtected(s, px)
        s.probed = true
        updateOverlay(s)
        guard newContent, s.blackCount == 0, Self.now() >= s.nextDetection else { return }
        s.nextDetection = settled(s) ? Self.now() + 4000 : 0
        s.detecting = true
        let w = s.staging.width, h = s.staging.height, screenW = s.pipeline.config.screenW
        let only = settings.sourceHeight, epoch = s.detectionEpoch
        DispatchQueue.global(qos: .utility).async { [weak self, weak s] in
            let r = SourceDetector.run(Self.toColumns(px, w, h), screenW: screenW, only: only)
            self?.queue.async {
                guard let self, let s, self.session === s, epoch == s.detectionEpoch else { return }
                s.detecting = false
                self.accept(s, r.found, r.conclusive)
            }
        }
    }

    static func stripX(_ index: Int, _ width: Int) -> Int { Int((Double(index) + 1.0) / Double(strips + 1) * Double(width)) - stripW / 2 }

    static func toColumns(_ bgra: [UInt8], _ w: Int, _ h: Int) -> [[Double]] {
        var cols = [[Double]](repeating: [], count: w)
        for x in 0..<w {
            var c = [Double](repeating: 0, count: h)
            for y in 0..<h {
                let o = (y * w + x) * 4
                c[y] = 0.114 * Double(bgra[o]) + 0.587 * Double(bgra[o + 1]) + 0.299 * Double(bgra[o + 2])
            }
            cols[x] = c
        }
        return cols
    }

    private func accept(_ s: Session, _ d: Detected?, _ conclusive: Bool) {
        guard let d else {
            // Wiele wyraźnych klatek bez śladu skalowania: to film w rozdzielczości ekranu albo zwykła strona.
            if conclusive { s.misses += 1 }
            // Przy rozdzielczości wybranej ręcznie brak wyniku niczego nie zmienia.
            if s.misses >= (s.isDetected ? Self.missLimitDetected : Self.missLimit) && !s.native && settings.sourceHeight == 0 {
                Log.write("Obraz nie jest rozciągany")
                s.native = true
                s.isDetected = false
                s.candidate = nil
                rebuild(s)
                updateOverlay(s)
            }
            return
        }
        s.misses = 0
        s.sameDetections = d.sameAs(s.candidate) ? s.sameDetections + 1 : 1
        s.candidate = d
        // Dwa zgodne wyniki z rzędu: pojedyncza nietypowa scena niczego nie przełącza.
        if s.sameDetections != 2 { return }
        Log.write("Wykryto film \(d.width)×\(d.height), skala \(String(format: "%.4f", d.scale)), przesunięcie \(d.shiftY), filtr \(d.kernel.rawValue), pewność \(String(format: "%.1f", d.confidence))")
        s.native = false
        s.isDetected = true
        s.detected = d
        rebuild(s)
    }

    private func checkProtected(_ s: Session, _ px: [UInt8]) {
        var black = 0
        let total = px.count / 4
        var i = 0
        while i < px.count { if (px[i] | px[i + 1] | px[i + 2]) == 0 { black += 1 }; i += 4 }
        if Double(black) <= Double(total) * 0.97 { s.blackCount = 0; return }
        s.blackCount += 1
        if s.blackCount == Self.blackLimit {
            s.overlay.hide()
            Log.write("Czarny obraz: film chroniony (DRM) albo czarna scena")
        }
    }

    private func publishRunning(_ s: Session) {
        // Przy zatrzymanym filmie nie ma nowych klatek, które przeliczyłyby licznik.
        let sec = Double(Self.now() - s.fpsSince) / 1000
        if sec >= 2.5 { countFps(s, sec) }
        let c = s.pipeline.config
        var (srcW, srcH) = (c.srcW, c.srcH)
        if s.isDetected, let d = s.detected { (srcW, srcH) = (d.width, d.height) }
        let state: EngineState = s.blackCount >= Self.blackLimit ? .protected : s.overlay.visible ? .running : s.native && !approved(s) ? .native : .detecting
        report(EngineStatus(state: state, program: s.target.program, srcW: srcW, srcH: srcH, outW: c.screenW, outH: c.screenH,
                            detected: s.isDetected, gpuMs: (s.gpuMs * 10).rounded() / 10, fps: s.fps.rounded(), slow: s.slow))
    }
}
