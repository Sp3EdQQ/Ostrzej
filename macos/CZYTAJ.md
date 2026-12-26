# Ostrzej na macOS

Wersja dla Maców z procesorem Apple (M1 i nowsze). Robi to samo co wersja na Windows, ale na Metal zamiast DirectX.

## Wymagania

macOS 14 lub nowszy i procesor Apple. Do zbudowania wystarczą narzędzia wiersza poleceń Xcode (`xcode-select --install`).

## Budowanie

```bash
./macos/build.sh
```

Powstaje `macos/build/Ostrzej.app` (około 3 MB). Program jest podpisany lokalnie, więc na innym Macu system
zablokuje pierwsze uruchomienie. Wtedy wejdź w Ustawienia systemowe › Prywatność i ochrona i kliknij „Otwórz mimo to”.

## Jak używać

1. Uruchom `Ostrzej.app`. Ikona pojawia się na pasku menu.
2. Zezwól na nagrywanie ekranu (Ustawienia systemowe › Prywatność i ochrona › Nagrywanie ekranu i dźwięku systemowego)
   i uruchom program ponownie. Bez tej zgody program nie widzi filmu.
3. Włącz film na pełnym ekranie. Program rozpozna rozdzielczość i po około sekundzie zacznie wyostrzać.

Na ekranach większych niż 1080p program czeka, aż rozpozna powiększony film, żeby nie psuć tekstu na zwykłych stronach.
Film w rozdzielczości ekranu (np. 4K na ekranie 4K) wygląda dla niego jak strona, więc włącz go skrótem Ctrl + Shift + F10.
Ręcznie wybrana rozdzielczość filmu włącza wyostrzanie od razu, także na stronach.

| Skrót | Działanie |
| --- | --- |
| Ctrl + Shift + F10 | Włącz lub wyłącz (działa też w programach spoza listy i gdy film nie został rozpoznany) |
| Ctrl + Shift + F11 | Porównaj: po lewej oryginał, po prawej wynik |
| Ctrl + Shift + F12 | Następny rodzaj obrazu |

Na klawiaturze MacBooka klawisze F wymagają zwykle przytrzymania Fn.
Jeśli ten sam skrót ma inny program, zareagują oba: macOS o tym nie ostrzega.

## Czym różni się od wersji na Windows

| Windows | macOS |
| --- | --- |
| Direct3D 11 | Metal |
| Windows.Graphics.Capture, jedno okno | ScreenCaptureKit, cały ekran bez okien programu |
| „Film i serial (NVIDIA RTX)” | „Film i serial (MetalFX)” |
| Zasobnik obok zegara | Pasek menu |
| Pliki obok programu | `~/Library/Application Support/Ostrzej` |

## Wydajność

Czas karty na klatkę, tryb „Anime”, MacBook Pro M3 Pro. Film 24 kl./s wymaga czasu poniżej 41 ms:

| Dokładność | 1080p na 4K | 1080p na 5K | 480p na 5K |
| --- | --- | --- | --- |
| Szybka | 13 ms | 17 ms | 18 ms |
| Wysoka | 29 ms | 32 ms | 22 ms |
| Najwyższa | 122 ms | 135 ms | 45 ms |

Gdy karta gubi klatki, okno programu podpowiada niższą dokładność.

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
