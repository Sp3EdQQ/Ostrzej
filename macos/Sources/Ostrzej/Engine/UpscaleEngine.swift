import AppKit
import Foundation
import Metal

enum EngineState { case starting, waiting, paused, preparing, running, protected, noPermission, error }

struct EngineStatus: Equatable {
    var state: EngineState
    var program = ""
    var srcW = 0, srcH = 0, outW = 0, outH = 0
    var detected = false
    var gpuMs = 0.0, fps = 0.0
    var compare = false
    var message = ""
    var gpu = ""
}

/// Pilnuje filmów na pełnym ekranie i na bieżąco je poprawia. Cała praca dzieje się w jednej kolejce;
/// główny wątek tylko podaje jej stan okien i odbiera zmiany stanu.
final class UpscaleEngine {
    static let strips = 8, stripW = 16
    private static let blackLimit = 5 // tyle czarnych próbek z rzędu (ok. 1,5 s) oznacza film chroniony

    private let queue = DispatchQueue(label: "Ostrzej.silnik", qos: .userInteractive)
    private var settings: Settings
    private var gpu: Gpu?
    private var session: Session?
    private var ignored: CGWindowID = 0 // okno, dla którego użytkownik wyłączył poprawianie
    private var forced: CGWindowID = 0  // okno włączone ręcznie, także spoza listy programów
    private var compare = false, redraw = false, toggleRequested = false, warm = false
    private var failures = 0
    private var retryAt: UInt64 = 0, lastStart: UInt64 = 0
    private var reported = EngineStatus(state: .starting)
    private var timer: Timer?

    /// Wołane w głównym wątku.
    var onStatus: ((EngineStatus) -> Void)?
    private(set) var status = EngineStatus(state: .starting)

    /// Wszystko, co żyje tak długo, jak trwa jeden film.
    private final class Session {
        let target: FullscreenWindow
        let overlay: Overlay
        var capture: ScreenCapture?
        var pipeline: Pipeline
        let staging: MTLTexture
        var probePending = false, detecting = false, hasFrame = false, isDetected = false
        var native = false // obraz jest w rozdzielczości ekranu, nie ma czego cofać
        var sameDetections = 0, blackCount = 0, frames = 0, inFlight = 0
        var misses = 0     // kolejne wyraźne klatki bez śladu rozciągania
        var candidate: Detected?
        var nextProbe: UInt64 = 0, fpsSince = UpscaleEngine.now()
        var fps = 0.0, gpuMs = 0.0

        init(target: FullscreenWindow, overlay: Overlay, pipeline: Pipeline, staging: MTLTexture) {
            self.target = target; self.overlay = overlay; self.pipeline = pipeline; self.staging = staging
        }

        func dispose() {
            capture?.stop()
            capture = nil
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
                try self.rebuild(s, s.candidate, s.isDetected)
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
            guard CGPreflightScreenCaptureAccess() else { report(EngineStatus(state: .noPermission)); return }
            if gpu == nil { gpu = try Gpu(); lastStart = Self.now() }
            if !warm && session == nil { try warmup() }
            if toggleRequested { toggleRequested = false; doToggle(snap) }
            try watch(snap)
            if redraw, let s = session, s.hasFrame { try render(s, nil) }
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
        if let s = session {
            if snap.fullscreen.contains(where: { $0.windowID == s.target.windowID }) && (settings.auto || s.target.windowID == forced) {
                if s.hasFrame && s.blackCount < Self.blackLimit { s.overlay.show() }
                publishRunning(s)
                return
            }
            stopSession(settings.auto ? "okno wyszło z pełnego ekranu" : "wyłączono automatyczne włączanie")
            forced = 0
        }
        if ignored != 0 && !snap.fullscreen.contains(where: { $0.windowID == ignored }) { ignored = 0 }

        if let fg = snap.frontmost, fg.windowID != ignored {
            let listed = settings.programs.contains { $0.caseInsensitiveCompare(fg.program) == .orderedSame || $0.caseInsensitiveCompare(fg.bundleID) == .orderedSame }
            if fg.windowID == forced || (listed && settings.auto) {
                try startSession(fg)
                return
            }
        }
        report(EngineStatus(state: ignored != 0 || !settings.auto ? .paused : .waiting))
    }

