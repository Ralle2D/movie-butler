<img src="images/icon.png" width="128" alt="App-Symbol">

# Movie Butler

Schneidet, verbindet, verbessert und komprimiert deine Videos. Stets zu Diensten.

[English](README.md)

> [!IMPORTANT]
> **Ausgabe immer als MP4 (H.264).** Kein Videokonverter: Andere Ausgabeformate gibt es nicht.
>
> **Nur für Macs mit Apple-Chip (M1 oder neuer).** Läuft nicht auf Intel-Macs, Windows oder Linux.
> Welchen Mac hast du? Unter Apfel-Menü > Über diesen Mac muss „Chip: Apple M…“ stehen.

## Funktionen

- **Schneiden:** Anfang und Ende setzen, Bereiche entfernen, ein- und ausblenden
- **Verbinden:** Ausschnitte aus einem oder mehreren Filmen zu einem neuen Film zusammenfügen
- **Zuschneiden:** freier Rahmen oder feste Seitenverhältnisse, quer, quadratisch und hoch, schwarze Ränder erkennen
- **Farbe:** Weißabgleich mit Pipette, Mitten, Kontrast, Sättigung, Wärme, Teal & Orange
- **Filter:** Schärfen, Entrauschen, Zeilensprung entfernen
- **(De)Muxen:** Bild und Ton trennen oder zusammenfügen, ohne das Bild neu zu kodieren
- **Komprimieren:** Dateigröße vorgeben oder feste Qualität wählen, mit eigenen Voreinstellungen
- **Mehrere Filme:** nacheinander kodieren, überwachte Ordner automatisch abarbeiten
- **Filmeinstellungen** sichern und auf andere Filme übertragen
- Deutsch und Englisch

Öffnet unter anderem MP4, MOV, MKV, AVI, WMV, MPG, TS, WebM und MXF. FFmpeg ist eingebaut, du musst nichts zusätzlich installieren.

Alles läuft auf deinem Mac, und deine Originale werden nicht verändert. Ins Internet geht die App nur für Updates: Dann fragt sie bei GitHub nach der neuesten Version. Die Suche beim Start ist ab Werk ausgeschaltet.

## Installation

1. ZIP-Datei unter „Releases“ laden und öffnen.
2. „Movie Butler“ in den Programme-Ordner ziehen und öffnen. Beim ersten Mal blockiert macOS die App, weil sie nicht von Apple beglaubigt ist.
3. Systemeinstellungen > Datenschutz & Sicherheit öffnen, nach unten scrollen und auf „Dennoch öffnen“ klicken.

Auf einem der getesteten Macs hüpfte das Symbol danach nur im Dock. Dort war leider einmal ein Neustart des Macs nötig, seitdem startet die App normal.

## Updates

Unter „Movie Butler > Einstellungen > Allgemein“ kannst du „Beim Start nach Updates suchen“ einschalten oder „Jetzt suchen“ klicken. Die App lädt eine neue Version als ZIP in den Ordner „Downloads“. Movie Butler beenden, ZIP öffnen und die neue App in den Programme-Ordner ziehen. Blockiert macOS sie, hilft wieder „Dennoch öffnen“.

Version 1.74.0 hat noch keine Update-Suche, lade die neue Version hier einmal selbst.

## Erste Schritte

1. Filme oder Ordner ins Fenster ziehen.
2. Voreinstellung wählen. Ein Doppelklick auf den Film öffnet das Bearbeiten-Fenster.
3. „Film kodieren“ klicken. Die fertigen Filme liegen in „Filme > Movie Butler“.

Alles Weitere steht in der App im Menü „Hilfe“.

## Gut zu wissen

- Der fertige Film enthält eine Tonspur in Stereo (AAC). Untertitel werden nicht übernommen.
- HDR wird in SDR umgerechnet.
- Beim (De)Muxen wird das Bild nur kopiert und behält sein Format. Das geht mit H.264, HEVC und AV1. Der Ton kann aus jeder gängigen Tondatei kommen.
- Filme, die macOS nicht abspielen kann (zum Beispiel MKV, AVI oder WMV), spielt die Vorschau über FFmpeg ab, mit höchstens 1280 Bildpunkten Breite. Reicht die Leistung des Macs nicht, lässt sie einzelne Bilder aus. Auf den fertigen Film hat das keinen Einfluss.
- Ohne Energiesparmodus kodiert der Mac schneller. Die App fragt, ob sie ihn so lange ausschalten soll. Stimmst du zu, verlangt macOS einmal dein Passwort. Damit wird die Datei `/etc/sudoers.d/moviebutler` angelegt, die nur das Umschalten des Energiesparmodus erlaubt. Mit „Anlassen“ wird nichts eingerichtet.

## Getestet mit

Zwei MacBooks mit macOS 26 und macOS 27. Die App ist für macOS 14 oder neuer gebaut, auf älteren Systemen aber nicht getestet.

## Wie dieses Projekt entstanden ist

Ich bin kein Programmierer. Die Ideen, die Vorgaben und das Testen kommen von mir, den Programmcode habe ich mit Claude Code schreiben lassen, dem KI-Werkzeug von Anthropic.

Fehler kannst du gern unter „Issues“ melden. Ich kann den Code aber nicht selbst anpassen und nicht versprechen, dass ein Wunsch umgesetzt wird. Du darfst das Projekt gern kopieren und selbst weiterentwickeln.

## Selbst bauen

Mit installierten Command Line Tools von Apple `NUR_BAUEN=1 ./build.sh` ausführen. Die App liegt danach im selben Ordner. Ohne `NUR_BAUEN=1` wird sie zusätzlich in den Programme-Ordner kopiert und ersetzt dort eine vorhandene Version. Vorher `ffmpeg` und `ffprobe` nach `FFmpeg/bin` legen: entweder aus der fertigen App (`Contents/Resources/bin`) kopieren oder mit `FFmpeg/ffmpeg-bauen.sh` selbst bauen. Die Quellpakete dafür liegen unter „Releases“.

## Lizenz

GPL-2.0, siehe [LICENSE](LICENSE) (englisch). Die App enthält diese Projekte, ihre Lizenzen liegen in `FFmpeg/Lizenzen`:

- [FFmpeg](https://ffmpeg.org) 8.1.2
- [x264](https://www.videolan.org/developers/x264.html) r3222
- [dav1d](https://www.videolan.org/projects/dav1d.html) 1.5.3

Die Software kommt ohne jede Gewährleistung.

FFmpeg ist eine Marke von Fabrice Bellard, dem Begründer des FFmpeg-Projekts. Movie Butler hat mit dem FFmpeg-Projekt nichts zu tun.
