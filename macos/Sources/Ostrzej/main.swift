import AppKit

// Polecenia testowe (--obraz, --wykryj, --zrzut) działają bez okna. Finder nie przekazuje argumentów z „--”.
let arguments = Array(CommandLine.arguments.dropFirst())
if let first = arguments.first, first.hasPrefix("--"), first != "--w-tle" {
    exit(Cli.run(arguments))
}

let app = NSApplication.shared
let delegate = AppDelegate(background: arguments.contains("--w-tle"))
app.delegate = delegate
app.setActivationPolicy(.accessory) // sama ikona na pasku menu, bez Docka
app.run()
