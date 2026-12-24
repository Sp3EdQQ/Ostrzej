# Ostrzej na macOS

Wersja dla Maców z procesorem Apple (M1 i nowsze). Robi to samo co wersja na Windows, ale na Metal zamiast DirectX.

## Wymagania

macOS 14 lub nowszy i procesor Apple. Do zbudowania wystarczą narzędzia wiersza poleceń Xcode (`xcode-select --install`).

## Budowanie

```bash
./macos/build.sh
```

Powstaje `macos/build/Ostrzej.app` (około 3 MB). Program jest podpisany lokalnie, więc na innym Macu trzeba go otworzyć
prawym przyciskiem › Otwórz.

## Jak używać

1. Uruchom `Ostrzej.app`. Ikona pojawia się na pasku menu.
2. Zezwól na nagrywanie ekranu (Ustawienia systemowe › Prywatność i ochrona › Nagrywanie ekranu i dźwięku systemowego)
   i uruchom program ponownie. Bez tej zgody program nie widzi filmu.
3. Włącz film na pełnym ekranie. Program sam go wykryje i rozpozna rozdzielczość.

| Skrót | Działanie |
| --- | --- |
| Ctrl + Shift + F10 | Włącz lub wyłącz (działa też w programach spoza listy) |
| Ctrl + Shift + F11 | Porównaj: po lewej oryginał, po prawej wynik |
| Ctrl + Shift + F12 | Następny rodzaj obrazu |

Na klawiaturze MacBooka klawisze F wymagają zwykle przytrzymania Fn.

## Czym różni się od wersji na Windows

| Windows | macOS |
| --- | --- |
| Direct3D 11 | Metal |
| Windows.Graphics.Capture, jedno okno | ScreenCaptureKit, cały ekran bez okien programu |
| „Film i serial (NVIDIA RTX)” | „Film i serial (MetalFX)” |
| Zasobnik obok zegara | Pasek menu |
| Pliki obok programu | `~/Library/Application Support/Ostrzej` |

## Wydajność

Czas karty na klatkę, film 1080p na ekranie 4K, MacBook Pro M3 Pro:

| Dokładność | Czas | Wystarcza na |
| --- | --- | --- |
| Szybka | 13 ms | 60 kl./s |
| Wysoka | 29 ms | 30 kl./s (anime ma 24) |
| Najwyższa | 122 ms | zatrzymany obraz |

Na słabszym układzie (M1, M2) wybierz „Szybka”.

## Ograniczenia

- Filmy chronione (DRM), na przykład Netflix i Apple TV, oddają czarny obraz. Program wtedy się chowa i zostaje oryginał.
- Po każdym budowaniu zgodę na nagrywanie ekranu trzeba nadać od nowa, bo system wiąże ją z podpisem programu.
- Obraz HDR jest przetwarzany jak zwykły (sRGB).
- Zmaksymalizowane okno przy ukrytym pasku menu i Docku wygląda dla programu jak pełny ekran.

## Testy z wiersza poleceń

```bash
BIN=macos/build/Ostrzej.app/Contents/MacOS/Ostrzej
$BIN --obraz wej.png wyj.png --outw 3840 --outh 2160 --srch 1080 --jakosc High --ostrosc 30
$BIN --wykryj zrzut.png --pokaz
$BIN --zrzut ekran.png
```

`--obraz` rozciąga plik jak przeglądarka, przepuszcza go przez cały tor i podaje czas karty.
`--wykryj` rozpoznaje rozdzielczość źródła na zrzucie ekranu. `--zrzut` zapisuje jedną przechwyconą klatkę.

## Pliki programu

W `~/Library/Application Support/Ostrzej`:

- `ustawienia.json`: ustawienia i lista programów (`Programs`), przy których Ostrzej włącza się sam.
  Wpis to nazwa programu (jak w Docku) albo jego identyfikator, na przykład `com.apple.Safari`.
- `dziennik.txt`: co program wykrył. Przydaje się, gdy coś nie działa.

Sieć neuronowa: Anime4K, © 2019–2021 bloc97, licencja MIT (`Ostrzej/Shaders/LICENSE-Anime4K.txt`).
