import Foundation

/// Ustawienia zapisywane w ~/Library/Application Support/Ostrzej/ustawienia.json.
struct Settings: Codable, Equatable {
    var auto = true
    var mode = Mode.Anime
    var quality = Quality.High
    var sharpen = 30
    /// 0 = wykrywaj automatycznie, inaczej wysokość filmu (np. 1080).
    var sourceHeight = 0
    /// Nazwy programów (jak w Docku) albo ich identyfikatory, przy których Ostrzej włącza się sam.
    var programs = [
        "Safari", "Google Chrome", "Firefox", "Microsoft Edge", "Brave Browser", "Opera", "Vivaldi", "Arc", "Zen", "Zen Browser",
        "LibreWolf", "Chromium", "Orion", "IINA", "VLC", "mpv", "QuickTime Player", "Plex", "Plex HTPC", "Stremio", "Kodi",
        "Jellyfin Media Player", "Infuse", "Infuse 7",
    ]

    enum CodingKeys: String, CodingKey {
        case auto = "Auto", mode = "Mode", quality = "Quality", sharpen = "Sharpen", sourceHeight = "SourceHeight", programs = "Programs"
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        auto = try c.decodeIfPresent(Bool.self, forKey: .auto) ?? auto
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? mode
        quality = (try? c.decodeIfPresent(Quality.self, forKey: .quality)) ?? quality
        sharpen = try c.decodeIfPresent(Int.self, forKey: .sharpen) ?? sharpen
        sourceHeight = try c.decodeIfPresent(Int.self, forKey: .sourceHeight) ?? sourceHeight
        programs = try c.decodeIfPresent([String].self, forKey: .programs) ?? programs
    }

    static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Ostrzej")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static let file = folder.appendingPathComponent("ustawienia.json")

    static func load() -> Settings {
        guard let data = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return s
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        if let data = try? enc.encode(self) { try? data.write(to: Settings.file, options: .atomic) }
    }
}

/// Krótki dziennik (dziennik.txt obok ustawień), zaczynany od nowa przy każdym starcie.
enum Log {
    private static let file = Settings.folder.appendingPathComponent("dziennik.txt")
    private static let lock = NSLock()
    private static var handle: FileHandle?
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func write(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        if handle == nil {
            FileManager.default.createFile(atPath: file.path, contents: nil)
            handle = try? FileHandle(forWritingTo: file)
        }
        handle?.write(Data("\(stamp.string(from: Date()))  \(text)\n".utf8))
    }
}
