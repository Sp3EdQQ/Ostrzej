# Ostrzej

Program na Windows i macOS, który wyostrza i powiększa anime do rozdzielczości monitora na żywo, w przeglądarce i w odtwarzaczu.
Włączasz film na pełnym ekranie, a program sam go wykrywa.

![Porównanie: sama przeglądarka i program Ostrzej dla filmu 1080p, 720p i 480p](porownanie.png)

Porównanie pochodzi z narysowanej klatki testowej na ekranie 2560×1440.

## Jak to działa

1. Przechwytuje okno z filmem (Windows.Graphics.Capture).
2. Rozpoznaje prawdziwą rozdzielczość filmu i cofa rozmycie, które dodała przeglądarka.
3. Odtwarza linie i powiększa obraz siecią neuronową [Anime4K](https://github.com/bloc97/Anime4K) na karcie graficznej (Direct3D 11).
4. Dopasowuje obraz do monitora i pokazuje go na nakładce, która przepuszcza kliknięcia.

Skróty, wymagania i ograniczenia opisuje [instrukcja](Ostrzej-gotowy/CZYTAJ.md).

Na Macach z procesorem Apple te same kroki wykonują ScreenCaptureKit i Metal.
Różnice opisuje [instrukcja dla macOS](macos/CZYTAJ.md).

## Budowanie

### Windows

Potrzebny jest [.NET 10 SDK](https://dotnet.microsoft.com/download/dotnet/10.0). W folderze `Ostrzej`:

```powershell
dotnet publish -c Release --self-contained true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true -o ../Ostrzej-gotowy
```

Powstaje jeden plik `Ostrzej.exe` (około 70 MB), który działa bez instalowania .NET.

### macOS (procesor Apple)

Potrzebne są narzędzia wiersza poleceń Xcode (`xcode-select --install`) i macOS 14 lub nowszy:

```bash
./macos/build.sh
```

Powstaje `macos/build/Ostrzej.app`.

## Znany błąd

Film przerzucony na pełnym ekranie na drugi monitor o tej samej rozdzielczości zostawia nakładkę na starym monitorze.
Pomaga wyjście z pełnego ekranu i ponowne włączenie go na nowym.

## Licencje

Pliki `Ostrzej/Shaders/*.glsl` pochodzą z Anime4K, © 2019–2021 bloc97, licencja MIT ([treść](Ostrzej/Shaders/LICENSE-Anime4K.txt)).
