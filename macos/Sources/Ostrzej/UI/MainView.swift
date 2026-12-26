import AppKit
import SwiftUI

private let modes: [(mode: Mode, name: String, description: String)] = [
    (.Anime, "Anime", "Odtwarza i wyostrza linie. Najlepsze do większości anime w FHD."),
    (.AnimeSoft, "Anime, łagodnie", "To samo, ale delikatniej. Wybierz, gdy linie wydają się za mocne."),
    (.AnimeDenoise, "Stare anime z szumem", "Usuwa ziarno i ślady kompresji, potem powiększa."),
    (.MetalFX, "Film i serial (MetalFX)", "Skalowanie wbudowane w macOS. Szybkie, do zwykłych filmów."),
    (.NoAi, "Bez sieci neuronowej", "Tylko dokładniejsze skalowanie i wyostrzanie."),
]

struct MainView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusCard

            header("Rodzaj obrazu")
            Picker("Rodzaj obrazu", selection: $model.settings.mode) {
                ForEach(modes, id: \.mode) { Text($0.name).tag($0.mode) }
            }
            .labelsHidden()
            Text(modes.first { $0.mode == model.settings.mode }?.description ?? "")
                .font(.callout).foregroundStyle(.secondary).frame(minHeight: 34, alignment: .top).padding(.top, 6)

            header("Dokładność sieci neuronowej")
            Picker("Dokładność sieci neuronowej", selection: $model.settings.quality) {
                Text("Szybka").tag(Quality.Fast)
                Text("Wysoka").tag(Quality.High)
                Text("Najwyższa").tag(Quality.Max)
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(model.settings.mode == .MetalFX || model.settings.mode == .NoAi)

            HStack {
                Text("Dodatkowe wyostrzenie").fontWeight(.semibold)
                Spacer()
                Text("\(model.settings.sharpen)%").foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.top, 20).padding(.bottom, 2)
            Slider(value: Binding(get: { Double(model.settings.sharpen) }, set: { model.settings.sharpen = Int($0) }), in: 0...100, step: 5)
                .accessibilityLabel("Dodatkowe wyostrzenie w procentach")

            header("Rozdzielczość filmu")
            Picker("Rozdzielczość filmu", selection: $model.settings.sourceHeight) {
                Text("Wykryj").tag(0)
                Text("1080p").tag(1080)
                Text("720p").tag(720)
                Text("480p").tag(480)
            }
            .pickerStyle(.segmented).labelsHidden()

            Toggle("Włączaj się przy filmie na pełnym ekranie", isOn: $model.settings.auto).padding(.top, 20)
            Toggle("Uruchamiaj przy logowaniu", isOn: Binding(get: { model.autostart }, set: { model.setAutostart($0) })).padding(.top, 4)
            if !model.autostartError.isEmpty { note(model.autostartError) }

            header("Skróty podczas filmu")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                shortcut("⌃ ⇧ F10", "Włącz lub wyłącz")
                shortcut("⌃ ⇧ F11", "Porównaj: po lewej oryginał")
                shortcut("⌃ ⇧ F12", "Następny rodzaj obrazu")
            }
            if !model.takenHotkeys.isEmpty {
                note("System nie przyjął skrótu Ctrl + Shift + \(model.takenHotkeys.joined(separator: ", ")), więc tu nie zadziała.")
            }
        }
        .padding(EdgeInsets(top: 16, leading: 24, bottom: 24, trailing: 24))
        .frame(width: 480)
        .onChange(of: model.settings) { _, _ in model.apply() }
    }

    private var statusCard: some View {
        let s = model.status
        let (title, detail, color) = describe(s)
        return HStack(alignment: .top, spacing: 12) {
            Circle().fill(color).frame(width: 12, height: 12).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3).fontWeight(.semibold)
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if s.state == .noPermission {
                    Button("Otwórz ustawienia prywatności") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
                    }
                    .padding(.top, 6)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
    }

    private func describe(_ s: EngineStatus) -> (String, String, Color) {
        switch s.state {
        case .running: return ("Wyostrzam obraz", runningDetail(s), .green)
        case .preparing: return ("Przygotowuję sieć neuronową", "Trwa to kilka sekund.", .yellow)
        case .detecting: return ("Rozpoznaję film", "\(s.program.isEmpty ? "Program" : s.program): wyostrzanie włączy się, gdy rozpoznam rozdzielczość. Ctrl + Shift + F10 włącza je od razu.", .yellow)
        case .native: return ("Nie widzę powiększonego filmu", "To zwykła strona albo film w rozdzielczości ekranu. Ctrl + Shift + F10 włącza wyostrzanie mimo to.", .gray)
        case .protected: return ("Ten film jest chroniony", "\(s.program.isEmpty ? "Program" : s.program) oddaje czarny obraz (DRM), więc nie mogę go poprawić. Oglądasz oryginał.", .yellow)
        case .paused: return ("Wyłączone", model.settings.auto ? "Ctrl + Shift + F10 włącza z powrotem." : "Włącz film na pełnym ekranie i naciśnij Ctrl + Shift + F10.", .gray)
        case .noPermission: return ("Potrzebna zgoda na nagrywanie ekranu", "Bez niej nie widzę filmu. Włącz Ostrzej na liście „Nagrywanie ekranu i dźwięku systemowego”, a potem uruchom program ponownie.", .yellow)
        case .error: return ("Coś poszło nie tak", s.message + " Próbuję ponownie.", .red)
        case .starting: return ("Uruchamiam", "", .yellow)
        case .waiting: return ("Czekam na film", "Włącz film na pełnym ekranie w przeglądarce lub odtwarzaczu.", .blue)
        }
    }

    private func runningDetail(_ s: EngineStatus) -> String {
        let name = s.program.isEmpty ? "Program" : s.program
        let src = s.srcH == s.outH ? "\(name): film w rozdzielczości ekranu, \(s.outW)×\(s.outH)"
            : "\(name): \(s.srcW)×\(s.srcH)\(s.detected ? "" : " (założone)") → \(s.outW)×\(s.outH)"
        let slow = s.slow ? "\nKarta nie nadąża i gubi klatki. Wybierz niższą dokładność." : ""
        return "\(src)\n\(String(format: "%.1f", s.gpuMs)) ms na klatkę, \(Int(s.fps)) kl./s\(slow)"
    }

    private func header(_ text: String) -> some View {
        Text(text).fontWeight(.semibold).padding(.top, 20).padding(.bottom, 6)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
    }

    private func shortcut(_ keys: String, _ text: String) -> some View {
        GridRow {
            Text(keys).monospaced().padding(.horizontal, 8).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .separatorColor)))
            Text(text)
        }
    }
}