    private func doToggle(_ snap: ScreenSnapshot) {
        if let s = session { ignored = s.target.windowID; forced = 0; stopSession("wyłączone skrótem"); return }
        guard let fg = snap.frontmost else { return }
        ignored = 0
        forced = fg.windowID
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

        let cfg = makeConfig(w, h, nil)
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
                        Log.write("Przechwytywanie przerwane: \(error.localizedDescription)")
                        self.stopSession("system zatrzymał przechwytywanie")
                    }
                })
        } catch { overlay.close(); throw error }
        session = s
    }

    /// Rozdzielczość źródła: z ustawień, z wykrycia albo rozsądne założenie (na ekranie większym niż FHD — film FHD).
    private func makeConfig(_ w: Int, _ h: Int, _ d: Detected?, native: Bool = false) -> PipelineConfig {
        let assumed = h > 1080 && !native ? min(Double(h) / 1080, Double(w) / 1920) : 1
        let scale = max(1, settings.sourceHeight > 0 ? Double(h) / Double(settings.sourceHeight) : d?.scale ?? assumed)
        return PipelineConfig(screenW: w, screenH: h, scale: scale, shiftY: settings.sourceHeight > 0 ? 0 : d?.shiftY ?? 0,
                              kernel: d?.kernel ?? .Bilinear, mode: settings.mode, quality: settings.quality)
    }

    private func rebuild(_ s: Session, _ source: Detected?, _ detected: Bool) throws {
        let old = s.pipeline
        let cfg = makeConfig(old.config.screenW, old.config.screenH, detected ? source : nil, native: s.native)
        s.isDetected = detected
        redraw = true
        if cfg == old.config { return }
        Log.write("Nowy tor: \(cfg)")
        let next = try Pipeline(gpu!, cfg)
        if let cmd = gpu!.queue.makeCommandBuffer() {
            Gpu.copy(cmd, from: old.input, w: cfg.screenW, h: cfg.screenH, to: next.input)
            cmd.commit()
        }
        s.pipeline = next
    }

    // ---------------------------------------------------------------- jedna klatka

    private func frame(_ s: Session, _ surface: IOSurfaceRef) throws {
        let c = s.pipeline.config
        if IOSurfaceGetWidth(surface) != c.screenW || IOSurfaceGetHeight(surface) != c.screenH { stopSession("zmienił się rozmiar ekranu"); return }
        try render(s, surface)
    }

    /// Przelicza i pokazuje klatkę. Bez `surface` rysuje ponownie ostatnią (np. po zmianie ustawień przy zatrzymanym filmie).
    private func render(_ s: Session, _ surface: IOSurfaceRef?) throws {
        let gpu = self.gpu!
        // Karta nie nadąża: tę klatkę pomijamy, zamiast odkładać pracę na później.
        if s.inFlight >= 2 { return }
        guard let cmd = gpu.queue.makeCommandBuffer() else { throw GpuError("Brak bufora poleceń") }
        let input = s.pipeline.input
        if let surface {
            guard let tex = gpu.wrap(surface) else { throw GpuError("Nie da się odczytać klatki") }
            // Licznik użycia nie pozwala systemowi nadpisać klatki, zanim karta ją skopiuje.
            IOSurfaceIncrementUseCount(surface)
            cmd.addCompletedHandler { _ in IOSurfaceDecrementUseCount(surface) }
            Gpu.copy(cmd, from: tex, w: input.width, h: input.height, to: input)
            s.frames += 1
        } else { redraw = false }

        let probing = (surface != nil || s.hasFrame) && !s.probePending && !s.detecting && Self.now() >= s.nextProbe
        if probing {
            s.nextProbe = Self.now() + (s.blackCount > 0 ? 250 : s.isDetected || s.native ? 4000 : 500)
            for i in 0..<Self.strips {
                Gpu.copy(cmd, from: input, x: Self.stripX(i, input.width), w: Self.stripW, h: input.height, to: s.staging, dx: i * Self.stripW)
            }
            s.probePending = true
        }

        s.pipeline.encode(cmd)
        if let drawable = s.overlay.nextDrawable() {
            try Pipeline.compose(gpu, cmd, image: s.pipeline.result, original: input, target: drawable.texture,
                                 sharpen: Float(settings.sharpen) / 100, split: compare ? 0.5 : 0)
            cmd.present(drawable)
        }
        s.inFlight += 1
        cmd.addCompletedHandler { [weak self, weak s] cmd in
            let ms = (cmd.gpuEndTime - cmd.gpuStartTime) * 1000
            let failed = cmd.error
            self?.queue.async {
                guard let self, let s else { return }
                s.inFlight -= 1
                guard self.session === s else { return }
                if let failed { self.guarded { throw GpuError("Karta zgłosiła błąd: \(failed.localizedDescription)") }; return }
                s.gpuMs = ms
                if !s.hasFrame { s.hasFrame = true; s.overlay.show() }
                if probing { self.probed(s) }
            }
        }
        cmd.commit()

        let sec = Double(Self.now() - s.fpsSince) / 1000
        if sec >= 2 { s.fps = Double(s.frames) / sec; s.frames = 0; s.fpsSince = Self.now() }
    }

    /// Kilka pionowych pasków obrazu: rozpoznaje rozdzielczość filmu i czarny obraz DRM.
    private func probed(_ s: Session) {
        s.probePending = false
        let px = Gpu.read(s.staging)
        checkProtected(s, px)
        guard settings.sourceHeight == 0, s.blackCount == 0 else { return }
        s.detecting = true
        let w = s.staging.width, h = s.staging.height, screenW = s.pipeline.config.screenW
        DispatchQueue.global(qos: .utility).async { [weak self, weak s] in
            let r = SourceDetector.run(Self.toColumns(px, w, h), screenW: screenW)
            self?.queue.async {
                guard let self, let s else { return }
                s.detecting = false
                if self.session === s { self.guarded { try self.accept(s, r.found, r.conclusive) } }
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

    private func accept(_ s: Session, _ d: Detected?, _ conclusive: Bool) throws {
        guard let d else {
            // Wiele wyraźnych klatek bez śladu skalowania: to film w rozdzielczości ekranu albo zwykła strona.
            if conclusive { s.misses += 1 }
            if conclusive && s.misses == 6 && !s.native {
                Log.write("Obraz nie jest rozciągany, pracuję w rozdzielczości ekranu")
                s.native = true
                s.candidate = nil
                try rebuild(s, nil, false)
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
        try rebuild(s, d, true)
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
        let c = s.pipeline.config
        var (srcW, srcH) = (c.srcW, c.srcH)
        if s.isDetected, let d = s.candidate { (srcW, srcH) = (d.width, d.height) }
        report(EngineStatus(state: s.blackCount >= Self.blackLimit ? .protected : .running, program: s.target.program, srcW: srcW, srcH: srcH,
                            outW: c.screenW, outH: c.screenH, detected: s.isDetected, gpuMs: (s.gpuMs * 10).rounded() / 10, fps: s.fps.rounded()))
    }
}
