import AppKit
import CoreGraphics

/// Okno wypełniające cały ekran (film na pełnym ekranie, a nie zwykłe zmaksymalizowane okno).
struct FullscreenWindow: Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let program: String
    let bundleID: String
    let displayID: CGDirectDisplayID
    let pixelW: Int, pixelH: Int
}

struct ScreenSnapshot {
    /// Wszystkie widoczne okna pełnoekranowe.
    let fullscreen: [FullscreenWindow]
    /// Pełnoekranowe okno programu, który jest na wierzchu.
    let frontmost: FullscreenWindow?
}

enum Screens {
    /// Rozmiar ekranu w prawdziwych pikselach (na ekranach Retina większy niż w punktach).
    static func pixelSize(_ display: CGDirectDisplayID) -> (Int, Int) {
        if let m = CGDisplayCopyDisplayMode(display) { return (m.pixelWidth, m.pixelHeight) }
        return (CGDisplayPixelsWide(display), CGDisplayPixelsHigh(display))
    }

    static func screen(_ display: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
    }

    /// Wołać z głównego wątku.
    static func snapshot() -> ScreenSnapshot {
        let me = getpid()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        // W przestrzeni pełnoekranowej system zgłasza tę opcję także innym programom.
        let systemFullscreen = NSApp?.currentSystemPresentationOptions.contains(.fullScreen) ?? false
        let displays: [(id: CGDirectDisplayID, bounds: CGRect, notch: CGFloat)] = NSScreen.screens.compactMap {
            guard let id = ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { return nil }
            return (id, CGDisplayBounds(id), $0.safeAreaInsets.top)
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else {
            return ScreenSnapshot(fullscreen: [], frontmost: nil)
        }
        var found: [FullscreenWindow] = []
        for w in list {
            guard (w[kCGWindowLayer] as? Int) == 0, let pid = w[kCGWindowOwnerPID] as? pid_t, pid != me, let id = w[kCGWindowNumber] as? CGWindowID,
                  let dict = w[kCGWindowBounds], let b = CGRect(dictionaryRepresentation: dict as! CFDictionary) else { continue }
            if let alpha = w[kCGWindowAlpha] as? Double, alpha <= 0 { continue }
            for d in displays {
                // Na ekranie z wcięciem film na pełnym ekranie zaczyna się pod wcięciem.
                let below = d.notch > 0 && systemFullscreen && abs(b.minX - d.bounds.minX) < 1 && abs(b.width - d.bounds.width) < 1
                    && abs(b.maxY - d.bounds.maxY) < 1 && abs(b.minY - d.bounds.minY - d.notch) < 2
                guard b.equalTo(d.bounds) || below else { continue }
                let app = NSRunningApplication(processIdentifier: pid)
                let (pw, ph) = pixelSize(d.id)
                found.append(FullscreenWindow(windowID: id, pid: pid, program: app?.localizedName ?? (w[kCGWindowOwnerName] as? String) ?? "",
                                              bundleID: app?.bundleIdentifier ?? "", displayID: d.id, pixelW: pw, pixelH: ph))
                break
            }
        }
        return ScreenSnapshot(fullscreen: found, frontmost: found.first { $0.pid == front })
    }
}
