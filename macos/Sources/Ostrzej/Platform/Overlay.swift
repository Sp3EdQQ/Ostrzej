import AppKit
import Metal
import QuartzCore

/// Niewidoczne dla myszy okno leżące dokładnie nad filmem, na którym rysujemy poprawiony obraz.
/// Tworzyć spoza głównego wątku: konstruktor czeka, aż główny wątek zbuduje okno.
final class Overlay {
    private var window: NSWindow!
    private var layer: CAMetalLayer!
    private(set) var visible = false
    private var closed = false
    private(set) var windowID: CGWindowID = 0

    init(_ gpu: Gpu, displayID: CGDirectDisplayID, w: Int, h: Int) throws {
        var failure: Error?
        DispatchQueue.main.sync {
            guard let screen = Screens.screen(displayID) else { failure = GpuError("Ekran został odłączony."); return }
            let win = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            // Mysz przechodzi na wylot. Okno i jego warstwa są zgłoszone jako przezroczyste (choć rysujemy pełne piksele),
            // żeby przeglądarka pod spodem nie uznała się za zasłoniętą: zasłonięta przestaje rysować film.
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.isReleasedWhenClosed = false
            win.animationBehavior = .none
            win.level = .screenSaver
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.setFrame(screen.frame, display: false)

            let metal = CAMetalLayer()
            metal.device = gpu.device
            metal.pixelFormat = .bgra8Unorm
            metal.framebufferOnly = false // rysujemy shaderem obliczeniowym
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metal.isOpaque = false
            metal.contentsScale = screen.backingScaleFactor
            metal.drawableSize = CGSize(width: w, height: h)
            metal.allowsNextDrawableTimeout = true
            let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.layer = metal
            view.wantsLayer = true
            win.contentView = view

            window = win
            layer = metal
            windowID = CGWindowID(win.windowNumber)
        }
        if let failure { throw failure }
    }

    func nextDrawable() -> CAMetalDrawable? { closed ? nil : layer.nextDrawable() }

    func show() {
        if visible || closed { return }
        visible = true
        DispatchQueue.main.async { [window] in window?.orderFrontRegardless() }
    }

    func hide() {
        if !visible { return }
        visible = false
        DispatchQueue.main.async { [window] in window?.orderOut(nil) }
    }

    func close() {
        closed = true
        visible = false
        DispatchQueue.main.async { [window] in
            window?.orderOut(nil)
            window?.close()
        }
    }
}
