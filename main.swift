// Movie Butler: schneidet Videos, stellt Bildausschnitt und Farben ein und macht daraus
// H.264-MP4 mit fester Zielgröße.
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import UserNotifications
import Combine
import IOKit.ps
import AVKit
import CoreImage
import CryptoKit

/// Läuft der Mac gerade auf Akku?
func onBattery() -> Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
    return (type as String) == kIOPSBatteryPowerValue
}

let appVersion = "1.76.0"
let audioKbps = 160.0
let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "wmv", "mpg", "mpeg", "ts", "m2ts", "mts",
                                    "webm", "flv", "vob", "ogv", "divx", "3gp", "asf", "rm", "rmvb", "mxf"]

// MARK: - Hilfen

/// Sprache der Oberfläche: Deutsch auf deutschen Macs, sonst Englisch (steht vor allem anderen, main.swift läuft von oben nach unten)
let uiGerman = Bundle.main.preferredLocalizations.first?.hasPrefix("de") ?? false
/// Text in der Sprache der Oberfläche. Protokoll und Testmodi bleiben deutsch
func tr(_ de: String, _ en: String) -> String { uiGerman ? de : en }

/// Bevorzugte Tonspur, wenn die Oberfläche nicht deutsch ist: die erste Sprache des Macs
enum AudioLanguage {
    static let code = Locale(identifier: Locale.preferredLanguages.first ?? "en").language.languageCode ?? .english
    static let name = Locale(identifier: "en").localizedString(forLanguageCode: code.identifier) ?? code.identifier
    /// Kürzel, wie sie in Filmen stehen: „en“, „eng“, dazu die abweichenden älteren wie „fre“ statt „fra“
    static let codes: Set<String> = {
        let a3 = code.identifier(.alpha3) ?? code.identifier
        let old = ["fra": "fre", "deu": "ger", "nld": "dut", "ces": "cze", "ell": "gre", "zho": "chi", "ron": "rum", "slk": "slo", "fas": "per", "isl": "ice"]
        return Set([code.identifier, a3, old[a3] ?? a3, name.lowercased()])
    }()
    static func matches(_ language: String, title: String) -> Bool {
        let l = language.lowercased()
        return codes.contains(l) || codes.contains(String(l.prefix { $0 != "-" })) || title.lowercased().contains(name.lowercased())
    }
}

enum Tools {
    static func find(_ name: String) -> String? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/\(name)").path
        for p in [bundled, "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"].compactMap({ $0 })
        where FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }
    static let ffmpeg = find("ffmpeg")
    static let ffprobe = find("ffprobe")
}

let deNumber: NumberFormatter = {
    let f = NumberFormatter()
    f.locale = Locale(identifier: uiGerman ? "de_DE" : "en_US")
    f.numberStyle = .decimal
    return f
}()

func num(_ v: Double, _ digits: Int) -> String {
    deNumber.minimumFractionDigits = digits
    deNumber.maximumFractionDigits = digits
    return deNumber.string(from: NSNumber(value: v)) ?? "\(v)"
}

/// Dateigröße für Menschen: ab 1 GB in GB, darunter in MB
func gb(_ bytes: Double) -> String {
    if bytes >= 1e9 { return num(bytes / 1e9, 2) + " GB" }
    if bytes >= 1e7 { return num(bytes / 1e6, 0) + " MB" }
    return num(bytes / 1e6, 1) + " MB"
}

/// Spielzeiten und Zeitpunkte im Film, überall gleich: "1:34:05", "0:02:10"
func duration(_ s: Double) -> String {
    let t = Int(max(0, s) + 0.01)
    return String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
}

/// Mit „ca.“ davor, außer bei „unter 1 Min“
func circa(_ s: Double) -> String {
    let t = human(s)
    return t.hasPrefix(tr("unter", "under")) ? t : tr("ca. ", "about ") + t
}

/// Zeitangabe für Menschen: "12 Min", "4 Std 56 Min"
func human(_ s: Double) -> String {
    let m = Int((s / 60).rounded())
    if m < 1 { return tr("unter 1 Min", "under 1 min") }
    if m < 60 { return tr("\(m) Min", "\(m) min") }
    return m % 60 == 0 ? tr("\(m / 60) Std", "\(m / 60) h") : tr("\(m / 60) Std \(m % 60) Min", "\(m / 60) h \(m % 60) min")
}

// MARK: - Voreinstellungen und überwachte Ordner

/// Wie umgewandelt wird. Drei Arten, die Größe festzulegen:
/// "proStunde" = GB pro Stunde Spielzeit (Spielfilme), "festMB" = feste Obergrenze in MB (Web-Header),
/// "qualitaet" = feste Qualität ohne Größenvorgabe (YouTube-Master, ein Durchlauf mit CRF)
struct Preset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var mode = "proStunde"
    var gbPerHour = 1.0
    var targetMB = 10.0
    var crf = 16
    var maxHeight = 1080
    var withAudio = true
    var audioKbps = 160
    /// doppelte Bilder entfernen (50 Bilder/s, von denen jedes zweite gleich ist), nach Inhalt erkannt
    var dedupe = true
    /// Zusatz am Dateinamen, z. B. " - Vorschau"
    var suffix = ""

    init(id: UUID = UUID(), name: String, mode: String = "proStunde", gbPerHour: Double = 1.0, targetMB: Double = 10,
         crf: Int = 16, maxHeight: Int = 1080, withAudio: Bool = true, audioKbps: Int = 160,
         dedupe: Bool = true, suffix: String = "") {
        self.id = id; self.name = name; self.mode = mode; self.gbPerHour = gbPerHour; self.targetMB = targetMB
        self.crf = crf; self.maxHeight = maxHeight; self.withAudio = withAudio; self.audioKbps = audioKbps
        self.dedupe = dedupe; self.suffix = suffix
    }

    /// Fehlende Felder (aus älteren Versionen gespeichert) bekommen den Standardwert
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Preset(name: "")
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? tr("Voreinstellung", "Preset")
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? d.mode
        gbPerHour = try c.decodeIfPresent(Double.self, forKey: .gbPerHour) ?? d.gbPerHour
        targetMB = try c.decodeIfPresent(Double.self, forKey: .targetMB) ?? d.targetMB
        crf = try c.decodeIfPresent(Int.self, forKey: .crf) ?? d.crf
        maxHeight = try c.decodeIfPresent(Int.self, forKey: .maxHeight) ?? d.maxHeight
        withAudio = try c.decodeIfPresent(Bool.self, forKey: .withAudio) ?? d.withAudio
        audioKbps = try c.decodeIfPresent(Int.self, forKey: .audioKbps) ?? d.audioKbps
        dedupe = try c.decodeIfPresent(Bool.self, forKey: .dedupe) ?? d.dedupe
        suffix = try c.decodeIfPresent(String.self, forKey: .suffix) ?? d.suffix
    }

    static let filmID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let youtubeID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    static let webID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    static let instaID = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
    static let whatsID = UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
    static let previewID = UUID(uuidString: "00000000-0000-0000-0000-000000000006")!
    static let builtIn: [Preset] = [
        Preset(id: filmID, name: tr("Spielfilmlänge", "Feature film"), mode: "proStunde", gbPerHour: 1.0, maxHeight: 1080,
               withAudio: true, audioKbps: 160),
        Preset(id: youtubeID, name: tr("YouTube-Master", "YouTube master"), mode: "qualitaet", crf: 16, maxHeight: 0,
               withAudio: true, audioKbps: 320),
        Preset(id: webID, name: tr("Web-Header", "Web header"), mode: "festMB", targetMB: 10, maxHeight: 1080, withAudio: false),
        Preset(id: instaID, name: "Instagram / Reels", mode: "qualitaet", crf: 18, maxHeight: 1080,
               withAudio: true, audioKbps: 256),
        Preset(id: whatsID, name: "WhatsApp", mode: "festMB", targetMB: 16, maxHeight: 720,
               withAudio: true, audioKbps: 128),
        Preset(id: previewID, name: tr("Vorschauqualität", "Preview quality"), mode: "festMB", targetMB: 50, maxHeight: 720,
               withAudio: true, audioKbps: 128, suffix: tr(" - Vorschau", " - Preview")),
    ]

    /// Namen eingebauter Voreinstellungen an die Sprache anpassen, falls der Mac umgestellt wurde; selbst vergebene Namen bleiben
    static func renamed(_ list: [Preset]) -> [Preset] {
        let old = [filmID: ["Spielfilmlänge", "Feature film"], previewID: ["Vorschauqualität", "Preview quality"],
                   youtubeID: ["YouTube-Master", "YouTube master"], webID: ["Web-Header", "Web header"]]
        return list.map { p in
            guard old[p.id]?.contains(p.name) == true, let b = builtIn.first(where: { $0.id == p.id }) else { return p }
            var q = p; q.name = b.name; return q
        }
    }

    var summary: String {
        var p: [String] = []
        switch mode {
        case "festMB": p.append(tr("höchstens \(num(targetMB, 0)) MB", "max. \(num(targetMB, 0)) MB"))
        case "qualitaet": p.append(tr("feste Qualität (CRF \(crf))", "constant quality (CRF \(crf))"))
        default: p.append(tr("\(num(gbPerHour, 1)) GB pro Stunde", "\(num(gbPerHour, 1)) GB per hour"))
        }
        p.append(sizeLabel(maxHeight))
        p.append(withAudio ? tr("Ton \(audioKbps) kbit/s", "audio \(audioKbps) kbit/s") : tr("ohne Ton", "no audio"))
        return p.joined(separator: " · ")
    }
}

/// Ein Ordner, in den z. B. Final Cut exportiert; neue Dateien werden automatisch umgewandelt.
struct WatchFolder: Codable, Identifiable, Hashable {
    var id = UUID()
    var path: String
    var presetId: UUID
    /// leer = Unterordner "Komprimiert" im überwachten Ordner
    var outputPath = ""
    /// Original nach geprüfter Umwandlung in den Papierkorb legen
    var trashSource = false
    var enabled = true
    /// true = sofort kodieren, false = nur in die Liste legen und auf Start warten
    var autoStart = true

    init(path: String, presetId: UUID) { self.path = path; self.presetId = presetId }

    /// Fehlende Felder (ältere Versionen) bekommen den Standardwert
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        path = try c.decode(String.self, forKey: .path)
        presetId = try c.decodeIfPresent(UUID.self, forKey: .presetId) ?? Preset.filmID
        outputPath = try c.decodeIfPresent(String.self, forKey: .outputPath) ?? ""
        trashSource = try c.decodeIfPresent(Bool.self, forKey: .trashSource) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        autoStart = try c.decodeIfPresent(Bool.self, forKey: .autoStart) ?? true
    }

    var url: URL { URL(fileURLWithPath: path) }
    var outputURL: URL { outputPath.isEmpty ? url.appendingPathComponent(tr("Komprimiert", "Compressed")) : URL(fileURLWithPath: outputPath) }
}

/// Übliche Videobreiten (gespeichert wird die passende 16:9-Höhe, 0 = wie Original)
let sizeChoices: [(h: Int, label: String)] = [
    (0, tr("wie Original", "same as original")),
    (360, tr("640 breit (360p)", "640 wide (360p)")),
    (405, tr("720 breit (SD)", "720 wide (SD)")),
    (540, tr("960 breit (540p)", "960 wide (540p)")),
    (720, tr("1280 breit (720p, HD)", "1280 wide (720p, HD)")),
    (1080, tr("1920 breit (1080p, Full HD)", "1920 wide (1080p, Full HD)")),
    (1440, tr("2560 breit (1440p)", "2560 wide (1440p)")),
    (2160, tr("3840 breit (4K)", "3840 wide (4K)")),
]

/// Text für die gewählte Bildgröße
func sizeLabel(_ h: Int) -> String {
    if h == 0 { return tr("Größe wie Original", "Same size as original") }
    if let c = sizeChoices.first(where: { $0.h == h }) { return tr("bis ", "up to ") + c.label }
    return tr("bis \(h * 16 / 9) breit", "up to \(h * 16 / 9) wide")
}

/// Auswahlmenü für die Bildgröße (Breiten), mit "Eigene Breite…"
struct SizePicker: View {
    @Binding var maxHeight: Int
    var askCustom: () -> Int?

    var body: some View {
        Menu {
            ForEach(sizeChoices, id: \.h) { c in
                Button(c.h == 0 ? tr("Größe wie Original", "Same size as original") : tr("bis ", "up to ") + c.label) { maxHeight = c.h }
            }
            Divider()
            Button(tr("Eigene Breite…", "Custom Width…")) { if let h = askCustom() { maxHeight = h } }
        } label: { Text(sizeLabel(maxHeight)) }
        .fixedSize()
        .tip(tr("Maximale Breite, bei Hochformat Höhe. Kein Hochskalieren.", "Maximum width, or height for portrait. No upscaling."))
    }
}

/// Anteil von Durchlauf 1 an der Gesamtzeit (gemessen 2026-12-05: 18 zu 39 Minuten)
let pass1Share = 0.3

func log(_ text: String) {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    let url = dir.appendingPathComponent("Movie Butler.log")
    let line = "[\(Date())] \(text)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Dateiname

func safeName(_ s: String) -> String {
    s.replacingOccurrences(of: ":", with: " -").replacingOccurrences(of: "/", with: "-")
        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
}

extension String {
    func ranges(of pattern: String) -> [Range<String.Index>] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: self, range: NSRange(startIndex..., in: self)).compactMap { Range($0.range, in: self) }
    }
}

// MARK: - Analyse mit ffprobe

/// Öffnen-Fenster für Einstellungen: nur Ordner und Einstellungsdateien wählbar (nach Endung)
final class SettingsPanelFilter: NSObject, NSOpenSavePanelDelegate {
    static let shared = SettingsPanelFilter()
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        url.hasDirectoryPath || FilmSettings.isFile(url)
    }
}

/// Gesicherte Einstellungen eines Films (Datei .moviebutler, JSON)
struct FilmSettings: Codable {
    static let ext = "moviebutler"
    static func isFile(_ url: URL) -> Bool { url.pathExtension.lowercased() == ext }

    /// in der Info.plist angemeldeter Dateityp (ohne Anmeldung bekamen die Dateien einen behelfsmäßigen Typ,
    /// und im Öffnen-Fenster ließen sie sich nicht per Klick markieren)
    static func withExtension(_ n: String) -> String { n.lowercased().hasSuffix(".moviebutler") ? n : n + ".moviebutler" }
    static var type: UTType { UTType("local.moviebutler.settings") ?? UTType(exportedAs: "local.moviebutler.settings", conformingTo: .json) }
    var format = 1
    // zum Wiedererkennen desselben Films
    var sourceName = "", sourceSize: Int64 = 0
    /// Ort des Films, um ihn beim Laden gleich mit zu öffnen (fehlt in Dateien vor 1.39.0)
    var sourcePath: String?
    var name = "", presetId: UUID?, maxHeight = 1080, passes = 2, targetGB = 1.0, userAdjusted = false
    var mids = 0.0, curve = 0.0, saturation = 1.0, warmth = 0.0, look = 0.0
    var exact = false, exactKeep = false
    var trimIn = 0.0, trimOut = 0.0
    var crop: [Int]?
    /// Blenden (optional, damit ältere Dateien lesbar bleiben)
    var fadeIn: Bool?, fadeOut: Bool?
    /// entfernte Bereiche [von, bis] in Sekunden der Originaldatei
    var cuts: [[Double]]?
    /// Weißabgleich: Verstärkung für Rot, Grün, Blau bei 100 % und Stärke 0…1 (fehlt in Dateien vor 1.57.0)
    var white: [Double]?, whiteMix: Double?
    /// Filter (fehlen in Dateien vor 1.58.0)
    var deint: Int?, denoise: Int?, sharpen: Double?

    static func size(_ u: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }
    init(from job: Job) {
        sourcePath = job.source.path
        sourceName = job.source.lastPathComponent; sourceSize = FilmSettings.size(job.source)
        name = job.name; presetId = job.preset.id; maxHeight = job.maxHeight; passes = job.passes
        targetGB = job.targetGB; userAdjusted = job.userAdjusted
        if let i = job.info {
            mids = i.mids; curve = i.curve; saturation = i.saturation; warmth = i.warmth; look = i.look
            if i.white.count == 3 { white = i.white; whiteMix = i.whiteMix }
            if i.deint != 0 { deint = i.deint }
            if i.denoise != 0 { denoise = i.denoise }
            if i.sharpen > 0.001 { sharpen = i.sharpen }
            exact = i.exactSize; exactKeep = i.exactKeepAspect
            trimIn = i.trimIn; trimOut = i.trimOut
            if let c = i.manualCrop { crop = [c.w, c.h, c.x, c.y] }
            fadeIn = i.fadeIn; fadeOut = i.fadeOut
            if !i.cuts.isEmpty { cuts = i.cuts.map { [$0.0, $0.1] } }
        }
    }
    /// Vergleichswert für „ungesicherte Änderungen“; nur, was für diesen Film selbst eingestellt wurde
    func fingerprint(_ preset: Preset) -> String {
        func n(_ d: Double) -> String { String(format: "%.3f", d) }
        var p = [name, "\(presetId as UUID?)", "\(passes)", maxHeight == preset.maxHeight ? "" : "\(maxHeight)", userAdjusted ? n(targetGB) : ""]
        p += [mids, curve, saturation, warmth, look, trimIn, trimOut].map(n)
        p += ["\(exact)", "\(exactKeep)", "\(crop ?? [])", "\(fadeIn ?? false)", "\(fadeOut ?? false)"]
        p += (cuts ?? []).map { $0.map(n).joined(separator: "-") }
        if deint != nil || denoise != nil || sharpen != nil { p.append("\(deint ?? 0)/\(denoise ?? 0)/" + n(sharpen ?? 0)) }
        if let w = white { p.append((w + [whiteMix ?? 1]).map(n).joined(separator: "/")) }
        return p.joined(separator: "|")
    }
    /// derselbe Film? Name und Größe gleich (Ordner darf sich ändern)
    func matches(_ u: URL) -> Bool { u.lastPathComponent == sourceName && FilmSettings.size(u) == sourceSize }
}

struct MediaInfo {
    var duration: Double = 0
    var width = 0, height = 0
    var fps = 24.0
    var fpsNum = 24, fpsDen = 1
    var halveFps = false
    var videoCodec = "", pixFmt = "", fieldOrder = "", transfer = ""
    var videoIndex = 0
    var audioIndex: Int?
    var audioCodec = "", audioChannels = 0, audioLang = ""
    var audioGerman = false
    var audioNote = ""
    var fileSize: Int64 = 0
    /// höchste Bildhöhe der Ausgabe (Breite = Höhe × 16/9), 0 = wie Original
    var maxH = 1080

    var maxW: Int { maxH * 16 / 9 }
    var hdr: Bool { transfer == "smpte2084" || transfer == "arib-std-b67" }
    /// Pixelformat (Seitenverhältnis eines Bildpunkts), Farbmatrix und Wertebereich laut Datei
    var sarNum = 1, sarDen = 1, colorSpace = "", colorRange = ""
    var interlaced: Bool { ["tt", "bb", "tb", "bt"].contains(fieldOrder) }
    /// doppelte Bilder nur entfernen, wenn die Voreinstellung das will (erkannt wird immer)
    var dedupe = true
    /// von Hand gewählter Bildausschnitt (Bearbeiten-Fenster)
    var manualCrop: (w: Int, h: Int, x: Int, y: Int)?
    /// Zeitausschnitt in Sekunden; trimOut 0 = bis zum Ende
    var trimIn = 0.0, trimOut = 0.0
    var trimmed: Bool { trimIn > 0.0005 || (trimOut > 0 && trimOut < duration - 0.0005) }
    var clipEnd: Double { trimOut > 0 ? min(trimOut, duration) : duration }
    /// Länge von Anfang bis Ende des Ausschnitts (mit den entfernten Bereichen)
    var spanDuration: Double { max(0, clipEnd - trimIn) }
    /// Länge des fertigen Films (ohne die entfernten Bereiche)
    var clipDuration: Double { max(0, spanDuration - cutTotal) }
    /// steht während der Analyse in der Filmliste
    var analysisLabel: String { trimmed || !activeCuts.isEmpty ? tr("Analyse des Ausschnitts", "Analyzing clip") : tr("Analyse des Films", "Analyzing video") }
    var encodingLabel: String { trimmed || !activeCuts.isEmpty ? tr("Kodierung des Ausschnitts", "Encoding clip") : tr("Kodierung des Films", "Encoding video") }
    /// -ss/-t vor dem -i: beim Neukodieren bildgenau
    var seekArgs: [String] {
        trimmed ? ["-ss", String(format: "%.4f", trimIn), "-t", String(format: "%.4f", spanDuration)] : []
    }
    /// entfernte Bereiche, [von, bis) in Sekunden der Originaldatei
    var cuts: [(Double, Double)] = []
    /// die Bereiche, die im Ausschnitt liegen, in Sekunden ab Ausschnittbeginn, sortiert
    var activeCuts: [(Double, Double)] {
        cuts.compactMap { c -> (Double, Double)? in
            let a = max(c.0, trimIn), b = min(c.1, clipEnd)
            return b > a + 0.0005 ? (a - trimIn, b - trimIn) : nil
        }.sorted { $0.0 < $1.0 }
    }
    var cutTotal: Double { activeCuts.reduce(0) { $0 + $1.1 - $1.0 } }
    var edited: Bool { trimmed || !activeCuts.isEmpty }
    /// Bild: Bilder in den Bereichen weglassen, Zeitstempel dahinter nachrücken
    /// (Bild k fällt weg, wenn von ≤ k/fps < bis; halbes Bild Spielraum gegen Rundung)
    var cutVideoFilter: [String] {
        let c = activeCuts
        guard !c.isEmpty else { return [] }
        let h = 0.5 / max(1, deint == 1 ? fps * 2 : fps)
        let sel = c.map { String(format: "between(t,%.5f,%.5f)", $0.0 - h, $0.1 - h) }.joined(separator: "+")
        let shift = c.map { String(format: "if(gte(T,%.5f),%.5f,0)", $0.1 - h, $0.1 - $0.0) }.joined(separator: "+")
        return ["select='not(\(sel))'", "setpts='PTS-(\(shift))/TB'"]
    }
    /// Ton: in 64er-Häppchen (1,3 ms) auswählen, lückenlos neu durchzählen,
    /// an jeder Schnittstelle 4 ms leiser und wieder lauter, damit nichts knackt
    var cutAudioFilter: [String] {
        let c = activeCuts
        guard !c.isEmpty else { return [] }
        let sel = c.map { String(format: "between(t,%.5f,%.5f)", $0.0, $0.1 - 0.00001) }.joined(separator: "+")
        var removed = 0.0, joins: [Double] = []
        for x in c { joins.append(x.0 - removed); removed += x.1 - x.0 }
        var vol = "1"
        for j in joins { vol = String(format: "min(\(vol),abs(t-%.5f)/0.004)", j) }
        return ["asetnsamples=n=64:p=0", "aselect='not(\(sel))'", "asetpts=N/SR/TB", "volume='min(1,\(vol))':eval=frame"]
    }
    /// alle Tonfilter (Schnitte, dann Blenden)
    var audioFilter: String { (cutAudioFilter + (hasFade ? [audioFade] : [])).joined(separator: ",") }
    var useCrop: (w: Int, h: Int, x: Int, y: Int)? { manualCrop }
    /// Zeilensprung: 0 automatisch (nach Kennzeichnung), 1 an (jedes Halbbild wird ein Bild, doppelte Bildrate), 2 aus
    var deint = 0
    /// Entrauschen 0 aus … 3 stark; Schärfen 0…3 (1 = Höchstwert bis 1.58.1, so bleiben gesicherte Einstellungen gleich stark),
    /// angezeigt als 0…100
    var denoise = 0, sharpen = 0.0
    static let sharpenMax = 3.0
    static func sharpenShown(_ v: Double) -> Int { Int((v / sharpenMax * 100).rounded()) }
    var useDeint: Bool { deint == 1 || (deint == 0 && interlaced) }
    var filtered: Bool { useDeint || denoise > 0 || sharpen > 0.001 }
    var deintFilter: [String] { useDeint ? ["bwdif=mode=" + (deint == 1 ? "send_field" : "send_frame")] : [] }
    /// hqdn3d kostet kaum Zeit (97 Bilder/s bei Full HD), nlmeans säubert besser, schafft aber nur 5 Bilder/s (gemessen 2026-12-23)
    var denoiseFilter: [String] {
        guard denoise > 0 else { return [] }
        return ["hqdn3d=" + ["2:1.5:3:3", "4:3:6:4.5", "8:6:12:9"][min(denoise, 3) - 1]]
    }
    /// nur die Helligkeit schärfen, sonst entstehen Farbsäume
    var sharpenFilter: [String] { sharpen > 0.001 ? [String(format: "unsharp=5:5:%.3f:5:5:0", sharpen * 1.5)] : [] }
    /// ganze Filterkette ab dem entpackten (bei HDR: umgerechneten) Bild; Export und Standbild-Vorschau nehmen dieselbe
    var mainFilters: [String] {
        deintFilter + preFilters + denoiseFilter + (needsResize ? [scaleFilter] : []) + ["format=yuv420p"] + sharpenFilter + postFilters
    }
    /// große Bilder entpackt der Apple-Chip schneller (4K: 1,2 statt 2,6 s für 5 s Film), Full HD nicht; gemessen 2026-12-26
    var chipDecode: Bool { (videoCodec == "hevc" || videoCodec == "h264") && width * height > 1920 * 1200 }
    static let hdrInput = ["-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld"]
    static let hdrFilters = ["scale_vt=color_matrix=bt709:color_primaries=bt709:color_transfer=bt709", "hwdownload", "format=p010le"]
    var filterText: String {
        var t: [String] = []
        if deint == 1 { t.append(tr("Zeilensprung entfernt", "Deinterlaced")) } else if deint == 2 && interlaced { t.append(tr("Zeilensprung bleibt", "Interlacing kept")) }
        if denoise > 0 { t.append(tr("Entrauschen ", "Denoise ") + [tr("leicht", "light"), tr("mittel", "medium"), tr("stark", "strong")][min(denoise, 3) - 1]) }
        if sharpen > 0.001 { t.append(tr("Schärfen \(MediaInfo.sharpenShown(sharpen))", "Sharpen \(MediaInfo.sharpenShown(sharpen))")) }
        return t.joined(separator: ", ")
    }
    var useHalve: Bool { dedupe && halveFps && !useDeint }
    var effWidth: Int { useCrop?.w ?? width }
    var effHeight: Int { useCrop?.h ?? height }
    var effFps: Double { useHalve ? fps / 2 : deint == 1 ? fps * 2 : fps }
    /// Hochformat (Social Media): die Grenze gilt für die kurze Seite, der Rahmen wird gedreht
    var portrait: Bool { effHeight > effWidth }
    var boxW: Int { portrait ? maxH : maxW }
    var boxH: Int { portrait ? maxW : maxH }
    /// Bildregler aus dem Bearbeiten-Fenster. mids -0,5…0,5 hellt nur die Mitten auf bzw. dunkelt sie ab
    /// (Gamma wie die Belichtung der Mitten in Final Cut: Schwarz und Weiß bleiben).
    /// curve -1…1: Kontrast als S-Kurve, Schwarz und Weiß bleiben; Sättigung als Faktor
    var mids = 0.0, curve = 0.0, saturation = 1.0
    /// Wärme -0,5…0,5: Rot rauf und Blau runter (oder umgekehrt), Schwarz bleibt schwarz
    /// Weißabgleich per Pipette: Verstärkung für R, G, B bei 100 % (leer = keiner) und Stärke 0…1
    var white: [Double] = [], whiteMix = 1.0
    var whiteGains: [Double]? {
        guard white.count == 3, whiteMix > 0.001 else { return nil }
        let g = white.map { 1 + whiteMix * ($0 - 1) }
        return g.contains { abs($0 - 1) > 0.0005 } ? g : nil
    }
    /// Verstärkung, die diese Farbe (Videosignal 0…1) neutral macht und ihre Helligkeit behält
    static func whiteBalance(_ r: Double, _ g: Double, _ b: Double) -> (gains: [Double], hint: String) {
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b, hi = max(r, g, b), lo = min(r, g, b)
        if hi > 0.97 { return ([], tr("Zu hell, bitte eine andere Stelle wählen.", "Too bright, please choose another spot.")) }
        if y < 0.12 || lo < 0.04 { return ([], tr("Zu dunkel, bitte eine andere Stelle wählen.", "Too dark, please choose another spot.")) }
        if hi / lo > 2 { return ([], tr("Zu farbig, bitte eine neutrale Stelle wählen.", "Too colorful, please choose a neutral spot.")) }
        return ([y / r, y / g, y / b], "")
    }
    var warmth = 0.0
    var warmGain: Double { warmth * 0.3 }
    /// Kino-Look 0…1: Teal in den Schatten, Orange in den Lichtern, Hauttöne geschont (Farbtabelle für FFmpeg)
    var look = 0.0
    /// FFmpeg-eq-Gamma: > 1 hellt die Mitten auf; +50 ergibt 2, -50 ergibt 0,5
    var gamma: Double { pow(2, mids * 2) }
    /// Bild- und Tonblende am Anfang bzw. Ende des Ausschnitts, Länge aus den Programmeinstellungen
    var fadeIn = false, fadeOut = false
    var fadeSeconds = 1.0
    var hasFade: Bool { fadeIn || fadeOut }
    /// Dauer der Blende, bei sehr kurzen Ausschnitten höchstens ein Drittel
    var fadeLen: Double { min(fadeSeconds, clipDuration / 3) }
    /// Ausblenden beginnt so, dass das letzte Bild schwarz ist (Ende = gesetzter Endpunkt)
    var fadeOutStart: Double { max(0, clipDuration - fadeLen - 1 / max(1, min(effFps, 60))) }
    var fadeFilters: [String] {
        var f: [String] = []
        if fadeIn { f.append(String(format: "fade=t=in:st=0:d=%.3f", fadeLen)) }
        if fadeOut { f.append(String(format: "fade=t=out:st=%.3f:d=%.3f", fadeOutStart, fadeLen)) }
        return f
    }
    var audioFade: String {
        var f: [String] = []
        if fadeIn { f.append(String(format: "afade=t=in:st=0:d=%.3f", fadeLen)) }
        if fadeOut { f.append(String(format: "afade=t=out:st=%.3f:d=%.3f", max(0, clipDuration - fadeLen), fadeLen)) }
        return f.joined(separator: ",")
    }
    /// Bildregler und Blenden hinter Skalierung und format=yuv420p
    var postFilters: [String] { (colorAdjusted ? [colorFilter] : []) + fadeFilters }
    var colorAdjusted: Bool {
        abs(mids) > 0.001 || abs(curve) > 0.001 || abs(saturation - 1) > 0.001 || abs(warmth) > 0.001
            || look > 0.001 || whiteGains != nil
    }
    /// Kontrast/Sättigung über eq, danach die Mitten als Kurve zwischen Videoschwarz 16 und Videoweiß 235
    /// (eq=gamma rechnet mit 0…255 und hebt dabei das Schwarz an, gemessen 2026-12-17)
    /// Stärke der S-Kurve: +100 entspricht 80 % Smoothstep
    var curveMix: Double { curve * 0.8 }
    var colorFilter: String {
        var f: [String] = []
        // Weißabgleich zuerst, alles andere baut auf dem neutralen Bild auf
        if let g = whiteGains {
            f.append(String(format: "colorchannelmixer=rr=%.5f:gg=%.5f:bb=%.5f,format=yuv420p", g[0], g[1], g[2]))
        }
        if abs(saturation - 1) > 0.001 {
            f.append(String(format: "eq=saturation=%.3f", saturation))
        }
        if abs(mids) > 0.001 || abs(curve) > 0.001 {
            // Helligkeit 0…1 zwischen 16 und 235; S-Kurve (Smoothstep, Anteil curveMix), dann Mitten-Gamma
            f.append(String(format: "lutyuv=y='st(0,clip((val-16)/219,0,1));"
                            + "st(0,clip(ld(0)+%.4f*(ld(0)*ld(0)*(3-2*ld(0))-ld(0)),0,1));16+219*pow(ld(0),%.5f)'",
                            curveMix, 1 / gamma))
        }
        if abs(warmth) > 0.001 {
            // braucht RGB; danach zurück nach yuv420p für den Encoder
            f.append(String(format: "colorchannelmixer=rr=%.4f:bb=%.4f,format=yuv420p", 1 + warmGain, 1 - warmGain))
        }
        if look > 0.001, let cube = lookCubeFile(look) {
            f.append("lut3d=file='\(cube.path)':interp=tetrahedral,format=yuv420p")
        }
        return f.joined(separator: ",")
    }
    var colorText: String {
        var t: [String] = []
        if whiteGains != nil { t.append(tr("Weißabgleich \(Int((whiteMix * 100).rounded())) %", "White balance \(Int((whiteMix * 100).rounded()))%")) }
        if abs(mids) > 0.001 { t.append(String(format: tr("Mitten %+d", "Midtones %+d"), Int((mids * 100).rounded()))) }
        if abs(curve) > 0.001 { t.append(String(format: tr("Kontrast %+d", "Contrast %+d"), Int((curve * 100).rounded()))) }
        if abs(saturation - 1) > 0.001 { t.append(tr("Sättigung \(Int((saturation * 100).rounded())) %", "Saturation \(Int((saturation * 100).rounded()))%")) }
        if abs(warmth) > 0.001 { t.append(String(format: tr("Wärme %+d", "Warmth %+d"), Int((warmth * 100).rounded()))) }
        if look > 0.001 { t.append("Teal & Orange \(Int((look * 100).rounded()))") }
        return t.joined(separator: ", ")
    }
    /// Bearbeiten-Fenster: Ausgabe genau auf die Zielgröße (z. B. 1920 × 1080) bringen, notfalls gestreckt
    var exactSize = false
    /// feste Breite (bei Hochformat Höhe), die andere Seite folgt dem Ausschnitt, z. B. CinemaScope 1920 × 800
    var exactKeepAspect = false
    /// Zielgröße für exactSize; bei "wie Original" Full HD
    var exactBox: (Int, Int) {
        let h = maxH > 0 ? maxH : 1080
        let w = (h * 16 / 9 + 1) / 2 * 2
        if exactKeepAspect && effWidth > 0 && effHeight > 0 {
            // in den Rahmen einpassen: CinemaScope füllt die Breite, 4:3 die Höhe (z. B. 1440 × 1080)
            let (bw, bh) = portrait ? (h, w) : (w, h)
            let sc = min(Double(bw) / Double(effWidth), Double(bh) / Double(effHeight))
            return (Int((Double(effWidth) * sc / 2).rounded()) * 2, Int((Double(effHeight) * sc / 2).rounded()) * 2)
        }
        if square { return (h, h) }
        return portrait ? (h, w) : (w, h)
    }
    /// (fast) quadratisch: gestreckt wird dann auf 1:1 statt auf 16:9
    var square: Bool { effHeight > 0 && abs(Double(effWidth) / Double(effHeight) - 1) <= 0.05 }
    /// wie stark das Bild bei exactSize verzerrt wird (Prozent, 0 = gar nicht)
    var stretchPercent: Double {
        let (w, h) = exactBox
        let a = Double(effWidth) / Double(effHeight), b = Double(w) / Double(h)
        return abs(a / b - 1) * 100
    }
    var needsResize: Bool {
        if exactSize { let (w, h) = exactBox; return effWidth != w || effHeight != h }
        return maxH > 0 && (effWidth > boxW || effHeight > boxH)
    }
    /// Skalierfilter; bei exactSize quadratische Bildpunkte erzwingen (sonst gleicht ffmpeg die Streckung wieder aus)
    var scaleFilter: String {
        let (w, h) = outSize
        return "scale=\(w):\(h):flags=lanczos" + (exactSize ? ",setsar=1" : "")
    }
    var outSize: (Int, Int) {
        if exactSize { return exactBox }
        guard needsResize else { return (effWidth - effWidth % 2, effHeight - effHeight % 2) }
        let s = min(Double(boxW) / Double(effWidth), Double(boxH) / Double(effHeight))
        return (Int((Double(effWidth) * s / 2).rounded()) * 2, Int((Double(effHeight) * s / 2).rounded()) * 2)
    }
    /// Wiederholungen nach Inhalt entfernen und die echten Bilder gleichmäßig auf die halbe Bildrate verteilen.
    /// Bildschirm-/Browser-Aufnahmen zeigen ein Bild mal nur einmal und das nächste dafür dreimal. Nur auf das Raster zu runden
    /// verlor in bewegten Szenen jedes sechste Bild (gemessen 2026-12-23). Jetzt bekommt jedes echte Bild den nächsten Platz;
    /// erst ab 0,85 Bildern Abstand zur wahren Zeit wird nachgestellt, darum bleibt der Ton synchron. max=2: höchstens zwei am Stück weg
    var halveFilter: String {
        let rate = "\(fpsNum)/\(fpsDen * 2)"
        // ld(1) = wahre Zeit in Bildern, ld(0) = Platz des vorigen Bildes
        let slot = "st(1,T*\(rate));st(0,if(eq(N,0),round(ld(1)),if(gt(ld(1)-ld(0)-1,0.85),round(ld(1)),if(gt(ld(0)+1-ld(1),0.85),ld(0),ld(0)+1))))"
        return "mpdecimate=hi=64*6:lo=64*2:frac=0.1:max=2,setpts='\(slot);ld(0)/(\(rate)*TB)',fps=\(rate):round=near"
    }
    /// Doppelte Bilder weglassen und auf den gewählten Ausschnitt zuschneiden
    var preFilters: [String] {
        var f: [String] = []
        f += cutVideoFilter
        if useHalve { f.append(halveFilter) }
        if let c = useCrop { f.append("crop=\(c.w):\(c.h):\(c.x):\(c.y)") }
        return f
    }
}

enum ProbeError: LocalizedError {
    case noTool, unreadable, noVideo
    var errorDescription: String? {
        switch self {
        case .noTool: return tr("FFmpeg nicht gefunden", "FFmpeg not found")
        case .unreadable: return tr("Datei lässt sich nicht lesen", "File can’t be read")
        case .noVideo: return tr("Keine Videospur gefunden", "No video track found")
        }
    }
}

func probe(_ url: URL) throws -> MediaInfo {
    guard let ffprobe = Tools.ffprobe else { throw ProbeError.noTool }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ffprobe)
    p.arguments = ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", url.path]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let streams = json["streams"] as? [[String: Any]] else { throw ProbeError.unreadable }
    let format = json["format"] as? [String: Any] ?? [:]

    func str(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
    func tags(_ d: [String: Any]) -> [String: String] {
        (d["tags"] as? [String: Any] ?? [:]).reduce(into: [:]) { $0[$1.key.lowercased()] = "\($1.value)" }
    }
    func flag(_ d: [String: Any], _ k: String) -> Bool { ((d["disposition"] as? [String: Any])?[k] as? Int) == 1 }

    var info = MediaInfo()
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    info.fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

    guard let v = streams.first(where: { str($0, "codec_type") == "video" && !flag($0, "attached_pic") })
    else { throw ProbeError.noVideo }
    info.videoIndex = v["index"] as? Int ?? 0
    info.width = v["width"] as? Int ?? 0
    info.height = v["height"] as? Int ?? 0
    let sideRot = (v["side_data_list"] as? [[String: Any]] ?? []).compactMap { $0["rotation"] as? Int }.first
    let rot = sideRot ?? Int(tags(v)["rotate"] ?? "") ?? 0
    let sar = str(v, "sample_aspect_ratio").split(separator: ":").compactMap { Int($0) }
    if sar.count == 2, sar[0] > 0, sar[1] > 0 { info.sarNum = sar[0]; info.sarDen = sar[1] }
    if abs(rot) % 180 == 90 { swap(&info.width, &info.height); swap(&info.sarNum, &info.sarDen) }
    info.colorSpace = str(v, "color_space")
    info.colorRange = str(v, "color_range")
    info.videoCodec = str(v, "codec_name")
    info.pixFmt = str(v, "pix_fmt")
    info.fieldOrder = str(v, "field_order")
    // Gesamtfilm der Ausschnittliste: Halbbilder sind progressiv gespeichert (sonst zeigt macOS kein Bild), Art steht im Kommentar
    if let c = tags(format)["comment"], let r = c.range(of: "fk_field_order=") {
        let fo = String(c[r.upperBound...].prefix(2))
        if ["tt", "bb", "tb", "bt"].contains(fo) { info.fieldOrder = fo }
    }
    info.transfer = str(v, "color_transfer")
    let rate = str(v, "avg_frame_rate").split(separator: "/").compactMap { Double($0) }
    if rate.count == 2, rate[1] > 0, rate[0] > 0 {
        info.fps = rate[0] / rate[1]
        info.fpsNum = Int(rate[0]); info.fpsDen = Int(rate[1])
    }
    info.duration = Double(str(format, "duration")) ?? Double(str(v, "duration")) ?? 0
    if info.duration <= 0, let d = tags(v)["duration"] {
        let parts = d.split(separator: ":").compactMap { Double($0) }
        if parts.count == 3 { info.duration = parts[0] * 3600 + parts[1] * 60 + parts[2] }
    }

    // Tonspur: deutsche bevorzugen, Kommentarspuren meiden
    let audios = streams.filter { str($0, "codec_type") == "audio" }
    func isPreferred(_ a: [String: Any]) -> Bool {
        let t = tags(a)
        if !uiGerman { return AudioLanguage.matches(t["language"] ?? "", title: t["title"] ?? "") }
        let lang = (t["language"] ?? "").lowercased()
        let title = (t["title"] ?? "").lowercased()
        return ["ger", "deu", "de", "german", "deutsch"].contains(lang) || title.contains("deutsch") || title.contains("german")
    }
    func isComment(_ a: [String: Any]) -> Bool {
        let title = (tags(a)["title"] ?? "").lowercased()
        return flag(a, "comment") || title.contains("kommentar") || title.contains("commentary")
    }
    let normal = audios.filter { !isComment($0) }
    var chosen: [String: Any]?
    if let g = normal.first(where: isPreferred) ?? audios.first(where: isPreferred) {
        chosen = g; info.audioGerman = true; info.audioNote = uiGerman ? "Deutsch" : AudioLanguage.name
    } else if audios.count == 1 {
        chosen = audios[0]
        let lang = tags(audios[0])["language"] ?? ""
        info.audioGerman = lang.isEmpty || lang == "und"
        info.audioNote = info.audioGerman ? tr("Sprache unbekannt", "unknown language") : tr("einzige Tonspur (\(lang))", "only audio track (\(lang))")
    } else if !audios.isEmpty {
        chosen = normal.first(where: { flag($0, "default") }) ?? normal.first ?? audios[0]
        let used = tags(chosen!)["language"]
        info.audioNote = tr("keine deutsche Spur, verwendet: \(used ?? "erste Spur")", "no \(AudioLanguage.name) track, using: \(used ?? "first track")")
    }
    if let a = chosen {
        info.audioIndex = a["index"] as? Int
        info.audioCodec = str(a, "codec_name")
        info.audioChannels = a["channels"] as? Int ?? 2
        info.audioLang = tags(a)["language"] ?? ""
    } else {
        info.audioNote = tr("kein Ton", "no audio")
        info.audioGerman = true
    }
    return info
}

/// Schaut sich 5 Stellen im Film an: Ist jedes zweite Bild doppelt?
/// Spielzeit einer Datei in Sekunden (zum Prüfen des Ergebnisses), nil wenn unlesbar
func probeDuration(_ url: URL) -> Double? {
    guard let tool = Tools.ffprobe else { return nil }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = ["-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", url.path]
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return Double(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

func scanPicture(_ url: URL, _ info: inout MediaInfo) {
    guard let ffmpeg = Tools.ffmpeg, info.duration > 0, info.fps > 0 else { return }
    // kurze Aufnahmen: drei Stellen statt nur des Anfangs (der ist oft ein Standbild oder Vorspann)
    let segLen = info.duration > 40 ? 8.0 : min(8.0, info.duration)
    let positions: [Double] = info.duration > 120 ? [0.15, 0.3, 0.45, 0.6, 0.75].map { $0 * info.duration }
        : info.duration > 40 ? [0.2, 0.45, 0.7].map { $0 * info.duration } : [0]
    var ratios: [Double] = []
    for pos in positions {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-nostdin", "-hwaccel", "videotoolbox",
                       "-ss", String(format: "%.2f", pos), "-t", String(format: "%.2f", segLen), "-i", url.path,
                       "-map", "0:\(info.videoIndex)", "-an", "-sn",
                       "-vf", "mpdecimate=hi=64*6:lo=64*2:frac=0.1:max=2", "-f", "null", "-"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        let out = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        if let r = out.ranges(of: #"frame=\s*\d+"#).last, let n = Double(out[r].filter(\.isNumber)) {
            ratios.append(n / (segLen * info.fps))
        }
    }
    // Doppelte Bilder: bei der Mehrheit der Stellen bleibt höchstens gut die Hälfte übrig. max=2 wie beim Entfernen, denn
    // Bildschirmaufnahmen zeigen ein Bild mal einmal, das nächste dreimal (mit max=1 blieben 55 bis 68 % statt 50 %, gemessen 2026-12-23).
    // 30 Bilder/s in einer 50er Aufnahme ergeben 60 % und dürfen nicht halbiert werden
    let doubled = ratios.filter { (0.3...0.56).contains($0) }.count
    info.halveFps = info.fps >= 47 && !info.interlaced && doubled * 2 > ratios.count
}

/// Schwarze Ränder für den Knopf „Ränder erkennen“: sieht sich bis zu 16 Stellen innerhalb der Bereiche an (Sekunden).
/// Die Ränder dürfen verschieden breit sein (Bildschirmaufnahmen). Eine Kante gilt, wenn sie an mindestens zwei Stellen
/// so weit außen liegt: eine einzelne Einblendung stört nicht, ein echter Formatwechsel im Film bleibt aber erhalten.
/// nil = nichts gefunden
func findBars(_ url: URL, _ info: MediaInfo, ranges: [(Double, Double)]) -> (w: Int, h: Int, x: Int, y: Int)? {
    guard let ffmpeg = Tools.ffmpeg else { return nil }
    let total = ranges.reduce(0) { $0 + max(0, $1.1 - $1.0) }
    guard total > 0 else { return nil }
    let n = total >= 60 ? 16 : total >= 8 ? 4 : 1
    let len = min(3, total / Double(n))
    var found: [(l: Int, t: Int, r: Int, b: Int)] = []
    for k in 0..<n {
        // Stelle im verbliebenen Film in eine Stelle der Datei umrechnen
        var rest = total * (Double(k) + 0.5) / Double(n) - len / 2, pos = ranges[0].0
        for g in ranges {
            let d = max(0, g.1 - g.0)
            if rest <= d { pos = g.0 + max(0, rest); break }
            rest -= d
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-nostdin", "-ss", String(format: "%.2f", pos), "-t", String(format: "%.2f", len), "-i", url.path,
                       "-map", "0:\(info.videoIndex)", "-an", "-sn", "-vf", "fps=2,cropdetect=limit=0.094:round=2:skip=0:reset=0", "-f", "null", "-"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard let r = out.ranges(of: #"crop=\d+:\d+:\d+:\d+"#).last else { continue }
        let c = out[r].dropFirst(5).split(separator: ":").compactMap { Int($0) }
        if c.count == 4 { found.append((c[2], c[3], info.width - c[0] - c[2], info.height - c[1] - c[3])) }
    }
    guard !found.isEmpty else { return nil }
    let need = min(2, found.count)
    func edge(_ v: [Int]) -> Int {
        let o = v.sorted()[need - 1]                       // so weit außen liegt die Kante mindestens zweimal
        if o < 4 { return 0 }
        let e = v.filter { abs($0 - o) <= 4 }.max() ?? o   // kleine Schwankung: knapp innen, damit keine dunkle Linie bleibt
        return (e + 1) / 2 * 2
    }
    let l = edge(found.map(\.l)), t = edge(found.map(\.t)), rr = edge(found.map(\.r)), b = edge(found.map(\.b))
    let w = (info.width - l - rr) / 2 * 2, h = (info.height - t - b) / 2 * 2
    guard l + t + rr + b > 0, w >= info.width / 4, h >= info.height / 4 else { return nil }
    return (w, h, l, t)
}

/// Schwarze Ränder an einer Stelle (Bildnummer), für Filme mit wechselndem Format.
/// Ein dunkles Bild sieht an den Kanten selbst wie Rand aus. Darum erst mit strenger Schwelle suchen (echte Ränder sind
/// ganz schwarz) und dann den kleinsten Bildbereich nehmen, der auch in den Sekunden davor und danach mehrfach vorkommt.
/// dark = Bild ganz schwarz, nichts zu erkennen; box = nil: keine Ränder
func findBarsAt(_ url: URL, _ info: MediaInfo, frame: Int, fps: Double) -> (dark: Bool, box: (w: Int, h: Int, x: Int, y: Int)?) {
    typealias Edges = [Int]   // links, oben, rechts, unten
    func scan(_ pos: Double, _ len: Double?, _ limit: Int) -> [Edges] {
        guard let ffmpeg = Tools.ffmpeg else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        let detect = String(format: "cropdetect=limit=%.4f:round=2:skip=0:reset=1", Double(limit) / 255)
        var args: [String] = ["-hide_banner", "-nostdin", "-ss", String(format: "%.4f", max(0, pos))]
        if let len { args += ["-t", String(format: "%.2f", len)] }
        args += ["-i", url.path, "-map", "0:\(info.videoIndex)", "-an", "-sn", "-vf"]
        args += len == nil ? [detect, "-frames:v", "1"] : ["fps=2," + detect]
        args += ["-f", "null", "-"]
        p.arguments = args
        let err = Pipe()
        p.standardError = err; p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let out = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return out.ranges(of: #"crop=-?\d+:-?\d+:-?\d+:-?\d+"#).compactMap {
            let c = out[$0].dropFirst(5).split(separator: ":").compactMap { Int($0) }
            guard c.count == 4, c[0] > 0, c[1] > 0 else { return nil }
            return [c[2], c[3], info.width - c[0] - c[2], info.height - c[1] - c[3]]
        }
    }
    let t = Double(frame) / fps, from = max(0, t - 4)
    var here: [Edges] = [], strict: [Edges] = [], loose: [Edges] = [], looseHere: [Edges] = []
    DispatchQueue.concurrentPerform(iterations: 4) { k in
        let e = k == 0 ? scan(t - 0.5 / fps, nil, 17) : k == 1 ? scan(from, 8, 17) : k == 2 ? scan(from, 8, 24) : scan(t - 0.5 / fps, nil, 24)
        barLock.lock(); defer { barLock.unlock() }
        if k == 0 { here = e } else if k == 1 { strict = e } else if k == 2 { loose = e } else { looseHere = e }
    }
    guard var now = here.first else { return (true, nil) }
    // Ränder mit leichtem Rauschen sind nicht ganz schwarz: dann mit der üblichen Schwelle suchen
    var near = strict
    if now.allSatisfy({ $0 < 4 }) {
        guard let l = looseHere.first else { return (true, nil) }
        now = l; near = loose
    }
    func close(_ a: Edges, _ b: Edges) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 4 } }
    let fits = near.filter { c in
        let around = zip(c, now).allSatisfy { $0 <= $1 + 4 }
        return around && near.filter { close($0, c) }.count >= 3
    }
    func area(_ e: Edges) -> Int { (info.width - e[0] - e[2]) * (info.height - e[1] - e[3]) }
    let best = fits.min { area($0) < area($1) } ?? now
    // knapp innen bleiben, damit keine dunkle Linie stehen bleibt
    let e = (0..<4).map { i -> Int in
        if best[i] < 4 { return 0 }
        let v = (near + loose + looseHere).map { $0[i] }.filter { abs($0 - best[i]) <= 4 }.max() ?? best[i]
        return (v + 1) / 2 * 2
    }
    let w = (info.width - e[0] - e[2]) / 2 * 2, h = (info.height - e[1] - e[3]) / 2 * 2
    guard w >= info.width / 4, h >= info.height / 4 else { return (true, nil) }
    return (false, e.allSatisfy { $0 == 0 } ? nil : (w, h, e[0], e[1]))
}
private let barLock = NSLock()

// MARK: - Auftrag in der Warteschlange

enum JobState: Equatable {
    case analyzing, waiting, running, done, failed(String)
}

/// Merkt sich eine Datei mit ihrer Dateinummer: liegt dort später eine andere, wird sie nicht angerührt
struct OldOutput {
    let url: URL, fileNo: Int
    init?(_ u: URL?) {
        guard let u, let n = OldOutput.number(u) else { return nil }
        url = u; fileNo = n
    }
    static func number(_ u: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.systemFileNumber] as? NSNumber)?.intValue
    }
    var unchanged: Bool { OldOutput.number(url) == fileNo }
}

final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let source: URL
    @Published var info: MediaInfo?
    /// nur zum Sammeln geöffnet (nicht in der Filmliste)
    var forCollecting = false
    /// aus der Ausschnittliste per „Ausschnitt ansehen“ geöffnet: „Übernehmen“ ändert diesen Ausschnitt
    var collectPartID: UUID?
    /// Film aus der Ausschnittliste: wird ohne Zwischendatei direkt aus diesen Ausschnitten kodiert
    var joinParts: [CollectPart]?
    /// Bearbeiten und Sichern gibt es nur für Filme mit eigener Datei
    var hasFile: Bool { joinParts == nil }
    var sourceText: String { joinParts.map { $0.map(\.name).joined(separator: ", ") } ?? source.path }
    /// Hinweis in der Karte, z. B. „Einstellungen „XYZ“ geladen“
    var loadedNote = ""
    /// zuletzt gesicherte/geladene Einstellungsdatei (für „Sichern“ ohne Nachfrage)
    var settingsURL: URL?
    /// Filmname, unter dem diese Datei gesichert oder geladen wurde
    var settingsName: String?
    /// seit dem Sichern umbenannt: die alte Datei passt nicht mehr zum Namen
    var renamedSinceSave: Bool { settingsURL != nil && settingsName != nil && settingsName != name }
    /// Vorschlag im Sichern-Fenster: immer der aktuelle Filmname, außer die Datei wurde bewusst anders genannt
    var settingsFileName: String {
        if let u = settingsURL, !renamedSinceSave { return u.deletingPathExtension().lastPathComponent }
        let n = safeName(name)
        return n.isEmpty ? source.deletingPathExtension().lastPathComponent : n
    }
    /// Einstellungen beim Hinzufügen, Laden oder letzten Sichern; weicht der jetzige Stand ab, ist etwas ungesichert
    private var savedPrint: String?
    private var nowPrint: String { FilmSettings(from: self).fingerprint(preset) }
    func markSaved() { if hasFile { savedPrint = nowPrint } }
    var unsaved: Bool { info != nil && savedPrint != nil && savedPrint != nowPrint }
    /// geladen, bevor die Analyse fertig war: danach anwenden
    var pendingSettings: (FilmSettings, Bool)?
    @Published var name: String
    @Published var targetGB = 1.0
    @Published var userAdjusted = false
    @Published var state: JobState = .analyzing
    @Published var progress = 0.0
    @Published var phase = ""
    @Published var eta = ""
    @Published var etaSeconds = 0.0
    @Published var elapsed = 0.0
    @Published var wasRemux = false
    @Published var output: URL?
    /// gewählte Bildgröße (siehe MediaInfo.maxH), wird ins info übernommen
    @Published var maxHeight = 1080 {
        didSet { info?.maxH = maxHeight }
    }
    @Published var preset: Preset {
        didSet { info?.dedupe = preset.dedupe }
    }
    /// eigener Ausgabeordner (überwachter Ordner), sonst der allgemeine
    var outputDir: URL?
    /// kam aus diesem überwachten Ordner (für Papierkorb)
    var watchId: UUID?
    var trashSource = false
    /// frisch dupliziert und noch nicht bearbeitet: läuft in einer laufenden Warteschlange nicht von selbst los
    @Published var untouched = false
    var copyBase: String?
    @Published var trashed = false
    /// fertige Datei vor der Korrektur: kommt nach der neuen, geprüften Fassung in den Papierkorb
    var oldOutput: OldOutput?
    @Published var replacedOld = false
    /// kleines Vorschaubild für die Liste
    @Published var thumb: NSImage?
    private var thumbStarted = false
    private static let thumbQueue = DispatchQueue(label: "vorschaubilder", qos: .utility)

    /// Vorschaubild einmal pro Film holen, immer nur eins gleichzeitig (Stelle: nach einem Fünftel des Films)
    func loadThumb() {
        guard !thumbStarted, let i = info, let ffmpeg = Tools.ffmpeg else { return }
        thumbStarted = true
        let first = joinParts?.first
        let src = first?.path ?? source.path, t = first.map { $0.start + $0.length / 2 } ?? i.duration / 5
        Job.thumbQueue.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-hide_banner", "-nostdin", "-v", "error", "-ss", String(format: "%.2f", t), "-i", src,
                           "-frames:v", "1", "-vf", "scale=192:-2", "-f", "image2pipe", "-c:v", "png", "-"]
            let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let img = NSImage(data: data) else { return }
            DispatchQueue.main.async { self?.thumb = img }
        }
    }
    /// 1 = ein Durchgang (schneller, Größe ungenauer), 2 = zwei Durchgänge (genaue Zielgröße)
    @Published var passes = 2
    /// per X während der Umwandlung abgebrochen: danach aus der Liste nehmen
    var removeAfterCancel = false
    var started = Date()

    init(source: URL, preset: Preset = Preset.builtIn[0]) {
        self.source = source
        self.preset = preset
        self.maxHeight = preset.maxHeight
        self.name = Job.defaultName(source, preset)
    }

    static func defaultName(_ source: URL, _ preset: Preset) -> String {
        safeName(source.deletingPathExtension().lastPathComponent) + preset.suffix
    }

    var fixedQuality: Bool { preset.mode == "qualitaet" }
    /// feste Qualität läuft immer in einem Durchgang
    var singlePass: Bool { fixedQuality || passes == 1 }

    var targetBytes: Double { targetGB * 1e9 }

    func recommendedGB(perHour: Double) -> Double {
        if preset.mode == "festMB" { return preset.targetMB / 1000 }
        guard let i = info else { return 1 }
        // Größer als Full HD braucht mehr Platz (4K etwa das 2,5-Fache)
        let (w, h) = i.outSize
        let factor = pow(max(1, Double(w * h) / (1920 * 1080)), 0.66)
        let gbv = i.clipDuration / 3600 * perHour * factor
        // auf 50 MB runden; kurze Clips (unter 300 MB) auf ganze MB, ohne Untergrenze
        if gbv >= 0.3 { return (gbv / 0.05).rounded() * 0.05 }
        return max(0.001, (gbv * 1000).rounded() / 1000)
    }

    func applyRecommendation() { targetGB = recommendedGB(perHour: preset.gbPerHour) }

    /// kurzer Clip: Größe in MB einstellen statt in GB
    var shortClip: Bool { preset.mode == "festMB" || recommendedGB(perHour: preset.gbPerHour) < 0.3 }

    /// Größer als das Original wird ein solcher Film nie, also endet der Regler dort
    var sizeCap: Double? { remuxable ? Double(info?.fileSize ?? 0) / 1e9 : nil }

    /// Größe, die Regler und Feld zeigen
    var shownGB: Double { min(targetGB, sizeCap ?? .infinity) }

    /// Eingabe von Regler oder Feld; ab der Originalgröße gilt genau diese
    func setSize(gb value: Double, step: Double) {
        let v = max(step, (value / step).rounded() * step)
        if let c = sizeCap, v > c - step / 2 { targetGB = c } else { targetGB = v }
        userAdjusted = true
    }

    var sliderRange: ClosedRange<Double> {
        let r = presetRange
        guard let c = sizeCap, c > 0, c < r.upperBound else { return r }
        return min(r.lowerBound, c / 2)...c
    }

    private var presetRange: ClosedRange<Double> {
        if shortClip {
            let base = preset.mode == "festMB" ? preset.targetMB : recommendedGB(perHour: preset.gbPerHour) * 1000
            let top = max(0.05, (max(base, targetGB * 1000) * 4 / 10).rounded(.up) * 10 / 1000)
            return 0.001...top
        }
        let top = max(4.0, ((recommendedGB(perHour: 1) * 2.5) / 0.5).rounded(.up) * 0.5)
        return 0.3...top
    }

    /// Schon H.264, höchstens Full HD und klein genug: nur in MP4 umverpacken
    var remuxOnly: Bool { remuxable && Double(info?.fileSize ?? 0) <= targetBytes + 1 }

    /// Könnte ohne Neukodierung bleiben, wenn die Zielgröße es zulässt
    var remuxable: Bool {
        guard let i = info, preset.mode == "proStunde", hasFile else { return false }
        // nicht, wenn doppelte Bilder entfernt oder das Bild zugeschnitten wird: dafür muss neu kodiert werden
        return i.videoCodec == "h264" && !i.edited && i.manualCrop == nil && !i.useHalve && !i.exactSize && !i.hasFade
            && !i.colorAdjusted && !i.needsResize && !i.hdr && !i.filtered
            && i.pixFmt == "yuv420p"
    }

    var audioKbpsUsed: Double { info?.audioIndex == nil || !preset.withAudio ? 0 : Double(preset.audioKbps) }

    var videoKbps: Double {
        guard let i = info, i.clipDuration > 0 else { return 0 }
        // etwa 0,5 % für den MP4-Container; bei fester Obergrenze 3 % Reserve, damit sie sicher eingehalten wird
        let total = targetBytes * 8 * (preset.mode == "festMB" ? (passes == 1 ? 0.93 : 0.97) : 0.995) / i.clipDuration / 1000
        return max(preset.mode == "festMB" ? 50 : 250, total - audioKbpsUsed)
    }

    /// Bildpunkte pro Sekunde Film im Ergebnis (in Millionen), Grundlage der Zeitschätzung
    var workUnits: Double {
        guard let i = info else { return 0 }
        let (w, h) = i.outSize
        return i.clipDuration * Double(w * h) / 1e6 * min(i.effFps, 60)
    }

    /// geschätzte Dauer in Sekunden; rate = Sekunden pro Arbeitseinheit (wird gemessen)
    func estimatedSeconds(rate: Double) -> Double {
        guard let i = info else { return 0 }
        if remuxOnly { return i.clipDuration * 0.002 }
        return singlePass ? workUnits * rate * (1 - pass1Share) : workUnits * rate
    }

    var quality: (String, Color) {
        guard let i = info else { return ("", .secondary) }
        if fixedQuality { return (preset.crf <= 18 ? tr("sehr hoch", "very high") : preset.crf <= 22 ? tr("hoch", "high") : tr("mittel", "medium"), .green) }
        let (w, h) = i.outSize
        let bpp = videoKbps * 1000 / (Double(w * h) * min(i.effFps, 60))
        if bpp >= 0.07 { return (tr("sehr gut", "very good"), .green) }
        if bpp >= 0.045 { return (tr("gut", "good"), .green) }
        if bpp >= 0.03 { return (tr("ordentlich", "fair"), .orange) }
        return (tr("knapp", "low"), .red)
    }
}

// MARK: - Restzeit

/// Rechnet die Restzeit laufend aus dem gemessenen Tempo. Analyse und Kodierung sind verschieden schnell und werden getrennt
/// geführt. Es wird nur mitgemessen, nichts vorab probiert: Das darf den Start nicht verzögern.
/// Solange die Analyse läuft, gilt für die Kodierung: gemessenes Tempo der Analyse (Entpacken und Filter kosten in beiden
/// gleich viel) plus der Mehraufwand der gründlichen Kodierung, gelernt aus früheren Filmen.
/// Bis 1.59.0 galt fest „Analyse = 30 %“, das lag mit Filtern weit daneben.
struct RestTime {
    let length: Double                     // Spielzeit des Ergebnisses in Sekunden
    /// erwarteter Mehraufwand der Kodierung gegenüber der Analyse, Rechenzeit pro Sekunde Film
    let extra: Double
    private(set) var analysis: Double?     // Rechenzeit der Analyse pro Sekunde Film
    /// erst danach wird etwas angezeigt
    static let settle = 30.0

    private(set) var stage = 0             // 1 Analyse, 2 Kodierung
    private(set) var active = 0.0          // gerechnete Zeit ohne Pausen, gesamt
    private(set) var stageTime = 0.0
    private var position = 0.0, last: Double?
    private var marks: [(time: Double, position: Double)] = []
    private var shown: Double?

    init(length: Double, extra: Double) { self.length = length; self.extra = extra }

    mutating func update(stage new: Int, position p: Double, now: Double) {
        // Lücken (Pause, Ruhezustand) zählen nicht als Rechenzeit; FFmpeg meldet sich zweimal pro Sekunde
        let dt = last.map { min(5, max(0, now - $0)) } ?? 0
        last = now
        if new != stage { stage = new; stageTime = 0; position = 0; marks = [] }
        active += dt; stageTime += dt; position = min(length, max(position, p))
        if stage == 1, position > 0.5 { analysis = stageTime / position }
        if marks.last.map({ stageTime - $0.time >= 5 }) ?? true { marks.append((stageTime, position)) }
        if let raw {
            // ruhig herunterzählen und Änderungen über etwa 20 Sekunden einblenden
            if let s = shown { shown = max(0, s - dt) + (raw - max(0, s - dt)) * min(1, dt / 20) } else if active >= Self.settle { shown = raw }
        }
    }

    /// Rechenzeit pro Sekunde Film im laufenden Abschnitt: ganzer Abschnitt und letzte fünf Minuten je zur Hälfte,
    /// damit einzelne Szenen wenig ausmachen, ein Wechsel auf Akku aber bald ankommt
    private var measured: Double? {
        guard position > 0.5, stageTime > 3 else { return nil }
        let all = stageTime / position
        guard let m = marks.last(where: { stageTime - $0.time >= 300 }), position - m.position > 0.5 else { return all }
        return (all + (stageTime - m.time) / (position - m.position)) / 2
    }
    private var raw: Double? {
        let left = length - position
        if stage == 1 { return measured.map { $0 * left + ($0 + extra) * length } }
        // am Anfang zählt die Erwartung aus der Analyse, mit wachsendem Fortschritt die Messung
        let trust = 0.05 * length
        guard let a = analysis else { return measured.map { $0 * left } }
        let expected = a + extra
        guard let m = measured else { return expected * left }
        return (m * position + expected * trust) / (position + trust) * left
    }
    var remaining: Double? { shown }
}

// MARK: - FFmpeg-Lauf

final class Encoder {
    let job: Job
    let outputDir: URL
    var process: Process?
    var cancelled = false
    var remuxed = false
    var wasPaused = false
    private var rest: RestTime?
    /// Mehraufwand der Kodierung gegenüber der Analyse in Sekunden pro Million Bildpunkte; lernt bei jedem Film dazu
    static var extraRate: Double {
        get { let f = UserDefaults.standard.double(forKey: "extraRate"); return f > 0 ? f : 0.0032 }
        set { UserDefaults.standard.set(min(0.05, max(0.0002, newValue)), forKey: "extraRate") }
    }
    /// Original nach geprüfter Umwandlung in den Papierkorb (Quelle, erwartete Spielzeit)
    var trashAfter: (URL, Double)?
    var trashedSource = false
    /// alte Fassung (nach einer Korrektur) in den Papierkorb gelegt
    var replacedOld = false
    private var replace: (old: OldOutput, base: String, length: Double)?

    init(job: Job, outputDir: URL) { self.job = job; self.outputDir = outputDir }

    func uniqueURL(_ base: String) -> URL {
        var url = outputDir.appendingPathComponent(base + ".mp4")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = outputDir.appendingPathComponent(tr("\(base) - Kopie \(n).mp4", "\(base) - Copy \(n).mp4")); n += 1
        }
        return url
    }

    /// Startet ffmpeg, meldet den Fortschritt im Bereich from...to und wartet auf das Ende.
    func runFFmpeg(_ args: [String], duration: Double, from: Double, to: Double, phase: String, stage: Int) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Tools.ffmpeg!)
        p.arguments = ["-hide_banner", "-nostdin", "-y", "-progress", "pipe:1", "-nostats"] + args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        var errTail = ""
        let lock = NSLock()
        err.fileHandleForReading.readabilityHandler = { h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            lock.lock(); errTail = String((errTail + s).suffix(6000)); lock.unlock()
        }
        var buffer = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            buffer += String(decoding: h.availableData, as: UTF8.self)
            while let nl = buffer.firstIndex(of: "\n") {
                let line = String(buffer[..<nl]); buffer = String(buffer[buffer.index(after: nl)...])
                if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)), duration > 0 {
                    let f = min(1, max(0, us / 1e6 / duration))
                    self?.report(from + (to - from) * f, phase, stage: stage, position: f * duration)
                }
            }
        }
        DispatchQueue.main.sync { process = p }
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        p.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        lock.lock(); let tail = errTail; lock.unlock()
        return (p.terminationStatus, tail)
    }

    func report(_ value: Double, _ phase: String, stage: Int, position: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async { [self] in
            job.phase = phase
            rest?.update(stage: stage, position: position, now: now)
            if let r = rest?.remaining {
                job.etaSeconds = r
                job.eta = tr("noch ", "") + circa(r) + tr("", " left")
                // Prozent nach Zeit: 50 % heißt, die Hälfte der Wartezeit ist um; nie rückwärts
                if let a = rest?.active, a + r > 0 { job.progress = max(job.progress, min(0.99, a / (a + r))) }
            } else {
                job.etaSeconds = 0
                job.eta = ""
                job.progress = max(job.progress, min(0.99, value))
            }
        }
    }

    func run(completion: @escaping (Result<URL, Error>) -> Void) {
        let job = self.job
        guard let info = job.info else { return }
        let name = job.name.isEmpty ? Job.defaultName(job.source, job.preset) : safeName(job.name)
        let finalURL = uniqueURL(name)
        replace = job.oldOutput.map { ($0, name, info.clipDuration) }
        let temp = outputDir.appendingPathComponent(".\(UUID().uuidString).teil.mp4")
        let remux = job.remuxOnly
        remuxed = remux
        let vKbps = Int(job.videoKbps.rounded())
        let withAudio = job.preset.withAudio, aKbps = job.preset.audioKbps
        let crf: Int? = job.fixedQuality ? job.preset.crf : nil
        let onePass = job.singlePass
        // Nach einem Zeitausschnitt bleibt das Original immer liegen (es enthält mehr als das Ergebnis)
        if job.trashSource && !info.edited { trashAfter = (job.source, info.duration) }
        let units = job.workUnits / max(1, info.clipDuration)   // Millionen Bildpunkte pro Sekunde Film
        let passDir = FileManager.default.temporaryDirectory.appendingPathComponent("moviebutler-\(UUID().uuidString)")

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            try? FileManager.default.createDirectory(at: passDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: passDir) }
            let src = job.source.path
            let joined = job.joinParts
            if let j = joined, let gone = j.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
                return completion(.failure(NSError(domain: "ffmpeg", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("Quelldatei fehlt: \(gone.name)", "Source file missing: \(gone.name)")])))
            }
            let inArgs = joined.map { Collector.joinGraph($0, sound: false).inputs } ?? info.seekArgs + ["-i", src]
            var audioArgs: [String] = []
            if let a = info.audioIndex, withAudio {
                let copyAudio = remux && info.audioCodec == "aac" && info.audioChannels <= 2
                // aus Ausschnitten: der Ton kommt fertig gefiltert aus picture()
                audioArgs = ["-map", joined == nil ? "0:\(a)" : "[a]"] + (copyAudio ? ["-c:a", "copy"]
                    : ["-c:a", "aac_at", "-b:a", "\(aKbps)k", "-ac", "2", "-ar", "48000"]
                        + (info.audioFilter.isEmpty || joined != nil ? [] : ["-af", info.audioFilter]))
                // Gewählte deutsche Spur auch als Deutsch kennzeichnen (sonst zeigen Player "Unbekannt")
                let lang = info.audioGerman && uiGerman ? "ger" : info.audioLang
                if !lang.isEmpty { audioArgs += ["-metadata:s:a:0", "language=\(lang)"] }
            }
            let common = ["-map_metadata", "-1", "-map_chapters", joined == nil ? "0" : "-1", "-metadata", "title=\(name)",
                          "-movflags", "+faststart", "-f", "mp4", temp.path]

            func fail(_ msg: String, _ tail: String) {
                try? FileManager.default.removeItem(at: temp)
                if self.cancelled { return completion(.failure(CancellationError())) }
                log("Fehler bei \(src): \(msg)\n\(tail)")
                let lastLine = tail.split(separator: "\n").last.map(String.init) ?? ""
                completion(.failure(NSError(domain: "ffmpeg", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "\(msg). \(lastLine)"])))
            }

            if remux {
                let args = ["-i", src, "-map", "0:\(info.videoIndex)", "-c:v", "copy", "-tag:v", "avc1"] + audioArgs + common
                let (st, tail) = runFFmpeg(args, duration: info.clipDuration, from: 0, to: 1, phase: tr("Umverpacken", "Remuxing"), stage: 2)
                if st != 0 { return fail(tr("Umverpacken fehlgeschlagen", "Remuxing failed"), tail) }
            } else {
                // Bildfilter
                var input: [String] = []
                var vf: String
                if info.hdr {
                    // HDR auf normale Farben umrechnen (Apple-Chip), dabei auf Full HD bringen
                    input = joined == nil ? MediaInfo.hdrInput : ["-init_hw_device", "videotoolbox=vt", "-filter_hw_device", "vt"]
                    vf = ((joined == nil ? [] : ["format=p010le", "hwupload"]) + MediaInfo.hdrFilters + info.mainFilters).joined(separator: ",")
                } else {
                    // Entpacken über den Apple-Chip (-hwaccel videotoolbox) gemessen 2026-12-21 mit einem Spielfilm (1080p48, 21 Mbit/s,
                    // 5 min): langsamer (161 s gegen 139/149 s), daher nicht verwenden
                    vf = info.mainFilters.joined(separator: ",")
                }
                let sound = !audioArgs.isEmpty
                let x264 = x264Args(info: info, vf: vf, sound: sound, vKbps: vKbps, crf: crf, passDir: passDir)
                let colorTags = ["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"]
                DispatchQueue.main.sync { self.rest = RestTime(length: info.clipDuration, extra: units * Encoder.extraRate) }
                if onePass {
                    // feste Qualität oder bewusst nur ein Durchgang (Zielbitrate ohne Vorlauf)
                    var (st, tail) = runFFmpeg(input + inArgs + x264 + (info.hdr ? colorTags : []) + audioArgs + ["-sn", "-dn"] + common,
                                               duration: info.clipDuration, from: 0, to: 1, phase: info.encodingLabel, stage: 2)
                    if st != 0 && !input.isEmpty && !cancelled {
                        log("Apple-Chip-Weg fehlgeschlagen, nehme normalen Weg: \(tail.suffix(500))")
                        let plain = info.mainFilters.joined(separator: ",")
                        (st, tail) = runFFmpeg(inArgs + x264Args(info: info, vf: plain, sound: sound, vKbps: vKbps, crf: crf, passDir: passDir)
                                               + audioArgs + ["-sn", "-dn"] + common,
                                               duration: info.clipDuration, from: 0, to: 1, phase: info.encodingLabel, stage: 2)
                    }
                    if st != 0 { return fail(tr("Kodierung fehlgeschlagen", "Encoding failed"), tail) }
                    return finish(temp: temp, finalURL: finalURL, completion: completion, fail: fail)
                }
                let pass1 = input + inArgs + x264Args(info: info, vf: vf, sound: false, vKbps: vKbps, crf: crf, passDir: passDir) + ["-pass", "1", "-an", "-sn", "-f", "null", "/dev/null"]
                var (st, tail) = runFFmpeg(pass1, duration: info.clipDuration, from: 0, to: pass1Share, phase: info.analysisLabel, stage: 1)
                if st != 0 && !input.isEmpty && !cancelled {
                    // Falls der Apple-Chip das Format nicht dekodieren kann: ohne ihn weiter (bei HDR ohne Umrechnung)
                    log("Apple-Chip-Weg fehlgeschlagen, nehme normalen Weg: \(tail.suffix(500))")
                    input = []
                    if info.hdr {
                        vf = info.mainFilters.joined(separator: ",")
                    }
                    return self.retryPlain(info: info, vf: vf, vKbps: vKbps, passDir: passDir, inArgs: inArgs,
                                           audioArgs: audioArgs, common: common, temp: temp,
                                           finalURL: finalURL, completion: completion, fail: fail)
                }
                if st != 0 { return fail(tr("Analyse fehlgeschlagen", "Analysis failed"), tail) }
                if cancelled { return fail("", "") }
                let pass2 = input + inArgs + x264 + ["-pass", "2"] + (info.hdr ? colorTags : []) + audioArgs + ["-sn", "-dn"] + common
                (st, tail) = runFFmpeg(pass2, duration: info.clipDuration, from: pass1Share, to: 1, phase: info.encodingLabel, stage: 2)
                if st != 0 { return fail(tr("Kodierung fehlgeschlagen", "Encoding failed"), tail) }
            }
            learn(units)
            finish(temp: temp, finalURL: finalURL, completion: completion, fail: fail)
        }
    }

    /// nach einem vollständigen Lauf mit Analyse: wirklichen Mehraufwand merken
    private func learn(_ units: Double) {
        guard !wasPaused, !cancelled, units > 0 else { return }
        DispatchQueue.main.async { [self] in
            guard let r = rest, r.stage == 2, let a = r.analysis, r.length > 0, r.stageTime > 30 else { return }
            Encoder.extraRate = (Encoder.extraRate + (r.stageTime / r.length - a) / units) / 2
        }
    }

    /// Bild (und bei Ausschnitten auch Ton) auswählen und filtern
    func picture(info: MediaInfo, vf: String, sound: Bool) -> [String] {
        guard let parts = job.joinParts else { return ["-map", "0:\(info.videoIndex)", "-vf", vf] }
        var fc = Collector.joinGraph(parts, sound: sound).graph + ";[jv]\(vf)[v]"
        if sound { fc += ";[ja]" + (info.audioFilter.isEmpty ? "anull" : info.audioFilter) + "[a]" }
        return ["-filter_complex", fc, "-map", "[v]"]
    }

    /// x264-Einstellungen: Zielbitrate für 2 Durchläufe oder feste Qualität (CRF)
    func x264Args(info: MediaInfo, vf: String, sound: Bool, vKbps: Int, crf: Int?, passDir: URL) -> [String] {
        let (w, h) = info.outSize
        var a = picture(info: info, vf: vf, sound: sound) + ["-c:v", "libx264", "-preset", "slow",
                 "-profile:v", "high", "-level:v", w * h > 1920 * 1088 ? "5.1" : info.deint == 1 ? "4.2" : "4.1"]
        if let crf {
            a += ["-crf", "\(crf)"]
        } else {
            let cap = max(vKbps * 4, vKbps < 1000 ? vKbps * 2 : 8000)
            a += ["-b:v", "\(vKbps)k", "-maxrate", "\(cap)k", "-bufsize", "\(cap)k",
                  "-passlogfile", passDir.appendingPathComponent("pass").path]
        }
        return a
    }

    func retryPlain(info: MediaInfo, vf: String, vKbps: Int, passDir: URL, inArgs: [String], audioArgs: [String],
                    common: [String], temp: URL, finalURL: URL,
                    completion: @escaping (Result<URL, Error>) -> Void, fail: (String, String) -> Void) {
        let x264 = x264Args(info: info, vf: vf, sound: !audioArgs.isEmpty, vKbps: vKbps, crf: nil, passDir: passDir)
        var (st, tail) = runFFmpeg(inArgs + x264Args(info: info, vf: vf, sound: false, vKbps: vKbps, crf: nil, passDir: passDir) + ["-pass", "1", "-an", "-sn", "-f", "null", "/dev/null"],
                                   duration: info.clipDuration, from: 0, to: pass1Share, phase: info.analysisLabel, stage: 1)
        if st != 0 { return fail(tr("Analyse fehlgeschlagen", "Analysis failed"), tail) }
        (st, tail) = runFFmpeg(inArgs + x264 + ["-pass", "2"] + audioArgs + ["-sn", "-dn"] + common,
                               duration: info.clipDuration, from: pass1Share, to: 1, phase: info.encodingLabel, stage: 2)
        if st != 0 { return fail(tr("Kodierung fehlgeschlagen", "Encoding failed"), tail) }
        finish(temp: temp, finalURL: finalURL, completion: completion, fail: fail)
    }

    func finish(temp: URL, finalURL: URL, completion: @escaping (Result<URL, Error>) -> Void, fail: (String, String) -> Void) {
        if cancelled { return fail("", "") }
        do {
            try FileManager.default.moveItem(at: temp, to: finalURL)
            if let (src, dur) = trashAfter {
                // Erst prüfen: neue Datei lesbar und gleich lang (höchstens 1 s oder 1 % Abweichung)
                let got = probeDuration(finalURL)
                if let got, abs(got - dur) <= max(1, dur * 0.01) {
                    do { try FileManager.default.trashItem(at: src, resultingItemURL: nil); trashedSource = true }
                    catch { log("Papierkorb ging nicht für \(src.path): \(error.localizedDescription)") }
                } else {
                    log("Original NICHT in den Papierkorb, Prüfung fehlgeschlagen: \(src.path) erwartet \(dur) s, neu \(got.map { "\($0)" } ?? "unlesbar")")
                }
            }
            completion(.success(replaceOld(with: finalURL)))
        } catch {
            fail(tr("Umbenennen fehlgeschlagen: \(error.localizedDescription)", "Renaming failed: \(error.localizedDescription)"), "")
        }
    }

    /// Nach einer Korrektur: neue Datei prüfen, alte Fassung in den Papierkorb, neue bekommt den freien Namen
    func replaceOld(with new: URL) -> URL {
        guard let (old, base, length) = replace, old.unchanged, old.url != new else { return new }
        let got = probeDuration(new)
        guard let got, abs(got - length) <= max(1, length * 0.01) else {
            log("Alte Fassung bleibt liegen, Prüfung fehlgeschlagen: \(old.url.path) erwartet \(length) s, neu \(got.map { "\($0)" } ?? "unlesbar")")
            return new
        }
        do { try FileManager.default.trashItem(at: old.url, resultingItemURL: nil) } catch {
            log("Papierkorb ging nicht für \(old.url.path): \(error.localizedDescription)")
            return new
        }
        replacedOld = true
        // uniqueURL findet jetzt evtl. einen besseren Namen (ohne „Kopie“ oder mit kleinerer Nummer)
        let better = uniqueURL(base)
        guard better.lastPathComponent.count < new.lastPathComponent.count || better == old.url else { return new }
        return (try? FileManager.default.moveItem(at: new, to: better)) == nil ? new : better
    }

    func cancel() {
        cancelled = true
        if let p = process, p.isRunning { p.resume(); p.terminate() }
    }
}

// MARK: - Warteschlange

final class Queue: ObservableObject {
    @Published var jobs: [Job] = []
    @Published var running = false
    @Published var paused = false
    @Published var dropping = false
    @Published var outputDir: URL {
        didSet { UserDefaults.standard.set(outputDir.path, forKey: "outputDir") }
    }
    /// Voreinstellungen (bearbeitbar), Änderungen gelten für wartende Filme mit dieser Voreinstellung
    @Published var presets: [Preset] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(presets), forKey: "presets")
            for j in jobs where j.state == .waiting || j.state == .analyzing {
                guard let p = presets.first(where: { $0.id == j.preset.id }), p != j.preset else { continue }
                let old = j.preset
                j.preset = p
                if p.maxHeight != old.maxHeight { j.maxHeight = p.maxHeight }
                if !j.userAdjusted || p.mode != old.mode { j.userAdjusted = false; j.applyRecommendation() }
            }
        }
    }
    /// Voreinstellung für Filme, die man von Hand hinzufügt
    @Published var defaultPresetId: UUID {
        didSet { UserDefaults.standard.set(defaultPresetId.uuidString, forKey: "defaultPreset") }
    }
    var defaultPreset: Preset { presets.first { $0.id == defaultPresetId } ?? presets.first ?? Preset.builtIn[0] }
    func preset(_ id: UUID?) -> Preset? { presets.first { $0.id == id } }

    /// überwachte Ordner (z. B. Final-Cut-Exporte auf der externen Platte)
    @Published var watchFolders: [WatchFolder] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(watchFolders), forKey: "watchFolders") }
    }
    /// schon verarbeitete Dateien aus überwachten Ordnern ("Pfad|Größe|Änderungsdatum")
    var processed: [String] {
        get { UserDefaults.standard.stringArray(forKey: "processed") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.suffix(1000)), forKey: "processed") }
    }
    /// Dateigrößen beim letzten Blick, damit erst fertig geschriebene Exporte genommen werden
    var seenSizes: [String: Int64] = [:]
    /// Hauptschalter für alle überwachten Ordner
    @Published var watchingOn: Bool {
        didSet { UserDefaults.standard.set(watchingOn, forKey: "watchingOn") }
    }
    var watchTick = 0
    /// Energiesparmodus beim Start: "fragen", "aus" (immer ausschalten) oder "an" (anlassen)
    /// Länge der Ein- und Ausblendung in Sekunden, gilt für alle Filme außer dem gerade laufenden
    static let fadeRange = 0.5...10.0
    @Published var fadeSeconds = 1.0 {
        didSet {
            UserDefaults.standard.set(fadeSeconds, forKey: "fadeSeconds")
            for j in jobs where j.state != .running { j.info?.fadeSeconds = fadeSeconds }
            for c in EditorController.open.values { c.model.fadeSeconds = fadeSeconds }
        }
    }
    @Published var lowPowerMode: String {
        didSet { UserDefaults.standard.set(lowPowerMode, forKey: "lowPowerMode") }
    }
    @Published var lowPowerNote = ""
    /// Auswahl in der Liste (wie im Finder) und Sortierung
    @Published var selection: Set<UUID> = []
    var anchor: UUID?
    @Published var sortKey = ""
    /// Film, dessen Name gerade per Doppelklick bearbeitet wird
    @Published var editingName: UUID?
    /// Merkschlüssel der Dateien aus überwachten Ordnern, die gerade in der Liste stehen
    var watchKeys: [String: String] = [:]

    func markWatchDone(_ job: Job) {
        if let k = watchKeys.removeValue(forKey: job.source.path) { processed.append(k) }
    }
    @Published var sortAsc = true
    var current: Encoder?
    var watchers: [UUID: AnyCancellable] = [:]
    var savePending = false
    var restored = false
    var activity: NSObjectProtocol?
    var finishedThisRun = 0
    /// „Nur diesen Film kodieren“: nur diese Filme laufen, nil = die ganze Liste
    @Published var only: Set<UUID>?
    func included(_ j: Job) -> Bool { only?.contains(j.id) ?? true }
    /// fertige Dateien dieses Durchlaufs, für „Im Finder zeigen“ in der Mitteilung
    var finishedFiles: [URL] = []
    @Published var batteryNow = onBattery()
    var timer: Timer?
    /// Sekunden Kodierzeit pro Arbeitseinheit (siehe Job.workUnits), wird nach jedem Film neu gemessen.
    /// Startwert aus dem ersten Lauf (Baader Meinhof Komplex, Energiesparmodus an).
    var rate: Double {
        get { let r = UserDefaults.standard.double(forKey: "rate"); return r > 0 ? r : 0.0079 }
        set { UserDefaults.standard.set(newValue, forKey: "rate") }
    }

    static let forecastHint = tr("Die Prognose der Restzeit lernt aus früheren Kodierungen.", "The time estimate learns from previous encodes.")
    /// abgeschlossene Kodierungen (ohne reines Umverpacken)
    var encodesDone: Int {
        get { UserDefaults.standard.integer(forKey: "encodesDone") }
        set { UserDefaults.standard.set(newValue, forKey: "encodesDone") }
    }

    /// Restzeit der ganzen Warteschlange: laufender Film plus alle wartenden
    var totalRemaining: Double {
        var t = 0.0
        for j in jobs {
            if j.state == .running {
                if j.etaSeconds <= 0 { return 0 }   // noch keine verlässliche Restzeit
                t += j.etaSeconds
            } else if j.state == .waiting && included(j) {
                t += j.estimatedSeconds(rate: rate)
            }
        }
        return t
    }

    init() {
        let d = UserDefaults.standard
        outputDir = d.string(forKey: "outputDir").map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Movie Butler")
        // Voreinstellungen laden; beim ersten Start die eingebauten
        var list: [Preset]
        if let data = d.data(forKey: "presets"), let saved = try? JSONDecoder().decode([Preset].self, from: data), !saved.isEmpty {
            list = Preset.renamed(saved)
        } else {
            list = Array(Preset.builtIn.prefix(3))
        }
        // neu eingebaute Voreinstellungen einmalig ergänzen (gelöschte kommen nicht wieder)
        var known = Set(d.stringArray(forKey: "builtInsKnownV2") ?? Preset.builtIn.prefix(3).map { $0.id.uuidString })
        for b in Preset.builtIn where !known.contains(b.id.uuidString) {
            if !list.contains(where: { $0.id == b.id }) { list.append(b) }
            known.insert(b.id.uuidString)
        }
        d.set(Array(known), forKey: "builtInsKnownV2")
        presets = list
        // didSet läuft im init nicht, darum hier selbst speichern
        d.set(try? JSONEncoder().encode(list), forKey: "presets")
        defaultPresetId = d.string(forKey: "defaultPreset").flatMap(UUID.init(uuidString:)) ?? Preset.filmID
        if let data = d.data(forKey: "watchFolders"), let list = try? JSONDecoder().decode([WatchFolder].self, from: data) {
            watchFolders = list
        } else {
            watchFolders = []
        }
        lowPowerMode = d.string(forKey: "lowPowerMode") ?? "fragen"
        if let f = d.object(forKey: "fadeSeconds") as? Double { fadeSeconds = min(max(f, Queue.fadeRange.lowerBound), Queue.fadeRange.upperBound) }
        watchingOn = d.object(forKey: "watchingOn") as? Bool ?? true
        // Anzeige regelmäßig auffrischen (Fenster im Hintergrund zeichnete sonst nicht immer neu)
        // und den Akkuzustand prüfen
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let b = onBattery()
            if b != self.batteryNow { self.batteryNow = b }
            if self.running { self.objectWillChange.send() }
            // überwachte Ordner alle 10 Sekunden ansehen
            self.watchTick += 1
            if self.watchTick % 5 == 0 { self.scanWatchFolders() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // Warteschlange über einen Neustart retten
    // MARK: Einstellungen sichern / laden (Menü Ablage)

    /// Ordner für gesicherte Einstellungen (Filme/Movie Butler Einstellungen)
    static var settingsDir: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(tr("Movie Butler Einstellungen", "Movie Butler Settings"), isDirectory: true)
    }
    /// zuletzt gesicherte Einstellungen fürs Menü (neueste zuerst)
    @Published var recentSettings: [URL] = []

    func refreshRecentSettings() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Queue.settingsDir, includingPropertiesForKeys: [.contentModificationDateKey]))?
            .filter { FilmSettings.isFile($0) } ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        recentSettings = Array(files.sorted { date($0) > date($1) }.prefix(12))
    }

    /// Film, auf den sich Sichern/Laden beziehen: offenes Bearbeiten-Fenster, sonst die Auswahl in der Liste
    func settingsTargets() -> (jobs: [Job], editor: EditorController?) {
        if let c = EditorController.open.values.first(where: { $0.window.isKeyWindow }) { return ([c.model.job], c) }
        return (jobs.filter { selection.contains($0.id) }, nil)
    }

    func settingsAlert(_ text: String, _ info: String = "") {
        let a = NSAlert(); a.messageText = text; a.informativeText = info; a.runModal()
    }

    /// Fenster der Ausschnittliste ist vorn: dann gelten Sichern und Laden im Menü Ablage für sie
    @Published var collectorFront = false

    func saveSettings(askName: Bool) {
        if collectorFront { Collector.shared.save(askName: askName); return }
        let (list, editor) = settingsTargets()
        guard list.count == 1, let job = list.first else {
            settingsAlert(tr("Bitte genau einen Film auswählen", "Please select exactly one video"))
            return
        }
        // im Bearbeiten-Fenster zählt, was gerade eingestellt ist
        if let editor { editor.model.apply() }
        guard job.info != nil else { settingsAlert(tr("Der Film wird noch geprüft", "The video is still being checked")); return }
        guard job.hasFile else { settingsAlert(tr("Nicht möglich bei Filmen aus der Ausschnittliste", "Not available for videos from the clip list")); return }
        var url = job.settingsURL
        // nach dem Umbenennen nicht still in die Datei mit dem alten Namen sichern
        if askName || url == nil || job.renamedSinceSave {
            try? FileManager.default.createDirectory(at: Queue.settingsDir, withIntermediateDirectories: true)
            let p = NSSavePanel()
            p.title = tr("Filmeinstellungen sichern", "Save Video Settings")
            p.prompt = tr("Sichern", "Save")
            p.directoryURL = url?.deletingLastPathComponent() ?? Queue.settingsDir
            // mit Endung, sonst ergänzt macOS sie nachträglich und markiert nur einen Teil des Namens
            p.nameFieldStringValue = FilmSettings.withExtension(job.settingsFileName)
            p.allowedContentTypes = [FilmSettings.type]
            guard p.runModal() == .OK, let u = p.url else { return }
            url = u
        }
        guard let url else { return }
        do {
            try writeSettings(job, to: url)
            job.loadedNote = tr("Filmeinstellungen „\(url.deletingPathExtension().lastPathComponent)“ gesichert", "Video settings “\(url.deletingPathExtension().lastPathComponent)” saved")
            job.objectWillChange.send()
            refreshRecentSettings()
        } catch {
            settingsAlert(tr("Sichern fehlgeschlagen", "Saving failed"), error.localizedDescription)
        }
    }

    private func writeSettings(_ job: Job, to url: URL) throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(FilmSettings(from: job)).write(to: url, options: .atomic)
        job.settingsURL = url
        job.settingsName = job.name
        job.markSaved()
    }

    // MARK: Nachfrage beim Beenden

    /// Filme mit ungesicherten Änderungen: in der Liste (außer fertigen) oder in einem offenen Bearbeiten-Fenster
    func unsavedJobs() -> [Job] {
        jobs.filter { j in
            if let m = EditorController.open[j.id]?.model, m.changed { return true }
            return j.state != .done && j.unsaved
        }
    }

    /// Jeden Film in seine eigene Datei sichern: vorhandene eigene Datei aktualisieren, sonst neu, nie eine fremde überschreiben
    /// Ergebnis: die geschriebenen Dateien
    @discardableResult
    func saveAll(_ list: [Job], in dir: URL = Queue.settingsDir) throws -> [URL] {
        let fm = FileManager.default
        var written: [URL] = []
        for job in list {
            if let m = EditorController.open[job.id]?.model, m.changed { m.apply(always: true) }
            var url = job.settingsURL
            if url == nil || job.renamedSinceSave {
                let base = job.settingsFileName
                var u = dir.appendingPathComponent(base + "." + FilmSettings.ext), n = 2
                while fm.fileExists(atPath: u.path) { u = dir.appendingPathComponent("\(base) \(n).\(FilmSettings.ext)"); n += 1 }
                url = u
            }
            try fm.createDirectory(at: url!.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeSettings(job, to: url!)
            written.append(url!)
        }
        return written
    }

    /// Ordner so, wie ihn der Finder nennt: „Filme › Movie Butler Einstellungen“
    static func finderPath(_ dir: URL) -> String {
        let fm = FileManager.default
        let all = fm.componentsToDisplay(forPath: dir.path) ?? dir.pathComponents
        let home = fm.homeDirectoryForCurrentUser.path
        guard dir.path.hasPrefix(home + "/"), let h = fm.componentsToDisplay(forPath: home), h.count < all.count else { return all.joined(separator: " › ") }
        return all.dropFirst(h.count).joined(separator: " › ")
    }

    /// Rückmeldung nach dem Sichern beim Beenden: was liegt jetzt wo
    func savedAlert(_ files: [URL]) -> NSAlert {
        let a = NSAlert(), one = files.count == 1
        a.messageText = one ? tr("Filmeinstellungen gesichert", "Video settings saved") : tr("\(files.count) Filmeinstellungen gesichert", "\(files.count) video settings saved")
        var t: [String] = []
        for dir in files.map({ $0.deletingLastPathComponent() }).reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } } {
            let names = files.filter { $0.deletingLastPathComponent() == dir }.map { tr("„\($0.deletingPathExtension().lastPathComponent)“", "“\($0.deletingPathExtension().lastPathComponent)”") }
            t.append(names.prefix(8).joined(separator: "\n") + (names.count > 8 ? tr("\nund \(names.count - 8) weitere", "\nand \(names.count - 8) more") : "") + tr("\nim Ordner \(Queue.finderPath(dir))", "\nin the folder \(Queue.finderPath(dir))"))
        }
        a.informativeText = t.joined(separator: "\n\n")
        a.addButton(withTitle: tr("Beenden", "Quit"))
        a.addButton(withTitle: tr("Im Finder zeigen", "Show in Finder"))
        return a
    }

    func unsavedAlert(_ list: [Job]) -> NSAlert {
        let a = NSAlert(), one = list.count == 1
        a.messageText = one ? tr("„\(list[0].name)“ hat ungesicherte Änderungen.", "“\(list[0].name)” has unsaved changes.") : tr("\(list.count) Filme haben ungesicherte Änderungen.", "\(list.count) videos have unsaved changes.")
        if !one { a.informativeText = list.prefix(8).map { "• " + $0.name }.joined(separator: "\n") + (list.count > 8 ? tr("\nund \(list.count - 8) weitere", "\nand \(list.count - 8) more") : "") }
        a.addButton(withTitle: one ? tr("Sichern", "Save") : tr("Alle sichern", "Save All"))
        a.addButton(withTitle: tr("Nicht sichern", "Don’t Save")).hasDestructiveAction = true
        a.addButton(withTitle: tr("Abbrechen", "Cancel")).keyEquivalent = "\u{1b}"
        return a
    }

    /// Gesamtfilme aus der Ausschnittliste: nach erfolgreichem Export in den Papierkorb
    @Published var tempJoins: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "tempJoins") ?? []) {
        didSet { UserDefaults.standard.set(Array(tempJoins), forKey: "tempJoins") }
    }
    /// nach der Untersuchung gleich im Bearbeiten-Fenster öffnen
    private var editWhenReady: URL?
    func addJoined(_ url: URL) {
        tempJoins.insert(url.path)
        editWhenReady = url
        add([url])
    }

    /// Ausschnitte als einen Film in die Liste und sofort kodieren, ohne Zwischendatei
    @discardableResult func encodeParts(_ parts: [CollectPart], name: String) -> Job? {
        guard let f = parts.first else { return nil }
        // eindeutige Kennung statt einer Datei, damit nichts den Eintrag mit einem anderen Film verwechselt
        let job = Job(source: f.url.deletingLastPathComponent().appendingPathComponent(".ausschnitte-\(UUID().uuidString)"), preset: defaultPreset)
        job.joinParts = parts
        job.name = name
        // die Originale werden noch gebraucht, auch wenn sie aus einem überwachten Ordner kommen
        let paths = Set(parts.map(\.path))
        for j in jobs where paths.contains(j.source.path) { j.trashSource = false }
        if let c = current, paths.contains(c.job.source.path) { c.trashAfter = nil }
        jobs.append(job)
        watchers[job.id] = job.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        selection = [job.id]
        if running { if only != nil { only?.insert(job.id) } } else { start(only: [job.id]) }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Collector.joinedInfo(parts) }
            DispatchQueue.main.async {
                switch result {
                case .success(var info):
                    info.maxH = job.maxHeight
                    info.fadeSeconds = self.fadeSeconds
                    info.dedupe = job.preset.dedupe
                    job.info = info
                    job.applyRecommendation()
                    job.state = .waiting
                case .failure(let e):
                    job.state = .failed(e.localizedDescription)
                }
                if self.running && self.current == nil { self.runNext() }
            }
        }
        return job
    }

    func openSettingsPanel() {
        try? FileManager.default.createDirectory(at: Queue.settingsDir, withIntermediateDirectories: true)
        let p = NSOpenPanel()
        p.title = collectorFront ? tr("Ausschnittliste laden", "Open Clip List") : tr("Filmeinstellungen laden", "Open Video Settings")
        p.prompt = tr("Laden", "Open")
        p.directoryURL = Queue.settingsDir
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        p.delegate = SettingsPanelFilter.shared
        guard p.runModal() == .OK, let u = p.url else { return }
        loadSettings(u)
    }

    /// Film zu einer Einstellungsdatei: schon in der Liste oder vom gespeicherten Ort hinzugefügt
    func sourceJob(for st: FilmSettings) -> Job? {
        if let job = jobs.first(where: { ($0.state == .waiting || $0.state == .analyzing) && st.matches($0.source) }) { return job }
        guard let path = st.sourcePath else {
            settingsAlert(tr("Speicherort des Films unbekannt", "Video location unknown"),
                          tr("\(st.sourceName)\n\nBitte den Film zuerst hinzufügen.", "\(st.sourceName)\n\nPlease add the video first."))
            return nil
        }
        let src = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            settingsAlert(tr("Film nicht gefunden", "Video not found"),
                          path)
            return nil
        }
        guard st.matches(src) else {
            settingsAlert(tr("Falsche Datei am Speicherort", "Wrong file at this location"),
                          tr("Größe weicht ab:\n\(path)", "Size differs:\n\(path)"))
            return nil
        }
        if jobs.contains(where: { $0.source.path == path && $0.state == .running }) {
            settingsAlert(tr("Dieser Film wird gerade kodiert", "This video is being encoded"))
            return nil
        }
        add([src])
        return jobs.last { $0.source.path == path && ($0.state == .analyzing || $0.state == .waiting) }
    }

    /// own: Doppelklick im Finder, dann zählt der Film aus der Datei und nicht die Markierung
    func loadSettings(_ url: URL, own: Bool = false) {
        // dieselbe Endung, anderer Inhalt: gesicherte Ausschnittliste
        if let f = PartsFile.read(url) { Collector.shared.load(f, from: url); return }
        let (marked, editor) = own ? ([], nil) : settingsTargets()
        guard let d = try? Data(contentsOf: url), let st = try? JSONDecoder().decode(FilmSettings.self, from: d) else {
            settingsAlert(tr("Die Datei lässt sich nicht lesen", "The file can’t be read"), url.lastPathComponent)
            return
        }
        // kein Film markiert: den Film aus der Einstellungsdatei nehmen, notfalls in die Liste holen
        var list = marked
        if list.isEmpty {
            guard let job = sourceJob(for: st) else { return }
            list = [job]
            selection = [job.id]
        }
        var skipped = 0
        for job in list {
            guard job.state == .waiting || job.state == .analyzing else { skipped += 1; continue }
            let same = st.matches(job.source)
            job.settingsURL = same ? url : nil
            if job.info == nil { job.pendingSettings = (st, same) } else { applySettings(st, same: same, to: job) }
            job.loadedNote = tr("Filmeinstellungen „\(url.deletingPathExtension().lastPathComponent)“ geladen", "Video settings “\(url.deletingPathExtension().lastPathComponent)” loaded")
                + (same ? "" : tr(" (ohne Schnitt und Zuschnitt, anderer Film)", " (without trim and crop, different video)"))
        }
        // Bearbeiten-Fenster neu öffnen, damit es die geladenen Werte zeigt
        if skipped == 0, let editor, let job = list.first {
            reopening = job.id
            editor.window.close()
            DispatchQueue.main.async { EditorController.show(job); self.reopening = nil; self.editingChanged() }
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        refreshRecentSettings()
        if skipped > 0 { settingsAlert(tr("Laufende und fertige Filme übersprungen: \(skipped)", "Running and finished videos skipped: \(skipped)")) }
    }

    /// same: derselbe Film (Name und Größe gleich) → auch Ausschnitt, Zeit und Name übernehmen
    func applySettings(_ st: FilmSettings, same: Bool, to job: Job) {
        if let pr = preset(st.presetId) { job.preset = pr }
        job.maxHeight = st.maxHeight
        job.passes = st.passes
        guard var i = job.info else { return }
        i.maxH = st.maxHeight
        i.dedupe = job.preset.dedupe
        i.mids = st.mids; i.curve = st.curve; i.saturation = st.saturation; i.warmth = st.warmth; i.look = st.look
        let gains = st.white ?? []
        i.white = gains.count == 3 && gains.allSatisfy { $0 > 0.1 && $0 < 10 } ? gains : []
        i.whiteMix = min(1, max(0, st.whiteMix ?? 1))
        i.deint = min(2, max(0, st.deint ?? 0)); i.denoise = min(3, max(0, st.denoise ?? 0)); i.sharpen = min(MediaInfo.sharpenMax, max(0, st.sharpen ?? 0))
        i.exactSize = st.exact; i.exactKeepAspect = st.exactKeep
        i.fadeIn = st.fadeIn ?? false; i.fadeOut = st.fadeOut ?? false
        if same {
            i.trimIn = st.trimIn; i.trimOut = st.trimOut
            i.cuts = (st.cuts ?? []).compactMap { $0.count == 2 && $0[1] > $0[0] ? ($0[0], $0[1]) : nil }
            if let c = st.crop, c.count == 4, c[0] + c[2] <= i.width, c[1] + c[3] <= i.height {
                i.manualCrop = (c[0], c[1], c[2], c[3])
            } else {
                i.manualCrop = nil
            }
        }
        job.info = i
        if same {
            job.name = st.name
            job.settingsName = st.name
            if st.userAdjusted { job.targetGB = st.targetGB; job.userAdjusted = true } else { job.userAdjusted = false; job.applyRecommendation() }
        } else if !job.userAdjusted {
            job.applyRecommendation()
        }
        if same { job.markSaved() }
        job.objectWillChange.send()
    }

    struct SavedJob: Codable {
        var path: String, name: String, targetGB: Double, userAdjusted: Bool
        var maxHeight: Int?
        var presetId: UUID?, watchId: UUID?
        var passes: Int?
    }

    func scheduleSave() {
        guard restored, !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.savePending = false
            let list = self.jobs.filter { $0.state != .done }.map {
                SavedJob(path: $0.source.path, name: $0.name, targetGB: $0.targetGB,
                         userAdjusted: $0.userAdjusted, maxHeight: $0.maxHeight,
                         presetId: $0.preset.id, watchId: $0.watchId, passes: $0.passes)
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: "queue")
        }
    }

    func restoreOnce() {
        guard !restored else { return }
        restored = true
        refreshRecentSettings()
        // Auf Wunsch startet die App immer mit leerer Liste
        UserDefaults.standard.removeObject(forKey: "queue")
        return
        guard let d = UserDefaults.standard.data(forKey: "queue"),
              let list = try? JSONDecoder().decode([SavedJob].self, from: d) else { return }
        let existing = list.filter { FileManager.default.fileExists(atPath: $0.path) }
        add(existing.map { URL(fileURLWithPath: $0.path) },
            presets: Dictionary(existing.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    var pendingCount: Int { jobs.filter { $0.state == .waiting || $0.state == .analyzing || $0.state == .running }.count }

    func add(_ urls: [URL], presets saved: [String: SavedJob] = [:], watch: WatchFolder? = nil) {
        var files: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                                                       options: [.skipsHiddenFiles, .skipsPackageDescendants])
                var found: [URL] = []
                while let f = e?.nextObject() as? URL {
                    if videoExtensions.contains(f.pathExtension.lowercased()) { found.append(f) }
                }
                files += found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            } else if videoExtensions.contains(url.pathExtension.lowercased()) {
                files.append(url)
            }
        }
        for f in files where !jobs.contains(where: { $0.source == f && $0.state != .done }) {
            let saved1 = saved[f.path]
            let w = watch ?? watchFolders.first { $0.id == saved1?.watchId }
            let pr = preset(saved1?.presetId) ?? preset(w?.presetId) ?? defaultPreset
            let job = Job(source: f, preset: pr)
            if let w {
                job.watchId = w.id
                job.outputDir = w.outputURL
                job.trashSource = w.trashSource
            }
            jobs.append(job)
            // Änderungen am Film auch an das Fenster weitergeben (sonst bleibt z. B. Start grau)
            watchers[job.id] = job.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.scheduleSave()
            }
            let preset = saved1
            if let preset {
                if let h = preset.maxHeight { job.maxHeight = h }
                if let n = preset.passes { job.passes = n }
                job.name = preset.name
            }
            DispatchQueue.global(qos: .utility).async {
                let result = Result { () throws -> MediaInfo in var i = try probe(f); scanPicture(f, &i); return i }
                DispatchQueue.main.async {
                    switch result {
                    case .success(var info):
                        info.maxH = job.maxHeight
                        info.fadeSeconds = self.fadeSeconds
                        info.dedupe = job.preset.dedupe
                        job.info = info
                        job.applyRecommendation()
                        job.markSaved()
                        if let (st, same) = job.pendingSettings {
                            job.pendingSettings = nil
                            self.applySettings(st, same: same, to: job)
                        }
                        if let preset {
                            if preset.userAdjusted { job.targetGB = preset.targetGB; job.userAdjusted = true }
                        }
                        let edit = self.editWhenReady == f
                        if edit { self.editWhenReady = nil; job.untouched = true }
                        job.state = .waiting
                        if !self.sortKey.isEmpty { self.applySort() }
                        if edit { EditorController.show(job) }
                    case .failure(let e):
                        job.state = .failed(e.localizedDescription)
                    }
                    if self.running && self.current == nil { self.runNext() }
                }
            }
        }
    }

    func openPanel() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.message = tr("Filme oder ganze Ordner auswählen", "Select videos or entire folders")
        p.prompt = tr("Hinzufügen", "Add")
        guard p.runModal() == .OK else { return }
        // einzelner Film, der schon in der Liste steht: nicht stumm übergehen
        if p.urls.count == 1, let old = jobs.last(where: { $0.source == p.urls[0] && $0.state != .done }), old.info != nil {
            let a = NSAlert()
            a.messageText = tr("Film ist schon in der Liste", "Video is already in the list")
            a.addButton(withTitle: tr("Duplizieren", "Duplicate"))
            a.addButton(withTitle: tr("Abbrechen", "Cancel"))
            if a.runModal() == .alertFirstButtonReturn { duplicate(old) }
            return
        }
        add(p.urls)
    }

    func chooseOutput() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.directoryURL = outputDir
        p.prompt = tr("Auswählen", "Select")
        if p.runModal() == .OK, let u = p.url { outputDir = u }
    }

    func start(automatic: Bool = false, only ids: Set<UUID>? = nil) {
        guard Tools.ffmpeg != nil else {
            let a = NSAlert()
            a.messageText = tr("FFmpeg nicht gefunden", "FFmpeg not found")
            a.informativeText = tr("Bitte Movie Butler neu installieren.", "Please reinstall Movie Butler.")
            a.runModal()
            return
        }
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        only = ids
        if !automatic { for j in jobs where j.untouched && included(j) { j.untouched = false } }
        running = true
        paused = false
        finishedThisRun = 0
        finishedFiles = []
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                         reason: tr("Filme werden konvertiert", "Encoding videos"))
        lowPowerPause(automatic: automatic)
        runNext()
    }

    /// Bearbeiten-Fenster öffnen; bei fertigen Filmen kann das Original inzwischen weg sein
    func edit(_ job: Job) {
        guard job.hasFile else { return }
        guard FileManager.default.fileExists(atPath: job.source.path) else {
            settingsAlert(tr("Original nicht gefunden", "Original not found"),
                          job.source.path)
            return
        }
        EditorController.show(job)
    }

    /// Name für das Duplikat: „… Folge 1“ wird „… Folge 2“, „… S01E01“ wird „… S01E02“, sonst wird eine Zahl angehängt
    func nextName(_ job: Job) -> String {
        let name = job.name
        func free(_ start: Int, _ title: (Int) -> String) -> String {
            var n = start
            while jobs.contains(where: { $0.name == title(n) }) { n += 1 }
            return title(n)
        }
        if let r = name.range(of: #"(?i)(?<=\bS\d{1,2}E)\d{1,3}$"#, options: .regularExpression), let n = Int(name[r]) {
            let head = String(name[..<r.lowerBound]), digits = name[r].count
            return free(n + 1) { head + String(format: "%0\(digits)d", $0) }
        }
        if let r = name.range(of: #"(?<=\b(Folge|Teil|Episode) )\d+$"#, options: .regularExpression), let n = Int(name[r]) {
            let head = String(name[..<r.lowerBound])
            return free(n + 1) { head + "\($0)" }
        }
        // Duplikat eines Duplikats: „Film 2“ wird „Film 3“, nicht „Film 2 2“
        let base = job.copyBase.flatMap { name.hasPrefix($0) ? $0 : nil } ?? name
        // endet der Name selbst mit einer Zahl („Folgen 1 und 2“), steht die neue in Klammern
        return free(2) { base.last?.isNumber == true ? "\(base) (\($0))" : "\(base) \($0)" }
    }

    /// Denselben Film noch einmal in die Liste, z. B. für die zweite Folge aus einer Aufnahme: Zuschnitt, Farbe, Filter und
    /// Größe wie beim ersten, Anfang, Ende und entfernte Bereiche neu
    @discardableResult func duplicate(_ job: Job) -> Job? {
        guard var i = job.info, let at = jobs.firstIndex(where: { $0.id == job.id }) else { return nil }
        // das Original wird jetzt mehrfach gebraucht, also nicht nach dem ersten Film in den Papierkorb
        let toTrash = jobs.filter { $0.source == job.source && $0.trashSource }
        for j in toTrash { j.trashSource = false }
        if let c = current, c.job.source == job.source { c.trashAfter = nil }
        let new = Job(source: job.source, preset: job.preset)
        new.joinParts = job.joinParts
        i.trimIn = 0; i.trimOut = 0; i.cuts = []
        new.maxHeight = job.maxHeight; new.passes = job.passes; new.outputDir = job.outputDir
        new.info = i
        if job.userAdjusted { new.targetGB = job.targetGB; new.userAdjusted = true } else { new.applyRecommendation() }
        new.name = nextName(job)
        new.copyBase = job.copyBase.flatMap { job.name.hasPrefix($0) ? $0 : nil } ?? job.name
        new.state = .waiting; new.untouched = job.hasFile
        new.markSaved()
        putIn([(new, at + 1)], undoName: tr("Duplizieren", "Duplicate"), toTrash: toTrash)
        return new
    }

    // MARK: ⌘Z in der Filmliste (Duplizieren und Entfernen)

    /// Widerrufen läuft über das Hauptfenster, dann stimmt auch der Menüpunkt unter „Bearbeiten“
    private func registerUndo(_ name: String, _ action: @escaping (Queue) -> Void) {
        let win = NSApp.windows.first { $0.identifier?.rawValue == "main" } ?? NSApp.mainWindow
        guard let u = win?.undoManager else { return }
        u.levelsOfUndo = 30
        u.registerUndo(withTarget: self, handler: action)
        u.setActionName(name)
    }

    /// Filme an ihre Stelle in die Liste setzen. toTrash: beim Duplizieren vor dem Papierkorb bewahrte Originale
    private func putIn(_ items: [(job: Job, at: Int)], undoName: String, toTrash: [Job] = []) {
        let new = items.filter { i in !jobs.contains { $0.id == i.job.id } }
        guard !new.isEmpty else { return }
        for j in toTrash { j.trashSource = false }
        for (job, at) in new {
            jobs.insert(job, at: min(at, jobs.count))
            watchers[job.id] = job.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.scheduleSave()
            }
        }
        let ids = Set(new.map(\.job.id))
        selection = ids
        scheduleSave()
        registerUndo(undoName) { $0.takeOut(ids, undoName: undoName, toTrash: toTrash) }
        if running && current == nil { runNext() }
    }

    /// Filme aus der Liste nehmen, laufende bleiben
    private func takeOut(_ ids: Set<UUID>, undoName: String, toTrash: [Job] = []) {
        let items = jobs.enumerated().filter { ids.contains($0.element.id) && $0.element.state != .running }.map { (job: $0.element, at: $0.offset) }
        guard !items.isEmpty else { return }
        for j in toTrash { j.trashSource = true }
        let gone = Set(items.map(\.job.id))
        for i in items { markWatchDone(i.job) }
        jobs.removeAll { gone.contains($0.id) }
        for id in gone { watchers[id] = nil }
        selection.subtract(gone)
        if let e = editingName, gone.contains(e) { editingName = nil }
        scheduleSave()
        registerUndo(undoName) { $0.putIn(items, undoName: undoName, toTrash: toTrash) }
        // war das der letzte Film, auf den gewartet wurde, ist der Durchlauf fertig
        if running && current == nil { runNext() }
    }

    /// Fertigen Film mit geänderten Einstellungen wieder auf „wartet“ setzen (die fertige Datei wird erst ersetzt, wenn die neue fertig ist)
    func requeue(_ job: Job) {
        guard job.state == .done else { return }
        job.progress = 0; job.phase = ""; job.eta = ""; job.etaSeconds = 0; job.elapsed = 0
        job.oldOutput = OldOutput(job.output)
        job.wasRemux = false; job.trashed = false; job.replacedOld = false; job.output = nil
        job.state = .waiting
        objectWillChange.send()
        if running && current == nil { runNext() }
    }

    /// Film, dessen Bearbeiten-Fenster zum Laden von Filmeinstellungen kurz geschlossen und neu geöffnet wird
    var reopening: UUID?
    func isEditing(_ j: Job) -> Bool { EditorController.open[j.id] != nil || reopening == j.id }

    /// Bearbeiten-Fenster auf oder zu: Anzeige auffrischen, ein wartender Film kann jetzt dran sein
    func editingChanged() {
        objectWillChange.send()
        if running && current == nil { runNext() }
    }

    func runNext() {
        guard running else { return }
        // Filme mit offenem Bearbeiten-Fenster überspringen, sonst gingen die Änderungen verloren
        guard let job = jobs.first(where: { $0.state == .waiting && !$0.untouched && included($0) && !isEditing($0) }) else {
            if jobs.contains(where: { included($0) && ($0.state == .analyzing || ($0.state == .waiting && isEditing($0))) }) { current = nil; return }
            finishRun()
            return
        }
        job.state = .running
        job.progress = 0
        job.eta = ""
        job.phase = tr("Startet", "Starting")
        job.started = Date()
        let dir = job.outputDir ?? outputDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = Encoder(job: job, outputDir: dir)
        current = enc
        enc.run { result in
            DispatchQueue.main.async {
                self.current = nil
                switch result {
                case .success(let url):
                    job.output = url
                    job.progress = 1
                    job.elapsed = Date().timeIntervalSince(job.started)
                    job.wasRemux = enc.remuxed
                    job.trashed = enc.trashedSource
                    job.replacedOld = enc.replacedOld
                    job.oldOutput = nil
                    job.state = .done
                    job.phase = ""
                    self.markWatchDone(job)
                    if self.tempJoins.contains(job.source.path),
                       !self.jobs.contains(where: { $0.id != job.id && $0.source == job.source && ($0.state == .waiting || $0.state == .running) }) {
                        // Zwischendatei der Ausschnittliste wird nicht mehr gebraucht
                        if !job.trashed { try? FileManager.default.trashItem(at: job.source, resultingItemURL: nil) }
                        self.tempJoins.remove(job.source.path)
                    }
                    // Tempo merken für die Schätzung der nächsten Filme (nur echte Kodierungen)
                    // Ausreißer (Mac eingeschlafen, Pause) nicht übernehmen
                    if !enc.remuxed && job.workUnits > 0 && !enc.wasPaused {
                        let r = job.elapsed / job.workUnits / (job.singlePass ? 1 - pass1Share : 1)
                        if r > self.rate / 3 && r < self.rate * 3 { self.rate = r }
                    }
                    if !enc.remuxed { self.encodesDone += 1 }
                    self.finishedThisRun += 1
                    self.finishedFiles.append(url)
                case .failure(let e):
                    if e is CancellationError && job.removeAfterCancel {
                        // per X abgebrochen: aus der Liste nehmen, nächster Film folgt
                        self.markWatchDone(job)
                        self.jobs.removeAll { $0.id == job.id }
                        self.watchers[job.id] = nil
                        self.selection.remove(job.id)
                    } else if e is CancellationError {
                        job.state = .waiting
                        job.progress = 0
                        job.phase = ""
                        job.eta = ""
                    } else {
                        job.state = .failed(e.localizedDescription)
                    }
                }
                self.runNext()
            }
        }
    }

    func finishRun() {
        running = false
        only = nil
        paused = false
        current = nil
        lowPowerResume()
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        if finishedThisRun > 0 {
            if Screencast.shared.active == 0 { NSSound(named: "Glass")?.play() }
            notify("Movie Butler", finishedThisRun == 1 ? tr("1 Film ist fertig.", "1 video is finished.") : tr("\(finishedThisRun) Filme sind fertig.", "\(finishedThisRun) videos are finished."), files: finishedFiles)
        }
    }

    func togglePause() {
        guard let p = current?.process, p.isRunning else { return }
        if paused { p.resume() } else { p.suspend(); current?.wasPaused = true }
        paused.toggle()
    }

    func stop() {
        running = false
        only = nil
        lowPowerResume()
        current?.cancel()
        current = nil
        paused = false
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }

    /// Entfernt den Film aus der Liste; ist er Teil einer Auswahl, alle ausgewählten (laufende bleiben)
    func remove(_ job: Job) {
        let ids = selection.contains(job.id) && selection.count > 1 ? selection : [job.id]
        removeIds(ids)
    }

    func removeSelected() { removeIds(selection) }

    /// Beim Beenden: Filme aus überwachten Ordnern, die noch nicht fertig sind, wieder als neu gelten lassen,
    /// damit sie nach dem Neustart (leere Liste) erneut aufgenommen werden
    func forgetUnfinishedWatchJobs() {
        let paths = jobs.filter { $0.watchId != nil && $0.state != .done }.map { $0.source.path + "|" }
        guard !paths.isEmpty else { return }
        processed.removeAll { k in paths.contains { k.hasPrefix($0) } }
    }

    func removeAll() { removeIds(Set(jobs.map(\.id))) }

    func removeIds(_ ids: Set<UUID>) {
        if let run = jobs.first(where: { ids.contains($0.id) && $0.state == .running }) {
            let a = NSAlert()
            a.messageText = tr("Kodierung abbrechen?", "Cancel encoding?")
            a.informativeText = tr("„\(run.name)“ ist zu \(Int(run.progress * 100)) % fertig.", "“\(run.name)” is \(Int(run.progress * 100))% complete.")
            a.addButton(withTitle: tr("Abbrechen und entfernen", "Cancel and Remove"))
            a.addButton(withTitle: tr("Weiterlaufen lassen", "Keep Encoding"))
            if a.runModal() == .alertFirstButtonReturn {
                run.removeAfterCancel = true
                current?.cancel()
            }
        }
        takeOut(ids, undoName: tr("Entfernen", "Remove"))
    }

    // MARK: Auswahl wie im Finder und Sortieren

    private var lastClick: (id: UUID, time: TimeInterval)?

    /// Klick: nur diesen; ⌘-Klick: dazu/weg; ⇧-Klick: alles vom letzten Klick bis hier
    func click(_ job: Job) {
        let f = NSEvent.modifierFlags.intersection([.shift, .command])
        // Doppelklick selbst erkennen: so markiert der erste Klick sofort, ohne auf den zweiten zu warten
        let now = ProcessInfo.processInfo.systemUptime
        if f.isEmpty, let l = lastClick, l.id == job.id, now - l.time <= NSEvent.doubleClickInterval {
            lastClick = nil
            if job.info != nil && (job.state == .waiting || job.state == .done) { edit(job) }
            return
        }
        lastClick = f.isEmpty ? (job.id, now) : nil
        if f.contains(.shift), let a = anchor, let i = jobs.firstIndex(where: { $0.id == a }),
           let k = jobs.firstIndex(where: { $0.id == job.id }) {
            let range = Set(jobs[min(i, k)...max(i, k)].map(\.id))
            selection = f.contains(.command) ? selection.union(range) : range
        } else if f.contains(.command) {
            if selection.contains(job.id) { selection.remove(job.id) } else { selection.insert(job.id) }
            anchor = job.id
        } else {
            selection = [job.id]
            anchor = job.id
        }
        if editingName != job.id { editingName = nil }
    }

    func selectAll() { selection = Set(jobs.map(\.id)); anchor = jobs.first?.id }

    /// Änderung an einem ausgewählten Film gilt für alle ausgewählten, die noch warten
    func targets(_ job: Job) -> [Job] {
        guard selection.contains(job.id), selection.count > 1 else { return [job] }
        return jobs.filter { selection.contains($0.id) && $0.state == .waiting }
    }

    func sortBy(_ key: String) {
        if sortKey == key { sortAsc.toggle() } else { sortKey = key; sortAsc = true }
        applySort()
    }

    /// Fertige und laufende bleiben oben stehen, die wartenden werden sortiert (= Reihenfolge beim Kodieren)
    func applySort() {
        guard !sortKey.isEmpty else { return }
        let fixed = jobs.filter { if case .failed = $0.state { return true }; return $0.state == .done || $0.state == .running }
        let fixedIds = Set(fixed.map(\.id))
        let rest = jobs.filter { !fixedIds.contains($0.id) }
        let known = rest.filter { $0.info != nil }, unknown = rest.filter { $0.info == nil }
        func less(_ a: Job, _ b: Job) -> Bool {
            let x = a.info!, y = b.info!
            switch sortKey {
            case "dur": return x.duration < y.duration
            case "res": return x.width * x.height < y.width * y.height
            case "codec": return codecName(x.videoCodec).localizedStandardCompare(codecName(y.videoCodec)) == .orderedAscending
            case "size": return x.fileSize < y.fileSize
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        let sorted = known.enumerated().sorted { p, q in
            let a = p.element, b = q.element
            if less(a, b) { return sortAsc }
            if less(b, a) { return !sortAsc }
            return p.offset < q.offset
        }.map(\.element)
        jobs = fixed + sorted + unknown
        scheduleSave()
    }

    func setPasses(_ job: Job, _ n: Int) {
        for j in targets(job) where !j.fixedQuality { j.passes = n }
    }

    func setSize(_ job: Job, _ h: Int) {
        for j in targets(job) {
            j.maxHeight = h
            if !j.userAdjusted { j.applyRecommendation() }
        }
    }

    func setPreset(_ job: Job, _ p: Preset) {
        for j in targets(job) { setPresetOne(j, p) }
    }

    func setPresetOne(_ job: Job, _ p: Preset) {
        let wasDefault = job.name == Job.defaultName(job.source, job.preset)
        job.preset = p
        job.maxHeight = p.maxHeight
        job.userAdjusted = false
        job.applyRecommendation()
        if wasDefault { job.name = Job.defaultName(job.source, p) }
    }

    // MARK: Voreinstellungen bearbeiten

    @Published var editPresetId: UUID?

    func duplicatePreset(_ i: Int?) {
        var p = i.map { presets[$0] } ?? Preset.builtIn[0]
        p.id = UUID()
        p.name += tr(" Kopie", " Copy")
        presets.append(p)
        editPresetId = p.id
    }

    func deletePreset(_ i: Int?) {
        guard let i, presets.count > 1 else { return }
        let p = presets[i]
        if watchFolders.contains(where: { $0.presetId == p.id }) {
            let a = NSAlert()
            a.messageText = tr("„\(p.name)“ wird von einem überwachten Ordner benutzt.", "“\(p.name)” is used by a watched folder.")
            a.runModal()
            return
        }
        presets.remove(at: i)
        if defaultPresetId == p.id { defaultPresetId = presets[0].id }
        editPresetId = presets[0].id
    }

    // MARK: Überwachte Ordner

    /// Sieht in die überwachten Ordner (nur oberste Ebene). Eine Datei wird genommen, wenn sie zweimal
    /// hintereinander gleich groß war (Export fertig) und noch nicht verarbeitet wurde.
    /// Ist die Platte nicht angeschlossen, passiert einfach nichts.
    func setWatching(_ on: Bool) {
        if on && watchFolders.isEmpty {
            addWatchFolder()
            watchingOn = !watchFolders.isEmpty
        } else {
            watchingOn = on
        }
    }

    func scanWatchFolders() {
        guard watchingOn else { return }
        let fm = FileManager.default
        var done = Set(processed)
        var newFiles: [(URL, WatchFolder)] = []
        for w in watchFolders where w.enabled {
            guard let items = try? fm.contentsOfDirectory(at: w.url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            for f in items where videoExtensions.contains(f.pathExtension.lowercased()) {
                guard let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                      v.isRegularFile == true, let size = v.fileSize, size > 0 else { continue }
                let key = "\(f.path)|\(size)|\(Int(v.contentModificationDate?.timeIntervalSince1970 ?? 0))"
                if done.contains(key) || jobs.contains(where: { $0.source == f && $0.state != .done }) { continue }
                if seenSizes[f.path] == Int64(size) {
                    newFiles.append((f, w))
                    done.insert(key)
                    // erst nach fertiger Umwandlung (oder Entfernen von Hand) als erledigt merken,
                    // damit nichts verloren geht, wenn die App vorher beendet wird
                    watchKeys[f.path] = key
                    seenSizes[f.path] = nil
                } else {
                    seenSizes[f.path] = Int64(size)
                }
            }
        }
        guard !newFiles.isEmpty else { return }
        let before = Set(jobs.map(\.id))
        for (f, w) in newFiles { add([f], watch: w) }
        // läuft gerade „Nur diesen Film“, kommen sofort zu kodierende Dateien trotzdem dran
        if only != nil {
            let now = Set(newFiles.filter { $0.1.autoStart }.map(\.0))
            for j in jobs where !before.contains(j.id) && now.contains(j.source) { only?.insert(j.id) }
        }
        // nur starten, wenn einer der Ordner auf "sofort kodieren" steht
        if !running && newFiles.contains(where: { $0.1.autoStart }) { start(automatic: true) }
    }

    func addWatchFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.message = tr("Zu überwachender Ordner", "Folder to watch")
        p.prompt = tr("Überwachen", "Watch")
        guard p.runModal() == .OK, let u = p.url else { return }
        // vorhandene Dateien gelten als schon erledigt, umgewandelt wird nur, was neu dazukommt
        markExistingDone(u)
        watchFolders.append(WatchFolder(path: u.path, presetId: defaultPresetId))
    }

    func markExistingDone(_ dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return }
        var list = processed
        for f in items where videoExtensions.contains(f.pathExtension.lowercased()) {
            guard let v = try? f.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = v.fileSize else { continue }
            list.append("\(f.path)|\(size)|\(Int(v.contentModificationDate?.timeIntervalSince1970 ?? 0))")
        }
        processed = list
    }

    func chooseWatchOutput(_ id: UUID) {
        guard let i = watchFolders.firstIndex(where: { $0.id == id }) else { return }
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.directoryURL = watchFolders[i].outputURL.deletingLastPathComponent()
        p.prompt = tr("Auswählen", "Select")
        guard p.runModal() == .OK, let u = p.url else { return }
        if u.standardizedFileURL.path == watchFolders[i].url.standardizedFileURL.path {
            let a = NSAlert()
            a.messageText = tr("Der überwachte Ordner kann nicht Ausgabeordner sein.", "The watched folder can’t be the output folder.")
            a.runModal()
            return
        }
        watchFolders[i].outputPath = u.path
    }

    /// Fragt eine eigene Größe ab: die längste Seite (Querformat: Breite), z. B. 1280 oder 2560.
    /// Intern gespeichert wird die passende 16:9-Höhe.
    func askCustomSize() -> Int? {
        let a = NSAlert()
        a.messageText = tr("Eigene Bildgröße", "Custom Frame Size")
        a.informativeText = tr("Lange Seite in Pixeln", "Long side in pixels")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        f.placeholderString = "1280"
        a.accessoryView = f
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn,
              let v = Int(f.stringValue.trimmingCharacters(in: .whitespaces)), v >= 256, v <= 7680 else { return nil }
        let h = Int((Double(v) * 9 / 16).rounded(.up))
        return h + h % 2
    }

    // MARK: Energiesparmodus

    /// Werte für Akku und Netzteil, nil wenn nicht lesbar
    func lowPowerState() -> (battery: Int, ac: Int)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "custom"]
        let out = Pipe(); p.standardOutput = out
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        var bat: Int?, ac: Int?, section = ""
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Battery Power") { section = "b" }
            else if line.hasPrefix("AC Power") { section = "c" }
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[0] == "lowpowermode", let v = Int(parts[1]) {
                if section == "b" { bat = v } else if section == "c" { ac = v }
            }
        }
        guard bat != nil || ac != nil else { return nil }
        return (bat ?? 0, ac ?? 0)
    }

    /// Freigabe-Datei: erlaubt nur "pmset lowpowermode 0/1" ohne Passwort, sonst nichts
    let sudoersPath = "/etc/sudoers.d/moviebutler"

    func runPmset(_ args: [String], sudo: Bool) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: sudo ? "/usr/bin/sudo" : "/usr/bin/pmset")
        p.arguments = sudo ? ["-n", "/usr/bin/pmset"] + args : args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Ist die Freigabe eingerichtet? Prüft es echt, indem es Akku und Netzteil ohne Passwort
    /// auf ihren jetzigen Wert setzt (ändert also nichts). "sudo -l" taugt nicht: es sagt nicht, ob ein Passwort nötig ist.
    func lowPowerAllowed() -> Bool {
        guard let st = lowPowerState() else { return false }
        return runPmset(["-c", "lowpowermode", "\(st.ac)"], sudo: true) == 0
            && runPmset(["-b", "lowpowermode", "\(st.battery)"], sudo: true) == 0
    }

    /// Einmalig mit Passwort: Freigabe anlegen (vorher von visudo prüfen lassen)
    func setupLowPowerPermission() -> Bool {
        let user = NSUserName()
        let cmds = ["-a", "-b", "-c"].flatMap { f in ["0", "1"].map { "/usr/bin/pmset \(f) lowpowermode \($0)" } }
        let rule = "# Movie Butler: Energiesparmodus beim Konvertieren aus- und wieder einschalten\n"
            + "\(user) ALL=(root) NOPASSWD: " + cmds.joined(separator: ", ") + "\n"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("moviebutler-sudoers")
        guard (try? rule.write(to: tmp, atomically: true, encoding: .utf8)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let shell = "/usr/sbin/visudo -cf '\(tmp.path)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp.path)' \(sudoersPath)"
        let script = NSAppleScript(source: "do shell script \"\(shell)\" with prompt \"\(tr("Movie Butler möchte den Energiesparmodus künftig selbst aus- und einschalten.", "Movie Butler wants to turn Low Power Mode off and on by itself."))\" with administrator privileges")
        var err: NSDictionary?
        script?.executeAndReturnError(&err)
        if let err { log("Energiesparmodus: Freigabe nicht eingerichtet \(err)"); return false }
        log("Energiesparmodus: Freigabe eingerichtet für \(user)")
        return lowPowerAllowed()
    }

    /// Schaltet den Energiesparmodus aus und merkt sich den alten Zustand (auch über einen Absturz hinweg).
    /// Zurück schaltet lowPowerResume, spätestens beim nächsten Start der App.
    func lowPowerPause(automatic: Bool = false) {
        lowPowerNote = ""
        guard lowPowerMode != "an", let st = lowPowerState(), st.battery == 1 || st.ac == 1 else { return }
        guard UserDefaults.standard.string(forKey: "lpmRestore") == nil else { return }
        // Automatisch gestartet (überwachter Ordner): nicht fragen, niemand sitzt davor
        if lowPowerMode == "fragen" && automatic { return }
        if lowPowerMode == "fragen" {
            let a = NSAlert()
            a.messageText = tr("Energiesparmodus ausschalten?", "Turn off Low Power Mode?")
            a.informativeText = tr("Kodiert ca. 20 % schneller, danach wieder an.", "Encodes about 20% faster, turned back on afterwards.")
            a.addButton(withTitle: tr("Ausschalten", "Turn Off"))
            a.addButton(withTitle: tr("Anlassen", "Leave On"))
            a.showsSuppressionButton = true
            a.suppressionButton?.title = tr("Nicht mehr fragen", "Don’t ask again")
            let off = a.runModal() == .alertFirstButtonReturn
            if a.suppressionButton?.state == .on { lowPowerMode = off ? "aus" : "an" }
            guard off else { return }
        }
        if !lowPowerAllowed() {
            if automatic {
                log("Energiesparmodus bleibt an: Freigabe fehlt (automatischer Start)")
                lowPowerNote = tr("Energiesparmodus bleibt an (Freigabe fehlt)", "Low Power Mode stays on (no permission)")
                return
            }
            guard setupLowPowerPermission() else { lowPowerNote = tr("Energiesparmodus bleibt an", "Low Power Mode stays on"); return }
        }
        UserDefaults.standard.set("\(st.battery),\(st.ac)", forKey: "lpmRestore")
        if runPmset(["-a", "lowpowermode", "0"], sudo: true) == 0 {
            lowPowerNote = tr("Energiesparmodus aus", "Low Power Mode off")
            log("Energiesparmodus ausgeschaltet (vorher Akku \(st.battery), Netzteil \(st.ac)), automatisch=\(automatic)")
        } else {
            UserDefaults.standard.removeObject(forKey: "lpmRestore")
            lowPowerNote = tr("Energiesparmodus bleibt an", "Low Power Mode stays on")
            log("Energiesparmodus: Ausschalten fehlgeschlagen")
        }
    }

    /// Alten Zustand wiederherstellen (nach dem Lauf, beim Stoppen, beim Beenden oder beim nächsten Start)
    func lowPowerResume() {
        lowPowerNote = ""
        guard let saved = UserDefaults.standard.string(forKey: "lpmRestore") else { return }
        let v = saved.split(separator: ",").map(String.init)
        guard v.count == 2 else { UserDefaults.standard.removeObject(forKey: "lpmRestore"); return }
        let ok = v[0] == v[1] ? runPmset(["-a", "lowpowermode", v[1]], sudo: true) == 0
            : runPmset(["-c", "lowpowermode", v[1]], sudo: true) == 0 && runPmset(["-b", "lowpowermode", v[0]], sudo: true) == 0
        if ok {
            UserDefaults.standard.removeObject(forKey: "lpmRestore")
            log("Energiesparmodus wieder eingeschaltet (Akku \(v[0]), Netzteil \(v[1]))")
        } else {
            log("Energiesparmodus: Zurückschalten fehlgeschlagen, versuche es beim nächsten Start erneut")
        }
    }

    func clearFinished() {
        jobs.removeAll { if case .failed = $0.state { return true }; return $0.state == .done }
        watchers = watchers.filter { id, _ in jobs.contains { $0.id == id } }
        scheduleSave()
    }

    func notify(_ title: String, _ body: String, files: [URL] = []) {
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let n = UNMutableNotificationContent()
            n.title = title
            n.body = body
            if !files.isEmpty { n.categoryIdentifier = FinishedNote.category; n.userInfo = ["files": files.map(\.path)] }
            c.add(UNNotificationRequest(identifier: UUID().uuidString, content: n, trigger: nil))
        }
    }
}

// MARK: - Screencast (Menü „Screencast vorbereiten“)

/// Zugriff auf den Mac, für Tests austauschbar
struct ScreencastSystem {
    /// Kennung des Hauptdisplays und seine Wiederholrate
    var rate: () -> (display: String, hz: Double)? = {
        let d = CGMainDisplayID()
        guard let m = CGDisplayCopyDisplayMode(d), let id = ScreencastSystem.id(d) else { return nil }
        return (id, m.refreshRate)
    }
    /// stellt nur die Wiederholrate um, Auflösung und Skalierung bleiben
    var setRate: (String, Double) -> Bool = { id, hz in
        guard let d = ScreencastSystem.display(id), let now = CGDisplayCopyDisplayMode(d) else { return false }
        if abs(now.refreshRate - hz) < 0.01 { return true }
        let all = CGDisplayCopyAllDisplayModes(d, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? []
        guard let m = all.first(where: { $0.width == now.width && $0.height == now.height && $0.pixelWidth == now.pixelWidth
            && $0.isUsableForDesktopGUI() && abs($0.refreshRate - hz) < 0.01 }) else { return false }
        var c: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&c) == .success else { return false }
        guard CGConfigureDisplayWithDisplayMode(c, d, m, nil) == .success else { CGCancelDisplayConfiguration(c); return false }
        // bleibt auch nach dem Beenden der App, wie in den Systemeinstellungen
        return CGCompleteDisplayConfiguration(c, .permanently) == .success
    }
    var alertVolume: () -> Int? = {
        var e: NSDictionary?
        guard let v = NSAppleScript(source: "alert volume of (get volume settings)")?.executeAndReturnError(&e), e == nil,
              v.descriptorType != typeType else { return nil }
        return Int(v.int32Value)
    }
    var setAlertVolume: (Int) -> Bool = {
        var e: NSDictionary?
        NSAppleScript(source: "set volume alert volume \(min(100, max(0, $0)))")?.executeAndReturnError(&e)
        return e == nil
    }
    var lowPower: () -> (battery: Int, ac: Int)? = { sharedQueue.lowPowerState() }
    var lowPowerOff: () -> Bool = {
        guard sharedQueue.lowPowerAllowed() || sharedQueue.setupLowPowerPermission() else { return false }
        return sharedQueue.runPmset(["-a", "lowpowermode", "0"], sudo: true) == 0
    }

    static func id(_ d: CGDirectDisplayID) -> String? {
        guard let u = CGDisplayCreateUUIDFromDisplayID(d)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, u) as String?
    }
    static func display(_ id: String) -> CGDirectDisplayID? {
        var n: UInt32 = 0, l = [CGDirectDisplayID](repeating: 0, count: 16)
        CGGetOnlineDisplayList(16, &l, &n)
        return l.prefix(Int(n)).first { ScreencastSystem.id($0) == id }
    }
}

/// Stellt den Mac für Bildschirmaufnahmen um und wieder zurück.
/// Der Ausgangszustand liegt in den Einstellungen der App und übersteht Beenden und Absturz.
final class Screencast: ObservableObject {
    static let shared = Screencast()
    var sys = ScreencastSystem()
    let d = UserDefaults.standard
    /// Wiederholraten im Menü, passend zu Filmen mit halber und ganzer Bildrate
    static let rates = [48, 50, 60]
    static func label(_ hz: Int) -> String { tr("Für \(hz / 2)/\(hz) Bilder/s", "For \(hz / 2)/\(hz) fps") }
    /// eingestellte Wiederholrate, 0 = Ausgangszustand
    @Published private(set) var active = UserDefaults.standard.integer(forKey: "castRate")

    /// Ergebnis: Überschrift und Text der Meldung
    func set(_ fps: Int) -> (String, String) {
        guard let now = sys.rate(), sys.setRate(now.display, Double(fps)) else {
            return (tr("Dieses Display bietet keine \(fps) Hz.", "This display doesn’t support \(fps) Hz."), "")
        }
        // Beim Wechsel zwischen den Raten bleibt der zuerst gemerkte Zustand
        if active == 0 {
            d.set(now.display, forKey: "castDisplay"); d.set(now.hz, forKey: "castHz")
            if let v = sys.alertVolume() { d.set(v, forKey: "castAlert") } else { d.removeObject(forKey: "castAlert") }
            d.removeObject(forKey: "castLpm")
        }
        active = fps; d.set(fps, forKey: "castRate")
        _ = sys.setAlertVolume(0)
        if let running = d.string(forKey: "lpmRestore") {
            // Eine laufende Kodierung hat ihn schon ausgeschaltet und würde ihn am Ende wieder einschalten
            d.set(running, forKey: "castLpm"); d.removeObject(forKey: "lpmRestore")
        } else if let p = sys.lowPower(), p.battery == 1 || p.ac == 1 {
            if sys.lowPowerOff(), d.string(forKey: "castLpm") == nil { d.set("\(p.battery),\(p.ac)", forKey: "castLpm") }
        }
        log("Screencast: eingerichtet für \(fps), vorher \(d.double(forKey: "castHz")) Hz")
        return (Screencast.label(fps) + tr(" eingerichtet", ": Mac is ready"), status() + tr("\n\nEmpfehlung: Stelle dein Aufnahmeprogramm auf \(fps / 2) oder \(fps) Bilder/s. ", "\n\nRecommendation: Set your recording app to \(fps / 2) or \(fps) fps. ")
            + tr("Aktiviere im Kontrollzentrum den Fokus „Nicht stören“ und beende Programme, die eigene Töne abspielen.", "Turn on the Do Not Disturb focus in Control Center and quit apps that play their own sounds."))
    }

    /// Die drei Werte, frisch vom Mac gelesen. Was sich nicht lesen lässt, fehlt.
    func status() -> String {
        var l: [String] = []
        if let r = sys.rate(), r.hz > 0 { l.append(tr("Monitor: \(Int(r.hz.rounded())) Hz", "Display: \(Int(r.hz.rounded())) Hz")) }
        if let v = sys.alertVolume() { l.append(tr("Hinweistöne: ", "Alert sounds: ") + (v == 0 ? tr("aus", "off") : tr("\(v) %", "\(v)%"))) }
        if let p = sys.lowPower() {
            let t: String
            switch (p.battery, p.ac) {
            case (0, 0): t = d.string(forKey: "lpmRestore") == nil ? tr("aus", "off") : tr("aus, nach der Kodierung wieder ein", "off, back on after encoding")
            case (_, 0): t = tr("ein bei Batteriebetrieb", "on when on battery")
            case (0, _): t = tr("ein am Netzteil", "on when plugged in")
            default: t = tr("ein", "on")
            }
            l.append(tr("Energiesparmodus: ", "Low Power Mode: ") + t)
        }
        return l.joined(separator: "\n")
    }

    /// Ergebnis: Überschrift und Text der Meldung, nil wenn nichts eingerichtet war
    func restore() -> (String, String)? {
        guard active != 0 else { return nil }
        if let v = d.object(forKey: "castAlert") as? Int { _ = sys.setAlertVolume(v) }
        if let p = d.string(forKey: "castLpm") {
            d.set(p, forKey: "lpmRestore"); d.removeObject(forKey: "castLpm")
            // läuft eine Kodierung, schaltet sie ihn an ihrem Ende wieder ein
            if !sharedQueue.running { resumeLowPower() }
        }
        let ok = sys.setRate(d.string(forKey: "castDisplay") ?? "", d.double(forKey: "castHz"))
        let hz = Int(d.double(forKey: "castHz").rounded())
        for k in ["castDisplay", "castHz", "castAlert", "castRate"] { d.removeObject(forKey: k) }
        active = 0
        log("Screencast: Ausgangszustand, \(hz) Hz, geklappt=\(ok)")
        return ok ? (tr("Ausgangszustand wiederhergestellt", "Original settings restored"), status()) : (tr("Wiederholrate nicht wiederhergestellt", "Refresh rate not restored"), tr("Vorher: \(hz) Hz\n\n", "Before: \(hz) Hz\n\n") + status())
    }
    var resumeLowPower: () -> Void = { sharedQueue.lowPowerResume() }

    /// Beim Beenden, solange eine Rate eingerichtet ist. Nicht ungefragt: Aufgenommen wird oft erst nach dem Beenden.
    func askOnQuit() {
        guard active != 0 else { return }
        let a = NSAlert()
        a.messageText = tr("Dein Mac ist aktuell für Screencasts mit \(active / 2)/\(active) Bilder/s eingerichtet.", "Your Mac is currently set up for \(active / 2)/\(active) fps screencasts.")
        a.informativeText = tr("Soll ich die ursprünglichen Einstellungen wiederherstellen?", "Restore the original settings?")
        a.addButton(withTitle: tr("Wiederherstellen", "Restore"))
        a.addButton(withTitle: tr("Beibehalten", "Keep")).keyEquivalent = "\u{1b}"
        guard a.runModal() == .alertFirstButtonReturn else { return }
        // Nur melden, wenn etwas nicht geklappt hat
        let hz = Int(d.double(forKey: "castHz").rounded())
        if let m = restore(), let now = sys.rate(), Int(now.hz.rounded()) != hz { Screencast.show(m) }
    }

    static func show(_ m: (String, String)?) {
        guard let m else { return }
        let a = NSAlert(); a.messageText = m.0; a.informativeText = m.1; a.runModal()
    }
}

struct ScreencastMenu: View {
    @ObservedObject var c = Screencast.shared
    var body: some View {
        ForEach(Screencast.rates, id: \.self) { f in
            Toggle(Screencast.label(f), isOn: Binding(get: { c.active == f }, set: { _ in Screencast.show(c.set(f)) }))
        }
        Divider()
        Button(tr("Ausgangszustand wiederherstellen", "Restore Original Settings")) { Screencast.show(c.restore()) }.disabled(c.active == 0)
    }
}

// MARK: - Bearbeiten: Zeitausschnitt und Bildausschnitt

/// Zeitcode H:MM:SS:BB (BB = Bild innerhalb der Sekunde)
func timecode(_ frame: Int, _ fps: Double) -> String {
    let f = max(1, Int(fps.rounded()))
    let s = Int(Double(frame) / fps)
    let ff = max(0, frame - Int((Double(s) * fps).rounded()))
    return String(format: "%d:%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60, min(ff, f - 1))
}

/// Film-Vorschau ohne eigene Bedienelemente; Klicks gehen an den Rahmen darüber
final class PassivePlayerView: AVPlayerView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Farbraum, in dem der Player Filme mit Rec. 709 anzeigt (CGColorSpace.itur_709 ist dunkler, coreMedia709 gibt es erst ab macOS 15)
let videoSpace: CGColorSpace? = CVImageBufferCreateColorSpaceFromAttachments([
    kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
    kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
    kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2] as CFDictionary)?.takeRetainedValue()

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = PassivePlayerView()
        v.controlsStyle = .none
        v.videoGravity = .resizeAspect
        v.player = player
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}

/// Kino-Look (Teal & Orange) für einen Farbwert im Videosignal 0…1. Dieselbe Rechnung steht im Vorschau-Kernel.
/// Schwarz und Weiß bleiben neutral; Hauttöne (Farbton um 25°) bekommen kein zusätzliches Orange, nur etwas Licht.
func lookRGB(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> (Double, Double, Double) {
    let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
    let mx = max(r, g, b), mn = min(r, g, b)
    let sat = mx > 0 ? (mx - mn) / mx : 0
    var h = 0.0
    if mx > mn {
        if mx == r { h = (g - b) / (mx - mn); h = h - 6 * (h / 6).rounded(.down) }
        else if mx == g { h = (b - r) / (mx - mn) + 2 }
        else { h = (r - g) / (mx - mn) + 4 }
        h *= 60
        if h < 0 { h += 360 }
    }
    let dh = min(abs(h - 25), 360 - abs(h - 25))
    let st = min(1, max(0, (sat - 0.6) / 0.2)), soft = 1 - 0.5 * st * st * (3 - 2 * st)
    let skin = max(0, 1 - dh / 30) * min(1, sat / 0.25) * soft
    let ws = 4 * y * (1 - y) * (1 - y) * 1.7, wh = 4 * y * y * (1 - y) * 1.7
    let k = a * 0.12, p = 1 - 0.8 * skin
    let lift = a * 0.05 * skin * 4 * y * (1 - y)
    var R = r - k * ws + k * wh * p + lift
    var G = g + k * 0.25 * ws + k * 0.2 * wh * p + lift
    var B = b + k * ws - k * wh * p + lift
    let y2 = 0.2126 * R + 0.7152 * G + 0.0722 * B, f = 1 - a * 0.15 * (1 - skin)
    R = y2 + f * (R - y2); G = y2 + f * (G - y2); B = y2 + f * (B - y2)
    return (min(1, max(0, R)), min(1, max(0, G)), min(1, max(0, B)))
}

/// Farbtabelle (.cube, 33³) für FFmpeg lut3d, je Stärke einmal im Cache-Ordner
func lookCubeFile(_ a: Double) -> URL? {
    let pct = Int((a * 100).rounded())
    let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Movie Butler")
    // Formelstand im Namen, damit alte Tabellen nach einer Änderung nicht weiterbenutzt werden
    let url = dir.appendingPathComponent("kinolook2-\(pct).cube")
    if FileManager.default.fileExists(atPath: url.path) { return url }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let n = 33, av = Double(pct) / 100
    var lines = ["TITLE \"Kino-Look \(pct)\"", "LUT_3D_SIZE \(n)", "DOMAIN_MIN 0 0 0", "DOMAIN_MAX 1 1 1"]
    lines.reserveCapacity(n * n * n + 4)
    for bi in 0..<n { for gi in 0..<n { for ri in 0..<n {
        let o = lookRGB(Double(ri) / Double(n - 1), Double(gi) / Double(n - 1), Double(bi) / Double(n - 1), av)
        lines.append(String(format: "%.6f %.6f %.6f", o.0, o.1, o.2))
    } } }
    do { try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
    return url
}

/// Vorschau der Bildregler, rechnet wie FFmpeg im Videosignal (nicht linear) und nur auf der Helligkeit:
/// Sättigung (eq), S-Kurve und Mitten (lutyuv auf Y), Wärme (colorchannelmixer)
let fkColorKernel = CIColorKernel(source: """
vec3 fkLook(vec3 c, float a) {
    float y = dot(c, vec3(0.2126, 0.7152, 0.0722));
    float mx = max(c.r, max(c.g, c.b));
    float mn = min(c.r, min(c.g, c.b));
    float sat = mx > 0.0 ? (mx - mn) / mx : 0.0;
    float h = 0.0;
    if (mx > mn) {
        if (mx == c.r) { h = mod((c.g - c.b) / (mx - mn), 6.0); }
        else if (mx == c.g) { h = (c.b - c.r) / (mx - mn) + 2.0; }
        else { h = (c.r - c.g) / (mx - mn) + 4.0; }
        h = h * 60.0;
        if (h < 0.0) { h = h + 360.0; }
    }
    float dh = min(abs(h - 25.0), 360.0 - abs(h - 25.0));
    float soft = 1.0 - 0.5 * smoothstep(0.6, 0.8, sat);
    float skin = max(0.0, 1.0 - dh / 30.0) * min(1.0, sat / 0.25) * soft;
    float ws = 4.0 * y * (1.0 - y) * (1.0 - y) * 1.7;
    float wh = 4.0 * y * y * (1.0 - y) * 1.7;
    float k = a * 0.12;
    float p = 1.0 - 0.8 * skin;
    float lift = a * 0.05 * skin * 4.0 * y * (1.0 - y);
    vec3 o = c + vec3(-k * ws + k * wh * p, k * 0.25 * ws + k * 0.2 * wh * p, k * ws - k * wh * p) + lift;
    float y2 = dot(o, vec3(0.2126, 0.7152, 0.0722));
    float f = 1.0 - a * 0.15 * (1.0 - skin);
    return clamp(y2 + f * (o - y2), 0.0, 1.0);
}
kernel vec4 fkColor(__sample s, vec3 wb, float sat, float c, float p, float rg, float bg, float look) {
    vec3 x = clamp(clamp(s.rgb, 0.0, 1.0) * wb, 0.0, 1.0);
    float y = dot(x, vec3(0.2126, 0.7152, 0.0722));
    x = y + sat * (x - y);
    float t = clamp(y, 0.0, 1.0);
    float sm = t * t * (3.0 - 2.0 * t);
    float y2 = pow(clamp(t + c * (sm - t), 0.0, 1.0), p);
    x = clamp(x + (y2 - y), 0.0, 1.0);   // FFmpeg schneidet hier beim Wechsel nach RGB ab
    x.r *= rg; x.b *= bg;
    x = clamp(x, 0.0, 1.0);
    if (look > 0.001) { x = fkLook(x, look); }
    return vec4(x, s.a);
}
""")

func previewColor(_ src: CIImage, mids: Double, curve: Double, saturation: Double, warmth: Double, look: Double, white: [Double]? = nil) -> CIImage {
    var i = MediaInfo(); i.mids = mids; i.curve = curve; i.saturation = saturation; i.warmth = warmth
    guard let k = fkColorKernel else { return src }
    let enc = src.applyingFilter("CILinearToSRGBToneCurve")
    guard let out = k.apply(extent: enc.extent, arguments: [enc, CIVector(x: white?[0] ?? 1, y: white?[1] ?? 1, z: white?[2] ?? 1), saturation, i.curveMix, 1 / i.gamma,
                                                            1 + i.warmGain, 1 - i.warmGain, look]) else { return src }
    return out.applyingFilter("CISRGBToneCurveToLinear")
}

/// Bildregler-Werte für den Vorschau-Filter (läuft auf einem anderen Thread)
final class ColorBox {
    private let lock = NSLock()
    private var v = (0.0, 0.0, 1.0, 0.0, 0.0)
    func set(_ b: Double, _ c: Double, _ s: Double, _ w: Double, _ l: Double) { lock.lock(); v = (b, c, s, w, l); lock.unlock() }
    private var wb: [Double]?
    func setWhite(_ g: [Double]?) { lock.lock(); wb = g; lock.unlock() }
    func white() -> [Double]? { lock.lock(); defer { lock.unlock() }; return wb }
    func get() -> (Double, Double, Double, Double, Double) { lock.lock(); defer { lock.unlock() }; return v }
    /// Blende bildgenau wie FFmpegs fade: erstes bzw. letztes Bild des Ausschnitts schwarz,
    /// n Bilder lang (Anfangs-/Endbild, an/aus, Bilder pro Sekunde, Länge in Bildern)
    private var f = (0, 0, false, false, 25.0, 25.0)
    func setFade(_ a: Int, _ b: Int, _ i: Bool, _ o: Bool, _ fps: Double, _ n: Double) { lock.lock(); f = (a, b, i, o, fps, n); lock.unlock() }
    /// Helligkeit 0…1 für das Bild zur Zeit t (1 = keine Blende; außerhalb des Ausschnitts nie)
    private var cutFrames: [ClosedRange<Int>] = []
    func setCuts(_ c: [ClosedRange<Int>]) { lock.lock(); cutFrames = c; lock.unlock() }
    func fade(at t: Double) -> Double {
        lock.lock(); let (a, b, i, o, fps, n) = f; let cf = cutFrames; lock.unlock()
        let fi = Int((t * fps + 0.001).rounded(.down))
        // Bild in einem entfernten Bereich: deutlich dunkler zeigen
        if cf.contains(where: { $0.contains(fi) }) { return 0.3 }
        guard fi >= a && fi <= b, n > 0 else { return 1 }
        var k = 1.0
        // Bilder in entfernten Bereichen zählen nicht mit, wie beim Umwandeln
        func gone(_ x: Int, _ y: Int) -> Int { y < x ? 0 : cf.reduce(0) { $0 + max(0, min($1.upperBound, y) - max($1.lowerBound, x) + 1) } }
        if i { k = min(k, Double(fi - a - gone(a, fi)) / n) }
        if o { k = min(k, Double(b - fi - gone(fi, b)) / n) }
        return max(0, k)
    }
}

/// Eine Anweisung für die ganze Vorschau: Reglerwerte und Umrechnung der Abspielzeit in die Zeit der Originaldatei
final class PreviewInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false, containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let track: CMPersistentTrackID, turn: CGAffineTransform, box: ColorBox, source: (Double) -> Double
    init(_ range: CMTimeRange, _ track: AVAssetTrack, _ box: ColorBox, _ source: @escaping (Double) -> Double) {
        timeRange = range; self.track = track.trackID; turn = track.preferredTransform; self.box = box; self.source = source
        requiredSourceTrackIDs = [NSNumber(value: track.trackID)]
    }
}

/// Bildregler und Blenden für die Vorschau. Eigener Compositor statt applyingCIFiltersWithHandler, weil dort das Farbprofil
/// des Bildes verloren geht: macOS zeigt dieselben Bilddaten dann dunkler an als QuickTime (Fehler bis 1.56.0)
final class PreviewCompositor: NSObject, AVVideoCompositing {
    static let format: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange],
                                        kCVPixelBufferMetalCompatibilityKey as String: true]
    let sourcePixelBufferAttributes: [String: Any]? = PreviewCompositor.format
    let requiredPixelBufferAttributesForRenderContext: [String: Any] = PreviewCompositor.format
    private let queue = DispatchQueue(label: "vorschau", qos: .userInteractive)
    static let context = CIContext(options: [.cacheIntermediates: false])
    func renderContextChanged(_ c: AVVideoCompositionRenderContext) {}

    /// Größe und Bildtakt wie von macOS vorgeschlagen, gezeichnet wird mit diesem Compositor
    static func composition(_ asset: AVAsset, _ box: ColorBox, source: @escaping (Double) -> Double) -> AVMutableVideoComposition? {
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let v = AVMutableVideoComposition(asset: asset, applyingCIFiltersWithHandler: { $0.finish(with: $0.sourceImage, context: nil) })
        let ranges = v.instructions.map(\.timeRange)
        v.customVideoCompositorClass = PreviewCompositor.self
        v.instructions = (ranges.isEmpty ? [CMTimeRange(start: .zero, duration: asset.duration)] : ranges).map { PreviewInstruction($0, track, box, source) }
        return v
    }

    static func colored(_ box: ColorBox) -> Bool {
        let (b, c, s, w, l) = box.get()
        return abs(b) > 0.001 || abs(c) > 0.001 || abs(s - 1) > 0.001 || abs(w) > 0.001 || l > 0.001 || box.white() != nil
    }

    /// Bildregler und Blende (k = Helligkeit 0…1); nil: nichts zu tun
    static func adjust(_ src: CIImage, _ box: ColorBox, _ k: Double) -> CIImage? {
        let on = colored(box)
        guard on || k < 0.999 else { return nil }
        var img = src
        if on { let (b, c, s, w, l) = box.get(); img = previewColor(img, mids: b, curve: c, saturation: s, warmth: w, look: l, white: box.white()) }
        if k < 0.999 {
            // Blende nach Schwarz wie FFmpegs fade, Helligkeit linear im Bildsignal. Core Image rechnet mit linearem Licht,
            // darum vorher umrechnen und danach zurück (bis 1.75.0 war die Blende in der Mitte zu hell)
            let v = CGFloat(max(0, k))
            img = img.applyingFilter("CILinearToSRGBToneCurve").applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: v, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: v, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: v, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)]).applyingFilter("CISRGBToneCurveToLinear")
        }
        return img
    }

    func startRequest(_ req: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let ins = req.videoCompositionInstruction as? PreviewInstruction, let buf = req.sourceFrame(byTrackID: ins.track) else {
                req.finish(with: NSError(domain: tr("Vorschau", "Preview"), code: 1)); return
            }
            let k = ins.box.fade(at: ins.source(req.compositionTime.seconds))
            let size = req.renderContext.size
            let fits = ins.turn.isIdentity && CVPixelBufferGetWidth(buf) == Int(size.width) && CVPixelBufferGetHeight(buf) == Int(size.height)
            // nichts zu tun: Bild unverändert durchreichen
            if !PreviewCompositor.colored(ins.box) && k >= 0.999 && fits { req.finish(withComposedVideoFrame: buf); return }
            guard let out = req.renderContext.newPixelBuffer() else { req.finish(with: NSError(domain: tr("Vorschau", "Preview"), code: 2)); return }
            var img = CIImage(cvPixelBuffer: buf)
            if !fits {
                // Drehung aus der Datei (Handyvideos); Core Image zählt von unten, die Datei von oben
                let flip = CGAffineTransform(scaleX: 1, y: -1)
                img = img.transformed(by: flip.concatenating(ins.turn).concatenating(flip))
                img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
                img = img.transformed(by: CGAffineTransform(scaleX: size.width / img.extent.width, y: size.height / img.extent.height))
            }
            img = PreviewCompositor.adjust(img, ins.box, k) ?? img
            CVBufferPropagateAttachments(buf, out)   // Farbprofil behalten, sonst wird das Bild dunkler angezeigt
            PreviewCompositor.context.render(img, to: out)
            req.finish(withComposedVideoFrame: out)
        }
    }
}

/// Tonblende der Vorschau: Lautstärke am Anfang und Ende eines Bildes wie afade, Bilder in entfernten Bereichen zählen nicht
struct SoundFade {
    var inF = 0, outF = 0, cuts: [ClosedRange<Int>] = [], fadeIn = false, fadeOut = false, n = 1.0
    private func kept(_ f: Int) -> Int { f - inF - cuts.reduce(0) { $0 + max(0, min($1.upperBound, f - 1) - max($1.lowerBound, inF) + 1) } }
    func gain(_ f: Int) -> (Float, Float) {
        guard fadeIn || fadeOut, f >= inF, f <= outF else { return (1, 1) }
        let k = kept(f), total = kept(outF + 1)
        func g(_ k: Int) -> Float { Float(max(0, min(1, fadeIn ? Double(k) / n : 1, fadeOut ? Double(total - k) / n : 1))) }
        return (g(k), g(k + 1))
    }
}

/// Spielt Formate ab, die macOS nicht kennt (MKV, AVI, WMV): FFmpeg liefert laufend verkleinerte Rohbilder und Ton,
/// Apples Synchronizer zeigt beides im richtigen Takt. Es entsteht keine Datei. Bildregler und Blenden wie im Player.
final class StreamPlayer {
    struct Plan {
        var path = "", video = 0, audio: Int?, width = 0, height = 0, fps = 25.0, rate = "25"
        var head = "", hdr = false, chip = false
        var pieces: [EditModel.Piece] = []
        var total: Int { pieces.last.map { $0.at + $0.to - $0.from + 1 } ?? 0 }
    }
    /// ein Start bis zum Anhalten; die Schleifen hören auf, sobald stopped gesetzt ist
    private final class Run {
        let plan: Plan
        private let lock = NSLock()
        private var procs: [Process] = [], off = false
        var videoReady = false, audioReady = false, started = false, waiting = false
        init(_ p: Plan) { plan = p }
        var stopped: Bool { lock.lock(); defer { lock.unlock() }; return off }
        func start(_ args: [String]) -> FileHandle? {
            guard let ffmpeg = Tools.ffmpeg else { return nil }
            let p = Process(), o = Pipe()
            p.executableURL = URL(fileURLWithPath: ffmpeg); p.arguments = ["-hide_banner", "-nostdin", "-v", "error"] + args
            p.standardOutput = o; p.standardError = FileHandle.nullDevice
            lock.lock(); defer { lock.unlock() }
            guard !off, (try? p.run()) != nil else { return nil }
            procs.removeAll { !$0.isRunning }
            procs.append(p)
            return o.fileHandleForReading
        }
        func stop() { lock.lock(); off = true; procs.forEach { if $0.isRunning { kill($0.processIdentifier, SIGKILL) } }; procs = []; lock.unlock() }
    }

    let layer = AVSampleBufferDisplayLayer()
    private let sync = AVSampleBufferRenderSynchronizer(), sound = AVSampleBufferAudioRenderer()
    private let videoQueue = DispatchQueue(label: "strom.bild", qos: .userInteractive), audioQueue = DispatchQueue(label: "strom.ton", qos: .userInteractive)
    private let box: ColorBox
    private var run: Run?, observer: Any?
    private let lock = NSLock()
    private var fadeNow = SoundFade()
    var fade: SoundFade { get { lock.lock(); defer { lock.unlock() }; return fadeNow } set { lock.lock(); fadeNow = newValue; lock.unlock() } }
    /// auf dem Hauptthread: es läuft; gezeigtes Bild (Nummer im gekürzten Film); Ende erreicht; nichts zu lesen
    var onStart: () -> Void = {}, onFrame: (Int) -> Void = { _ in }, onEnd: () -> Void = {}, onFail: () -> Void = {}
    /// nur für den Test
    var tapVideo: ((Int, CVPixelBuffer, Double) -> Void)?, tapAudio: ((Int, [Float]) -> Void)?
    private(set) var dropped = 0, waits = 0
    var volume: Float { get { sound.volume } set { sound.volume = newValue } }
    static let rate = 48000

    init(_ box: ColorBox) {
        self.box = box
        layer.videoGravity = .resize
        sync.addRenderer(layer.sampleBufferRenderer)
        sync.addRenderer(sound)
        observer = sync.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 50), queue: .main) { [weak self] t in
            guard let self, let r = self.run, r.started, self.sync.rate > 0 else { return }
            let f = Int(t.seconds * r.plan.fps + 0.001)
            if f >= r.plan.total { self.onEnd() } else if f >= 0 { self.onFrame(f) }
        }
    }
    deinit { run?.stop(); if let o = observer { sync.removeTimeObserver(o) } }

    private var clock: Double { CMTimebaseGetTime(sync.timebase).seconds }

    func play(_ plan: Plan) {
        stop()
        let r = Run(plan)
        run = r; dropped = 0; waits = 0
        r.audioReady = plan.audio == nil
        sync.setRate(0, time: .zero)
        videoQueue.async { [weak self] in self?.pumpVideo(r) }
        if plan.audio != nil { audioQueue.async { [weak self] in self?.pumpAudio(r) } }
    }

    func stop() {
        run?.stop(); run = nil
        sync.setRate(0, time: sync.currentTime())
        sound.flush()
    }

    private func ready(_ r: Run, video: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.run === r, !r.started else { return }
            if video { r.videoReady = true } else { r.audioReady = true }
            guard r.videoReady, r.audioReady else { return }
            r.started = true
            self.sync.setRate(1, time: .zero)
            self.onStart()
        }
    }

    private static func fill(_ h: FileHandle, _ p: UnsafeMutableRawPointer, _ n: Int) -> Int {
        var got = 0
        while got < n {
            let k = read(h.fileDescriptor, p + got, n - got)
            if k > 0 { got += k } else if k < 0 && errno == EINTR { continue } else { break }
        }
        return got
    }

    private func open(_ r: Run, _ k: Int, hdr: Bool, chip: Bool) -> FileHandle? {
        let p = r.plan, x = p.pieces[k], n = x.to - x.from + 1
        let vf = (hdr ? MediaInfo.hdrFilters.joined(separator: ",") + "," : "") + p.head
            + "scale=\(p.width):\(p.height):out_color_matrix=bt709:out_range=tv,setsar=1,format=nv12,setpts=PTS-STARTPTS,fps=\(p.rate)"
        return r.start((hdr ? MediaInfo.hdrInput : chip ? ["-hwaccel", "videotoolbox"] : [])
            + ["-ss", String(format: "%.4f", max(0, (Double(x.from) - 0.5) / p.fps)), "-i", p.path, "-map", "0:\(p.video)", "-vf", vf,
               "-frames:v", "\(n)", "-f", "rawvideo", "-"])
    }

    private func pumpVideo(_ r: Run) {
        let p = r.plan, w = p.width, h = p.height, size = w * h * 3 / 2
        guard !r.stopped else { return }
        let show = layer.sampleBufferRenderer
        show.flush()
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferWidthKey: w,
                                           kCVPixelBufferHeightKey: h, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pool)
        guard let pool else { return }
        func buffer() -> CVPixelBuffer? {
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
            if let b {
                CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            }
            return b
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 64)
        defer { raw.deallocate() }
        var hdr = p.hdr, chip = p.chip, any = false
        // das nächste Stück läuft schon an, während das laufende gezeigt wird: so entsteht am Schnitt keine Pause
        var next = open(r, 0, hdr: hdr, chip: chip)
        for k in p.pieces.indices {
            var src = next
            next = k + 1 < p.pieces.count ? open(r, k + 1, hdr: hdr, chip: chip) : nil
            var i = 0
            while !r.stopped {
                guard let s = src else { break }
                if StreamPlayer.fill(s, raw, size) < size {
                    // der Apple-Chip kann diesen Film nicht entpacken: ohne ihn (HDR dann ohne Umrechnung)
                    if !any && (hdr || chip) && !r.stopped {
                        hdr = false; chip = false
                        src = open(r, k, hdr: false, chip: false)
                        next = k + 1 < p.pieces.count ? open(r, k + 1, hdr: false, chip: false) : nil
                        continue
                    }
                    break
                }
                let f = p.pieces[k].at + i, t = Double(f) / p.fps
                i += 1
                // zu spät: Bild auslassen; weit zurück: Uhr anhalten, bis es wieder reicht
                if any && r.started {
                    let late = clock - t
                    if late > 0.7 && !r.waiting { r.waiting = true; waits += 1; sync.setRate(0, time: sync.currentTime()) }
                    if late > 1 / p.fps { dropped += 1; continue }
                    if r.waiting && !r.stopped { r.waiting = false; DispatchQueue.main.async { [weak self] in if let self, self.run === r { self.sync.rate = 1 } } }
                }
                while !r.stopped && (!show.isReadyForMoreMediaData || t > (r.started ? clock : 0) + 0.3) { usleep(3000) }
                guard !r.stopped, var pic = buffer() else { break }
                CVPixelBufferLockBaseAddress(pic, [])
                for (plane, rows, from) in [(0, h, 0), (1, h / 2, w * h)] {
                    guard let to = CVPixelBufferGetBaseAddressOfPlane(pic, plane) else { continue }
                    let step = CVPixelBufferGetBytesPerRowOfPlane(pic, plane)
                    for y in 0..<rows { memcpy(to + y * step, raw + from + y * w, w) }
                }
                CVPixelBufferUnlockBaseAddress(pic, [])
                let fadeK = box.fade(at: (Double(EditModel.sourceFrame(f, p.pieces)) + 0.01) / p.fps)
                if let img = PreviewCompositor.adjust(CIImage(cvPixelBuffer: pic), box, fadeK), let out = buffer() {
                    PreviewCompositor.context.render(img, to: out)
                    pic = out
                }
                var desc: CMVideoFormatDescription?, sample: CMSampleBuffer?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pic, formatDescriptionOut: &desc)
                var time = CMSampleTimingInfo(duration: CMTime(seconds: 1 / p.fps, preferredTimescale: 90000), presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 90000), decodeTimeStamp: .invalid)
                if let desc { CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pic, formatDescription: desc, sampleTiming: &time, sampleBufferOut: &sample) }
                if let sample, !r.stopped { show.enqueue(sample); tapVideo?(f, pic, r.started ? t - clock : 0) }
                if !any { any = true; ready(r, video: true) }
            }
            if r.stopped { return }
        }
        if !any { DispatchQueue.main.async { [weak self] in if let self, self.run === r { self.stop(); self.onFail() } } }
    }

    private func pumpAudio(_ r: Run) {
        guard let stream = r.plan.audio, !r.stopped else { return }
        let p = r.plan, hz = Double(StreamPlayer.rate), chunk = 2400
        var fmt = AudioStreamBasicDescription(mSampleRate: hz, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &fmt, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
        func open(_ k: Int) -> FileHandle? {
            let x = p.pieces[k], len = Double(x.to - x.from + 1) / p.fps
            return r.start(["-ss", String(format: "%.4f", Double(x.from) / p.fps), "-i", p.path, "-map", "0:\(stream)",
                            "-af", "aresample=\(StreamPlayer.rate):async=1:first_pts=0,aformat=channel_layouts=stereo,apad,atrim=end=" + String(format: "%.4f", len), "-f", "f32le", "-"])
        }
        var buf = [Float](repeating: 0, count: chunk * 2), told = false
        var next = open(0)
        for k in p.pieces.indices {
            let src = next
            next = k + 1 < p.pieces.count ? open(k + 1) : nil
            var at = Int((Double(p.pieces[k].at) / p.fps * hz).rounded())
            while !r.stopped, let s = src {
                let got = buf.withUnsafeMutableBytes { StreamPlayer.fill(s, $0.baseAddress!, $0.count) } / 8
                guard got > 0 else { break }
                let t = Double(at) / hz
                while !r.stopped && (!sound.isReadyForMoreMediaData || t > (r.started ? clock : 0) + 0.6) { usleep(5000) }
                guard !r.stopped else { return }
                // Tonblende, innerhalb eines Bildes gleichmäßig
                let fade = self.fade
                if fade.fadeIn || fade.fadeOut {
                    var last = -1, g: (Float, Float) = (1, 1)
                    for n in 0..<got {
                        let x = Double(at + n) / hz * p.fps, f = Int(x)
                        if f != last { last = f; g = fade.gain(EditModel.sourceFrame(f, p.pieces)) }
                        let v = g.0 + (g.1 - g.0) * Float(x - Double(f))
                        buf[2 * n] *= v; buf[2 * n + 1] *= v
                    }
                }
                var block: CMBlockBuffer?, sample: CMSampleBuffer?
                CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: got * 8, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: got * 8, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                if let block, let desc {
                    _ = buf.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: got * 8) }
                    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: desc, sampleCount: got,
                                                                         presentationTimeStamp: CMTime(value: Int64(at), timescale: Int32(StreamPlayer.rate)), packetDescriptions: nil, sampleBufferOut: &sample)
                }
                if let sample { sound.enqueue(sample) }
                tapAudio?(at, Array(buf[0..<(got * 2)]))
                at += got
                if !told && t > 0.15 { told = true; ready(r, video: false) }
            }
            if r.stopped { return }
        }
        if !told { ready(r, video: false) }
    }
}

struct StreamSurface: NSViewRepresentable {
    let stream: StreamPlayer
    final class Host: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); layer?.sublayers?.first?.frame = bounds; CATransaction.commit() }
    }
    func makeNSView(context: Context) -> NSView {
        let v = Host()
        v.wantsLayer = true
        v.layer?.addSublayer(stream.layer)
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

/// Ton beim Springen und Ziehen: spielt ein kurzes Stück ab dem angezeigten Bild, damit man nach Gehör schneiden kann.
/// Der Ton kommt über FFmpeg (geht auch bei MKV) in Stücken von 12 Sekunden, darum klingt es beim Weiterspringen sofort.
final class SkimSound {
    static let rate = 48000
    let path: String, stream: Int
    private let load = DispatchQueue(label: "skim", qos: .userInteractive)
    private var from = 0.0, pcm: [Float] = []          // geladener Ausschnitt, Stereo abwechselnd
    private var want: (t: Double, len: Double, at: Date)?
    private var loading = false, closed = false, atEnd = false
    private var idle: DispatchWorkItem?

    private struct Voice { var data: [Float]; var pos = 0; var out = -1 }   // out: Samples bis zum Verstummen, -1 = läuft
    private var voices: [Voice] = []
    private let lock = NSLock()
    private static let ramp = 144                      // 3 ms auf- und zublenden, damit nichts knackt
    private var engine: AVAudioEngine?

    init(path: String, stream: Int) { self.path = path; self.stream = stream }

    func play(_ t: Double, _ len: Double) {
        want = (t, len, Date())
        let end = from + Double(pcm.count / 2) / Double(SkimSound.rate)
        if !pcm.isEmpty, t >= from, t + len <= end || atEnd {
            fire()
            // rechtzeitig nachladen, bevor der Rand erreicht ist
            if (t - from < 2 && from > 0) || (end - t < 3 && !atEnd) { fetch(t) }
        } else { fetch(t) }
    }

    private func fetch(_ t: Double) {
        guard !loading, !closed, let ffmpeg = Tools.ffmpeg else { return }
        loading = true
        let a = max(0, t - 5), path = path, stream = stream
        load.async { [weak self] in
            let p = Process(); p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-hide_banner", "-nostdin", "-v", "error", "-ss", String(format: "%.4f", a), "-t", "12", "-i", path, "-map", "0:\(stream)",
                           "-af", "aresample=\(SkimSound.rate):async=1:first_pts=0", "-ac", "2", "-f", "f32le", "-"]
            let o = Pipe(); p.standardOutput = o; p.standardError = FileHandle.nullDevice
            var d = Data()
            if (try? p.run()) != nil { d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit() }
            var f = [Float](repeating: 0, count: d.count / 4)
            _ = f.withUnsafeMutableBytes { d.copyBytes(to: $0) }
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.loading = false; self.from = a; self.pcm = f
                self.atEnd = f.count / 2 < 11 * SkimSound.rate   // Dateiende erreicht, dahinter kommt nichts mehr
                guard let w = self.want, !f.isEmpty else { return }
                let end = a + Double(f.count / 2) / Double(SkimSound.rate)
                if w.t < a || w.t > end { if w.t < a || !self.atEnd { self.fetch(w.t) } }   // inzwischen weitergesprungen
                else if Date().timeIntervalSince(w.at) < 0.6 { self.fire() }
            }
        }
    }

    /// das gewünschte Stück hörbar machen, ein noch klingendes wird kurz ausgeblendet
    private func fire() {
        guard let w = want else { return }
        want = nil
        let i = max(0, Int(((w.t - from) * Double(SkimSound.rate)).rounded())) * 2, j = min(pcm.count, i + Int(w.len * Double(SkimSound.rate)) * 2)
        guard i < j else { return }
        lock.lock()
        for k in voices.indices where voices[k].out < 0 { voices[k].out = SkimSound.ramp }
        voices.append(Voice(data: Array(pcm[i..<j])))
        lock.unlock()
        start()
    }

    /// n Bilder Stereo mischen (wird vom Audiosystem aufgerufen, im Test direkt)
    func render(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        for k in 0..<n { l[k] = 0; r[k] = 0 }
        lock.lock(); defer { lock.unlock() }
        for v in voices.indices {
            let total = voices[v].data.count / 2
            for k in 0..<n {
                let p = voices[v].pos
                if p >= total || voices[v].out == 0 { voices[v].pos = total; break }
                var g = Float(min(p, total - 1 - p, SkimSound.ramp)) / Float(SkimSound.ramp)
                if voices[v].out > 0 { g *= Float(voices[v].out) / Float(SkimSound.ramp); voices[v].out -= 1 }
                l[k] += voices[v].data[2 * p] * g; r[k] += voices[v].data[2 * p + 1] * g
                voices[v].pos = p + 1
            }
        }
        voices.removeAll { $0.pos >= $0.data.count / 2 }
    }

    private func start() {
        if engine == nil {
            let e = AVAudioEngine(), f = AVAudioFormat(standardFormatWithSampleRate: Double(SkimSound.rate), channels: 2)!
            let n = AVAudioSourceNode(format: f) { [weak self] _, _, frames, list in
                let b = UnsafeMutableAudioBufferListPointer(list)
                guard b.count > 1, let l = b[0].mData?.assumingMemoryBound(to: Float.self), let r = b[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                if let self { self.render(l, r, Int(frames)) } else { for k in 0..<Int(frames) { l[k] = 0; r[k] = 0 } }
                return noErr
            }
            e.attach(n); e.connect(n, to: e.mainMixerNode, format: f)
            engine = e
        }
        // nach einem Wechsel des Ausgabegeräts steht die Engine und startet hier neu
        if engine?.isRunning == false { do { try engine?.start() } catch { log("Ton beim Springen: \(error.localizedDescription)"); engine = nil } }
        idle?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.engine?.pause() }   // im Ruhezustand keinen Strom verbrauchen
        idle = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    func hush() {
        want = nil
        lock.lock(); for k in voices.indices where voices[k].out < 0 { voices[k].out = SkimSound.ramp }; lock.unlock()
    }
    func close() { closed = true; hush(); idle?.cancel(); engine?.stop(); engine = nil }
}

final class EditModel: ObservableObject {
    let job: Job
    let info: MediaInfo
    let fps: Double
    let frames: Int
    let vw: Double, vh: Double
    let player: AVPlayer?
    let urlAsset: AVURLAsset
    /// für Formate, die macOS nicht abspielen kann (z. B. MKV): Standbilder über ffmpeg
    @Published var still: NSImage?
    @Published var cur = 0 { didSet { if !playing { if starting { stream.stop(); starting = false }; show() } } }
    @Published var inF = 0 { didSet { fadeChanged() } }
    @Published var outF = 0 { didSet { fadeChanged() } }
    @Published var fadeIn = false { didSet { fadeChanged(); colorChanged() } }
    @Published var fadeSeconds = 1.0 { didSet { fadeChanged(); colorChanged() } }
    /// entfernte Bereiche in Bildnummern (beide Enden gehören dazu), sortiert, ohne Überlappung
    @Published var cuts: [ClosedRange<Int>] = [] { didSet {
        colors.setCuts(cuts); fadeChanged(); colorChanged()
        if let c = selectedCut, !cuts.contains(c) { selectedCut = nil }
        if playing && !jumping && !usingCut { armStop() }
        cutsChanged()
    } }
    /// in der Liste markierter Bereich: I, O, ⇧I und ⇧O beziehen sich dann auf ihn statt auf den ganzen Film
    @Published var selectedCut: ClosedRange<Int>?
    func clickCut(_ r: ClosedRange<Int>) { selectedCut = selectedCut == r ? nil : r }
    /// Anfang und Ende, die gerade gemeint sind
    var markIn: Int { selectedCut?.lowerBound ?? inF }
    var markOut: Int { selectedCut?.upperBound ?? outF }
    private func changeCut(_ old: ClosedRange<Int>, to new: ClosedRange<Int>) {
        // nie über einen anderen Bereich hinweg, sonst ginge der Film dazwischen verloren
        guard !cuts.contains(where: { $0 != old && $0.overlaps(new) }) else {
            note = tr("Überschneidet einen anderen Bereich, nichts geändert.", "Overlaps another section, nothing changed.")
            return
        }
        let list = EditModel.merge(cuts.filter { $0 != old } + [new])
        cuts = list
        selectedCut = list.first { $0.contains(new.lowerBound) }
        note = tr("Bereich geändert: \(timecode(new.lowerBound, fps)) bis \(timecode(new.upperBound, fps)).", "Section changed: \(timecode(new.lowerBound, fps)) to \(timecode(new.upperBound, fps)).")
    }
    @Published var fadeOut = false { didSet { fadeChanged(); colorChanged() } }
    @Published var crop: CGRect
    /// Rückmeldung direkt unter dem Knopf „Ränder erkennen“
    @Published var barsNote = ""
    @Published var searchingBars = false
    /// Reiter der rechten Spalte: 0 Zuschnitt, 1 Farbe, 2 Schnitt
    @Published var tab = 0 { didSet { if tab != 1 { picking = false } } }
    @Published var showKeys = false
    /// Lupe: welcher Anfasspunkt gerade gezogen wird, und das aktuelle Bild in voller Auflösung
    @Published var activeEdge = ""
    /// Stelle entlang der Kante in Bildpunkten (x bei oben/unten, y bei links/rechts), nil = Anfasspunkt
    @Published var loupeAt: Double?
    /// Lupe nur, solange mit gedrückter Maustaste gezogen wird
    var loupeEdge: String { activeEdge }
    /// Falls macOS das Ende eines Zugs nicht gemeldet hat (z. B. Programmwechsel dabei): beim nächsten Mauskontakt aufräumen
    func endLostDrag() {
        guard dragStart != nil, NSEvent.pressedMouseButtons == 0 else { return }
        dragStart = nil; dragMode = ""; activeEdge = ""
    }
    @Published var fullFrame: CGImage?
    private var fullFrameAt = -1
    private let frameQueue = DispatchQueue(label: "lupe")
    @Published var ratio = 0.0
    /// Lage im Reiter Zuschnitt: 0 Querformat, 1 Quadrat, 2 Hochformat (nur, welche Formate angeboten werden)
    @Published var shape = 0
    static let shapes: [[(String, Double)]] = [
        [(tr("Frei", "Free"), 0), ("4:3", 4.0 / 3), ("3:2", 1.5), ("16:9", 16.0 / 9), (tr("1,85:1", "1.85:1"), 1.85), (tr("2,39:1", "2.39:1"), 2.39)],
        [],   // Quadrat ist immer 1:1, keine Auswahl nötig
        [(tr("Frei", "Free"), 0), ("9:16", 9.0 / 16), ("4:5", 0.8), ("3:4", 0.75), ("2:3", 2.0 / 3)]]
    /// Lage passend zum aktuellen Ausschnitt
    func shapeFromCrop() {
        let r = crop.width / max(1, crop.height)
        shape = abs(r - 1) <= 0.01 ? 1 : r < 1 ? 2 : 0
        if shape == 1 { ratio = 1 }
    }
    /// Quadrat setzt den Rahmen sofort auf 1:1. Quer- und Hochformat zeigen nur die passenden Formate,
    /// der Rahmen bleibt, bis eins gewählt wird
    func setShape(_ n: Int) {
        shape = n
        if n == 1 { setRatio(1) } else { ratio = 0 }
    }
    /// Bild ohne die gefundenen schwarzen Ränder; neue Formate werden hier eingepasst statt ins ganze Bild
    var picture: CGRect?
    /// Verzerrung, falls auf das volle Format gestreckt würde
    var forcedStretch: Double {
        var i = info
        i.maxH = exactH; i.manualCrop = cropIsFull ? nil : evenCrop; i.exactKeepAspect = false
        return i.stretchPercent
    }
    /// Zielformat beim Strecken
    var stretchTarget: String {
        var i = info
        i.manualCrop = cropIsFull ? nil : evenCrop
        return i.square ? "1:1" : i.portrait ? "9:16" : "16:9"
    }
    /// große Abweichung (z. B. 4:5, CinemaScope): Einpassen vorschlagen, damit nichts ungewollt verzerrt wird
    func suggestKeep() { if forcedStretch > 10 { exactKeep = true } }
    @Published var exact = false
    /// Zielhöhe für die feste Ausgabegröße (720, 1080, 2160)
    @Published var exactH = 1080
    /// true: Höhe folgt dem Ausschnitt (CinemaScope), false: genau 16:9, notfalls gestreckt
    @Published var exactKeep = false
    /// Bildregler; die Vorschau zeigt sie sofort
    @Published var bright = 0.0 { didSet { colorChanged() } }
    @Published var contr = 0.0 { didSet { colorChanged() } }
    @Published var satur = 1.0 { didSet { colorChanged() } }
    @Published var warm = 0.0 { didSet { colorChanged() } }
    @Published var cine = 0.0 { didSet { colorChanged() } }
    /// Weißabgleich (R, G, B bei 100 %, leer = keiner) und Stärke
    @Published var white: [Double] = [] { didSet { colorChanged() } }
    @Published var whiteMix = 1.0 { didSet { colorChanged() } }
    /// Filter: Zeilensprung (0 automatisch, 1 an, 2 aus), Entrauschen 0…3, Schärfen 0…3
    @Published var deint = 0
    @Published var denoise = 0
    @Published var sharpen = 0.0
    func resetFilters() { deint = 0; denoise = 0; sharpen = 0 }

    // MARK: Standbild mit der echten Filterkette
    // Entrauschen, Schärfen und Zeilensprung rechnet FFmpeg wie beim Export, sobald der Film steht

    /// 200 %: ein Bildpunkt des fertigen Films = 2 × 2 Bildpunkte des Monitors
    @Published var zoom = false { didSet { if zoom { zoomAt = CGPoint(x: crop.midX, y: crop.midY) } } }
    @Published var zoomAt = CGPoint.zero
    var zoomFrom: CGPoint?
    struct Filtered { var image: CGImage, frame: Int, crop: CGRect }
    @Published var filtered: Filtered?
    private var filterKey = "", filterRequest = 0
    private var filterCache: [(String, Filtered)] = []
    private let filterQueue = DispatchQueue(label: "filterbild")
    private var filterWatch: AnyCancellable?

    /// Einstellungen für ein einzelnes Bild: ohne Schnitt, Blenden und Entfernen doppelter Bilder
    var previewInfo: MediaInfo {
        var i = info
        i.maxH = exact ? exactH : job.maxHeight
        i.manualCrop = cropIsFull ? nil : evenCrop
        i.exactSize = exact; i.exactKeepAspect = exactKeep
        i.cuts = []; i.trimIn = 0; i.trimOut = 0; i.fadeIn = false; i.fadeOut = false; i.dedupe = false
        i.mids = 0; i.curve = 0; i.saturation = 1; i.warmth = 0; i.look = 0; i.white = []
        i.deint = 2; i.denoise = 0; i.sharpen = 0
        if !showOriginal {
            i.mids = bright; i.curve = contr; i.saturation = satur; i.warmth = warm; i.look = cine; i.white = white; i.whiteMix = whiteMix
            i.deint = deint; i.denoise = denoise; i.sharpen = sharpen
        }
        return i
    }
    var filtersOn: Bool { !showOriginal && (denoise > 0 || sharpen > 0.001 || deint == 1 || (deint == 0 && info.interlaced)) }
    /// im Reiter Zuschnitt und beim Abspielen nie; in einer Blende zeigt der Player das abgedunkelte Bild
    var wantsFiltered: Bool {
        tab != 0 && !playing && (zoom || filtersOn) && colors.fade(at: (Double(cur) + 0.5) / fps) > 0.999
    }
    var outWidth: Double { Double(previewInfo.outSize.0) }

    func refreshFiltered() {
        guard wantsFiltered, let ffmpeg = Tools.ffmpeg else { filterKey = ""; return }
        let i = previewInfo, f = cur, c = i.manualCrop.map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) } ?? CGRect(x: 0, y: 0, width: vw, height: vh)
        let chain = i.mainFilters.joined(separator: ",")
        let key = "\(f)|" + chain
        guard key != filterKey else { return }
        filterKey = key
        filterRequest += 1
        if let hit = filterCache.first(where: { $0.0 == key }) { filtered = hit.1; return }
        // Vorlauf, damit Entrauschen und Zeilensprung wie im laufenden Film arbeiten
        let lead = min(f, i.denoise > 0 ? 8 : i.useDeint ? 2 : 0), nth = lead * (i.deint == 1 ? 2 : 1)
        // Farbmatrix: ohne Angabe im Film gilt ab 720 Zeilen 709, darunter 601 (wie AVFoundation)
        let tail = ",select='gte(n,\(nth))',scale=out_range=full" + (i.hdr ? ":in_color_matrix=bt709" : "") + ",format=rgb24"
        let vf = (i.hdr ? MediaInfo.hdrFilters.joined(separator: ",") + "," : "") + chain + tail
        let req = filterRequest, src = job.source.path
        let start = max(0, (Double(f - lead) - 0.5) / fps)
        filterQueue.async { [weak self] in
            guard let self, req == self.filterRequest else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-hide_banner", "-nostdin", "-v", "error"] + (i.hdr ? MediaInfo.hdrInput : []) + ["-ss", String(format: "%.4f", start), "-i", src,
                           "-map", "0:\(i.videoIndex)", "-vf", vf, "-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "-compression_level", "1", "-"]
            let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            // gleicher Farbraum wie das Bild im Player, sonst ändert sich die Helligkeit beim Umschalten
            guard let s = CGImageSourceCreateWithData(data as CFData, nil), let raw = CGImageSourceCreateImageAtIndex(s, 0, nil),
                  let space = videoSpace, let img = raw.copy(colorSpace: space) else { return }
            DispatchQueue.main.async {
                let new = Filtered(image: img, frame: f, crop: c)
                self.filterCache.append((key, new))
                if self.filterCache.count > 6 { self.filterCache.removeFirst() }
                if req == self.filterRequest { self.filtered = new }
            }
        }
    }
    /// Pipette ist aktiv: der nächste Klick ins Bild wählt die neutrale Stelle
    @Published var picking = false
    private var pickAt: CGPoint?

    func startPicking() {
        if picking { picking = false; return }
        if playing { togglePlay() }
        note = ""; pickAt = nil; picking = true
        loadFullFrame()
    }

    /// p in Bildpunkten des Originals; das Bild ohne Regler wird bei Bedarf noch geladen
    func pick(_ p: CGPoint) {
        guard picking, crop.contains(p) else { return }
        guard let img = fullFrame, fullFrameAt == cur else { pickAt = p; loadFullFrame(); return }
        pickAt = nil
        guard let c = EditModel.average(img, at: CGPoint(x: p.x / vw, y: p.y / vh), hdr: info.hdr) else { note = tr("Farbe nicht lesbar.", "Color can’t be read."); return }
        let w = MediaInfo.whiteBalance(c.0, c.1, c.2)
        guard w.hint.isEmpty else { note = w.hint; return }   // Pipette bleibt aktiv für den nächsten Versuch
        picking = false; note = ""
        if showOriginal { showOriginal = false }
        whiteMix = 1; white = w.gains
    }

    /// Mittelwert einer kleinen Fläche (1 % der Bildbreite) im Videosignal 0…1; at in Anteilen 0…1, von oben links
    static func average(_ img: CGImage, at: CGPoint, hdr: Bool) -> (Double, Double, Double)? {
        let n = max(5, img.width / 100)
        let box = CGRect(x: Int(at.x * Double(img.width)) - n / 2, y: Int(at.y * Double(img.height)) - n / 2, width: n, height: n)
            .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        // im Farbraum des Bildes zeichnen, damit die Werte des Videosignals unverändert bleiben; HDR wird umgerechnet
        let own = img.colorSpace.flatMap { $0.model == .rgb && !hdr ? $0 : nil }
        guard !box.isEmpty, let part = img.cropping(to: box), let space = own ?? CGColorSpace(name: CGColorSpace.itur_709),
              let ctx = CGContext(data: nil, width: part.width, height: part.height, bitsPerComponent: 8, bytesPerRow: part.width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        guard let d = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var s = (0.0, 0.0, 0.0), k = part.width * part.height
        for i in 0..<k { s.0 += Double(d[4 * i]); s.1 += Double(d[4 * i + 1]); s.2 += Double(d[4 * i + 2]) }
        k *= 255
        return (s.0 / Double(k), s.1 / Double(k), s.2 / Double(k))
    }
    /// Vorher/Nachher: true zeigt in der Vorschau das Original ohne alle Bildregler (Einstellungen bleiben)
    @Published var showOriginal = false { didSet { colorChanged() } }
    private let colors = ColorBox()
    @Published var playing = false
    /// beim Start vor dem Endpunkt: dort anhalten; ab dem Endpunkt gestartet: weiterlaufen (Übergang prüfen)
    var stopAtOut = true
    /// Schalter neben Play: entfernte Bereiche beim Abspielen überspringen (gilt nur für die Vorschau, beim Öffnen immer an)
    @Published var skipCuts = true {
        didSet {
            guard skipCuts != oldValue, playing else { return }
            // läuft gerade: an derselben Stelle mit der neuen Einstellung weiter
            togglePlay(); togglePlay()
        }
    }
    /// Bereiche, die beim Abspielen übersprungen werden
    private var skipped: [ClosedRange<Int>] { skipCuts ? cuts : [] }
    @Published var dragMode = ""
    @Published var note = ""
    private var timeObserver: Any?
    /// Zustand während des Ziehens (Rahmen bzw. Zeitleiste)
    var dragStart: CGRect?
    var barTarget = ""
    private var stillRequest = 0
    private let stillQueue = DispatchQueue(label: "standbild")

    init(job: Job) {
        self.job = job
        let i = job.info!
        info = i
        fps = i.fps > 0 ? i.fps : 25
        frames = max(1, Int((i.duration * fps).rounded()))
        vw = Double(i.width); vh = Double(i.height)
        let asset = AVURLAsset(url: job.source)
        urlAsset = asset
        player = asset.isPlayable ? AVPlayer(playerItem: AVPlayerItem(asset: asset)) : nil
        if let c = i.manualCrop {
            crop = CGRect(x: c.x, y: c.y, width: c.w, height: c.h)
        } else {
            crop = CGRect(x: 0, y: 0, width: Double(i.width), height: Double(i.height))
        }
        exact = i.exactSize
        exactH = job.maxHeight > 0 ? job.maxHeight : 1080
        exactKeep = i.exactKeepAspect
        bright = i.mids; contr = i.curve; satur = i.saturation; warm = i.warmth
        cine = i.look
        white = i.white; whiteMix = i.whiteMix
        deint = i.deint; denoise = i.denoise; sharpen = i.sharpen
        filterWatch = objectWillChange.throttle(for: .milliseconds(80), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshFiltered() } }
        colors.setWhite(i.whiteGains)
        colors.set(i.mids, i.curve, i.saturation, i.warmth, i.look)
        fadeIn = i.fadeIn; fadeOut = i.fadeOut
        fadeSeconds = sharedQueue.fadeSeconds
        cuts = EditModel.merge(i.cuts.compactMap { c -> ClosedRange<Int>? in
            let a = max(0, Int((c.0 * fps).rounded())), b = min(frames - 1, Int((c.1 * fps).rounded()) - 1)
            return b >= a ? a...b : nil
        })
        colors.setCuts(cuts)
        inF = Int((i.trimIn * fps).rounded())
        outF = i.trimOut > 0 ? min(frames - 1, Int((i.trimOut * fps).rounded()) - 1) : frames - 1
        if let item = player?.currentItem {
            item.videoComposition = PreviewCompositor.composition(asset, colors) { $0 }
        }
        if let p = player {
            p.isMuted = false
            timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 50), queue: .main) { [weak self] t in
                guard let self, self.playing, !self.usingCut, !self.jumping else { return }
                let f = min(self.frames - 1, Int(t.seconds * self.fps))
                if self.skipped.contains(where: { $0.contains(f) }) || (self.stopAtOut && f >= self.outF) || f >= self.frames - 1 {
                    self.reachedStop(f)
                } else { self.cur = f }
            }
            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main) { [weak self] _ in
                guard let self, self.playing, !self.usingCut, !self.jumping else { return }
                self.reachedStop(self.stopFrame ?? self.frames - 1)
            }
        }
        // im init laufen die didSet-Beobachter nicht: Blende für die Vorschau hier setzen
        fadeChanged()
        shapeFromCrop()
        cutsChanged()
        lastSaved = snapshot()
        opened = lastSaved
        undoWatch = objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.record() }
        DispatchQueue.main.async { self.show() }
    }

    // MARK: Nahtlos über entfernte Bereiche abspielen

    /// Zweiter Player mit dem schon geschnittenen Film (nur eine Abspielliste, keine neue Datei). Er liegt über dem normalen
    /// und ist nur beim Abspielen über einen Schnitt zu sehen: Springen im normalen Player würde am Schnitt kurz anhalten
    let cutPlayer = AVPlayer()
    @Published var showCut = false
    private var usingCut = false
    private var cutRun = 0
    /// behaltene Stücke in Bildnummern: von, bis (gehört dazu), erste Bildnummer im geschnittenen Film
    struct Piece { let from: Int, to: Int, at: Int }
    private var pieces: [Piece] = []
    private var cutObserver: Any?
    private var cutEnd: NSObjectProtocol?
    private var prepareRun = 0

    static func sourceFrame(_ f: Int, _ p: [Piece]) -> Int {
        guard let x = p.last(where: { $0.at <= f }) ?? p.first else { return f }
        return min(x.to, x.from + max(0, f - x.at))
    }
    private func cutFrame(_ src: Int) -> Int {
        guard let x = pieces.last(where: { $0.from <= src }) ?? pieces.first else { return src }
        return x.at + min(max(0, src - x.from), x.to - x.from)
    }
    private func frameTime(_ quarter: Int) -> CMTime {
        let den = info.fpsDen > 0 ? info.fpsDen : 1, num = info.fpsNum > 0 ? info.fpsNum : Int(fps.rounded())
        return CMTime(value: Int64(quarter) * Int64(den), timescale: Int32(clamping: 4 * num))
    }

    /// kurz nach der letzten Änderung vorbereiten, damit die Leertaste ohne Wartezeit startet
    private func cutsChanged() {
        if player == nil { if playing || starting { stopStream() }; return }
        if usingCut && playing { togglePlay() }
        prepareRun += 1
        pieces = []
        let run = prepareRun
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            if let self, self.prepareRun == run { self.prepareCut() }
        }
    }

    private func prepareCut() {
        guard player != nil, !cuts.isEmpty, pieces.isEmpty, let v = urlAsset.tracks(withMediaType: .video).first else { return }
        var list: [Piece] = [], a = 0, at = 0
        for c in cuts + [frames...frames] {
            if c.lowerBound > a { list.append(Piece(from: a, to: c.lowerBound - 1, at: at)); at += c.lowerBound - a }
            a = c.upperBound + 1
        }
        guard !list.isEmpty else { return }
        let comp = AVMutableComposition()
        // dieselbe Tonspur wie beim Umwandeln
        let sound = urlAsset.tracks(withMediaType: .audio)
        let tone = sound.first { Int($0.trackID) - 1 == info.audioIndex } ?? sound.first { $0.isEnabled } ?? sound.first
        do {
            for t in [v, tone].compactMap({ $0 }) {
                guard let to = comp.addMutableTrack(withMediaType: t.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { return }
                if t.mediaType == .video { to.preferredTransform = t.preferredTransform }
                for p in list {
                    let want = CMTimeRange(start: frameTime(4 * p.from), end: frameTime(4 * (p.to + 1)))
                    let has = want.intersection(t.timeRange)
                    guard has.duration > .zero else { continue }
                    try to.insertTimeRange(has, of: t, at: frameTime(4 * p.at) + (has.start - want.start))
                }
            }
        } catch { return }
        let item = AVPlayerItem(asset: comp), rate = fps
        let vc = PreviewCompositor.composition(comp, colors) { t in
            Double(EditModel.sourceFrame(Int((t * rate + 0.01).rounded(.down)), list)) / rate
        }
        vc?.frameDuration = frameTime(4)
        item.videoComposition = vc
        if let o = cutEnd { NotificationCenter.default.removeObserver(o) }
        cutEnd = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self, self.usingCut, self.playing else { return }
            self.stopCut(at: self.stopAtOut ? self.outF : self.frames - 1)
        }
        cutPlayer.replaceCurrentItem(with: item)
        cutPlayer.actionAtItemEnd = .pause
        if cutObserver == nil {
            cutObserver = cutPlayer.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 50), queue: .main) { [weak self] t in
                guard let self, self.usingCut, self.playing, self.cutPlayer.rate > 0 else { return }
                let f = EditModel.sourceFrame(Int(t.seconds * self.fps), self.pieces)
                // erst zeigen, wenn er wirklich läuft, sonst blitzte sein letztes Bild auf
                if !self.showCut && f > self.cutFrom { self.showCut = true }
                if f != self.cur { self.cur = f }
            }
        }
        pieces = list
        fadeSound()
    }
    private var cutFrom = 0

    /// true: ab hier spielt der geschnittene Film
    private func playCut() -> Bool {
        guard skipped.contains(where: { $0.lowerBound > cur && (!stopAtOut || $0.lowerBound <= outF) }) else { return false }
        if pieces.isEmpty { prepareCut() }
        guard !pieces.isEmpty, let item = cutPlayer.currentItem else { return false }
        cutRun += 1
        let run = cutRun
        usingCut = true; playing = true; cutFrom = cur
        item.forwardPlaybackEndTime = stopAtOut ? frameTime(4 * cutFrame(outF) + 3) : .invalid
        cutPlayer.seek(to: frameTime(4 * cutFrame(cur) + 2), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.usingCut, self.playing, self.cutRun == run else { return }
                self.cutPlayer.play()
            }
        }
        return true
    }

    /// anhalten; der normale Player übernimmt an derselben Stelle, erst dann verschwindet der geschnittene
    private func stopCut(at f: Int? = nil) {
        cutPlayer.pause()
        cutRun += 1
        let run = cutRun
        let now = showCut ? EditModel.sourceFrame(Int(cutPlayer.currentTime().seconds * fps), pieces) : cur
        usingCut = false; playing = false
        cur = f ?? now
        player?.seek(to: time(cur), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if let self, self.cutRun == run { self.showCut = false }
            }
        }
    }

    // MARK: Formate abspielen, die macOS nicht kann

    lazy var stream: StreamPlayer = {
        let s = StreamPlayer(colors)
        s.onStart = { [weak self] in
            guard let self, self.starting else { return }
            self.starting = false; self.playing = true; self.showCut = true
        }
        s.onFrame = { [weak self] f in
            guard let self, self.playing else { return }
            let x = EditModel.sourceFrame(f, self.pieces)
            if x != self.cur { self.cur = x }
        }
        s.onEnd = { [weak self] in
            guard let self, self.playing, let l = self.pieces.last else { return }
            self.stopStream(at: l.to)
        }
        s.onFail = { [weak self] in
            self?.starting = false; self?.playing = false
            self?.note = tr("Abspielen an dieser Stelle nicht möglich.", "Can’t play at this position.")
        }
        return s
    }()
    /// zwischen Play und dem ersten Bild
    @Published var starting = false

    /// ohne Angabe im Film gilt wie bei macOS: ab 720 Zeilen Rec. 709, darunter Rec. 601
    private var colorHint: String {
        guard !info.hdr, info.colorSpace.isEmpty || info.colorSpace == "unknown" else { return "" }
        let c = info.height >= 720 ? "bt709" : "smpte170m"
        return "setparams=colorspace=\(c):color_primaries=\(c):color_trc=\(c),"
    }

    private func toggleStream() {
        skimSound?.hush()
        picking = false
        if playing || starting { stopStream(); return }
        // Start und Halt wie beim normalen Player
        if cur >= frames - 1 { cur = inF }
        stopAtOut = cur < outF
        if let c = skipped.first(where: { $0.contains(cur) }) { cur = min(frames - 1, c.upperBound + 1) }
        let last = stopAtOut ? outF : frames - 1
        var list: [Piece] = [], a = cur, at = 0
        for c in skipped where c.upperBound >= a && c.lowerBound <= last {
            if c.lowerBound > a { list.append(Piece(from: a, to: c.lowerBound - 1, at: at)); at += c.lowerBound - a }
            a = c.upperBound + 1
        }
        if a <= last { list.append(Piece(from: a, to: last, at: at)) }
        guard !list.isEmpty else { return }
        pieces = list
        note = ""
        // höchstens 1280 breit, das reicht fürs Fenster und hält auch langsamere Macs im Takt
        let w = max(2, min(1280, info.width) / 2 * 2), h = max(2, Int((Double(w) * vh / vw / 2).rounded()) * 2)
        starting = true
        fadeSound()
        stream.play(StreamPlayer.Plan(path: job.source.path, video: info.videoIndex, audio: info.audioIndex, width: w, height: h, fps: fps,
                                      rate: info.fpsNum > 0 && info.fpsDen > 0 ? "\(info.fpsNum)/\(info.fpsDen)" : "\(fps)",
                                      head: colorHint + (info.interlaced ? "bwdif=mode=send_frame," : ""), hdr: info.hdr,
                                      chip: info.chipDecode, pieces: list))
    }

    func stopStream(at f: Int? = nil) {
        stream.stop()
        starting = false; playing = false
        cur = f ?? cur   // lädt das Standbild, erst danach verschwindet das letzte Bild
    }

    // MARK: Widerrufen und Wiederholen

    /// alles, was „Übernehmen“ speichern würde; dazu Anzeigezustände, die beim Widerrufen passend mitkommen
    struct Snapshot {
        var inF: Int, outF: Int, cuts: [ClosedRange<Int>], fadeIn: Bool, fadeOut: Bool
        var crop: CGRect, exact: Bool, exactH: Int, exactKeep: Bool, color: [Double]
        var ratio: Double, shape: Int, picture: CGRect?, selectedCut: ClosedRange<Int>?
        /// gleiche Einstellungen; Markierung und Formatauswahl allein sind kein eigener Schritt
        func same(_ o: Snapshot) -> Bool {
            inF == o.inF && outF == o.outF && cuts == o.cuts && fadeIn == o.fadeIn && fadeOut == o.fadeOut
                && crop == o.crop && exact == o.exact && exactH == o.exactH && exactKeep == o.exactKeep && color == o.color
        }
    }
    @Published private(set) var undoList: [Snapshot] = []
    @Published private(set) var redoList: [Snapshot] = []
    private var lastSaved: Snapshot!
    private var opened: Snapshot!
    private var undoWatch: AnyCancellable?
    private var recordLater = false

    private func snapshot() -> Snapshot {
        Snapshot(inF: inF, outF: outF, cuts: cuts, fadeIn: fadeIn, fadeOut: fadeOut, crop: crop, exact: exact, exactH: exactH,
                 exactKeep: exactKeep, color: [bright, contr, satur, warm, cine, whiteMix, Double(deint), Double(denoise), sharpen] + white, ratio: ratio, shape: shape, picture: picture, selectedCut: selectedCut)
    }

    /// Nach jeder Änderung: neuen Schritt merken. Solange die Maustaste gedrückt ist (Rahmen, Regler, Zeitleiste),
    /// wird gewartet, damit ein ganzer Zug genau ein Schritt ist
    private func record() {
        guard !recordLater else { return }
        if NSEvent.pressedMouseButtons != 0 {
            recordLater = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.recordLater = false; self?.record() }
            return
        }
        let now = snapshot()
        if !now.same(lastSaved) {
            undoList.append(lastSaved)
            if undoList.count > 200 { undoList.removeFirst() }
            redoList = []
        }
        lastSaved = now
    }

    func undo() { travel(back: true) }
    func redo() { travel(back: false) }

    private func travel(back: Bool) {
        // nicht mitten im Ziehen
        guard NSEvent.pressedMouseButtons == 0 else { return }
        recordLater = false
        record()
        guard let s = back ? undoList.popLast() : redoList.popLast() else {
            note = back ? tr("Nichts zu widerrufen.", "Nothing to undo.") : tr("Nichts zu wiederholen.", "Nothing to redo.")
            return
        }
        if back { redoList.append(lastSaved) } else { undoList.append(lastSaved) }
        let old = lastSaved!
        inF = s.inF; outF = s.outF; fadeIn = s.fadeIn; fadeOut = s.fadeOut
        crop = s.crop; exact = s.exact; exactH = s.exactH; exactKeep = s.exactKeep
        bright = s.color[0]; contr = s.color[1]; satur = s.color[2]; warm = s.color[3]; cine = s.color[4]
        deint = Int(s.color[6]); denoise = Int(s.color[7]); sharpen = s.color[8]
        whiteMix = s.color[5]; white = Array(s.color.dropFirst(9)); picking = false
        ratio = s.ratio; shape = s.shape; picture = s.picture; barsNote = ""; barsWarn = ""
        cuts = s.cuts
        selectedCut = s.selectedCut.flatMap { cuts.contains($0) ? $0 : nil }
        lastSaved = snapshot()
        // den Reiter zeigen, in dem sich etwas geändert hat, sonst sähe man die Wirkung evtl. nicht
        if s.color != old.color { tab = 1 }
        else if s.crop != old.crop || s.exact != old.exact || s.exactH != old.exactH || s.exactKeep != old.exactKeep { tab = 0 }
        else if s.cuts != old.cuts || s.fadeIn != old.fadeIn || s.fadeOut != old.fadeOut { tab = 2 }
        note = back ? tr("Widerrufen.", "Undone.") : tr("Wiederholt.", "Redone.")
    }

    deinit {
        if let o = timeObserver { player?.removeTimeObserver(o) }
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        if let o = cutObserver { cutPlayer.removeTimeObserver(o) }
        if let o = cutEnd { NotificationCenter.default.removeObserver(o) }
    }

    private var endObserver: NSObjectProtocol?
    /// gerade beim Sprung über einen entfernten Bereich
    private var jumping = false
    /// letztes Bild, das beim Abspielen gezeigt werden darf (vor einem entfernten Bereich bzw. am Endpunkt)
    private var stopFrame: Int?

    /// AVPlayer selbst genau nach diesem Bild anhalten lassen. Der Zeitbeobachter allein kommt bis zu 80 ms zu spät,
    /// dann blitzten Bilder hinter dem Ende auf (gemessen 2026-12-23)
    private func armStop() {
        let cut = skipped.first { $0.lowerBound > cur }.map { $0.lowerBound - 1 }
        let out = stopAtOut ? outF : nil
        stopFrame = [cut, out].compactMap { $0 }.min()
        let den = info.fpsDen > 0 ? info.fpsDen : 1, num = info.fpsNum > 0 ? info.fpsNum : Int(fps.rounded())
        player?.currentItem?.forwardPlaybackEndTime = stopFrame.map {
            CMTime(value: Int64(4 * $0 + 3) * Int64(den), timescale: Int32(clamping: 4 * num))
        } ?? .invalid
    }

    private func disarmStop() {
        stopFrame = nil; jumping = false
        player?.currentItem?.forwardPlaybackEndTime = .invalid
    }

    /// Endpunkt, Dateiende oder entfernter Bereich erreicht
    private func reachedStop(_ f: Int) {
        guard let p = player else { return }
        let last = stopAtOut ? outF : frames - 1
        if f < last, let c = skipped.first(where: { $0.contains(f) || $0.lowerBound == f + 1 }), c.upperBound < last {
            // entfernten Bereich überspringen und weiterspielen
            jumping = true
            p.pause()
            cur = c.upperBound + 1
            p.currentItem?.forwardPlaybackEndTime = .invalid
            p.seek(to: time(cur), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.playing, self.jumping else { return }
                    self.jumping = false
                    self.armStop()
                    p.play()
                }
            }
            return
        }
        // anhalten und genau das letzte Bild zeigen
        p.pause(); disarmStop(); playing = false
        cur = last
        show()
    }

    /// Zeit in der Mitte des Bildes: so zeigt die Vorschau sicher genau dieses Bild
    func time(_ f: Int) -> CMTime {
        if info.fpsNum > 0 && info.fpsDen > 0 {
            return CMTime(value: Int64(2 * f + 1) * Int64(info.fpsDen), timescale: Int32(clamping: 2 * info.fpsNum))
        }
        return CMTime(seconds: (Double(f) + 0.5) / fps, preferredTimescale: 600_000)
    }

    func show() {
        if let p = player {
            p.seek(to: time(cur), toleranceBefore: .zero, toleranceAfter: .zero)
            return
        }
        guard !playing, let ffmpeg = Tools.ffmpeg else { return }
        stillRequest += 1
        // -ss liefert das erste Bild AB dieser Zeit, darum unten ein ganzes Bild früher ansetzen
        let req = stillRequest, t = (Double(cur) + 0.5) / fps, rate = fps, src = job.source.path
        var ci = info
        if !showOriginal { ci.mids = bright; ci.curve = contr; ci.saturation = satur; ci.warmth = warm; ci.look = cine; ci.white = white; ci.whiteMix = whiteMix }
        // Blende wie im Film: Bild in einer Blende abgedunkelt zeigen
        let k = colors.fade(at: (Double(cur) + 0.5) / fps)
        stillFade = k
        let eq = [ci.colorFilter, k < 0.999 ? String(format: "format=yuv420p,lutyuv=y=16+(val-16)*%.4f:u=128+(val-128)*%.4f:v=128+(val-128)*%.4f", k, k, k) : ""]
            .filter { !$0.isEmpty }.joined(separator: ",")
        let hint = colorHint, isHDR = info.hdr, chip = info.chipDecode
        stillQueue.async { [weak self] in
            guard let self, req == self.stillRequest else { return }
            var data = Data()
            // HDR wie beim Kodieren umrechnen; geht das auf dem Apple-Chip nicht, ohne Umrechnung
            for hdr in isHDR ? [true, false] : [false] where data.isEmpty {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ffmpeg)
                p.arguments = ["-hide_banner", "-nostdin", "-v", "error"] + (hdr ? MediaInfo.hdrInput : chip ? ["-hwaccel", "videotoolbox"] : [])
                    + ["-ss", String(format: "%.4f", max(0, t - 1 / rate)), "-i", src, "-frames:v", "1",
                       "-vf", (hdr ? MediaInfo.hdrFilters.joined(separator: ",") + "," : hint) + "scale=1280:-2,format=yuv420p" + (eq.isEmpty ? "" : "," + eq), "-f", "image2pipe", "-c:v", "png", "-"]
                let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { break }
                data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
            }
            // Farbraum wie im Player, sonst springt die Helligkeit, wenn ein Filter dazukommt
            var img = NSImage(data: data)
            if let s = CGImageSourceCreateWithData(data as CFData, nil), let raw = CGImageSourceCreateImageAtIndex(s, 0, nil),
               let space = videoSpace, let c = raw.copy(colorSpace: space) { img = NSImage(cgImage: c, size: .zero) }
            DispatchQueue.main.async { [img] in
                guard req == self.stillRequest else { return }
                if let img { self.still = img }
                if !self.playing { self.showCut = false }   // das letzte Bild des Abspielens erst jetzt ausblenden
            }
        }
    }

    /// Bild an der aktuellen Stelle in voller Auflösung für die Lupe laden (einmal pro Bild)
    func loadFullFrame() {
        guard fullFrameAt != cur else { return }
        fullFrameAt = cur
        fullFrame = nil
        let f = cur, t = (Double(cur) + 0.5) / fps, rate = fps, asset = urlAsset, playable = player != nil, src = job.source.path
        frameQueue.async { [weak self] in
            var img: CGImage?
            if playable {
                let g = AVAssetImageGenerator(asset: asset)
                g.appliesPreferredTrackTransform = true
                g.requestedTimeToleranceBefore = .zero
                g.requestedTimeToleranceAfter = .zero
                img = try? g.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil)
            } else if let ffmpeg = Tools.ffmpeg {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: ffmpeg)
                p.arguments = ["-hide_banner", "-nostdin", "-v", "error", "-ss", String(format: "%.4f", max(0, t - 1 / rate)), "-i", src,
                               "-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "-"]
                let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
                if (try? p.run()) != nil {
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    if let src = CGImageSourceCreateWithData(data as CFData, nil) { img = CGImageSourceCreateImageAtIndex(src, 0, nil) }
                }
            }
            DispatchQueue.main.async { if let self, self.fullFrameAt == f { self.fullFrame = img; if img != nil, let p = self.pickAt { self.pick(p) } } }
        }
    }

    func colorChanged() {
        if showOriginal { colors.set(0, 0, 1, 0, 0) } else { colors.set(bright, contr, satur, warm, cine) }
        var w = MediaInfo(); w.white = white; w.whiteMix = whiteMix
        colors.setWhite(showOriginal ? nil : w.whiteGains)
        if let item = player?.currentItem {
            // angehalten zeichnet AVPlayer das Bild nur neu, wenn die Komposition neu gesetzt wird
            // (an dieselbe Stelle springen reicht nicht, getestet 2026-12-17)
            if !playing { item.videoComposition = item.videoComposition?.mutableCopy() as? AVVideoComposition }
        } else {
            show()
        }
    }

    func resetColor() { bright = 0; contr = 0; satur = 1; warm = 0; cine = 0; white = []; whiteMix = 1; picking = false }

    /// Blende für die Vorschau: Zeiten wie beim Export (Ende = Zeit nach dem letzten Bild)
    func fadeChanged() {
        let removed = cuts.reduce(0) { $0 + max(0, min($1.upperBound, outF) - max($1.lowerBound, inF) + 1) }
        let len = Double(outF + 1 - inF - removed) / fps
        colors.setFade(inF, outF, fadeIn, fadeOut, fps, min(fadeSeconds, len / 3) * fps)
        if player == nil, !playing, stillFade >= 0, abs(colors.fade(at: (Double(cur) + 0.5) / fps) - stillFade) > 0.001 { show() }
        fadeFrames = max(1, Int((min(fadeSeconds, len / 3) * fps).rounded()))
        // beim Ziehen am Anfang oder Ende nur einmal je Durchlauf
        guard !soundPending else { return }
        soundPending = true
        DispatchQueue.main.async { [weak self] in self?.soundPending = false; self?.fadeSound() }
    }
    private var fadeFrames = 1, soundPending = false
    private var stillFade = -1.0

    /// Tonblende für die Vorschau, gleichmäßig wie afade beim Export; außerhalb des Ausschnitts volle Lautstärke
    private func fadeSound() {
        if player == nil {
            stream.fade = SoundFade(inF: inF, outF: outF, cuts: cuts, fadeIn: fadeIn, fadeOut: fadeOut, n: Double(fadeFrames))
            return
        }
        // Bild, bis zu dem ab hier n behaltene Bilder vergehen (Bilder in entfernten Bereichen zählen nicht)
        func walk(_ from: Int, _ step: Int) -> Int {
            var f = from, n = fadeFrames
            while n > 0, f >= inF, f <= outF {
                if let c = cuts.first(where: { $0.contains(f) }) { f = step > 0 ? c.upperBound + 1 : c.lowerBound - 1; continue }
                f += step; n -= 1
            }
            return f
        }
        func mix(_ asset: AVAsset, _ at: (Int) -> Int) -> AVAudioMix? {
            let tracks = asset.tracks(withMediaType: .audio)
            guard fadeIn || fadeOut, outF > inF, !tracks.isEmpty else { return nil }
            let m = AVMutableAudioMix()
            m.inputParameters = tracks.map { t in
                let p = AVMutableAudioMixInputParameters(track: t)
                p.setVolume(1, at: .zero)
                if fadeIn {
                    // davor ausdrücklich gleich laut, sonst gleitet der Ton schon vom Filmanfang an auf 0
                    if at(inF) > 0 { p.setVolumeRamp(fromStartVolume: 1, toEndVolume: 1, timeRange: CMTimeRange(start: .zero, end: frameTime(4 * at(inF)))) }
                    p.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1, timeRange: CMTimeRange(start: frameTime(4 * at(inF)), end: frameTime(4 * (at(walk(inF, 1) - 1) + 1))))
                }
                if fadeOut {
                    let end = frameTime(4 * (at(outF) + 1))
                    p.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: CMTimeRange(start: frameTime(4 * at(walk(outF, -1) + 1)), end: end))
                    p.setVolume(1, at: end)
                }
                return p
            }
            return m
        }
        player?.currentItem?.audioMix = mix(urlAsset) { $0 }
        if !pieces.isEmpty, let i = cutPlayer.currentItem { i.audioMix = mix(i.asset) { cutFrame($0) } }
    }

    func step(_ n: Int) {
        if playing { togglePlay() }
        cur = max(0, min(frames - 1, cur + n))
        skim(abs(n) == 1)
    }

    /// Ton beim Springen mit den Pfeiltasten und beim Ziehen in der Zeitleiste
    @Published var skimOn = UserDefaults.standard.object(forKey: "skimSound") as? Bool ?? true {
        didSet { UserDefaults.standard.set(skimOn, forKey: "skimSound"); if !skimOn { skimSound?.hush() } }
    }
    lazy var skimSound: SkimSound? = info.audioIndex.map { SkimSound(path: job.source.path, stream: $0) }

    /// single: genau das angezeigte Bild (mindestens 40 ms, kürzer hört man nur ein Knacken), sonst ein etwas längeres Stück
    func skim(_ single: Bool) {
        guard skimOn, !playing else { return }
        skimSound?.play(Double(cur) / fps, single ? max(1 / fps, 0.04) : 0.12)
    }

    func togglePlay() {
        guard let p = player else { toggleStream(); return }
        skimSound?.hush()
        picking = false
        if playing && usingCut {
            stopCut()
        } else if playing {
            p.pause(); disarmStop(); playing = false
            show()
        } else {
            // wie in Final Cut ab dem Abspielkopf; nur am Dateiende geht es am Anfangspunkt los.
            // Vor dem Endpunkt gestartet: dort anhalten. Am oder hinter dem Endpunkt gestartet: bis zum Dateiende
            if cur >= frames - 1 { cur = inF }
            stopAtOut = cur < outF
            if let c = skipped.first(where: { $0.contains(cur) }) { cur = min(frames - 1, c.upperBound + 1) }
            if playCut() { return }
            showCut = false
            playing = true
            armStop()
            p.play()
        }
    }

    /// wie in Final Cut: Anfang hinter dem Ende setzen löscht das Ende (und umgekehrt)
    /// Ist ein entfernter Bereich markiert, ändert I/O dessen Anfang/Ende; liegt die Stelle jenseits des Bereichs, ist der Film gemeint
    func setIn() {
        if playing { togglePlay() }
        if let c = selectedCut {
            if cur <= c.upperBound { changeCut(c, to: cur...c.upperBound); return }
            selectedCut = nil
        }
        if cur > outF { outF = frames - 1 }; inF = cur
    }
    func setOut() {
        if playing { togglePlay() }
        if let c = selectedCut {
            if cur >= c.lowerBound { changeCut(c, to: c.lowerBound...cur); return }
            selectedCut = nil
        }
        if cur < inF { inF = 0 }; outF = cur
    }
    /// ⇧I / ⇧O: zum Anfangs- bzw. Endpunkt springen (wie in Final Cut)
    func goIn() { if playing { togglePlay() }; cur = markIn; skim(false) }
    func goOut() { if playing { togglePlay() }; cur = markOut; skim(false) }
    func clearIn() { inF = 0 }
    func clearOut() { outF = frames - 1 }

    func setRatio(_ r: Double) {
        ratio = r
        guard r > 0 else { return }
        let p = picture ?? CGRect(x: 0, y: 0, width: vw, height: vh)
        var w = p.height * r, h = p.height
        if w > p.width { w = p.width; h = p.width / r }
        let cx = crop.midX, cy = crop.midY
        crop = CGRect(x: min(max(p.minX, cx - w / 2), p.maxX - w), y: min(max(p.minY, cy - h / 2), p.maxY - h), width: w, height: h)
        if exact { suggestKeep() }
    }

    /// behaltene Teile des Films in Sekunden (Anfang bis Ende ohne entfernte Bereiche)
    var keptRanges: [(Double, Double)] {
        var out: [(Double, Double)] = [], a = inF
        for c in cuts where c.upperBound >= inF && c.lowerBound <= outF {
            if c.lowerBound > a { out.append((Double(a) / fps, Double(c.lowerBound) / fps)) }
            a = max(a, c.upperBound + 1)
        }
        if a <= outF { out.append((Double(a) / fps, Double(outF + 1) / fps)) }
        return out
    }

    /// Warnung, wenn der Rahmen andere Szenen beschneidet
    @Published var barsWarn = ""
    private var barsRun = 0

    private func applyBars(_ c: (w: Int, h: Int, x: Int, y: Int)) {
        picture = CGRect(x: c.x, y: c.y, width: c.w, height: c.h)
        // gewähltes Seitenverhältnis behalten und in den gefundenen Bildbereich einpassen
        if ratio > 0 { setRatio(ratio); return }
        crop = picture!
        shapeFromCrop()
    }

    /// here: nur das Bild am Abspielkopf ansehen, sonst den ganzen Film (größter Bildbereich, nichts geht verloren)
    func autoCrop(here: Bool = false) {
        guard !searchingBars else { return }
        if playing { togglePlay() }
        searchingBars = true; barsNote = ""; barsWarn = ""
        barsRun += 1
        let run = barsRun, url = job.source, i = info, ranges = keptRanges, frame = cur, rate = fps
        let full = (w: i.width, h: i.height, x: 0, y: 0)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if !here {
                let c = findBars(url, i, ranges: ranges)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.searchingBars = false
                    guard let c else { self.barsNote = tr("Keine schwarzen Ränder gefunden.", "No black bars found."); return }
                    self.applyBars(c)
                    self.barsNote = tr("Rahmen angepasst.", "Frame adjusted.")
                }
                return
            }
            let f = findBarsAt(url, i, frame: frame, fps: rate)
            DispatchQueue.main.async {
                guard let self else { return }
                self.searchingBars = false
                if f.dark { self.barsNote = tr("Bild zu dunkel, bitte ein helleres wählen.", "Frame too dark, please choose a brighter one."); return }
                self.applyBars(f.box ?? full)
                self.barsNote = f.box == nil ? tr("Keine schwarzen Ränder in diesem Bild.", "No black bars in this frame.") : tr("Rahmen an dieses Bild angepasst.", "Crop adjusted to this frame.")
            }
            guard !f.dark, let b = f.box else { return }
            // danach still im ganzen Film nachsehen, ob andere Szenen größer sind
            let a = findBars(url, i, ranges: ranges) ?? full
            let cut = max(b.x - a.x, b.y - a.y, a.x + a.w - b.x - b.w, a.y + a.h - b.y - b.h)
            guard cut > 8 else { return }
            DispatchQueue.main.async {
                guard let self, self.barsRun == run, self.ratio == 0, self.crop == CGRect(x: b.x, y: b.y, width: b.w, height: b.h) else { return }
                self.barsWarn = tr("Andere Szenen sind größer (\(a.w) × \(a.h)) und werden beschnitten.", "Other scenes are larger (\(a.w) × \(a.h)) and will be cropped.")
            }
        }
    }

    func resetCrop() { ratio = 0; barsNote = ""; barsWarn = ""; picture = nil; crop = CGRect(x: 0, y: 0, width: vw, height: vh); shapeFromCrop() }

    /// Rahmen ziehen; edge z. B. "w", "ne" oder "move". ohne Taste um die Mitte des Rahmens, ⌥ = nur die gezogene Seite, ⇧ = Seitenverhältnis halten
    func drag(_ edge: String, from o: CGRect, dx: Double, dy: Double) {
        let flags = NSEvent.modifierFlags
        let oneSide = flags.contains(.option), shift = flags.contains(.shift)
        if edge == "move" {
            // ⇧: nur waagerecht oder nur senkrecht, je nachdem, wohin hauptsächlich gezogen wird
            let mx = shift && abs(dy) > abs(dx) ? 0 : dx, my = shift && abs(dx) >= abs(dy) ? 0 : dy
            crop.origin = CGPoint(x: min(max(0, o.minX + mx), vw - o.width), y: min(max(0, o.minY + my), vh - o.height))
            dragMode = shift ? (abs(dx) >= abs(dy) ? tr("nur waagerecht (⇧)", "horizontal only (⇧)") : tr("nur senkrecht (⇧)", "vertical only (⇧)")) : ""
            return
        }
        let cx = o.midX, cy = o.midY, minS = 32.0
        var x1 = o.minX, y1 = o.minY, x2 = o.maxX, y2 = o.maxY
        if edge.contains("w") { x1 += dx }
        if edge.contains("e") { x2 += dx }
        if edge.contains("n") { y1 += dy }
        if edge.contains("s") { y2 += dy }
        if !oneSide {
            if edge.contains("w") { x2 = 2 * cx - x1 }
            if edge.contains("e") { x1 = 2 * cx - x2 }
            if edge.contains("n") { y2 = 2 * cy - y1 }
            if edge.contains("s") { y1 = 2 * cy - y2 }
        }
        let r = ratio > 0 ? ratio : (shift ? o.width / o.height : 0)
        if r > 0 {
            var w = x2 - x1, h = y2 - y1
            if edge == "n" || edge == "s" { w = h * r } else { h = w / r }
            if !oneSide {
                x1 = cx - w / 2; x2 = cx + w / 2; y1 = cy - h / 2; y2 = cy + h / 2
            } else {
                if edge.contains("w") { x1 = x2 - w } else if edge.contains("e") { x2 = x1 + w } else { x1 = cx - w / 2; x2 = x1 + w }
                if edge.contains("n") { y1 = y2 - h } else if edge.contains("s") { y2 = y1 + h } else { y1 = cy - h / 2; y2 = y1 + h }
            }
        }
        if !oneSide {
            // am Bildrand anhalten, die Mitte bleibt stehen; bei festem Verhältnis beide Richtungen gleich begrenzen
            var hw = (x2 - x1) / 2, hh = (y2 - y1) / 2
            let mw = min(cx, vw - cx), mh = min(cy, vh - cy)
            if r > 0 { if hw > 0 && hh > 0 { let k = min(1, mw / hw, mh / hh); hw *= k; hh *= k } }
            else { hw = min(hw, mw); hh = min(hh, mh) }
            x1 = cx - hw; x2 = cx + hw; y1 = cy - hh; y2 = cy + hh
        }
        if x2 - x1 < minS || y2 - y1 < minS { return }
        if r > 0 {
            if x1 < -0.5 || y1 < -0.5 || x2 > vw + 0.5 || y2 > vh + 0.5 { return }
        } else {
            x1 = max(0, x1); y1 = max(0, y1); x2 = min(vw, x2); y2 = min(vh, y2)
        }
        crop = CGRect(x: max(0, x1), y: max(0, y1), width: min(vw, x2) - max(0, x1), height: min(vh, y2) - max(0, y1))
        dragMode = [oneSide ? tr("nur die gezogene Seite (⌥)", "dragged side only (⌥)") : "", (shift && ratio == 0) ? tr("Seitenverhältnis gehalten (⇧)", "aspect ratio kept (⇧)") : ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Ausschnitt in ganzen, geraden Pixeln (braucht der Encoder)
    var evenCrop: (w: Int, h: Int, x: Int, y: Int) {
        func ev(_ v: Double) -> Int { Int((v / 2).rounded()) * 2 }
        let w = max(32, min(ev(crop.width), info.width - info.width % 2))
        let h = max(32, min(ev(crop.height), info.height - info.height % 2))
        let x = max(0, min(ev(crop.minX), info.width - w))
        let y = max(0, min(ev(crop.minY), info.height - h))
        return (w, h, x - x % 2, y - y % 2)
    }

    var cropIsFull: Bool { let c = evenCrop; return c.w >= info.width - 1 && c.h >= info.height - 1 }

    var cropText: String {
        let c = evenCrop
        var t = tr("\(c.w) × \(c.h) · Rand links \(c.x), rechts \(info.width - c.x - c.w), oben \(c.y), unten \(info.height - c.y - c.h)", "\(c.w) × \(c.h) · Margins left \(c.x), right \(info.width - c.x - c.w), top \(c.y), bottom \(info.height - c.y - c.h)")
        if !dragMode.isEmpty { t += " · " + dragMode }
        return t
    }

    /// Ausgabe mit dem aktuellen Rahmen und Schalter
    var exactInfo: (out: String, stretch: Double) {
        var i = info
        i.maxH = exact ? exactH : job.maxHeight
        i.manualCrop = cropIsFull ? nil : evenCrop
        i.exactSize = exact
        i.exactKeepAspect = exactKeep
        let (ow, oh) = i.outSize
        return (tr("Ausgabe \(ow) × \(oh)", "Output \(ow) × \(oh)"), exact ? i.stretchPercent : 0)
    }

    /// Seitenverhältnis des Ausschnitts und das nächstliegende bekannte Format; exact = trifft es (±1 %)
    /// übliches Format, das der Rahmen knapp verfehlt (bis 6 %), mit dem dafür mittig verkleinerten Rahmen
    var nearFormat: (name: String, ratio: Double, crop: CGRect)? {
        let now = evenCrop
        let r = Double(now.w) / Double(now.h)
        let list: [(String, Double)] = r < 0.99
            ? [("1:1", 1), ("4:5", 0.8), ("3:4", 0.75), ("2:3", 2.0 / 3), ("9:16", 9.0 / 16)]
            : [("1:1", 1), ("4:3", 4.0 / 3), ("3:2", 1.5), ("16:9", 16.0 / 9), (tr("1,85:1", "1.85:1"), 1.85), ("CinemaScope", 2.39)]
        guard let best = list.min(by: { abs(log(r / $0.1)) < abs(log(r / $1.1)) }), abs(r / best.1 - 1) <= 0.06 else { return nil }
        // nur kleiner, nie größer: so kommt kein schwarzer Rand zurück
        var w = Double(now.w), h = Double(now.h)
        if w / h > best.1 { w = h * best.1 } else { h = w / best.1 }
        let ew = Int((w / 2).rounded()) * 2, eh = Int((h / 2).rounded()) * 2
        guard ew != now.w || eh != now.h else { return nil }
        return (best.0, best.1, CGRect(x: Double(now.x) + (Double(now.w) - w) / 2, y: Double(now.y) + (Double(now.h) - h) / 2, width: w, height: h))
    }

    func applyNearFormat() {
        guard let n = nearFormat else { return }
        crop = n.crop
        shape = n.ratio == 1 ? 1 : n.ratio < 1 ? 2 : 0
        ratio = n.ratio
        barsNote = ""
        if exact { suggestKeep() }
    }

    var ratioInfo: (text: String, exact: Bool) {
        let c = evenCrop
        let long = Double(max(c.w, c.h)), short = Double(max(1, min(c.w, c.h)))
        let r = long / short
        func dez(_ v: Double) -> String { String(format: "%.2f", v).replacingOccurrences(of: ".", with: tr(",", ".")) }
        let portrait = c.h > c.w
        let formats: [(String, Double)] = portrait
            ? [("1:1", 1), ("4:5", 1.25), ("3:4", 4.0 / 3), ("2:3", 1.5), ("9:16", 16.0 / 9)]
            : [("1:1", 1), ("4:3", 4.0 / 3), ("3:2", 1.5), ("16:9", 16.0 / 9), (tr("Kino 1,85 : 1", "Cinema 1.85 : 1"), 1.85), (tr("CinemaScope 2,39 : 1", "CinemaScope 2.39 : 1"), 2.39)]
        var t = portrait ? tr("Seitenverhältnis 1 : \(dez(r))", "Aspect ratio 1 : \(dez(r))") : tr("Seitenverhältnis \(dez(r)) : 1", "Aspect ratio \(dez(r)) : 1")
        guard let best = formats.min(by: { abs(log(r / $0.1)) < abs(log(r / $1.1)) }) else { return (t, false) }
        let off = abs(r / best.1 - 1)
        if off <= 0.01 { t += " · \(best.0)" } else if off <= 0.06 { t += tr(" · nahe \(best.0)", " · close to \(best.0)") }
        return (t, off <= 0.01)
    }

    var clipText: String {
        let removed = cuts.reduce(0) { $0 + max(0, min($1.upperBound, outF) - max($1.lowerBound, inF) + 1) }
        let len = Double(outF - inF + 1 - removed) / fps
        return (removed > 0 ? tr("Fertiger Film ", "Finished video ") : tr("Ausschnitt ", "Clip ")) + tr("\(duration(len)) von \(duration(info.duration))", "\(duration(len)) of \(duration(info.duration))")
    }

    /// überlappende oder aneinanderstoßende Bereiche zusammenfassen
    static func merge(_ r: [ClosedRange<Int>]) -> [ClosedRange<Int>] {
        var out: [ClosedRange<Int>] = []
        for x in r.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let l = out.last, x.lowerBound <= l.upperBound + 1 {
                out[out.count - 1] = l.lowerBound...max(l.upperBound, x.upperBound)
            } else { out.append(x) }
        }
        return out
    }

    /// Anfang bis Ende als Bereich entfernen; danach sind Anfang und Ende wieder frei
    func removeRange() {
        if playing { togglePlay() }
        // sonst würde statt des markierten Bereichs alles zwischen Anfang und Ende des Films entfernt
        if selectedCut != nil {
            note = tr("Bereits entfernt. ✕ in der Liste stellt ihn wieder her.", "Already removed. ✕ in the list restores it.")
            return
        }
        guard inF > 0 || outF < frames - 1 else {
            note = tr("Erst Anfang (I) und Ende (O) setzen.", "Set start (I) and end (O) first.")
            return
        }
        guard !(inF == 0 && outF == frames - 1) && outF - inF + 1 < frames else { return }
        let r = inF...outF
        cuts = EditModel.merge(cuts + [r])
        inF = 0; outF = frames - 1
        cur = min(frames - 1, r.upperBound + 1)
        note = tr("Bereich \(timecode(r.lowerBound, fps)) bis \(timecode(r.upperBound, fps)) entfernt (\(duration(Double(r.count) / fps))).", "Section \(timecode(r.lowerBound, fps)) to \(timecode(r.upperBound, fps)) removed (\(duration(Double(r.count) / fps))).")
    }
    func restoreCut(_ r: ClosedRange<Int>) { cuts.removeAll { $0 == r } }

    /// aktuellen Anfang/Ende als Teil in die Ausschnittliste legen (ohne Export)
    func collect() {
        if playing { togglePlay() }
        let n = Collector.shared.add(from: self)
        note = tr("Ausschnitt \(n) hinzugefügt (\(duration(Double(outF + 1 - inF) / fps))).", "Clip \(n) added (\(duration(Double(outF + 1 - inF) / fps))).")
    }
    weak var window: NSWindow?

    /// weicht vom Stand beim Öffnen des Fensters ab (noch nicht übernommen)
    var changed: Bool { !job.forCollecting && !snapshot().same(opened) }

    /// wie der Knopf „Übernehmen“
    func takeOver() {
        apply()
        // fertiger Film: bleibt an seinem Platz in der Liste, Status wieder „wartet“
        if job.state == .done { sharedQueue.requeue(job) }
    }

    func apply(always: Bool = false) {
        if playing { togglePlay() }
        guard always || job.state == .waiting || job.state == .analyzing || job.state == .done, var i = job.info else { return }
        defer { opened = snapshot() }
        i.manualCrop = cropIsFull ? nil : evenCrop
        i.exactSize = exact
        i.exactKeepAspect = exactKeep
        if exact {
            // gewählte feste Größe wird die Größe des Films
            i.maxH = exactH
            job.maxHeight = exactH
        }
        i.mids = bright; i.curve = contr; i.saturation = satur; i.warmth = warm; i.look = cine
        job.untouched = false
        i.white = white; i.whiteMix = whiteMix
        i.deint = deint; i.denoise = denoise; i.sharpen = sharpen
        i.fadeIn = fadeIn; i.fadeOut = fadeOut; i.fadeSeconds = fadeSeconds
        i.cuts = cuts.map { (Double($0.lowerBound) / fps, Double($0.upperBound + 1) / fps) }
        i.trimIn = inF > 0 ? Double(inF) / fps : 0
        i.trimOut = outF < frames - 1 ? Double(outF + 1) / fps : 0
        job.info = i
        if !job.userAdjusted { job.applyRecommendation() }
    }
}

/// Bild mit abgedunkeltem Rand und Rahmen mit 8 Anfasspunkten
struct CropOverlay: View {
    @ObservedObject var m: EditModel

    func handle(_ edge: String, _ p: CGPoint, scale: Double) -> some View {
        Rectangle()
            .fill(Color.white)
            .overlay(Rectangle().stroke(Color.black.opacity(0.7), lineWidth: 1))
            .frame(width: 11, height: 11)
            .contentShape(Rectangle().inset(by: -6))
            .position(p)
            .onHover { inside in
                // Bild schon laden, damit die Lupe beim Ziehen sofort da ist
                if inside && !m.playing { m.endLostDrag(); m.loadFullFrame() }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if m.dragStart == nil { m.dragStart = m.crop; m.activeEdge = edge; m.loupeAt = nil; m.loadFullFrame() }
                    m.drag(edge, from: m.dragStart!, dx: g.translation.width / scale, dy: g.translation.height / scale)
                }
                .onEnded { _ in m.dragStart = nil; m.dragMode = ""; m.activeEdge = "" })
    }

    /// unsichtbarer Streifen entlang einer Kante: dadurch ist die Kante an jeder Stelle ziehbar
    func band(_ edge: String, _ r: CGRect, scale s: Double) -> some View {
        let horiz = edge == "n" || edge == "s"
        let t: CGFloat = 12
        let frame = horiz ? CGRect(x: r.minX, y: (edge == "n" ? r.minY : r.maxY) - t / 2, width: r.width, height: t)
                          : CGRect(x: (edge == "w" ? r.minX : r.maxX) - t / 2, y: r.minY, width: t, height: r.height)
        let along: (CGPoint) -> Double = { p in
            horiz ? min(max(0, p.x / s), m.vw) : min(max(0, p.y / s), m.vh)
        }
        return Rectangle()
            .fill(Color.white.opacity(0.001))
            .frame(width: max(1, frame.width), height: max(1, frame.height))
            .position(x: frame.midX, y: frame.midY)
            .onContinuousHover(coordinateSpace: .named("crop")) { phase in
                switch phase {
                case .active:
                    guard !m.playing else { return }
                    m.endLostDrag(); m.loadFullFrame()
                    (horiz ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).set()
                case .ended:
                    if m.dragStart == nil { NSCursor.arrow.set() }
                }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("crop"))
                .onChanged { g in
                    if m.dragStart == nil { m.dragStart = m.crop; m.activeEdge = edge; m.loadFullFrame() }
                    m.loupeAt = along(g.location)
                    m.drag(edge, from: m.dragStart!, dx: g.translation.width / s, dy: g.translation.height / s)
                }
                .onEnded { _ in m.dragStart = nil; m.dragMode = ""; m.activeEdge = "" })
    }

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / m.vw
            let r = CGRect(x: m.crop.minX * s, y: m.crop.minY * s, width: m.crop.width * s, height: m.crop.height * s)
            ZStack {
                Path { p in p.addRect(CGRect(origin: .zero, size: geo.size)); p.addRect(r) }
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
                Rectangle()
                    .fill(Color.white.opacity(0.001))
                    .overlay(Rectangle().stroke(Color.white, lineWidth: 1.5))
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .gesture(DragGesture(minimumDistance: 1)
                        .onChanged { g in
                            if m.dragStart == nil { m.dragStart = m.crop }
                            m.drag("move", from: m.dragStart!, dx: g.translation.width / s, dy: g.translation.height / s)
                        }
                        .onEnded { _ in m.dragStart = nil; m.dragMode = "" })
                if !m.activeEdge.isEmpty && !m.dragMode.contains("⌥") {
                    Image(systemName: "plus").font(.system(size: 16, weight: .bold)).foregroundStyle(.orange)
                        .position(x: r.midX, y: r.midY).allowsHitTesting(false)
                }
                ForEach(["n", "s", "w", "e"], id: \.self) { band($0, r, scale: s) }
                handle("nw", CGPoint(x: r.minX, y: r.minY), scale: s)
                handle("n", CGPoint(x: r.midX, y: r.minY), scale: s)
                handle("ne", CGPoint(x: r.maxX, y: r.minY), scale: s)
                handle("e", CGPoint(x: r.maxX, y: r.midY), scale: s)
                handle("se", CGPoint(x: r.maxX, y: r.maxY), scale: s)
                handle("s", CGPoint(x: r.midX, y: r.maxY), scale: s)
                handle("sw", CGPoint(x: r.minX, y: r.maxY), scale: s)
                handle("w", CGPoint(x: r.minX, y: r.midY), scale: s)
                if !m.loupeEdge.isEmpty && !m.playing {
                    let e = m.loupeEdge
                    let a = m.loupeAt.map { $0 * s }
                    let hp = CGPoint(x: e.contains("w") ? r.minX : e.contains("e") ? r.maxX : (e.count == 1 ? a ?? r.midX : r.midX),
                                     y: e.contains("n") ? r.minY : e.contains("s") ? r.maxY : (e.count == 1 ? a ?? r.midY : r.midY))
                    let L = CropLoupe.size
                    CropLoupe(m: m)
                        .position(x: min(max(L / 2 + 4, hp.x + (hp.x > geo.size.width / 2 ? -1 : 1) * (L / 2 + 24)), geo.size.width - L / 2 - 4),
                                  y: min(max(L / 2 + 4, hp.y + (hp.y > geo.size.height / 2 ? -1 : 1) * (L / 2 + 24)), geo.size.height - L / 2 - 4))
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "crop")
        }
    }
}

/// Lupe beim Ziehen eines Anfasspunkts: 25 × 25 Bildpunkte achtfach vergrößert, orange Linien = Schnittkante
struct CropLoupe: View {
    @ObservedObject var m: EditModel
    static let size: CGFloat = 200
    static let zoom: CGFloat = 8

    var body: some View {
        let L = CropLoupe.size, z = CropLoupe.zoom, n = L / z
        let c = m.evenCrop
        let e = m.loupeEdge
        // Mittelpunkt in Bildpunkten: Ecke, Anfasspunkt oder die Stelle der Kante unter der Maus
        let mid = e.count == 1 ? m.loupeAt : nil
        let px = e.contains("w") ? Double(c.x) : e.contains("e") ? Double(c.x + c.w) : mid ?? Double(c.x) + Double(c.w) / 2
        let py = e.contains("n") ? Double(c.y) : e.contains("s") ? Double(c.y + c.h) : mid ?? Double(c.y) + Double(c.h) / 2
        let rx = min(max(0, (px - n / 2).rounded()), max(0, m.vw - n))
        let ry = min(max(0, (py - n / 2).rounded()), max(0, m.vh - n))
        ZStack(alignment: .topLeading) {
            Color.black
            if let img = m.fullFrame {
                let sx = Double(img.width) / m.vw, sy = Double(img.height) / m.vh
                if let sub = img.cropping(to: CGRect(x: rx * sx, y: ry * sy, width: n * sx, height: n * sy)) {
                    Image(decorative: sub, scale: 1).interpolation(.none).resizable().frame(width: L, height: L)
                }
            } else {
                ProgressView().controlSize(.small).frame(width: L, height: L)
            }
            Path { p in
                for x in [Double(c.x), Double(c.x + c.w)] where x >= rx && x <= rx + n {
                    let X = (x - rx) * z; p.move(to: CGPoint(x: X, y: 0)); p.addLine(to: CGPoint(x: X, y: L))
                }
                for y in [Double(c.y), Double(c.y + c.h)] where y >= ry && y <= ry + n {
                    let Y = (y - ry) * z; p.move(to: CGPoint(x: 0, y: Y)); p.addLine(to: CGPoint(x: L, y: Y))
                }
            }
            .stroke(Color.orange, lineWidth: 1.5)
            Text("8×").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(Color.black.opacity(0.6)).padding(4)
        }
        .frame(width: L, height: L)
        .clipped()
        .overlay(Rectangle().stroke(Color.white, lineWidth: 2))
        // Bild gewechselt (Pfeiltasten), während die Lupe offen ist
        .onChange(of: m.cur) { _, _ in m.loadFullFrame() }
        .shadow(radius: 6)
    }
}

/// Knopf „Bereich entfernen“ und Liste der entfernten Bereiche
struct CutList: View {
    @ObservedObject var m: EditModel
    var body: some View {
        if m.cuts.isEmpty {
            Text(tr("Anfang (I) und Ende (O) setzen, dann ⌫.", "Set start (I) and end (O), then ⌫."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(spacing: 0) {
                ForEach(m.cuts, id: \.lowerBound) { c in
                    let on = m.selectedCut == c
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(timecode(c.lowerBound, m.fps)) – \(timecode(c.upperBound, m.fps))")
                                .font(.system(.callout, design: .monospaced)).fixedSize()
                            Text(Double(c.count) < m.fps ? tr("\(c.count) \(c.count == 1 ? "Bild" : "Bilder")", "\(c.count) \(c.count == 1 ? "frame" : "frames")") : duration(Double(c.count) / m.fps))
                                .font(.caption).foregroundStyle(on ? Color.white.opacity(0.8) : Color.secondary).monospacedDigit()
                        }
                        Spacer(minLength: 0)
                        Button { m.restoreCut(c) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless)
                            .tip(tr("Wiederherstellen", "Restore"))
                    }
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .foregroundStyle(on ? Color.white : Color.primary)
                    .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.accentColor : Color.clear))
                    .contentShape(Rectangle())
                    .onTapGesture { m.clickCut(c) }
                    .tip(tr("Markieren: I/O ändern Anfang/Ende, ⇧I/⇧O springen dorthin, Esc hebt auf", "Select: I/O change start/end, ⇧I/⇧O jump there, Esc deselects"))
                    Divider()
                }
            }
        }
    }
}

/// Ein Teil der Ausschnittliste in der rechten Spalte, mit Anfang und Ende
struct PartRow: View {
    @ObservedObject var m: EditModel
    let n: Int
    let p: CollectPart

    var fps: Double { Double(p.fpsNum) / Double(max(1, p.fpsDen)) }
    var here: Bool { p.path == m.job.source.path }
    var first: Int { Int((p.start * fps).rounded()) }
    var last: Int { max(first, Int(((p.start + p.length) * fps).rounded()) - 1) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(timecode(first, fps)) – \(timecode(last, fps))")
                        .font(.system(.callout, design: .monospaced)).fixedSize()
                    Text(tr("Ausschnitt \(n) · \(duration(p.length))", "Clip \(n) · \(duration(p.length))") + (here ? "" : " · \(p.name)"))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    if here { if m.playing { m.togglePlay() }; m.selectedCut = nil; m.cur = min(m.frames - 1, first) }
                    else { openForCollecting(p.url, start: p.start, length: p.length, part: p.id) }
                } label: { Image(systemName: "eye") }.buttonStyle(.borderless)
                    .tip(here ? tr("Zum Anfang des Ausschnitts", "Go to start of clip") : tr("Ausschnitt öffnen", "Open clip"))
                Button { Collector.shared.parts.removeAll { $0.id == p.id } } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless)
                    .tip(tr("Ausschnitt entfernen", "Remove clip"))
            }
            .padding(.vertical, 6).padding(.horizontal, 8)
            Divider()
        }
    }
}

/// Zeitleiste mit gelben Griffen für Anfang und Ende und roter Abspielposition
struct TrimBar: View {
    @ObservedObject var m: EditModel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x: (Int) -> Double = { Double($0) / Double(max(1, m.frames - 1)) * w }
            let yellow = Color(red: 0.94, green: 0.62, blue: 0.15)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08))
                Rectangle().fill(yellow.opacity(0.25))
                    .overlay(VStack { Rectangle().fill(yellow).frame(height: 2); Spacer(); Rectangle().fill(yellow).frame(height: 2) })
                    .frame(width: max(1, x(m.outF) - x(m.inF)))
                    .offset(x: x(m.inF))
                // Blenden als Schrägen, zur Sichtbarkeit mindestens 22 Punkte breit
                let real = x(m.inF + Int(m.fadeSeconds * m.fps)) - x(m.inF)
                let fw = min(max(22, real), max(0, x(m.outF) - x(m.inF)) / 3)
                if m.fadeIn {
                    Path { p in p.move(to: .zero); p.addLine(to: CGPoint(x: fw, y: 0)); p.addLine(to: CGPoint(x: 0, y: geo.size.height)); p.closeSubpath() }
                        .fill(Color.black.opacity(0.6)).frame(width: max(1, fw)).offset(x: x(m.inF)).allowsHitTesting(false)
                }
                if m.fadeOut {
                    Path { p in p.move(to: .zero); p.addLine(to: CGPoint(x: fw, y: 0)); p.addLine(to: CGPoint(x: fw, y: geo.size.height)); p.closeSubpath() }
                        .fill(Color.black.opacity(0.6)).frame(width: max(1, fw)).offset(x: x(m.outF) - fw).allowsHitTesting(false)
                }
                UnevenRoundedRectangle(topLeadingRadius: 3, bottomLeadingRadius: 3).fill(yellow)
                    .frame(width: 9).offset(x: x(m.inF) - 9)
                UnevenRoundedRectangle(bottomTrailingRadius: 3, topTrailingRadius: 3).fill(yellow)
                    .frame(width: 9).offset(x: x(m.outF))
                ForEach(m.cuts, id: \.lowerBound) { c in
                    Rectangle().fill(m.selectedCut == c ? Color.accentColor : Color(red: 0.72, green: 0.26, blue: 0.24).opacity(0.85))
                        .frame(width: max(2, x(c.upperBound + 1) - x(c.lowerBound))).offset(x: x(c.lowerBound))
                        .allowsHitTesting(false)
                }
                Rectangle().fill(Color.red).frame(width: 2).padding(.vertical, -4).offset(x: x(m.cur) - 1)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let f = max(0, min(m.frames - 1, Int((g.location.x / w * Double(m.frames - 1)).rounded())))
                    if m.barTarget.isEmpty {
                        let sx = g.startLocation.x
                        m.barTarget = abs(sx - (x(m.inF) - 4)) < 9 ? "in" : abs(sx - (x(m.outF) + 4)) < 9 ? "out" : "kopf"
                        if m.playing { m.togglePlay() }
                    }
                    let before = m.cur
                    defer { if m.cur != before { m.skim(false) } }
                    switch m.barTarget {
                    case "in": m.inF = min(f, m.outF); m.cur = m.inF
                    case "out": m.outF = max(f, m.inF); m.cur = m.outF
                    default:
                        m.cur = f
                        // Klick neben den markierten Bereich hebt die Markierung auf
                        if let c = m.selectedCut, !c.contains(f) { m.selectedCut = nil }
                    }
                }
                .onEnded { _ in m.barTarget = "" })
        }
        .frame(height: 34)
    }
}

/// Bildregler; Doppelklick auf einen Regler setzt ihn zurück
struct ColorSliders: View {
    @ObservedObject var m: EditModel

    func row(_ title: String, _ v: Binding<Double>, _ range: ClosedRange<Double>, _ neutral: Double, _ text: String) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(text).monospacedDigit().foregroundStyle(v.wrappedValue == neutral ? .secondary : .primary)
            }
            // Regler bewegen schaltet von „Vorher“ zurück auf „Nachher“
            Slider(value: Binding(get: { v.wrappedValue }, set: { v.wrappedValue = ($0 * 100).rounded() / 100; if m.showOriginal { m.showOriginal = false } }),
                   in: range)
                .controlSize(.small)
                .labelsHidden()
                .simultaneousGesture(TapGesture(count: 2).onEnded { v.wrappedValue = neutral; m.showOriginal = false })
        }
    }

    func signed(_ v: Double) -> String { let i = Int((v * 100).rounded()); return i > 0 ? "+\(i)" : "\(i)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 3) {
                HStack {
                    Text(tr("Weißabgleich", "White balance"))
                    Spacer()
                    Text(m.white.isEmpty ? tr("aus", "off") : tr("\(Int((m.whiteMix * 100).rounded())) %", "\(Int((m.whiteMix * 100).rounded()))%")).monospacedDigit()
                        .foregroundStyle(m.white.isEmpty ? .secondary : .primary)
                }
                HStack(spacing: 8) {
                    Button { m.startPicking() } label: { Image(systemName: "eyedropper").frame(width: 20, height: 14) }
                        .buttonStyle(.borderedProminent).tint(m.picking ? Color.accentColor : Color.gray).controlSize(.small)
                        .tip(tr("Pipette: neutrale Stelle im Bild anklicken", "Eyedropper: click a neutral spot in the picture")).accessibilityLabel(tr("Weißabgleich-Pipette", "White balance eyedropper"))
                    Slider(value: Binding(get: { m.white.isEmpty ? 0 : m.whiteMix },
                                          set: { m.whiteMix = ($0 * 100).rounded() / 100; if m.showOriginal { m.showOriginal = false } }), in: 0...1)
                        .controlSize(.small).labelsHidden().disabled(m.white.isEmpty)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { m.white = []; m.whiteMix = 1; m.showOriginal = false })
                }
                if m.picking {
                    Text(tr("Weiße oder graue Stelle im Bild anklicken", "Click a white or gray spot in the picture")).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            row(tr("Mitten", "Midtones"), $m.bright, -0.5...0.5, 0, signed(m.bright))
            // S-Kurve, Schwarz und Weiß bleiben
            row(tr("Kontrast", "Contrast"), $m.contr, -1...1, 0, signed(m.contr))
            row(tr("Sättigung", "Saturation"), $m.satur, 0...2, 1, tr("\(Int((m.satur * 100).rounded())) %", "\(Int((m.satur * 100).rounded()))%"))
            row(tr("Wärme", "Warmth"), $m.warm, -0.5...0.5, 0, signed(m.warm))
            row("Teal & Orange", $m.cine, 0...1, 0, "\(Int((m.cine * 100).rounded()))")
            HStack {
                Spacer()
                Button(tr("Farbe zurücksetzen", "Reset Color")) { m.resetColor() }.controlSize(.small).fixedSize()
            }
        }
    }
}

/// Auswahlfelder in gleich breiten Spalten, bricht in mehrere Reihen um, damit nie etwas abgeschnitten wird
struct ChoiceGrid<T: Hashable>: View {
    let items: [(String, T)]
    let selected: T
    var columns = 4
    let pick: (T) -> Void

    var body: some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(Array(stride(from: 0, to: items.count, by: columns)), id: \.self) { a in
                GridRow {
                    ForEach(a..<(a + columns), id: \.self) { k in
                        if k < items.count {
                            let on = items[k].1 == selected
                            Button { pick(items[k].1) } label: {
                                Text(items[k].0).lineLimit(1).frame(maxWidth: .infinity).padding(.vertical, 5)
                                    .foregroundStyle(on ? Color.white : Color.primary)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.accentColor : Color.primary.opacity(0.09)))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else { Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                    }
                }
            }
        }
    }
}

/// Abschnitt der rechten Spalte: kleine Überschrift, darunter der Inhalt
struct InspectorSection<C: View>: View {
    let title: String
    @ViewBuilder var content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Klickfläche über dem Bild: meldet Klicks (Punkt von oben links) und Ziehen (Weg seit dem Drücken, nil = losgelassen)
struct MouseArea: NSViewRepresentable {
    let cursor: NSCursor
    let click: (CGPoint) -> Void
    let drag: (CGSize?) -> Void

    final class Area: NSView {
        var cursor = NSCursor.arrow, click: (CGPoint) -> Void = { _ in }, drag: (CGSize?) -> Void = { _ in }
        private var start: CGPoint?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
        override func mouseDown(with e: NSEvent) {
            start = e.locationInWindow
            click(convert(e.locationInWindow, from: nil))
        }
        override func mouseDragged(with e: NSEvent) {
            guard let s = start else { return }
            drag(CGSize(width: e.locationInWindow.x - s.x, height: s.y - e.locationInWindow.y))
        }
        override func mouseUp(with e: NSEvent) { start = nil; drag(nil) }
    }
    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ v: Area, context: Context) {
        v.click = click; v.drag = drag
        if v.cursor != cursor { v.cursor = cursor; v.window?.invalidateCursorRects(for: v) }
    }
}

/// Vorschau: im Reiter Zuschnitt das ganze Bild mit Rahmen, sonst das fertig zugeschnittene Bild
struct EditorPreview: View {
    @ObservedObject var m: EditModel
    let showFrame: Bool
    @Environment(\.displayScale) private var displayScale

    /// Mitte der Ansicht so begrenzen, dass kein Rand neben dem Bild erscheint
    private func clamp(_ v: Double, _ lo: Double, _ hi: Double, _ view: Double) -> Double {
        hi - lo <= view ? (lo + hi) / 2 : min(max(v, lo + view / 2), hi - view / 2)
    }

    var body: some View {
        GeometryReader { g in
            let area = showFrame ? CGRect(x: 0, y: 0, width: m.vw, height: m.vh) : m.crop
            let zoomed = m.zoom && !showFrame
            let s = zoomed ? 2 / displayScale * m.outWidth / area.width
                           : max(0.01, min((g.size.width - 24) / area.width, (g.size.height - 24) / area.height))
            let mid = zoomed ? CGPoint(x: clamp(m.zoomAt.x, area.minX, area.maxX, g.size.width / s), y: clamp(m.zoomAt.y, area.minY, area.maxY, g.size.height / s))
                             : CGPoint(x: area.midX, y: area.midY)
            ZStack {
                Color.black
                Group {
                    if let p = m.player {
                        ZStack {
                            PlayerSurface(player: p)
                            PlayerSurface(player: m.cutPlayer).opacity(m.showCut ? 1 : 0)
                        }
                    }
                    else if let img = m.still {
                        ZStack {
                            Image(nsImage: img).resizable()
                            StreamSurface(stream: m.stream).opacity(m.showCut ? 1 : 0)
                        }
                    }
                    else { ProgressView().controlSize(.small) }
                }
                .frame(width: m.vw * s, height: m.vh * s)
                .overlay {
                    if !showFrame, m.wantsFiltered, let f = m.filtered, f.frame == m.cur {
                        Image(decorative: f.image, scale: 1).resizable().interpolation(zoomed ? .none : .high)
                            .frame(width: f.crop.width * s, height: f.crop.height * s)
                            .position(x: f.crop.midX * s, y: f.crop.midY * s)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if showFrame { CropOverlay(m: m) } else {
                        // alles außerhalb des Ausschnitts schwarz abdecken
                        Path { p in
                            p.addRect(CGRect(x: -4, y: -4, width: m.vw * s + 8, height: m.vh * s + 8))
                            p.addRect(CGRect(x: m.crop.minX * s, y: m.crop.minY * s, width: m.crop.width * s, height: m.crop.height * s))
                        }
                        .fill(Color.black, style: FillStyle(eoFill: true))
                        .allowsHitTesting(false)
                    }
                }
                .position(x: g.size.width / 2 + (m.vw / 2 - mid.x) * s, y: g.size.height / 2 + (m.vh / 2 - mid.y) * s)
            }
            .clipped()
            // Klickfläche genau so groß wie das Vorschaufenster: clipped() schneidet nur das Bild ab, nicht die Klicks.
            // Am vergrößerten Bild befestigt, lag sie über den Knöpfen (Fehler in 1.58.0)
            .overlay {
                if !showFrame && (zoomed || m.picking) {
                    MouseArea(cursor: m.picking ? .crosshair : .openHand) { p in
                        if m.picking { m.pick(CGPoint(x: mid.x + (p.x - g.size.width / 2) / s, y: mid.y + (p.y - g.size.height / 2) / s)) }
                    } drag: { d in
                        guard zoomed, !m.picking else { return }
                        guard let d else { m.zoomFrom = nil; return }
                        if m.zoomFrom == nil { m.zoomFrom = mid }
                        let o = m.zoomFrom ?? mid
                        m.zoomAt = CGPoint(x: clamp(o.x - d.width / s, area.minX, area.maxX, g.size.width / s),
                                           y: clamp(o.y - d.height / s, area.minY, area.maxY, g.size.height / s))
                    }
                }
            }
        }
    }
}

struct ShortcutList: View {
    let keys: [(String, String)] = [
        (tr("Leertaste", "Space"), tr("Abspielen / Anhalten", "play / pause")), ("← →", tr("1 Bild zurück / vor", "1 frame back / forward")), ("⇧← ⇧→", tr("1 Sekunde zurück / vor", "1 second back / forward")),
        ("I  O", tr("Anfang / Ende setzen", "set start / end")), ("⇧I  ⇧O", tr("zum Anfang / Ende springen", "go to start / end")), ("⌥I  ⌥O", tr("Anfang / Ende löschen", "clear start / end")),
        ("⌫", tr("Bereich entfernen", "remove section")), (tr("Klick auf Bereich", "Click a section"), tr("markieren, I/O ändern ihn, Esc hebt auf", "select, I/O change it, Esc deselects")), ("⌘Z  ⇧⌘Z", tr("widerrufen / wiederholen", "undo / redo")), ("⌘K", tr("in die Ausschnittliste", "add to clip list")),
        (tr("ziehen", "Drag"), tr("Rahmen: um die Mitte", "frame: around the center")), (tr("⌥ ziehen", "⌥ drag"), tr("Rahmen: nur diese Seite", "frame: this side only")), (tr("⇧ ziehen", "⇧ drag"), tr("Rahmen: proportional, gerade verschieben", "frame: proportional, move straight"))]
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            ForEach(keys, id: \.0) { k in
                GridRow { Text(k.0).fontWeight(.semibold); Text(k.1).foregroundStyle(.secondary) }
            }
        }
        .font(.callout).fixedSize().padding(16)
    }
}

/// Zwei Filmstücke mit einer Lücke dazwischen: an = ein Pfeil springt darüber, aus = die Lücke ist gefüllt
struct SkipIcon: View {
    let on: Bool
    var body: some View {
        Canvas { c, z in
            let ink = GraphicsContext.Shading.foreground, w = z.width, h = z.height
            let top = h * 0.62, bar = h - top
            c.fill(Path(roundedRect: CGRect(x: 0, y: top, width: w * 0.27, height: bar), cornerRadius: 1.5), with: ink)
            c.fill(Path(roundedRect: CGRect(x: w * 0.73, y: top, width: w * 0.27, height: bar), cornerRadius: 1.5), with: ink)
            let gap = CGRect(x: w * 0.35, y: top, width: w * 0.30, height: bar)
            if on {
                c.stroke(Path(roundedRect: gap.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1), with: ink, style: StrokeStyle(lineWidth: 1, dash: [1.6, 1.4]))
                var a = Path()
                a.move(to: CGPoint(x: w * 0.14, y: h * 0.48))
                a.addQuadCurve(to: CGPoint(x: w * 0.84, y: h * 0.42), control: CGPoint(x: w * 0.48, y: -h * 0.36))
                c.stroke(a, with: ink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
                var tip = Path()
                tip.addLines([CGPoint(x: w * 0.66, y: h * 0.40), CGPoint(x: w * 0.85, y: h * 0.46), CGPoint(x: w * 0.89, y: h * 0.10)])
                c.stroke(tip, with: ink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
            } else {
                c.fill(Path(roundedRect: gap, cornerRadius: 1), with: ink)
                var a = Path()
                a.move(to: CGPoint(x: w * 0.10, y: h * 0.28)); a.addLine(to: CGPoint(x: w * 0.88, y: h * 0.28))
                a.move(to: CGPoint(x: w * 0.76, y: h * 0.08)); a.addLine(to: CGPoint(x: w * 0.89, y: h * 0.28)); a.addLine(to: CGPoint(x: w * 0.76, y: h * 0.48))
                c.stroke(a, with: ink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

struct EditorView: View {
    @ObservedObject var col = Collector.shared
    @ObservedObject var m: EditModel
    var close: () -> Void
    var tab: Int { m.tab }
    /// Breite der rechten Spalte: fest, nur die Vorschau gibt nach
    static let inspectorW: CGFloat = 340

    var cropChanged: Bool { !m.cropIsFull || m.exact }
    var colorChanged: Bool { m.bright != 0 || m.contr != 0 || m.satur != 1 || m.warm != 0 || m.cine != 0 || !m.white.isEmpty }
    var filterChanged: Bool { m.deint != 0 || m.denoise != 0 || m.sharpen > 0.001 }
    var cutChanged: Bool { !m.cuts.isEmpty || m.fadeIn || m.fadeOut }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text(m.clipText).monospacedDigit()
                        Spacer()
                        Button { m.zoom.toggle() } label: { Text(tr("200 %", "200%")).frame(width: 44) }
                            .buttonStyle(.borderedProminent)
                            .tint(m.zoom && tab != 0 ? Color.accentColor : Color.gray)
                            .disabled(tab == 0)
                            .tip(tr("Vergrößern, ziehen verschiebt das Bild", "Zoom in, drag to move the picture"))
                        // ein Knopf zum Hin- und Herschalten, damit die Maus an einer Stelle bleibt
                        Button { m.showOriginal.toggle() } label: { Text(m.showOriginal ? tr("Vorschau aus", "Preview Off") : tr("Vorschau an", "Preview On")).frame(width: 88) }
                            .buttonStyle(.borderedProminent)
                            .tint(m.showOriginal ? Color.gray : Color.accentColor)
                            .tip(tr("Vorher/Nachher, nur in der Vorschau", "Before/after, preview only"))
                    }
                    .font(.callout).lineLimit(1)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    if !m.note.isEmpty {
                        Text(m.note).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.bottom, 8)
                    }
                    EditorPreview(m: m, showFrame: tab == 0)
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                inspector.frame(width: Self.inspectorW)
            }
            Divider()
            timeline
            Divider()
            footer
        }
        .frame(minWidth: 1120, minHeight: 650)
    }

    var inspector: some View {
        VStack(spacing: 0) {
            Picker("", selection: $m.tab) {
                Text(cropChanged ? tr("Zuschnitt •", "Crop •") : tr("Zuschnitt", "Crop")).tag(0)
                Text(colorChanged ? tr("Farbe •", "Color •") : tr("Farbe", "Color")).tag(1)
                Text(filterChanged ? tr("Filter •", "Filters •") : tr("Filter", "Filters")).tag(3)
                Text(cutChanged ? tr("Schnitt •", "Trim •") : tr("Schnitt", "Trim")).tag(2)
            }
            .pickerStyle(.segmented).labelsHidden()
            .tip(tr("Punkt = geändert", "Dot = changed"))
            .padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch tab {
                    case 0: cropTab
                    case 1: ColorSliders(m: m)
                    case 3: filterTab
                    default: cutTab
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    @ViewBuilder var filterTab: some View {
        InspectorSection(title: tr("Schärfen", "Sharpen")) {
            HStack(spacing: 10) {
                Slider(value: Binding(get: { m.sharpen / MediaInfo.sharpenMax * 100 }, set: { m.sharpen = $0.rounded() / 100 * MediaInfo.sharpenMax; if m.showOriginal { m.showOriginal = false } }), in: 0...100)
                    .controlSize(.small).labelsHidden()
                    .simultaneousGesture(TapGesture(count: 2).onEnded { m.sharpen = 0 })
                Text("\(MediaInfo.sharpenShown(m.sharpen))").monospacedDigit().frame(width: 30, alignment: .trailing)
                    .foregroundStyle(m.sharpen > 0.001 ? .primary : .secondary)
            }
        }
        InspectorSection(title: tr("Entrauschen", "Denoise")) {
            Picker("", selection: Binding(get: { m.denoise }, set: { m.denoise = $0; if m.showOriginal { m.showOriginal = false } })) {
                Text(tr("Aus", "Off")).tag(0); Text(tr("Leicht", "Light")).tag(1); Text(tr("Mittel", "Medium")).tag(2); Text(tr("Stark", "Strong")).tag(3)
            }
            .pickerStyle(.segmented).labelsHidden()
        }
        InspectorSection(title: tr("Zeilensprung entfernen", "Deinterlace")) {
            Picker("", selection: Binding(get: { m.deint }, set: { m.deint = $0; if m.showOriginal { m.showOriginal = false } })) {
                Text(tr("Automatisch", "Automatic")).tag(0); Text(tr("An", "On")).tag(1); Text(tr("Aus", "Off")).tag(2)
            }
            .pickerStyle(.segmented).labelsHidden()
            Text(m.deint == 1 ? tr("Ergebnis: \(fpsText(m.fps * 2)) Bilder/s", "Result: \(fpsText(m.fps * 2)) fps") : m.info.interlaced ? tr("Zeilensprung erkannt", "Interlacing detected") : tr("Kein Zeilensprung erkannt", "No interlacing detected"))
                .font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            Spacer()
            Button(tr("Filter zurücksetzen", "Reset Filters")) { m.resetFilters() }.controlSize(.small).disabled(!filterChanged)
        }
    }

    @ViewBuilder var cropTab: some View {
        InspectorSection(title: tr("Seitenverhältnis", "Aspect ratio")) {
            Picker("", selection: Binding(get: { m.shape }, set: { m.setShape($0) })) {
                Text(tr("Querformat", "Landscape")).tag(0)
                Text(tr("Quadrat", "Square")).tag(1)
                Text(tr("Hochformat", "Portrait")).tag(2)
            }
            .pickerStyle(.segmented).labelsHidden()
            if m.shape != 1 { ChoiceGrid(items: EditModel.shapes[m.shape], selected: m.ratio, columns: 3) { m.setRatio($0) } }
        }
        InspectorSection(title: tr("Schwarze Ränder erkennen", "Detect black bars")) {
            HStack(spacing: 8) {
                Button { m.autoCrop(here: true) } label: { Text(tr("In diesem Bild", "In This Frame")).frame(maxWidth: .infinity) }
                    .tip(tr("Nur das Bild am Abspielkopf", "Only the frame at the playhead"))
                Button { m.autoCrop() } label: { Text(tr("Im ganzen Film", "In Entire Video")).frame(maxWidth: .infinity) }
                    .tip(tr("Größter Bildbereich, keine Szene wird beschnitten", "Largest picture area, no scene gets cropped"))
            }
            .disabled(m.searchingBars)
            if m.searchingBars { Text(tr("Suche…", "Searching…")).font(.callout).foregroundStyle(.secondary) }
            if !m.barsNote.isEmpty { Text(m.barsNote).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if !m.barsWarn.isEmpty && m.crop == m.picture { Text(m.barsWarn).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        }
        InspectorSection(title: tr("Bildausschnitt", "Crop")) {
            let ri = m.ratioInfo
            Text(m.cropText).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(ri.text).foregroundStyle(ri.exact ? Color.green : Color.secondary).fixedSize(horizontal: false, vertical: true)
            let near = m.nearFormat
            HStack(spacing: 8) {
                Button { m.resetCrop() } label: { Text(tr("Zuschnitt aufheben", "Remove Crop")).lineLimit(1).fixedSize().frame(maxWidth: near == nil ? nil : .infinity) }
                    .disabled(m.cropIsFull)
                    .tip(tr("Ganzes Bild", "Full picture"))
                if let near {
                    Button { m.applyNearFormat() } label: { Text(tr("\(near.name) anwenden", "Apply \(near.name)")).lineLimit(1).fixedSize().frame(maxWidth: .infinity) }
                        .tip(tr("Rahmen mittig auf dieses Seitenverhältnis setzen", "Center the frame at this aspect ratio"))
                }
            }
        }
        .font(.callout).monospacedDigit()
        let ex = m.exactInfo
        InspectorSection(title: tr("Ausgabegröße", "Output size")) {
            ChoiceGrid(items: [("Auto", 0), ("720p", 720), ("1080p", 1080), ("4K", 2160)], selected: m.exact ? m.exactH : 0) { h in
                m.exact = h > 0
                if h > 0 { m.exactH = h; m.suggestKeep() }
            }
            .tip(tr("Auto: wie Voreinstellung. Sonst exakt diese Größe.", "Auto: as in the preset. Otherwise exactly this size."))
            Text(ex.out).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.callout)
        if m.exact && m.forcedStretch >= 0.5 {
            InspectorSection(title: tr("Wenn das Format nicht passt", "If the format doesn’t match")) {
                ChoiceGrid(items: [(tr("Einpassen", "Fit"), true), (tr("Auf \(m.stretchTarget) strecken", "Stretch to \(m.stretchTarget)"), false)], selected: m.exactKeep, columns: 2) { m.exactKeep = $0 }
                Text(m.exactKeep ? tr("Ohne Verzerrung", "No distortion")
                     : ex.stretch >= 0.5 ? tr("\(num(ex.stretch, 1)) % verzerrt", "\(num(ex.stretch, 1))% distorted")
                     : tr("Unter 0,5 % verzerrt", "Less than 0.5% distorted"))
                    .foregroundStyle(!m.exactKeep && ex.stretch > 3 ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
        }
    }

    func fadeButton(_ title: String, _ on: Binding<Bool>, _ help: String) -> some View {
        Button { on.wrappedValue.toggle() } label: { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent).tint(on.wrappedValue ? Color.accentColor : Color.gray)
            .tip(help)
    }

    @ViewBuilder var cutTab: some View {
        InspectorSection(title: tr("Blenden (\(secondsText(m.fadeSeconds)), Bild und Ton)", "Fades (\(secondsText(m.fadeSeconds)), video and audio)")) {
            HStack(spacing: 8) {
                fadeButton(tr("Einblenden", "Fade In"), $m.fadeIn, tr("Bild und Ton einblenden, Dauer in den Einstellungen (⌘,)", "Fade in video and audio, duration in Settings (⌘,)"))
                fadeButton(tr("Ausblenden", "Fade Out"), $m.fadeOut, tr("Bild und Ton ausblenden, Dauer in den Einstellungen (⌘,)", "Fade out video and audio, duration in Settings (⌘,)"))
            }
        }
        if !m.job.forCollecting {
            let total = m.cuts.reduce(0) { $0 + $1.count }
            InspectorSection(title: m.cuts.isEmpty ? tr("Entfernte Bereiche", "Removed sections") : tr("Entfernte Bereiche (\(m.cuts.count), zusammen \(duration(Double(total) / m.fps)))", "Removed sections (\(m.cuts.count), total \(duration(Double(total) / m.fps)))")) {
                CutList(m: m)
            }
        }
        InspectorSection(title: col.parts.isEmpty ? tr("Ausschnittliste", "Clip List") : tr("Ausschnittliste (\(col.parts.count), zusammen \(duration(col.total)))", "Clip list (\(col.parts.count), total \(duration(col.total)))")) {
            if !col.parts.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(col.parts.enumerated()), id: \.element.id) { n, p in PartRow(m: m, n: n + 1, p: p) }
                }
            }
            Button { m.collect() } label: { Text(tr("Als Ausschnitt \(col.parts.count + 1) hinzufügen", "Add as Clip \(col.parts.count + 1)")).frame(maxWidth: .infinity) }
                .tip(tr("Anfang bis Ende in die Ausschnittliste (⌘K)", "Add start to end to the clip list (⌘K)"))
            Button { CollectorController.show() } label: { Text(tr("Ausschnittliste öffnen", "Open Clip List")).frame(maxWidth: .infinity) }
                .tip(tr("Ausschnitte sortieren und verbinden (⇧⌘K)", "Sort and join clips (⇧⌘K)"))
            if m.cuts.contains(where: { $0.overlaps(min(m.inF, m.outF)...max(m.inF, m.outF)) }) {
                Text(tr("Ausschnitte enthalten auch entfernte Bereiche.", "Clips also include removed sections."))
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Knopf mit Taste dahinter, z. B. „Anfang setzen: I“
    func keyButton(_ title: String, _ key: String, _ help: String, _ go: @escaping () -> Void) -> some View {
        Button(action: go) { Text(title + ": ") + Text(key).foregroundColor(.secondary) }.fixedSize().tip(help)
    }

    /// Zeit von Anfang bzw. Ende; blau, wenn ein entfernter Bereich markiert ist
    func markTime(_ f: Int) -> some View {
        Text(timecode(f, m.fps)).font(.system(.callout, design: .monospaced)).fixedSize()
            .foregroundStyle(m.selectedCut == nil ? Color.primary : Color.accentColor)
    }

    /// blau = Ton ist auch beim Springen mit den Pfeiltasten und beim Ziehen zu hören
    var skimButton: some View {
        Button { m.skimOn.toggle() } label: { Image(systemName: "waveform").frame(width: 22, height: 16) }
            .buttonStyle(.borderedProminent)
            .tint(m.skimOn ? Color.accentColor : Color.gray)
            .tip(m.skimOn ? tr("Audio-Skimming: an", "Audio skimming: on") : tr("Audio-Skimming: aus", "Audio skimming: off"))
            .accessibilityLabel(tr("Audio-Skimming", "Audio skimming")).accessibilityValue(m.skimOn ? tr("an", "on") : tr("aus", "off"))
    }

    /// blau = Play überspringt die roten Bereiche, grau = sie werden mitgespielt
    var skipButton: some View {
        Button { m.skipCuts.toggle() } label: { SkipIcon(on: m.skipCuts).frame(width: 26, height: 16) }
            .buttonStyle(.borderedProminent)
            .tint(m.skipCuts ? Color.accentColor : Color.gray)
            .tip(m.skipCuts ? tr("Entfernte Bereiche: überspringen", "Removed sections: skip") : tr("Entfernte Bereiche: mitspielen", "Removed sections: play"))
            .accessibilityLabel(tr("Entfernte Bereiche überspringen", "Skip removed sections")).accessibilityValue(m.skipCuts ? tr("an", "on") : tr("aus", "off"))
    }

    var timeline: some View {
        VStack(spacing: 10) {
            HStack(spacing: 0) {
                HStack(spacing: 10) {
                    keyButton(tr("Anfang setzen", "Set Start"), "I", tr("Anfang am Abspielkopf setzen", "Set start at the playhead")) { m.setIn() }
                    keyButton(tr("Gehe zum Anfang", "Go to Start"), "⇧I", tr("Zum Anfang springen", "Go to start")) { m.goIn() }
                    markTime(m.markIn)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
                HStack(spacing: 10) {
                    Button { m.step(-1) } label: { Image(systemName: "chevron.left") }.tip(tr("Ein Bild zurück (←)", "One frame back (←)"))
                    Button { m.togglePlay() } label: { Image(systemName: m.playing || m.starting ? "pause.fill" : "play.fill").frame(width: 22) }
                        .tip(tr("Abspielen / Anhalten (Leertaste)", "Play / pause (space)"))
                    Button { m.step(1) } label: { Image(systemName: "chevron.right") }.tip(tr("Ein Bild vor (→)", "One frame forward (→)"))
                    if m.info.audioIndex != nil { skimButton }
                    if !m.cuts.isEmpty { skipButton }
                    Text(timecode(m.cur, m.fps)).font(.system(.title3, design: .monospaced)).fixedSize()
                }
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    markTime(m.markOut)
                    keyButton(tr("Gehe zum Ende", "Go to End"), "⇧O", tr("Zum Ende springen", "Go to end")) { m.goOut() }
                    keyButton(tr("Ende setzen", "Set End"), "O", tr("Ende am Abspielkopf setzen", "Set end at the playhead")) { m.setOut() }
                }
                .frame(maxWidth: .infinity)
            }
            TrimBar(m: m).padding(.horizontal, 10)
            HStack {
                if !m.job.forCollecting {
                    Button { m.removeRange() } label: { Text(tr("Bereich entfernen  ", "Remove Section  ")) + Text("⌫").foregroundColor(.white.opacity(0.75)) }
                        .buttonStyle(.borderedProminent).tint(Color(red: 0.72, green: 0.26, blue: 0.24))
                        .tip(tr("Anfang bis Ende entfernen (⌫)", "Remove start to end (⌫)"))
                }
                Spacer()
                Button { m.showKeys.toggle() } label: { Label(tr("Tastenkürzel", "Shortcuts"), systemImage: "keyboard") }
                    .buttonStyle(.borderless)
                    .popover(isPresented: $m.showKeys) { ShortcutList() }
            }
            .overlay {
                // Anfang und Ende zählen beide mit; blau wie die Zeiten oben, wenn ein entfernter Bereich markiert ist
                HStack(spacing: 6) {
                    Text(tr("Länge:", "Length:")).font(.callout).foregroundStyle(.secondary)
                    markTime(abs(m.markOut - m.markIn) + 1)
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    var footer: some View {
        HStack(spacing: 10) {
            Button(tr("Alles zurücksetzen", "Reset All")) { m.resetCrop(); m.clearIn(); m.clearOut(); m.resetColor(); m.resetFilters(); m.exact = false; m.fadeIn = false; m.fadeOut = false; m.cuts = [] }
            Button { m.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(m.undoList.isEmpty).tip(tr("Widerrufen (⌘Z)", "Undo (⌘Z)"))
            Button { m.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(m.redoList.isEmpty).tip(tr("Wiederholen (⇧⌘Z)", "Redo (⇧⌘Z)"))
            Spacer()
            Button(tr("Abbrechen", "Cancel")) { close() }.keyboardShortcut(.cancelAction)
            if m.job.forCollecting {
                // aus der Ausschnittliste geöffnet: „Übernehmen“ ändert den Teil an seinem Platz
                if let n = col.number(of: m.job.collectPartID), let id = m.job.collectPartID {
                    Button(tr("Übernehmen", "Apply")) { if m.playing { m.togglePlay() }; col.update(id, from: m); close() }
                        .keyboardShortcut(.defaultAction)
                        .tip(tr("Anfang und Ende von Ausschnitt \(n) ändern", "Change start and end of clip \(n)"))
                }
            } else {
                Button(tr("Übernehmen", "Apply")) {
                    m.takeOver()
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .tip(m.job.state == .done ? tr("Wird neu kodiert, die alte Datei kommt danach in den Papierkorb.", "Will be encoded again, the old file then goes to the Trash.") : tr("Änderungen übernehmen", "Apply changes"))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

/// Hält das Fenster, die Tastatur-Überwachung und das Modell zusammen
/// Beantwortet Bearbeiten › Widerrufen / Wiederholen aus der Menüleiste. Das Menü schickt „undo:“ und „redo:“ an das
/// vordere Fenster; ohne diese Klasse blieben beide Einträge grau, obwohl ⌘Z ging. Die Menüleiste selbst bleibt unberührt.
final class EditorWindow: NSWindow {
    weak var model: EditModel?

    @objc func undo(_ sender: Any?) { model?.undo() }
    @objc func redo(_ sender: Any?) { model?.redo() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(undo(_:)) { return model?.undoList.isEmpty == false }
        if item.action == #selector(redo(_:)) { return model?.redoList.isEmpty == false }
        return super.validateMenuItem(item)
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) { return model?.undoList.isEmpty == false }
        if item.action == #selector(redo(_:)) { return model?.redoList.isEmpty == false }
        return super.validateUserInterfaceItem(item)
    }
}

final class EditorController: NSObject, NSWindowDelegate {
    static var open: [UUID: EditorController] = [:]
    let window: NSWindow
    let model: EditModel
    var monitor: Any?

    /// Startgröße, höchstens so groß wie der Bildschirm
    static var startRect: NSRect {
        let v = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        return NSRect(x: 0, y: 0, width: min(1320, v.width - 40), height: min(860, v.height - 60))
    }

    static func show(_ job: Job) {
        if let c = open[job.id] { c.window.makeKeyAndOrderFront(nil); return }
        guard job.info != nil else { return }
        let c = EditorController(job: job)
        open[job.id] = c
        c.window.makeKeyAndOrderFront(nil)
        sharedQueue.objectWillChange.send()
    }

    init(job: Job) {
        model = EditModel(job: job)
        let win = EditorWindow(contentRect: EditorController.startRect,
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        win.model = model
        window = win
        super.init()
        window.title = (job.forCollecting ? (Collector.shared.number(of: job.collectPartID).map { tr("Ausschnitt \($0): ", "Clip \($0): ") } ?? tr("Für Ausschnittliste: ", "For clip list: ")) : tr("Bearbeiten: ", "Edit: ")) + job.source.lastPathComponent
        model.window = window
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: EditorView(m: model, close: { [weak self] in self?.window.close() }))
        window.center()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, e.window === self.window else { return e }
            let m = self.model
            let shift = e.modifierFlags.contains(.shift), alt = e.modifierFlags.contains(.option)
            if e.modifierFlags.contains(.command) {
                // ⌘K: Teil in die Ausschnittliste; andere ⌘-Tasten gehen ans Menü
                if !shift && e.charactersIgnoringModifiers?.lowercased() == "k" { m.collect(); return nil }
                // ⌘Z / ⇧⌘Z: Änderungen in diesem Fenster widerrufen bzw. wiederholen
                if !alt && e.charactersIgnoringModifiers?.lowercased() == "z" && !(self.window.firstResponder is NSTextView) {
                    if shift { m.redo() } else { m.undo() }
                    return nil
                }
                return e
            }
            let fps1 = max(1, Int(m.fps.rounded()))
            switch e.keyCode {
            case 123: m.step(shift ? -fps1 : -1); return nil
            case 124: m.step(shift ? fps1 : 1); return nil
            case 49: m.togglePlay(); return nil
            case 53 where m.picking: m.picking = false; return nil
            case 53 where m.selectedCut != nil: m.selectedCut = nil; return nil   // Esc: erst die Markierung aufheben
            case 53:
                // Esc schließt wie der rote Knopf, also mit Nachfrage; im Textfeld nur die Eingabe beenden
                if self.window.firstResponder is NSTextView { self.window.makeFirstResponder(nil) } else { self.window.performClose(nil) }
                return nil
            case 51, 117:
                if !m.job.forCollecting && !(self.window.firstResponder is NSTextView) { m.removeRange(); return nil }
            default: break
            }
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "i": if shift { m.goIn() } else if alt { m.clearIn() } else { m.setIn() }; return nil
            case "o": if shift { m.goOut() } else if alt { m.clearOut() } else { m.setOut() }; return nil
            default: return e
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let mon = monitor { NSEvent.removeMonitor(mon) }
        monitor = nil
        model.player?.pause()
        model.cutPlayer.pause()
        if model.player == nil { model.stream.stop() }
        model.skimSound?.close()
        EditorController.open[model.job.id] = nil
        sharedQueue.editingChanged()
    }

    /// roter Knopf, ⌘W und Esc: bei Änderungen nachfragen. „Abbrechen“ und „Übernehmen“ schließen direkt.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.changed else { return true }
        if model.playing { model.togglePlay() }
        let a = NSAlert()
        a.messageText = tr("Änderungen übernehmen?", "Apply changes?")
        a.addButton(withTitle: tr("Übernehmen", "Apply"))
        a.addButton(withTitle: tr("Verwerfen", "Discard")).hasDestructiveAction = true
        a.addButton(withTitle: tr("Weiter bearbeiten", "Keep Editing")).keyEquivalent = "\u{1b}"
        switch a.runModal() {
        case .alertFirstButtonReturn: model.takeOver(); return true
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }
}

// MARK: - Ausschnittliste (Teile aus einem oder mehreren Filmen verlustfrei verbinden)

/// Ein Teil der Ausschnittliste: Zeitbereich aus einer Quelldatei
struct CollectPart: Codable, Identifiable, Equatable {
    var id = UUID()
    var path: String
    var start: Double, length: Double
    var width = 0, height = 0, fpsNum = 25, fpsDen = 1
    var pixFmt = "", fieldOrder = ""
    var videoIndex = 0
    var audioIndex: Int?
    var audioChannels = 0
    // seit 1.66.0; nil bei älteren gespeicherten Einträgen, wird beim Start nachgelesen
    var sarNum: Int?, sarDen: Int?, transfer: String?, colorSpace: String?, colorRange: String?
    /// Vorgabe: Dieser Ausschnitt bestimmt Bildgröße, Bildrate und Ton (seit 1.67.0). Hängt am Ausschnitt, nicht am Platz.
    var lead: Bool?
    var url: URL { URL(fileURLWithPath: path) }
    /// „1920×1080, 25 Bilder/s, Ton stereo“
    var techText: String { width == 0 ? "" : CollectPart.tech(width, height, fps, audioIndex == nil ? 0 : audioChannels) + (hdr ? ", HDR" : "") }
    static func tech(_ w: Int, _ h: Int, _ r: Double, _ channels: Int) -> String {
        let fps = abs(r - r.rounded()) < 0.005 ? "\(Int(r.rounded()))" : String(format: "%.3f", r).replacingOccurrences(of: ".", with: tr(",", "."))
        let ton = channels == 0 ? tr("ohne Ton", "no audio") : tr("Ton ", "") + (channels == 1 ? "mono" : channels == 2 ? "stereo" : tr("\(channels) Kanäle", "\(channels) channels"))
        return tr("\(w)×\(h), \(fps) Bilder/s, \(ton)", "\(w)×\(h), \(fps) fps, \(ton)")
    }
    var name: String { url.lastPathComponent }
    var fpsText: String {
        let f = Double(fpsNum) / Double(max(1, fpsDen))
        return abs(f - f.rounded()) < 0.005 ? "\(Int(f.rounded()))" : String(format: "%.3f", f).replacingOccurrences(of: ".", with: tr(",", "."))
    }
    var fps: Double { Double(fpsNum) / Double(max(1, fpsDen)) }
    var sar: Double { Double(sarNum ?? 1) / Double(max(1, sarDen ?? 1)) }
    var interlaced: Bool { ["tt", "bb", "tb", "bt"].contains(fieldOrder) }
    var hdr: Bool { transfer == "smpte2084" || transfer == "arib-std-b67" }
    /// Farbmatrix; ohne Angabe wie üblich nach der Bildhöhe (bis 576 Zeilen Rec. 601)
    var matrix: String {
        switch colorSpace ?? "" {
        case "smpte170m", "bt470bg": return "bt601"
        case "bt709": return "bt709"
        case "bt2020nc", "bt2020c": return "bt2020"
        case "smpte240m": return "smpte240m"
        case "fcc": return "fcc"
        default: return min(width, height) <= 576 ? "bt601" : "bt709"
        }
    }
    var isRGB: Bool { colorSpace == "gbr" || ["gbr", "rgb", "bgr", "argb", "abgr", "0rgb", "0bgr"].contains { pixFmt.hasPrefix($0) } }
    var fullRange: Bool { isRGB || colorRange == "pc" || pixFmt.hasPrefix("yuvj") }

    init(url: URL, start: Double, length: Double, info i: MediaInfo) {
        path = url.path; self.start = start; self.length = length
        adopt(i)
    }
    /// technische Daten aus der Analyse übernehmen
    mutating func adopt(_ i: MediaInfo) {
        sarNum = i.sarNum; sarDen = i.sarDen; transfer = i.transfer; colorSpace = i.colorSpace; colorRange = i.colorRange
        width = i.width; height = i.height; fpsNum = i.fpsNum; fpsDen = i.fpsDen
        pixFmt = i.pixFmt; fieldOrder = i.fieldOrder
        videoIndex = i.videoIndex; audioIndex = i.audioIndex; audioChannels = i.audioChannels
    }
}

/// Gesicherte Ausschnittliste. Enthält nur Verweise auf die Filme, nicht die Filme selbst.
struct PartsFile: Codable {
    var format = 1
    var ausschnitte: [CollectPart]
    static func read(_ url: URL) -> PartsFile? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(PartsFile.self, from: $0) }
    }
}

extension Array where Element == CollectPart {
    /// Platz des Ausschnitts, an den die anderen angeglichen werden; ohne eigene Wahl der erste
    var leadIndex: Int { firstIndex { $0.lead == true } ?? 0 }
    var leading: CollectPart? { isEmpty ? nil : self[leadIndex] }
}

/// „1 Sekunde“, „2,5 Sekunden“
func secondsText(_ s: Double) -> String {
    let t = s == s.rounded() ? "\(Int(s))" : String(format: "%.1f", s).replacingOccurrences(of: ".", with: tr(",", "."))
    return t + (s == 1 ? tr(" Sekunde", " second") : tr(" Sekunden", " seconds"))
}

/// Zeitangabe hh:mm:ss
/// Farb- und Halbbild-Kennzeichnung einer Spur (für die Zwischendatei übernehmen)
func streamTags(_ url: URL, index: Int) -> [String: String] {
    guard let ffprobe = Tools.ffprobe else { return [:] }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ffprobe)
    p.arguments = ["-v", "error", "-select_streams", "\(index)", "-print_format", "json",
                   "-show_entries", "stream=color_space,color_primaries,color_transfer,color_range,field_order", url.path]
    let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return [:] }
    let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    guard let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let s = (j["streams"] as? [[String: Any]])?.first else { return [:] }
    var r: [String: String] = [:]
    for (k, v) in s { if let v = v as? String, !v.isEmpty, v != "unknown" { r[k] = v } }
    return r
}

/// Vorgaben für das Verbinden: der als Vorgabe gewählte Ausschnitt bestimmt, was angeglichen wird
struct JoinPlan {
    var width = 0, height = 0
    var fpsNum = 25, fpsDen = 1
    var channels = 0
    var pixFmt = "yuv420p"
    /// was sich unterscheidet und darum umgerechnet wird
    var geometry = false, rate = false, deinterlace = false, color = false, format = false, audio = false
    /// Bild wird umgerechnet, sonst bleibt es verlustfrei
    var picture: Bool { geometry || rate || deinterlace || color || format }
    var any: Bool { picture || audio }

    static let formats: Set<String> = ["yuv420p", "yuvj420p", "yuv422p", "yuvj422p", "yuv444p", "yuvj444p",
                                       "yuv420p10le", "yuv422p10le", "yuv444p10le", "gray"]

    init(_ parts: [CollectPart]) {
        guard let f = parts.leading else { return }
        func near(_ a: Double, _ b: Double, _ t: Double) -> Bool { abs(a - b) <= t * max(a, b) }
        width = f.width; height = f.height
        fpsNum = f.fpsNum; fpsDen = f.fpsDen
        channels = (f.audioIndex != nil ? f : parts.first { $0.audioIndex != nil })?.audioChannels ?? 0
        pixFmt = JoinPlan.formats.contains(f.pixFmt) ? f.pixFmt : "yuv420p"
        geometry = parts.contains { $0.width != f.width || $0.height != f.height || !near($0.sar, f.sar, 0.005) }
        rate = parts.contains { !near($0.fps, f.fps, 0.0005) }
        color = parts.contains { $0.matrix != f.matrix || $0.fullRange != f.fullRange || $0.isRGB != f.isRGB }
        format = parts.contains { $0.pixFmt != f.pixFmt }
        audio = parts.contains { ($0.audioIndex == nil) != (f.audioIndex == nil) || $0.audioChannels != f.audioChannels }
        // Halbbilder vertragen weder Skalieren noch eine andere Bildrate
        deinterlace = parts.contains { $0.interlaced } && (geometry || rate || parts.contains { $0.fieldOrder != f.fieldOrder && ($0.interlaced || f.interlaced) })
        if geometry {
            // quadratische Bildpunkte: das Bild wird nur größer, nie kleiner
            if f.sar > 1.005 { width = Int((Double(f.width) * f.sar).rounded()) } else if f.sar < 0.995 { height = Int((Double(f.height) / f.sar).rounded()) }
            width += width % 2; height += height % 2
        }
        if rate {
            // gemessene Raten wie 49,98 auf die übliche Rate setzen
            let std = [(24000, 1001), (24, 1), (25, 1), (30000, 1001), (30, 1), (48, 1), (50, 1), (60000, 1001), (60, 1)]
            if let n = std.min(by: { abs(Double($0.0) / Double($0.1) - f.fps) < abs(Double($1.0) / Double($1.1) - f.fps) }),
               near(Double(n.0) / Double(n.1), f.fps, 0.002) { fpsNum = n.0; fpsDen = n.1 }
        }
    }

    /// Filter für das Bild eines Ausschnitts, nach dem Schneiden
    func filters(_ p: CollectPart, lead f: CollectPart) -> [String] {
        var a: [String] = []
        if deinterlace && p.interlaced {
            // zu mindestens doppelter Bildrate: aus jedem Halbbild ein Bild
            let double = rate && Double(fpsNum) / Double(fpsDen) > p.fps * 1.5
            a.append("bwdif=mode=\(double ? "send_field" : "send_frame"):parity=\(p.fieldOrder == "tt" ? "tff" : p.fieldOrder == "bb" ? "bff" : "auto"):deint=all")
        }
        if rate { a.append("fps=\(fpsNum)/\(fpsDen)") }
        var conv = ""
        if color {
            conv = (p.isRGB ? "" : ":in_color_matrix=\(p.matrix)") + ":out_color_matrix=\(f.matrix)"
                + ":in_range=\(p.fullRange ? "pc" : "tv"):out_range=\(targetFull(f) ? "pc" : "tv")"
        }
        if geometry {
            // einpassen, Rest schwarz; bis 1 % Abweichung füllt das Bild ganz
            let ar = Double(p.width) * p.sar / Double(max(1, p.height)), box = Double(width) / Double(height)
            var w = width, h = height
            if ar > box * 1.01 { h = min(height, Int((Double(width) / ar / 2).rounded()) * 2) }
            else if ar < box / 1.01 { w = min(width, Int((Double(height) * ar / 2).rounded()) * 2) }
            a.append("scale=\(max(2, w)):\(max(2, h)):flags=lanczos" + conv)
            a.append("format=\(pixFmt)")
            if w != width || h != height { a.append("pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2:color=black") }
        } else if color || format {
            a.append("scale=flags=lanczos" + conv)
            a.append("format=\(pixFmt)")
        }
        a.append(geometry ? "setsar=1" : "setsar=\(f.sarNum ?? 1)/\(max(1, f.sarDen ?? 1))")
        return a
    }
    /// RGB wird in den üblichen Videobereich umgerechnet
    func targetFull(_ f: CollectPart) -> Bool { f.fullRange && !f.isRGB }

    var text: String { CollectPart.tech(width, height, Double(fpsNum) / Double(max(1, fpsDen)), channels) }
}

final class Collector: ObservableObject {
    static let shared = Collector()
    @Published var parts: [CollectPart] = [] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(parts), forKey: "sammelliste")
            // geleert: die nächste Sammlung soll die alte Datei nicht überschreiben
            if parts.isEmpty { file = nil }
        }
    }
    /// Datei, in die ⌘S ohne Nachfrage sichert
    var file: URL? = UserDefaults.standard.string(forKey: "sammellisteDatei").map { URL(fileURLWithPath: $0) } {
        didSet { UserDefaults.standard.set(file?.path, forKey: "sammellisteDatei") }
    }
    /// läuft gerade ein Verbinden: Fortschritt 0…1
    @Published var progress: Double?
    @Published var status = ""
    /// markierter Teil im Fenster
    @Published var selected: UUID?
    private var process: Process?
    private var cancelled = false

    init() {
        if let d = UserDefaults.standard.data(forKey: "sammelliste"),
           let p = try? JSONDecoder().decode([CollectPart].self, from: d) { parts = p }
        // Einträge aus älteren Versionen: fehlende technische Daten nachlesen
        for p in parts where p.transfer == nil {
            DispatchQueue.global(qos: .utility).async {
                guard let i = try? probe(p.url) else { return }
                DispatchQueue.main.async { if let n = self.parts.firstIndex(where: { $0.id == p.id }) { self.parts[n].adopt(i) } }
            }
        }
    }

    var total: Double { parts.reduce(0) { $0 + $1.length } }

    /// Prüfung der technischen Daten; ok = false: Verbinden geht nicht, adapt = es wird angeglichen
    func check() -> (ok: Bool, adapt: Bool, text: String) {
        guard let f = parts.leading else { return (false, false, "") }
        if parts.contains(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            return (false, false, tr("Quelldatei fehlt.", "Source file missing."))
        }
        if parts.contains(where: { $0.hdr != f.hdr }) {
            return (false, false, tr("Verbinden nicht möglich: HDR und normales Bild gemischt.", "Can’t join: HDR and SDR are mixed."))
        }
        if f.hdr, parts.contains(where: { $0.transfer != f.transfer }) {
            return (false, false, tr("Verbinden nicht möglich: unterschiedliche HDR-Formate.", "Can’t join: different HDR formats."))
        }
        let plan = JoinPlan(parts)
        return (true, plan.any, (plan.any ? tr("Wird angeglichen an Ausschnitt \(parts.leadIndex + 1): ", "Will be matched to clip \(parts.leadIndex + 1): ") : tr("Technische Daten passen: ", "Specs match: ")) + plan.text)
    }

    /// Teil aus dem Bearbeiten-Fenster aufnehmen (aktueller Anfang/Ende)
    @discardableResult
    func add(from m: EditModel) -> Int {
        let start = Double(m.inF) / m.fps
        let length = Double(m.outF + 1 - m.inF) / m.fps
        parts.append(CollectPart(url: m.job.source, start: start, length: length, info: m.info))
        return parts.count
    }

    /// Eckdaten des zusammengefügten Films, ohne ihn zu erzeugen
    static func joinedInfo(_ parts: [CollectPart]) throws -> MediaInfo {
        guard let f = parts.leading else { throw ProbeError.unreadable }
        let plan = JoinPlan(parts)
        if let gone = parts.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            throw NSError(domain: "ausschnitte", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("Quelldatei fehlt: \(gone.name)", "Source file missing: \(gone.name)")])
        }
        var one: [String: MediaInfo] = [:]
        for p in parts where one[p.path] == nil { var i = try probe(p.url); scanPicture(p.url, &i); one[p.path] = i }
        var i = MediaInfo()
        i.width = plan.width; i.height = plan.height
        i.fpsNum = plan.fpsNum; i.fpsDen = plan.fpsDen; i.fps = Double(plan.fpsNum) / Double(max(1, plan.fpsDen))
        i.duration = parts.reduce(0) { $0 + $1.length }
        i.videoCodec = one[f.path]?.videoCodec ?? ""
        i.pixFmt = plan.pixFmt; i.transfer = f.transfer ?? ""
        i.fieldOrder = plan.deinterlace ? "progressive" : f.fieldOrder
        if !plan.geometry { i.sarNum = f.sarNum ?? 1; i.sarDen = f.sarDen ?? 1 }
        i.colorSpace = f.colorSpace ?? ""; i.colorRange = f.colorRange ?? ""
        if plan.channels > 0 { i.audioIndex = 0; i.audioChannels = plan.channels; i.audioCodec = "pcm_s24le"; i.audioNote = tr("Sprache unbekannt", "unknown language") } else { i.audioNote = tr("kein Ton", "no audio") }
        i.audioGerman = true
        // Anteil der Ausschnitte an den Originalen
        i.fileSize = Int64(parts.reduce(0.0) { n, p in
            guard let o = one[p.path], o.duration > 0 else { return n }
            return n + Double(o.fileSize) * min(1, p.length / o.duration)
        })
        // jedes Bild doppelt: schon im Original oder weil ein Ausschnitt auf die doppelte Bildrate gebracht wird
        i.halveFps = i.fps >= 47 && !i.interlaced && parts.allSatisfy { p in
            one[p.path]?.halveFps == true || (plan.rate && !p.interlaced && abs(p.fps * 2 / i.fps - 1) < 0.002)
        }
        return i
    }

    /// Name abfragen, dann direkt aus den Originalen kodieren
    func encode() {
        guard progress == nil, parts.count > 1, check().ok, let f = parts.first else { return }
        let preset = f.url.deletingPathExtension().lastPathComponent + tr(" Gesamt", " Joined") + sharedQueue.defaultPreset.suffix
        let a = NSAlert(); a.messageText = tr("Name des Films", "Video Name")
        let t = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24)); t.stringValue = preset
        a.accessoryView = t; a.window.initialFirstResponder = t
        a.addButton(withTitle: tr("Kodieren", "Encode")); a.addButton(withTitle: tr("Abbrechen", "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let n = safeName(t.stringValue.trimmingCharacters(in: .whitespaces))
        let name = n.isEmpty ? safeName(preset) : n
        sharedQueue.encodeParts(parts, name: name)
        status = tr("„\(name)“ steht jetzt in der Filmliste.", "“\(name)” is now in the video list.")
    }

    /// ffmpeg-Befehl: jedes Teil bildgenau ausschneiden (-ss/-t vor -i, wie beim normalen Ausschnitt),
    /// bei Bedarf an die Vorgabe angleichen, aneinanderhängen und verlustfrei speichern (H.264 ohne Verlust, Ton unkomprimiert)
    static func joinArgs(_ parts: [CollectPart], out: URL) -> [String] {
        guard let f = parts.leading else { return [] }
        let plan = JoinPlan(parts), g = joinGraph(parts, sound: true)
        var a = g.inputs + ["-filter_complex", g.graph, "-map", "[jv]", "-map", "[ja]",
              "-c:v", "libx264", "-qp", "0", "-preset", "ultrafast", "-pix_fmt", plan.pixFmt]
        let tags = streamTags(f.url, index: f.videoIndex)
        for (k, opt) in [("color_space", "-colorspace"), ("color_primaries", "-color_primaries"),
                         ("color_transfer", "-color_trc"), ("color_range", "-color_range")] {
            if let v = tags[k], !(f.isRGB && (k == "color_space" || k == "color_range")) { a += [opt, v] }
        }
        if f.interlaced && !plan.deinterlace {
            // Halbbilder: progressiv kodiert (verlustfrei, macOS kann es zeigen), Art als Kommentar für die spätere Umwandlung
            a += ["-metadata", "comment=fk_field_order=\(f.fieldOrder)"]
        }
        a += ["-c:a", "pcm_s24le", "-map_metadata", "-1", "-map_chapters", "-1", "-movflags", "+faststart", out.path]
        return a
    }

    /// Eingänge und Filter: Ausschnitte schneiden, angleichen, aneinanderhängen; Ergebnis [jv] und mit Ton [ja]
    static func joinGraph(_ parts: [CollectPart], sound: Bool) -> (inputs: [String], graph: String) {
        guard let f = parts.leading else { return ([], "") }
        // Suchen landet bei manchen Formaten (z. B. DVD .mpg) ein paar Bilder zu spät: darum 10 s früher
        // einsteigen und dann per trim aufs Bild genau schneiden (halbes Bild Spielraum gegen Rundung)
        let margin = 10.0
        var a: [String] = [], cut: [(Double, Double)] = []
        for p in parts {
            let ss = max(0, p.start - margin), m = p.start - ss
            if ss > 0 { a += ["-ss", String(format: "%.4f", ss)] }
            a += ["-t", String(format: "%.4f", m + p.length + 2), "-i", p.path]
            cut.append((m, m + p.length))
        }
        func f4(_ v: Double) -> String { String(format: "%.4f", v) }
        let plan = JoinPlan(parts)
        let layout = [1: "mono", 2: "stereo", 6: "5.1", 8: "7.1"][plan.channels] ?? "stereo"
        var fc: [String] = [], cat = ""
        for (n, p) in parts.enumerated() {
            let (m, e) = cut[n], half = 0.5 * Double(p.fpsDen) / Double(max(1, p.fpsNum))
            fc.append("[\(n):\(p.videoIndex)]trim=start=\(f4(max(0, m - half))):end=\(f4(e - half)),setpts=PTS-STARTPTS,"
                      + plan.filters(p, lead: f).joined(separator: ",") + "[v\(n)]")
            if !sound {
                cat += "[v\(n)]"
                continue
            }
            if let ai = p.audioIndex {
                fc.append("[\(n):\(ai)]atrim=start=\(f4(m)):end=\(f4(e)),asetpts=PTS-STARTPTS,aresample=48000,aformat=sample_fmts=s32:channel_layouts=\(layout),apad=whole_dur=\(f4(p.length)),atrim=duration=\(f4(p.length))[a\(n)]")
            } else {
                fc.append("anullsrc=r=48000:cl=\(layout),atrim=duration=\(String(format: "%.4f", p.length)),aformat=sample_fmts=s32[a\(n)]")
            }
            cat += "[v\(n)][a\(n)]"
        }
        fc.append(cat + "concat=n=\(parts.count):v=1:a=\(sound ? "1[jv][ja]" : "0[jv]")")
        return (a, fc.joined(separator: ";"))
    }

    /// Verbinden ausführen (blockiert, also nicht im Hauptthread aufrufen); liefert Status und Fehlertext
    static func runJoin(_ parts: [CollectPart], out: URL, onProcess: (Process) -> Void = { _ in },
                        progress: @escaping (Double) -> Void) -> (Int32, String) {
        guard let ff = Tools.ffmpeg else { return (-1, tr("FFmpeg nicht gefunden", "FFmpeg not found")) }
        let total = max(0.1, parts.reduce(0) { $0 + $1.length })
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ff)
        p.arguments = ["-hide_banner", "-nostdin", "-y", "-progress", "pipe:1", "-nostats"] + joinArgs(parts, out: out)
        let o = Pipe(), e = Pipe()
        p.standardOutput = o; p.standardError = e
        var errTail = ""
        let lock = NSLock()
        e.fileHandleForReading.readabilityHandler = { h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            lock.lock(); errTail = String((errTail + s).suffix(3000)); lock.unlock()
        }
        o.fileHandleForReading.readabilityHandler = { h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            for line in s.split(separator: "\n") where line.hasPrefix("out_time_us=") {
                if let us = Double(line.dropFirst(12)) { progress(min(1, us / 1_000_000 / total)) }
            }
        }
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        onProcess(p)
        p.waitUntilExit()
        o.fileHandleForReading.readabilityHandler = nil
        e.fileHandleForReading.readabilityHandler = nil
        lock.lock(); defer { lock.unlock() }
        return (p.terminationStatus, errTail)
    }

    /// Verbinden mit Speichern-Dialog; danach kommt der Gesamtfilm in die Liste
    func join() {
        guard progress == nil, let f = parts.first, check().ok else { return }
        let panel = NSSavePanel()
        panel.title = tr("Gesamtfilm sichern", "Save Joined Video")
        panel.prompt = tr("Verbinden", "Join")
        panel.message = tr("Zwischendatei, kommt nach der Kodierung in den Papierkorb.", "Intermediate file, goes to the Trash after encoding.")
        panel.directoryURL = f.url.deletingLastPathComponent()
        panel.nameFieldStringValue = f.url.deletingPathExtension().lastPathComponent + tr(" Gesamt.mov", " Joined.mov")
        panel.allowedContentTypes = [.quickTimeMovie]
        guard panel.runModal() == .OK, let out = panel.url else { return }
        let list = parts
        progress = 0; status = tr("Verbinde \(list.count) Ausschnitte …", "Joining \(list.count) clips …"); cancelled = false
        DispatchQueue.global(qos: .userInitiated).async {
            let (st, tail) = Collector.runJoin(list, out: out, onProcess: { p in DispatchQueue.main.async { self.process = p } }) { v in
                DispatchQueue.main.async { if self.progress != nil { self.progress = v } }
            }
            DispatchQueue.main.async {
                self.process = nil
                self.progress = nil
                if st == 0 && !self.cancelled {
                    self.status = tr("Fertig: „\(out.lastPathComponent)“ steht jetzt in der Filmliste.", "Done: “\(out.lastPathComponent)” is now in the video list.")
                    sharedQueue.addJoined(out)
                } else {
                    try? FileManager.default.removeItem(at: out)
                    let last = tail.split(separator: "\n").last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
                    self.status = self.cancelled ? tr("Verbinden abgebrochen.", "Joining canceled.") : tr("Verbinden fehlgeschlagen: \(last)", "Joining failed: \(last)")
                }
            }
        }
    }

    func cancel() { cancelled = true; process?.terminate() }

    // MARK: Als Datei sichern und laden (Menü Ablage, wenn das Fenster vorn ist)

    /// steht so, wie sie ist, in ihrer Datei
    var isSaved: Bool { parts.isEmpty || file.flatMap(PartsFile.read)?.ausschnitte == parts }

    /// false: abgebrochen oder fehlgeschlagen
    @discardableResult func save(askName: Bool) -> Bool {
        guard let f = parts.first else { sharedQueue.settingsAlert(tr("Keine Ausschnitte", "No Clips")); return false }
        var url = file
        if askName || url.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true {
            try? FileManager.default.createDirectory(at: Queue.settingsDir, withIntermediateDirectories: true)
            let p = NSSavePanel()
            p.title = tr("Ausschnittliste sichern", "Save Clip List")
            p.prompt = tr("Sichern", "Save")
            p.directoryURL = Queue.settingsDir
            p.nameFieldStringValue = FilmSettings.withExtension(file?.deletingPathExtension().lastPathComponent ?? f.url.deletingPathExtension().lastPathComponent + tr(" Ausschnitte", " Clips"))
            p.allowedContentTypes = [FilmSettings.type]
            guard p.runModal() == .OK, let u = p.url else { return false }
            url = u
        }
        guard let url else { return false }
        return write(to: url)
    }

    @discardableResult func write(to url: URL) -> Bool {
        do {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(PartsFile(ausschnitte: parts)).write(to: url, options: .atomic)
        } catch {
            sharedQueue.settingsAlert(tr("Sichern fehlgeschlagen", "Saving failed"), error.localizedDescription)
            return false
        }
        file = url
        status = tr("Ausschnittliste „\(url.deletingPathExtension().lastPathComponent)“ gesichert.", "Clip list “\(url.deletingPathExtension().lastPathComponent)” saved.")
        sharedQueue.refreshRecentSettings()
        return true
    }

    func load(_ f: PartsFile, from url: URL) {
        guard progress == nil else { sharedQueue.settingsAlert(tr("Die Ausschnittliste wird gerade verbunden", "The clip list is being joined")); return }
        if !isSaved {
            let a = NSAlert()
            a.messageText = tr("Die aktuelle Ausschnittliste ist nicht gesichert.", "The current clip list hasn’t been saved.")
            a.addButton(withTitle: tr("Sichern", "Save"))
            a.addButton(withTitle: tr("Nicht sichern", "Don’t Save")).hasDestructiveAction = true
            a.addButton(withTitle: tr("Abbrechen", "Cancel")).keyEquivalent = "\u{1b}"
            switch a.runModal() {
            case .alertFirstButtonReturn: guard save(askName: false) else { return }
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        // „Sichern“ kann gerade in dieselbe Datei geschrieben haben: dann gilt der neue Stand
        parts = (PartsFile.read(url) ?? f).ausschnitte
        selected = nil
        file = parts.isEmpty ? nil : url
        status = tr("Ausschnittliste „\(url.deletingPathExtension().lastPathComponent)“ geladen.", "Clip list “\(url.deletingPathExtension().lastPathComponent)” loaded.")
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        sharedQueue.refreshRecentSettings()
        // beim Doppelklick im Finder erst nach dem Hauptfenster
        DispatchQueue.main.async { CollectorController.show() }
    }

    func setLead(_ id: UUID) {
        parts = parts.map { p in var p = p; p.lead = p.id == id ? true : nil; return p }
    }

    /// Nummer (1 …) eines Teils in der Liste, nil wenn er nicht mehr drin ist
    func number(of id: UUID?) -> Int? {
        guard let id, let i = parts.firstIndex(where: { $0.id == id }) else { return nil }
        return i + 1
    }

    /// Anfang/Ende eines vorhandenen Teils aus dem Bearbeiten-Fenster ändern (Platz in der Liste bleibt)
    func update(_ id: UUID, from m: EditModel) {
        guard let i = parts.firstIndex(where: { $0.id == id }) else { return }
        parts[i].start = Double(m.inF) / m.fps
        parts[i].length = Double(m.outF + 1 - m.inF) / m.fps
        status = tr("Ausschnitt \(i + 1) geändert: \(duration(parts[i].start)) bis \(duration(parts[i].start + parts[i].length)).", "Clip \(i + 1) changed: \(duration(parts[i].start)) to \(duration(parts[i].start + parts[i].length)).")
    }
}

/// Datei ohne Platz in der Filmliste im Bearbeiten-Fenster öffnen (für die Ausschnittliste), optional mit Zeitbereich
func openForCollecting(_ url: URL, start: Double? = nil, length: Double? = nil, part: UUID? = nil) {
    DispatchQueue.global(qos: .userInitiated).async {
        let r = Result { try probe(url) }
        DispatchQueue.main.async {
            switch r {
            case .success(var i):
                if let start, let length { i.trimIn = start; i.trimOut = start + length }
                let job = Job(source: url, preset: sharedQueue.defaultPreset)
                job.info = i
                job.state = .waiting
                job.forCollecting = true
                job.collectPartID = part
                EditorController.show(job)
            case .failure(let e):
                let a = NSAlert(); a.messageText = tr("Datei lässt sich nicht öffnen", "File can’t be opened"); a.informativeText = e.localizedDescription; a.runModal()
            }
        }
    }
}

final class CollectorController: NSObject, NSWindowDelegate {
    static var current: CollectorController?
    let window: NSWindow

    /// key: Fenster nach vorn und aktiv; sonst nur sichtbar machen (Bearbeiten-Fenster bleibt aktiv)
    static func show(key: Bool = true) {
        let c = current ?? CollectorController()
        current = c
        if key { c.window.makeKeyAndOrderFront(nil) } else { c.window.orderFront(nil) }
    }

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 380),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = tr("Ausschnittliste", "Clip List")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: CollectorView())
        window.setFrameAutosaveName("Sammelliste")
        if !window.setFrameUsingName("Sammelliste") { window.center() }
    }

    func windowWillClose(_ notification: Notification) { CollectorController.current = nil; sharedQueue.collectorFront = false }
    func windowDidBecomeKey(_ notification: Notification) { sharedQueue.collectorFront = true }
    func windowDidResignKey(_ notification: Notification) { sharedQueue.collectorFront = false }
}

/// Blau: Dieser Ausschnitt ist die Vorgabe. Es ist immer genau einer.
struct LeadButton: View {
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(tr("Vorgabe", "Reference")).font(.callout).foregroundStyle(on ? Color.white : Color.primary)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(on ? Color.accentColor : Color.primary.opacity(0.1)))
                // auf einer markierten, ebenfalls blauen Zeile sonst nicht zu erkennen
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.white.opacity(on ? 0.45 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct CollectorView: View {
    @ObservedObject var c = Collector.shared

    var body: some View {
        let chk = c.check()
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(tr("Ausschnittliste", "Clip List")).font(.headline)
                Text("· \(c.parts.count) \(c.parts.count == 1 ? tr("Ausschnitt", "clip") : tr("Ausschnitte", "clips")) · \(duration(c.total))").foregroundStyle(.secondary)
                Spacer()
            }
            if c.parts.count > 1 {
                Text(tr("Klicke auf „Vorgabe“, um festzulegen, welcher Ausschnitt Bildgröße und Bildrate des fertigen Films bestimmt.", "Click “Reference” to choose which clip sets the frame size and frame rate of the finished video."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if c.parts.isEmpty {
                Text(tr("Keine Ausschnitte", "No Clips"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                List(selection: $c.selected) {
                    ForEach(Array(c.parts.enumerated()), id: \.element.id) { n, p in
                        HStack(spacing: 10) {
                            Text(tr("Ausschnitt \(n + 1)", "Clip \(n + 1)")).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name).lineLimit(1).truncationMode(.middle)
                                    .foregroundStyle(FileManager.default.fileExists(atPath: p.path) ? Color.primary : Color.red)
                                Text(p.techText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if c.parts.count > 1 { LeadButton(on: n == c.parts.leadIndex) { c.setLead(p.id) } }
                            Text(tr("\(duration(p.start)) bis \(duration(p.start + p.length))", "\(duration(p.start)) to \(duration(p.start + p.length))")).foregroundStyle(.secondary).monospacedDigit()
                            Text(duration(p.length)).monospacedDigit().frame(width: 64, alignment: .trailing)
                            Button { c.parts.removeAll { $0.id == p.id } } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless).tip(tr("Ausschnitt entfernen", "Remove clip"))
                        }
                        .tag(p.id)
                        .contextMenu {
                            Button(tr("Ausschnitt ansehen", "View Clip")) { openForCollecting(p.url, start: p.start, length: p.length, part: p.id) }
                            Button(tr("Entfernen", "Remove")) { c.parts.removeAll { $0.id == p.id } }
                        }
                    }
                    .onMove { c.parts.move(fromOffsets: $0, toOffset: $1) }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                Text(chk.text).font(.caption).foregroundStyle(!chk.ok ? Color.orange : chk.adapt ? Color.primary : Color.green)
            }
            if let v = c.progress {
                HStack {
                    ProgressView(value: v)
                    Text(tr("\(Int(v * 100)) %", "\(Int(v * 100))%")).monospacedDigit().frame(width: 44, alignment: .trailing)
                    Button(tr("Abbrechen", "Cancel")) { c.cancel() }
                }
            }
            if !c.status.isEmpty && c.progress == nil { Text(c.status).font(.caption) }
            HStack(spacing: 8) {
                Button(tr("Datei öffnen…", "Open File…")) {
                    let p = NSOpenPanel()
                    p.title = tr("Datei für die Ausschnittliste öffnen", "Open a file for the clip list")
                    p.allowsMultipleSelection = false
                    if p.runModal() == .OK, let u = p.url { openForCollecting(u) }
                }
                Button(tr("Ausschnitt ansehen", "View Clip")) {
                    if let id = c.selected, let p = c.parts.first(where: { $0.id == id }) { openForCollecting(p.url, start: p.start, length: p.length, part: p.id) }
                }
                .disabled(c.selected == nil)
                Button(tr("Leeren", "Clear")) {
                    let a = NSAlert(); a.messageText = tr("Ausschnittliste leeren?", "Clear the clip list?")
                    a.addButton(withTitle: tr("Leeren", "Clear")); a.addButton(withTitle: tr("Abbrechen", "Cancel"))
                    if a.runModal() == .alertFirstButtonReturn { c.parts = []; c.status = "" }
                }
                .disabled(c.parts.isEmpty || c.progress != nil)
                Spacer()
                Button(tr("Verbinden und bearbeiten…", "Join and Edit…")) { c.join() }
                    .tip(tr("Erstellt eine Zwischendatei für Zuschnitt, Farbe und Schnitt am Gesamtfilm", "Creates an intermediate file to crop, color and trim the joined video"))
                    .disabled(c.parts.count < 2 || !chk.ok || c.progress != nil)
                Button(tr("Kodieren…", "Encode…")) { c.encode() }
                    .tip(tr("Kodiert direkt aus den Originalen", "Encodes directly from the originals"))
                    .keyboardShortcut(.defaultAction)
                    .disabled(c.parts.count < 2 || !chk.ok || c.progress != nil)
            }
        }
        .padding(14)
        .frame(minWidth: 720, minHeight: 300)
    }
}

// MARK: - (De)Muxen

/// Was in einer Datei steckt, soweit es fürs Kopieren von Bild und Ton gebraucht wird
struct MuxSource {
    let url: URL
    var duration = 0.0, start = 0.0
    var videoIndex: Int?, videoCodec = "", videoStart = 0.0, videoLength = 0.0, width = 0, height = 0
    var audioIndex: Int?, audioCodec = "", audioStart = 0.0, audioLength = 0.0, channels = 2, rate = 48000, fmt = "", bits = 0, lang = ""

    /// diese Formate passen unverändert in eine MP4-Datei und laufen auf dem Mac
    var videoFits: Bool { ["h264", "hevc", "av1"].contains(videoCodec) }
    /// Beginn des Bildes ab Dateianfang; auf diesen Zeitpunkt wird alles bezogen, sonst verschiebt sich der Ton
    var offset: Double { videoIndex == nil ? 0 : videoStart - start }
    /// WAV ohne Verlust: 16 und 24 Bit bleiben, alles andere (auch AAC und MP3) als 32 Bit Fließkomma
    var wavCodec: String { fmt.hasPrefix("s16") ? "pcm_s16le" : bits == 24 ? "pcm_s24le" : "pcm_f32le" }
    var channelText: String {
        channels == 1 ? "Mono" : channels == 2 ? "Stereo" : tr("\(channels) Kanäle", "\(channels) channels")
    }
    var videoText: String { "\(codecName(videoCodec)) · \(width) × \(height) · \(muxTime(videoLength))" }
    var audioText: String {
        let c = audioCodec.hasPrefix("pcm") ? "PCM" : ["mp3float": "MP3", "vorbis": "Vorbis", "opus": "Opus"][audioCodec] ?? audioCodec.uppercased()
        return "\(c) · \(channelText) · \(num(Double(rate) / 1000, rate % 1000 == 0 ? 0 : 1)) kHz · \(muxTime(audioLength))"
    }

    init(_ url: URL) throws {
        self.url = url
        guard let tool = Tools.ffprobe else { throw ProbeError.noTool }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", url.path]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]], !streams.isEmpty else { throw ProbeError.unreadable }
        func dbl(_ d: [String: Any], _ k: String) -> Double? { (d[k] as? String).flatMap(Double.init) }
        func int(_ d: [String: Any], _ k: String) -> Int { d[k] as? Int ?? Int(d[k] as? String ?? "") ?? 0 }
        let format = json["format"] as? [String: Any] ?? [:]
        duration = dbl(format, "duration") ?? 0
        start = dbl(format, "start_time") ?? 0
        // Bild und Tonspur wie sonst im Programm wählen (Hüllenbilder in Tondateien zählen nicht als Bild)
        let info = try? probe(url)
        if let i = info, let v = streams.first(where: { $0["index"] as? Int == i.videoIndex }) {
            videoIndex = i.videoIndex; videoCodec = i.videoCodec; width = i.width; height = i.height
            videoStart = dbl(v, "start_time") ?? start
            videoLength = dbl(v, "duration") ?? max(0, duration - (videoStart - start))
        }
        let a = info != nil ? streams.first { info?.audioIndex != nil && $0["index"] as? Int == info?.audioIndex }
            : streams.first { $0["codec_type"] as? String == "audio" }
        if let a {
            audioIndex = a["index"] as? Int
            audioCodec = a["codec_name"] as? String ?? ""
            channels = a["channels"] as? Int ?? 2
            rate = int(a, "sample_rate") > 0 ? int(a, "sample_rate") : 48000
            fmt = a["sample_fmt"] as? String ?? ""
            bits = int(a, "bits_per_raw_sample")
            audioStart = dbl(a, "start_time") ?? start
            audioLength = dbl(a, "duration") ?? max(0, duration - (audioStart - start))
            lang = (a["tags"] as? [String: Any])?["language"] as? String ?? ""
            if lang == "und" { lang = "" }
        }
    }
}

/// „0:46,2“ bzw. „1:02:03,4“
func muxTime(_ s: Double) -> String {
    let t = Int((s * 10).rounded()), h = t / 36000, m = t / 600 % 60, sec = t / 10 % 60
    let tail = String(format: "%02d", sec) + tr(",", ".") + "\(t % 10)"
    return h > 0 ? String(format: "%d:%02d:", h, m) + tail : "\(m):" + tail
}

enum MuxMode { case demux, mux }

final class Muxer: ObservableObject {
    let mode: MuxMode
    @Published var video: MuxSource?
    @Published var audio: MuxSource?
    @Published var progress: Double?
    @Published var message = ""
    @Published var failed = false
    @Published var results: [URL] = []
    private var process: Process?
    private var cancelled = false
    private var temps: [URL] = []

    init(_ mode: MuxMode) { self.mode = mode }

    /// Tonlänge minus Bildlänge, beides ab Bildanfang
    var difference: Double? {
        guard let v = video, let a = audio else { return nil }
        return a.audioLength + (a.audioStart - a.start - a.offset) - v.videoLength
    }
    var lengthNote: (String, Color)? {
        guard mode == .mux, let d = difference else { return nil }
        if abs(d) <= 0.1 { return (tr("Länge passt", "Length matches"), .green) }
        let s = num(abs(d), 1)
        return (d > 0 ? tr("Ton ist \(s) s länger, das Ende wird abgeschnitten", "Audio is \(s) s longer, the end will be cut off")
                      : tr("Ton ist \(s) s kürzer, das Ende bleibt still", "Audio is \(s) s shorter, the end will be silent"), .orange)
    }
    var videoNote: String? {
        guard let v = video, !v.videoFits else { return nil }
        let c = codecName(v.videoCodec)
        return mode == .demux ? tr("\(c) passt nicht unverändert in MP4, gesichert wird nur der Ton.", "\(c) can’t be copied into MP4, only the audio will be saved.")
                              : tr("\(c) passt nicht unverändert in MP4. Den Film vorher kodieren.", "\(c) can’t be copied into MP4. Encode the video first.")
    }
    var ready: Bool {
        guard progress == nil, let v = video else { return false }
        return mode == .demux ? v.audioIndex != nil : v.videoFits && audio?.audioIndex != nil
    }

    // MARK: FFmpeg-Aufrufe

    static func demuxArgs(_ s: MuxSource, video: URL?, audio: URL) -> [String] {
        var a = ["-itsoffset", f6(-s.offset), "-i", s.url.path]
        if let video, let v = s.videoIndex {
            a += ["-map", "0:\(v)", "-c:v", "copy"] + tag(s) + ["-map_metadata", "-1", "-map_chapters", "-1", "-movflags", "+faststart", "-f", "mp4", video.path]
        }
        // ab Bildanfang, fehlender Ton am Anfang wird Stille: So passt die WAV-Datei ohne Versatz wieder an
        a += ["-map", "0:\(s.audioIndex ?? 0)", "-af", "aresample=async=1:first_pts=0", "-c:a", s.wavCodec, "-map_metadata", "-1", "-rf64", "auto", "-f", "wav", audio.path]
        return a
    }

    static func muxArgs(_ v: MuxSource, _ s: MuxSource, name: String, to out: URL) -> [String] {
        // AAC unverändert übernehmen, wenn es zeitlich sitzt; sonst einmal als AAC sichern
        let copy = s.audioCodec == "aac" && abs(s.offset) < 0.001 && abs(s.audioStart - s.start) < 0.05
        var a = ["-itsoffset", f6(-v.offset), "-i", v.url.path]
        if copy { a += ["-t", f6(v.videoLength)] }
        a += ["-itsoffset", f6(-s.offset), "-i", s.url.path, "-map", "0:\(v.videoIndex ?? 0)", "-map", "1:\(s.audioIndex ?? 0)", "-c:v", "copy"] + tag(v)
        if copy { a += ["-c:a", "copy"] } else {
            let rate = min(s.rate, 48000)
            a += ["-af", "aresample=\(rate):async=1:first_pts=0,atrim=end=\(f6(v.videoLength))",
                  "-c:a", "aac_at", "-b:a", s.channels == 1 ? "160k" : s.channels == 2 ? "320k" : "512k"]
        }
        if !s.lang.isEmpty { a += ["-metadata:s:a:0", "language=\(s.lang)"] }
        return a + ["-map_metadata", "-1", "-map_chapters", "0", "-metadata", "title=\(name)", "-movflags", "+faststart", "-f", "mp4", out.path]
    }

    private static func f6(_ d: Double) -> String { String(format: "%.6f", d) }
    private static func tag(_ s: MuxSource) -> [String] { s.videoCodec == "hevc" ? ["-tag:v", "hvc1"] : s.videoCodec == "h264" ? ["-tag:v", "avc1"] : [] }

    static func run(_ args: [String], duration: Double, onProcess: (Process) -> Void = { _ in }, progress: @escaping (Double) -> Void = { _ in }) -> (Int32, String) {
        guard let tool = Tools.ffmpeg else { return (-1, ProbeError.noTool.localizedDescription) }
        let p = Process(), out = Pipe(), err = Pipe(), lock = NSLock()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = ["-hide_banner", "-nostdin", "-y", "-v", "error", "-progress", "pipe:1", "-nostats"] + args
        p.standardOutput = out; p.standardError = err
        var tail = "", buffer = ""
        err.fileHandleForReading.readabilityHandler = { h in
            let s = String(decoding: h.availableData, as: UTF8.self)
            lock.lock(); tail = String((tail + s).suffix(3000)); lock.unlock()
        }
        out.fileHandleForReading.readabilityHandler = { h in
            buffer += String(decoding: h.availableData, as: UTF8.self)
            while let nl = buffer.firstIndex(of: "\n") {
                let line = String(buffer[..<nl]); buffer = String(buffer[buffer.index(after: nl)...])
                if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)), duration > 0 { progress(min(1, max(0, us / 1e6 / duration))) }
            }
        }
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        onProcess(p)
        p.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        lock.lock(); defer { lock.unlock() }
        return (p.terminationStatus, tail)
    }

    // MARK: Bedienung

    func choose(audio wantsAudio: Bool) {
        let p = NSOpenPanel()
        p.title = wantsAudio ? tr("Ton auswählen", "Choose Audio") : tr("Bild auswählen", "Choose Video")
        p.message = wantsAudio ? tr("Tondatei oder Film", "Audio file or video") : ""
        p.allowsMultipleSelection = false
        p.directoryURL = (wantsAudio ? audio?.url ?? video?.url : video?.url)?.deletingLastPathComponent()
        guard p.runModal() == .OK, let u = p.url else { return }
        load(u, audio: wantsAudio)
    }

    func load(_ u: URL, audio wantsAudio: Bool) {
        message = ""; failed = false; results = []
        do {
            let s = try MuxSource(u)
            if wantsAudio && s.audioIndex == nil { throw NSError(domain: "mux", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("Keine Tonspur gefunden", "No audio track found")]) }
            if !wantsAudio && s.videoIndex == nil { throw ProbeError.noVideo }
            if wantsAudio { audio = s } else { video = s }
        } catch {
            sharedQueue.settingsAlert(u.lastPathComponent, error.localizedDescription)
        }
    }

    func save() {
        guard ready, let v = video else { return }
        let base = v.url.deletingPathExtension().lastPathComponent
        if mode == .demux {
            let p = NSOpenPanel()
            p.title = tr("Ordner für Bild und Ton", "Folder for Video and Audio"); p.prompt = tr("Sichern", "Save")
            p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
            p.directoryURL = v.url.deletingLastPathComponent()
            guard p.runModal() == .OK, let dir = p.url else { return }
            func free(_ name: String, _ ext: String) -> URL {
                var u = dir.appendingPathComponent("\(name).\(ext)"), n = 2
                while FileManager.default.fileExists(atPath: u.path) { u = dir.appendingPathComponent("\(name) \(n).\(ext)"); n += 1 }
                return u
            }
            let wav = free(base + tr(" - Ton", " - Audio"), "wav"), pic = v.videoFits ? free(base + tr(" - Bild", " - Video"), "mp4") : nil
            start([pic, wav].compactMap { $0 }, duration: max(v.videoLength, v.audioLength)) { t in Muxer.demuxArgs(v, video: pic == nil ? nil : t[0], audio: t[t.count - 1]) }
        } else if let a = audio {
            let p = NSSavePanel()
            p.title = tr("Film sichern", "Save Video"); p.prompt = tr("Sichern", "Save")
            p.directoryURL = v.url.deletingLastPathComponent()
            p.nameFieldStringValue = base + tr(" - gemuxt", " - muxed") + ".mp4"
            p.allowedContentTypes = [.mpeg4Movie]
            guard p.runModal() == .OK, let u = p.url else { return }
            // die eigenen Quellen nie überschreiben
            if [v.url, a.url].contains(where: { $0.resolvingSymlinksInPath().path.lowercased() == u.resolvingSymlinksInPath().path.lowercased() }) {
                return sharedQueue.settingsAlert(tr("Das Original wird nicht überschrieben", "The original won’t be overwritten"), tr("Bitte einen anderen Namen wählen.", "Please choose another name."))
            }
            start([u], duration: v.videoLength) { t in Muxer.muxArgs(v, a, name: u.deletingPathExtension().lastPathComponent, to: t[0]) }
        }
    }

    /// schreibt zuerst in Zwischendateien im Zielordner, damit bei Abbruch nichts Halbes liegen bleibt
    private func start(_ targets: [URL], duration d: Double, _ args: ([URL]) -> [String]) {
        temps = targets.map { $0.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\($0.pathExtension)") }
        let t = temps, list = args(t)
        progress = 0; message = ""; failed = false; results = []; cancelled = false
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var (st, tail) = Muxer.run(list, duration: d, onProcess: { p in DispatchQueue.main.async { self.process = p; if self.cancelled { p.terminate() } } }) { v in
                DispatchQueue.main.async { if self.progress != nil { self.progress = v } }
            }
            DispatchQueue.main.async {
                self.process = nil; self.progress = nil
                if st == 0 && !self.cancelled {
                    do {
                        for (from, to) in zip(t, targets) {
                            if FileManager.default.fileExists(atPath: to.path) { _ = try FileManager.default.replaceItemAt(to, withItemAt: from) }
                            else { try FileManager.default.moveItem(at: from, to: to) }
                        }
                        self.results = targets
                        self.message = tr("Fertig", "Done")
                    } catch { st = -1; tail = error.localizedDescription }
                }
                if st != 0 || self.cancelled {
                    for u in t { try? FileManager.default.removeItem(at: u) }
                    self.failed = !self.cancelled
                    let last = tail.split(separator: "\n").last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
                    if self.failed { log("(De)Muxen fehlgeschlagen: \(tail)") }
                    self.message = self.cancelled ? tr("Abgebrochen", "Canceled") : tr("Fehlgeschlagen: \(last)", "Failed: \(last)")
                }
                self.temps = []
            }
        }
    }

    func cancel() { cancelled = true; process?.terminate() }
    /// beim Beenden der App: FFmpeg stoppen, Zwischendateien weg
    func abort() {
        guard progress != nil else { return }
        cancel(); process?.waitUntilExit()
        for u in temps { try? FileManager.default.removeItem(at: u) }
    }
}

final class MuxController: NSObject, NSWindowDelegate {
    static var open: [MuxMode: MuxController] = [:]
    let window: NSWindow
    let m: Muxer

    static func show(_ mode: MuxMode, film: URL?) {
        let c = open[mode] ?? MuxController(mode)
        open[mode] = c
        if c.m.progress == nil, let film {
            if mode == .mux && c.m.video?.url != film { c.m.audio = nil }
            c.m.load(film, audio: false)
        }
        c.window.makeKeyAndOrderFront(nil)
    }

    init(_ mode: MuxMode) {
        m = Muxer(mode)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 230), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = mode == .demux ? tr("Demuxen", "Demux") : tr("Muxen", "Mux")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: MuxView(m: m))
        window.center()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { m.cancel(); return true }
    func windowWillClose(_ notification: Notification) { MuxController.open[m.mode] = nil }
}

struct MuxView: View {
    @ObservedObject var m: Muxer

    @ViewBuilder func row(_ title: String, _ icon: String, _ s: MuxSource?, audio: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon).font(.title2).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let s {
                    Text(s.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Text(audio ? (s.audioIndex == nil ? tr("Kein Ton", "No audio") : s.audioText) : s.videoText)
                        .font(.callout).foregroundStyle(audio && s.audioIndex == nil ? Color.orange : Color.secondary).monospacedDigit()
                } else {
                    Text(audio ? tr("Tondatei oder Film auswählen", "Choose an audio file or video") : tr("Film auswählen", "Choose a video")).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if m.mode == .mux {
                Button(tr("Auswählen…", "Choose…")) { m.choose(audio: audio) }.disabled(m.progress != nil)
            } else {
                Text(audio ? "WAV" : "MP4").foregroundStyle(.secondary).opacity(audio || s?.videoFits != false ? 1 : 0)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            row(tr("Bild", "Video"), "film", m.video, audio: false)
            Divider()
            row(tr("Ton", "Audio"), "waveform", m.mode == .demux ? m.video : m.audio, audio: true)
            if let n = m.videoNote { Text(n).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            else if let n = m.lengthNote { Text(n.0).font(.callout).foregroundStyle(n.1).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if let v = m.progress {
                    ProgressView(value: v)
                    Button(tr("Abbrechen", "Cancel")) { m.cancel() }
                } else {
                    Text(m.message).font(.callout).foregroundStyle(m.failed ? Color.red : m.results.isEmpty ? Color.secondary : Color.green).lineLimit(2)
                    Spacer()
                    if !m.results.isEmpty { Button(tr("Im Finder zeigen", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting(m.results) } }
                    Button(tr("Sichern…", "Save…")) { m.save() }.keyboardShortcut(.defaultAction).disabled(!m.ready)
                }
            }
        }
        .padding(18)
        .frame(width: 560)
        .frame(minHeight: 230)
    }
}

// MARK: - Update-Suche

/// Fragt bei GitHub nach der neuesten Version und lädt sie auf Wunsch als ZIP. Installiert wird nichts.
/// Ohne den Schalter in den Einstellungen geht die App von sich aus nie ins Internet.
final class Updates: ObservableObject {
    static let shared = Updates()
    struct Release: Equatable { var version: String, url: URL, sha256: String }
    enum State: Equatable { case idle, searching, current, found(Release), loading(Double), loaded(URL), failed(String) }

    @Published var atStart = UserDefaults.standard.bool(forKey: "updateSuche") {
        didSet { UserDefaults.standard.set(atStart, forKey: "updateSuche") }
    }
    @Published var state = State.idle
    var api = URL(string: "https://api.github.com/repos/Ralle2D/movie-butler/releases/latest")!
    var installed = appVersion
    private var watch: NSKeyValueObservation?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral   // keine Cookies, kein Zwischenspeicher
        c.timeoutIntervalForRequest = 15
        c.httpAdditionalHeaders = ["User-Agent": "Movie Butler", "Accept": "application/vnd.github+json"]
        return URLSession(configuration: c)
    }()

    var busy: Bool { if case .loading = state { return true }; return state == .searching }

    var text: String {
        switch state {
        case .idle: return tr("Installiert ist \(installed)", "You have \(installed)")
        case .searching: return tr("Suche läuft …", "Checking…")
        case .current: return tr("\(installed) ist die neueste Version", "\(installed) is the latest version")
        case .found(let r): return tr("\(r.version) ist verfügbar", "\(r.version) is available")
        case .loading(let p): return tr("Update wird geladen: \(Int(p * 100)) %", "Downloading update: \(Int(p * 100))%")
        case .loaded(let u): return tr("Geladen: \(u.lastPathComponent)", "Downloaded: \(u.lastPathComponent)")
        case .failed(let t): return t
        }
    }

    /// „1.10.0“ ist neuer als „1.9.2“
    static func newer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    /// Antwort von GitHub lesen; geladen wird nur eine ZIP von github.com, zu der eine Prüfsumme vorliegt
    static func parse(_ data: Data) -> Release? {
        guard let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = d["tag_name"] as? String,
              let assets = d["assets"] as? [[String: Any]] else { return nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        for a in assets {
            guard let n = a["name"] as? String, n.hasPrefix("Movie-Butler-"), n.hasSuffix(".zip"),
                  let u = (a["browser_download_url"] as? String).flatMap(URL.init(string:)), u.scheme == "https", u.host == "github.com",
                  let h = a["digest"] as? String, h.hasPrefix("sha256:") else { continue }
            return Release(version: version, url: u, sha256: String(h.dropFirst(7)))
        }
        return nil
    }

    func searchAtStart() {
        guard atStart else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.search(quiet: true) }
    }

    /// quiet: beim Start, Fehler stehen dann nur im Protokoll
    func search(quiet: Bool = false, ask: Bool = true) {
        guard !busy else { return }
        state = .searching
        session.dataTask(with: api) { data, resp, err in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let r = ok ? data.flatMap(Updates.parse) : nil
            DispatchQueue.main.async {
                guard let r else {
                    log("Update-Suche: \(err?.localizedDescription ?? "keine brauchbare Antwort (\((resp as? HTTPURLResponse)?.statusCode ?? 0))")")
                    self.state = quiet ? .idle : .failed(err != nil ? tr("Keine Verbindung zu GitHub", "Can’t connect to GitHub") : tr("GitHub hat keine Version gemeldet", "GitHub didn’t report a version"))
                    return
                }
                guard Updates.newer(r.version, than: self.installed) else { self.state = .current; return }
                self.state = .found(r)
                if ask { self.offer(r) }
            }
        }.resume()
    }

    func offer(_ r: Release) {
        // steht gerade ein anderer Dialog offen, nicht dazwischenfunken
        if NSApp.modalWindow != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.offer(r) }; return }
        let a = NSAlert()
        a.messageText = tr("Movie Butler \(r.version) ist verfügbar", "Movie Butler \(r.version) is available")
        a.informativeText = tr("Installiert ist \(installed).", "You have \(installed).")
        a.addButton(withTitle: tr("Laden", "Download")); a.addButton(withTitle: tr("Später", "Later"))
        if a.runModal() == .alertFirstButtonReturn { load(r) }
    }

    func load(_ r: Release, into folder: URL? = nil) {
        guard !busy, let dir = folder ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        state = .loading(0)
        let t = session.downloadTask(with: r.url) { tmp, resp, err in
            let result: State
            do {
                if let err { throw err }
                guard let tmp, (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(tr("GitHub hat die Datei nicht geliefert", "GitHub didn’t deliver the file")) }
                let hash = SHA256.hash(data: try Data(contentsOf: tmp, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
                guard hash == r.sha256.lowercased() else { throw Failure(tr("Prüfsumme stimmt nicht", "Checksum doesn’t match")) }
                let base = r.url.deletingPathExtension().lastPathComponent
                var to = dir.appendingPathComponent(base + ".zip"), n = 2
                while FileManager.default.fileExists(atPath: to.path) { to = dir.appendingPathComponent("\(base) \(n).zip"); n += 1 }
                try FileManager.default.moveItem(at: tmp, to: to)
                // wie beim Laden im Browser kennzeichnen, damit macOS die neue App beim ersten Öffnen prüft
                var v = URLResourceValues()
                v.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Movie Butler", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
                try to.setResourceValues(v)
                result = .loaded(to)
            } catch { result = .failed(error.localizedDescription) }
            DispatchQueue.main.async {
                self.watch = nil
                self.state = result
                switch result {
                case .loaded(let u): log("Update geladen: \(u.lastPathComponent)"); if folder == nil { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                case .failed(let why):
                    log("Update nicht geladen: \(why)")
                    guard folder == nil else { return }
                    let a = NSAlert(); a.messageText = tr("Update nicht geladen", "Update not downloaded"); a.informativeText = why; a.runModal()
                default: break
                }
            }
        }
        watch = t.progress.observe(\.fractionCompleted) { p, _ in
            let f = p.fractionCompleted
            DispatchQueue.main.async { if case .loading = self.state { self.state = .loading(min(1, max(0, f))) } }
        }
        t.resume()
    }

    struct Failure: LocalizedError { let t: String; init(_ t: String) { self.t = t }; var errorDescription: String? { t } }
}

// MARK: - Oberfläche

/// Hilfetexte am Mauszeiger, abschaltbar in den Einstellungen
final class Tips: ObservableObject {
    static let shared = Tips()
    @Published var on = UserDefaults.standard.object(forKey: "hilfetexte") as? Bool ?? true {
        didSet { UserDefaults.standard.set(on, forKey: "hilfetexte") }
    }
    /// macOS wartet sonst rund 1,6 Sekunden bei völlig ruhiger Maus, da sieht sie kaum jemand (gemessen 2026-12-25)
    static func quicker() { UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 500]) }
}

struct Tip: ViewModifier {
    @ObservedObject var t = Tips.shared
    let text: String
    func body(content: Content) -> some View { content.help(t.on ? text : "") }
}

extension View {
    /// überall statt .help verwenden, sonst wirkt der Schalter nicht
    func tip(_ text: String) -> some View { modifier(Tip(text: text)) }
}

/// Lesbarer Name des Videoformats
func codecName(_ c: String) -> String {
    ["h264": "H.264", "hevc": "HEVC", "av1": "AV1", "prores": "ProRes", "mpeg2video": "MPEG-2", "mpeg4": "MPEG-4",
     "vp9": "VP9", "vp8": "VP8", "vc1": "VC-1", "wmv3": "WMV", "dnxhd": "DNxHD", "mjpeg": "MJPEG"][c] ?? c.uppercased()
}

func fpsText(_ f: Double) -> String { num(f, abs(f - f.rounded()) < 0.01 ? 0 : 2) }

/// Größe der fertigen Datei
func fileSize(_ u: URL) -> Double {
    (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.doubleValue ?? 0
}

/// Eine Zeile der Filmliste: Vorschaubild, Name, Spielzeit und Größe vorher → nachher, Stand
struct JobRow: View {
    @ObservedObject var job: Job
    /// steht gerade in der rechten Spalte
    var shown = false
    @EnvironmentObject var q: Queue
    @FocusState private var nameFocus: Bool

    var editable: Bool { job.state == .waiting }
    var selected: Bool { q.selection.contains(job.id) }

    var summary: String {
        guard let i = job.info else { return job.hasFile ? job.source.lastPathComponent : "" }
        let from = gb(Double(i.fileSize))
        if job.state == .done, let o = job.output { return "\(duration(i.clipDuration)) · \(from) → \(gb(fileSize(o)))" }
        if job.fixedQuality { return tr("\(duration(i.clipDuration)) · \(from) → feste Qualität", "\(duration(i.clipDuration)) · \(from) → constant quality") }
        let to = job.remuxOnly ? gb(Double(i.fileSize)) : job.shortClip ? num(job.targetGB * 1000, 0) + " MB" : gb(job.targetBytes)
        return tr("\(duration(i.clipDuration)) · \(from) → ca. \(to)", "\(duration(i.clipDuration)) · \(from) → about \(to)")
    }

    @ViewBuilder var thumb: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.1))
            if let t = job.thumb {
                Image(nsImage: t).resizable().aspectRatio(contentMode: t.size.width > t.size.height * 1.2 ? .fill : .fit)
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .frame(width: 78, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    @ViewBuilder var name: some View {
        if editable && q.editingName == job.id {
            TextField("Name", text: $job.name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocus)
                .onAppear { DispatchQueue.main.async { nameFocus = true } }
                .onSubmit { q.editingName = nil }
                .onExitCommand { q.editingName = nil }
                .onChange(of: nameFocus) { _, f in if !f && q.editingName == job.id { q.editingName = nil } }
                .tip(tr("Name der fertigen Datei", "Name of the finished file"))
        } else if editable {
            Text(job.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                .tip((job.hasFile ? tr("Doppelklick: Bearbeiten. ", "Double-click: edit. ") : "") + tr("Quelle: \(job.sourceText)", "Source: \(job.sourceText)"))
        } else {
            Text(job.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                .tip(tr("Quelle: \(job.sourceText)", "Source: \(job.sourceText)"))
        }
    }

    @ViewBuilder var status: some View {
        switch job.state {
        case .analyzing:
            ProgressView().controlSize(.small)
        case .waiting:
            let open = q.isEditing(job)
            Text(q.running && (open || job.untouched) ? tr("wartet auf abgeschlossene Bearbeitung", "waiting for edits to be finished") : tr("wartet", "waiting")).foregroundStyle(.secondary)
                .tip(!q.running ? "" : open ? tr("Startet, sobald das Bearbeiten-Fenster geschlossen ist.", "Starts as soon as the edit window is closed.")
                      : job.untouched ? tr("Startet nach „Bearbeiten“ und „Übernehmen“.", "Starts after “Edit” and “Apply”.") : "")
        case .running:
            VStack(alignment: .trailing, spacing: 2) {
                Text(tr("\(Int(job.progress * 100)) %", "\(Int(job.progress * 100))%") + (q.paused || job.eta.isEmpty ? "" : ", " + job.eta)).fontWeight(.semibold).monospacedDigit()
                Text(q.paused ? tr("pausiert", "paused") : job.eta.isEmpty ? tr("Restzeit wird berechnet", "estimating time") : job.phase).font(.caption).foregroundStyle(.secondary)
            }
            .tip(Queue.forecastHint)
        case .done:
            Label(tr("fertig", "done"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Label(tr("Fehler", "Error"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            thumb
            VStack(alignment: .leading, spacing: 3) {
                name
                Text(summary).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                if job.state == .running {
                    ProgressView(value: job.progress).controlSize(.small)
                    // nur bei den ersten zehn Kodierungen, danach steht es im Tooltip
                    if q.encodesDone < 10 { Text(Queue.forecastHint).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            Spacer(minLength: 0)
            status.font(.callout).fixedSize()
            Button { q.remove(job) } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .tip(job.state == .running ? tr("Kodierung abbrechen und aus der Liste entfernen", "Cancel encoding and remove from list")
                      : selected && q.selection.count > 1
                      ? tr("\(q.selection.count) Filme aus der Liste entfernen", "Remove \(q.selection.count) Videos from List") : tr("Aus der Liste entfernen", "Remove from List"))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(selected ? Color.accentColor.opacity(0.4) : Color.primary.opacity(shown ? 0.1 : 0)))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture { q.click(job) }
        .onAppear { job.loadThumb() }
        .onChange(of: job.info == nil) { _, _ in job.loadThumb() }
        .contextMenu {
            let many = selected && q.selection.count > 1
            if (editable || job.state == .done) && job.info != nil && job.hasFile { Button(tr("Bearbeiten…", "Edit…")) { q.edit(job) } }
            if editable { Button(tr("Umbenennen", "Rename")) { q.editingName = job.id } }
            if job.info != nil { Button(tr("Duplizieren", "Duplicate")) { q.duplicate(job) } }
            if editable && !q.running {
                let ids = Set(q.jobs.filter { $0.state == .waiting && (many ? q.selection.contains($0.id) : $0.id == job.id) }.map(\.id))
                if q.jobs.contains(where: { $0.state == .waiting && !ids.contains($0.id) }) {
                    Button(ids.count > 1 ? tr("Nur diese \(ids.count) Filme kodieren", "Encode Only These \(ids.count) Videos") : tr("Nur diesen Film kodieren", "Encode Only This Video")) { q.start(only: ids) }
                }
            }
            if let o = job.output { Button(tr("Im Finder zeigen", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([o]) } }
            Divider()
            Button(many ? tr("\(q.selection.count) Filme aus der Liste entfernen", "Remove \(q.selection.count) Videos from List") : tr("Aus der Liste entfernen", "Remove from List")) { q.remove(job) }
            Divider()
            Button(tr("Alle auswählen", "Select All")) { q.selectAll() }
            Button(tr("Alle aus der Liste entfernen", "Remove All from List")) { q.removeAll() }
        }
    }
}

/// Rechte Spalte: alles zum markierten Film
struct JobInspector: View {
    @ObservedObject var job: Job
    @EnvironmentObject var q: Queue

    var editable: Bool { job.state == .waiting }

    /// alles zu Länge und Schnitt
    var cutNotes: [(String, Color)] {
        guard let i = job.info else { return [] }
        var n: [(String, Color)] = []
        if i.trimmed { n.append((tr("Ausschnitt \(duration(i.trimIn)) bis \(duration(i.clipEnd))", "Clip \(duration(i.trimIn)) to \(duration(i.clipEnd))"), .primary)) }
        if !i.activeCuts.isEmpty {
            let k = i.activeCuts.count
            n.append((tr("\(k) \(k == 1 ? "Bereich" : "Bereiche") entfernt (\(duration(i.cutTotal)))", "\(k) \(k == 1 ? "section" : "sections") removed (\(duration(i.cutTotal)))"), .primary))
        }
        if !job.remuxOnly && !job.wasRemux {
            if i.hasFade { n.append((i.fadeIn && i.fadeOut ? tr("Ein- und Ausblenden", "Fade in and out") : i.fadeIn ? tr("Einblenden", "Fade In") : tr("Ausblenden", "Fade Out"), .primary)) }
            if sharedQueue.tempJoins.contains(job.source.path) { n.append((tr("Aus der Ausschnittliste, Zwischendatei kommt danach in den Papierkorb", "From the clip list, intermediate file goes to the Trash afterwards"), .primary)) }
            if let p = job.joinParts { n.append((tr("Aus \(p.count) Ausschnitten", "From \(p.count) clips"), .primary)) }
            if !job.loadedNote.isEmpty { n.append((job.loadedNote, .primary)) }
        }
        return n
    }

    /// alles zu Bild und Ton
    var pictureNotes: [(String, Color)] {
        guard let i = job.info else { return [] }
        var n: [(String, Color)] = []
        if !job.remuxOnly && !job.wasRemux {
            if let c = i.manualCrop { n.append((tr("Zugeschnitten auf \(c.w)×\(c.h)", "Cropped to \(c.w)×\(c.h)"), .primary)) }
            if i.exactSize {
                let (w, h) = i.outSize
                n.append((i.stretchPercent >= 0.5 ? String(format: tr("Auf %d×%d gestreckt (%.1f %%)", "Stretched to %d×%d (%.1f%%)"), w, h, i.stretchPercent)
                                                  : tr("Skaliert auf \(w)×\(h)", "Scaled to \(w)×\(h)"), .primary))
            }
            if i.colorAdjusted { n.append((tr("Farbe: ", "Color: ") + i.colorText, .primary)) }
            if !i.filterText.isEmpty { n.append((tr("Filter: ", "Filters: ") + i.filterText, .primary)) }
            if i.useHalve { n.append((tr("Doppelte Bilder entfernt → \(fpsText(i.effFps)) Bilder/s", "Duplicate frames removed → \(fpsText(i.effFps)) fps"), .primary)) }
            if i.hdr { n.append(("HDR → SDR", .primary)) }
        }
        if i.audioIndex == nil { n.append((tr("Kein Ton", "No audio"), .orange)) }
        else if !i.audioGerman { n.append((tr("Ton: \(i.audioNote)", "Audio: \(i.audioNote)"), .orange)) }
        return n
    }

    func line(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(k).foregroundStyle(.secondary).frame(width: 82, alignment: .leading)
            Text(v).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    func noteList(_ title: String, _ notes: [(String, Color)]) -> some View {
        InspectorSection(title: title) {
            ForEach(Array(notes.enumerated()), id: \.offset) { _, n in
                Text(n.0).foregroundStyle(n.1).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                head
                if editable { settings }
                if job.info != nil && job.hasFile && !(q.selection.count > 1 && q.selection.contains(job.id)) {
                    InspectorSection(title: tr("(De)Muxen", "(De)mux")) {
                        HStack(spacing: 8) {
                            Button { MuxController.show(.demux, film: job.source) } label: { Text(tr("Demuxen…", "Demux…")).frame(maxWidth: .infinity) }
                                .tip(tr("Trennt Bild und Ton, ohne das Bild neu zu kodieren", "Separates video and audio without re-encoding the video"))
                            Button { MuxController.show(.mux, film: job.source) } label: { Text(tr("Muxen…", "Mux…")).frame(maxWidth: .infinity) }
                                .tip(tr("Fügt Bild und Ton zusammen, ohne das Bild neu zu kodieren", "Combines video and audio without re-encoding the video"))
                        }
                    }
                }
                if let i = job.info {
                    if !cutNotes.isEmpty { noteList(tr("Schnitt", "Trim"), cutNotes) }
                    if !pictureNotes.isEmpty { noteList(tr("Bild und Ton", "Video and audio"), pictureNotes) }
                    InspectorSection(title: "Original") {
                        line(tr("Spielzeit", "Duration"), duration(i.duration))
                        line(tr("Bild", "Picture"), "\(i.width) × \(i.height)" + (i.hdr ? " · HDR" : "") + (i.interlaced ? tr(" · Zeilensprung", " · interlaced") : ""))
                        line("Video", tr("\(codecName(i.videoCodec)) · \(fpsText(i.fps)) Bilder/s", "\(codecName(i.videoCodec)) · \(fpsText(i.fps)) fps"))
                        line(tr("Größe", "Size"), gb(Double(i.fileSize)))
                    }
                }
            }
            .font(.callout)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder var head: some View {
        VStack(alignment: .leading, spacing: 10) {
            if q.selection.count > 1 && q.selection.contains(job.id) {
                Text(tr("\(q.selection.count) Filme ausgewählt", "\(q.selection.count) videos selected")).font(.headline)
                Text(tr("Voreinstellung, Bildgröße und Analyse gelten für alle.", "Preset, frame size and analysis apply to all."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(job.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                    if editable {
                        Button { q.editingName = job.id } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                            .tip(tr("Umbenennen", "Rename"))
                    }
                }
            }
            if (editable || job.state == .done) && job.info != nil && job.hasFile {
                Button { q.edit(job) } label: { Label(tr("Bearbeiten…", "Edit…"), systemImage: "scissors").frame(maxWidth: .infinity) }
                    .controlSize(.large)
                    .tip(job.state == .done ? tr("Ändern und neu kodieren", "Change and encode again")
                          : tr("Zuschnitt, Farbe und Schnitt", "Crop, color and trim"))
            }
            switch job.state {
            case .analyzing:
                Text(tr("Wird geprüft…", "Checking…")).foregroundStyle(.secondary)
            case .running:
                InspectorSection(title: tr("Kodierung", "Encoding")) { result }
            case .done:
                InspectorSection(title: tr("Fertig", "Done")) { finished }
            case .failed(let msg):
                Text(msg).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if job.info != nil {
                    Button(tr("Erneut versuchen", "Try Again")) { job.state = .waiting; if q.only != nil { q.only?.insert(job.id) }; if q.running && q.current == nil { q.runNext() } }
                }
            case .waiting:
                EmptyView()
            }
        }
    }

    @ViewBuilder var finished: some View {
        if let o = job.output, let i = job.info {
            let (w, h) = i.outSize
            line(tr("Größe", "Size"), gb(fileSize(o)))
            if job.wasRemux {
                Text(tr("Nur umverpackt, nicht neu kodiert", "Remuxed only, not re-encoded")).foregroundStyle(.secondary)
            } else {
                line(tr("Bild", "Picture"), tr("\(w) × \(h) · \(fpsText(min(i.effFps, 60))) Bilder/s", "\(w) × \(h) · \(fpsText(min(i.effFps, 60))) fps"))
                line(tr("Kodierdauer", "Time taken"), human(job.elapsed))
            }
            if job.replacedOld { Text(tr("Alte Fassung im Papierkorb", "Old version in the Trash")).foregroundStyle(.secondary) }
            if job.trashed { Text(tr("Original im Papierkorb", "Original in the Trash")).foregroundStyle(.secondary) }
            else if job.trashSource {
                Text(tr("Prüfung fehlgeschlagen, Original behalten", "Check failed, original kept")).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(tr("Im Finder zeigen", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([o]) }
        }
    }

    /// was herauskommt
    @ViewBuilder var result: some View {
        if let i = job.info {
            let (ow, oh) = i.outSize
            line(tr("Spielzeit", "Duration"), duration(i.clipDuration))
            if job.remuxOnly {
                Text(tr("Wird nur umverpackt, bleibt ca. \(gb(Double(i.fileSize)))", "Will only be remuxed, stays about \(gb(Double(i.fileSize)))")).foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let (qt, qc) = job.quality
                line(tr("Bild", "Picture"), "\(ow) × \(oh)")
                HStack(spacing: 10) {
                    Text(tr("Qualität", "Quality")).foregroundStyle(.secondary).frame(width: 82, alignment: .leading)
                    Text(qt).foregroundStyle(qc)
                }
                .tip(job.fixedQuality ? "CRF \(job.preset.crf)" : tr("\(num(job.videoKbps, 0)) kbit/s fürs Bild", "\(num(job.videoKbps, 0)) kbit/s for video"))
                if job.passes == 1 && job.preset.mode == "festMB" && !job.fixedQuality {
                    Text(tr("Ohne Analyse ist die Größe ungenauer", "Size is less accurate without analysis")).foregroundStyle(.orange)
                        .tip(tr("Bei fester Obergrenze Analyse einschalten", "Turn on analysis for a fixed size limit"))
                }
            }
        }
    }

    @ViewBuilder var settings: some View {
        InspectorSection(title: tr("Voreinstellung", "Preset")) {
            Menu {
                ForEach(q.presets) { p in Button(p.name) { q.setPreset(job, p) } }
            } label: { Text(job.preset.name) }
            .tip(job.preset.summary)
        }
        InspectorSection(title: tr("Bildgröße", "Frame size")) {
            SizePicker(maxHeight: Binding(get: { job.maxHeight }, set: { q.setSize(job, $0) }), askCustom: { q.askCustomSize() })
        }
        if job.fixedQuality {
            InspectorSection(title: tr("Dateigröße", "File size")) {
                Text(tr("Variabel (feste Qualität)", "Variable (constant quality)")).foregroundStyle(.secondary)
            }
        } else {
            InspectorSection(title: tr("Dateigröße", "File size")) { sizeRow }
        }
        if !job.fixedQuality && !job.remuxOnly {
            InspectorSection(title: tr("Film vor der Kodierung analysieren", "Analyze before encoding")) {
                ChoiceGrid(items: [(tr("Nein (schneller)", "No (faster)"), 1), (tr("Ja (genauer)", "Yes (accurate)"), 2)], selected: job.passes, columns: 2) { q.setPasses(job, $0) }
                    .tip(tr("Ja: 2 Durchgänge, Dateigröße genauer. Nein: 1 Durchgang, ca. 30 % schneller.", "Yes: 2 passes, more accurate file size. No: 1 pass, about 30% faster."))
            }
        }
        InspectorSection(title: tr("Ergebnis", "Result")) { result }
    }

    @ViewBuilder var sizeRow: some View {
        let rec = job.recommendedGB(perHour: job.preset.gbPerHour)
        let back = min(rec, job.sizeCap ?? .infinity)
        let mb = job.shortClip
        let step = mb ? 0.001 : 0.05
        HStack(spacing: 8) {
            Slider(value: Binding(get: { job.shownGB }, set: { job.setSize(gb: $0, step: step) }),
                   in: job.sliderRange)
                .controlSize(.small)
            if mb {
                TextField("", value: Binding(get: { (job.shownGB * 1000).rounded() },
                                             set: { job.setSize(gb: $0 / 1000, step: step) }),
                          format: .number.precision(.fractionLength(0)))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 58)
                    .tip(tr("Zielgröße in MB", "Target size in MB"))
                Text("MB").fontWeight(.semibold)
            } else {
                Text(gb(job.remuxOnly ? Double(job.info?.fileSize ?? 0) : job.targetBytes)).fontWeight(.semibold).monospacedDigit().fixedSize().frame(minWidth: 62, alignment: .trailing)
            }
            Button { job.targetGB = rec; job.userAdjusted = false } label: { Image(systemName: "arrow.counterclockwise") }
                .buttonStyle(.borderless)
                .tip(tr("Zurück zur Voreinstellung (\(mb ? num(back * 1000, 0) + " MB" : gb(back * 1e9)))", "Back to preset (\(mb ? num(back * 1000, 0) + " MB" : gb(back * 1e9)))"))
                .opacity(abs(job.shownGB - back) < 0.0005 ? 0 : 1)
        }
    }
}

/// Die Filmklappe aus dem Programmsymbol, einfarbig mit ausgespartem Gesicht (Startbild).
/// Maße wie in Symbol-Entwürfe/zeichnen.py, gezeigt wird der Bereich ab (150, 120) mit 724 × 760.
struct ButlerMark: View {
    var body: some View {
        // Die Zeichnung ist nur die Schablone (deckend schwarz), gefärbt wird einmal am Stück.
        // Sonst wären überlagerte Teile heller bzw. dunkler, weil die Systemfarben durchscheinen.
        Rectangle().fill(.secondary).mask { drawing }.accessibilityHidden(true)
    }

    private var drawing: some View {
        Canvas { ctx, size in
            let k = min(size.width / 724, size.height / 760)
            ctx.scaleBy(x: k, y: k)
            ctx.translateBy(x: -150, y: -120)
            ctx.drawLayer { c in Self.draw(c) }
        }
    }

    private static func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }

    private static func draw(_ base: GraphicsContext) {
        let ink = GraphicsContext.Shading.color(.black)
        var cut = base
        cut.blendMode = .destinationOut
        let hole = GraphicsContext.Shading.color(.black)
        // Frack, unten gerade abgeschnitten
        var body = Path()
        body.move(to: pt(150, 880))
        body.addCurve(to: pt(512, 640), control1: pt(170, 730), control2: pt(280, 654))
        body.addCurve(to: pt(874, 880), control1: pt(744, 654), control2: pt(854, 730))
        body.closeSubpath()
        base.fill(body, with: ink)
        // Hemd mit Knöpfen
        var shirt = Path()
        shirt.addLines([pt(404, 630), pt(620, 630), pt(536, 880), pt(488, 880)]); shirt.closeSubpath()
        cut.fill(shirt, with: hole)
        for y in [800.0, 852] { base.fill(Path(ellipseIn: CGRect(x: 498, y: y - 14, width: 28, height: 28)), with: ink) }
        // Platz um die Fliege, dann die Fliege selbst
        var bow = Path()
        for d in [-1.0, 1.0] {
            func p(_ x: Double, _ y: Double) -> CGPoint { pt(512 + d * x * 1.35, 694 + y * 1.35) }
            bow.move(to: p(22, -8))
            bow.addCurve(to: p(96, -40), control1: p(44, -32), control2: p(74, -44))
            bow.addCurve(to: p(96, 40), control1: p(106, -14), control2: p(106, 14))
            bow.addCurve(to: p(22, 8), control1: p(74, 44), control2: p(44, 32))
            bow.closeSubpath()
        }
        let knot = Path(roundedRect: CGRect(x: 482, y: 660, width: 60, height: 68), cornerRadius: 18)
        cut.stroke(bow, with: hole, style: StrokeStyle(lineWidth: 36, lineJoin: .round)); cut.fill(bow, with: hole)
        base.fill(bow, with: ink)
        cut.stroke(knot, with: hole, lineWidth: 22); cut.fill(knot, with: hole)
        base.fill(knot, with: ink)
        // Klappe: Tafel und zwei gestreifte Balken
        base.fill(Path(roundedRect: CGRect(x: 257, y: 338, width: 510, height: 286), cornerRadius: 26), with: ink)
        func bar(_ c: GraphicsContext, _ cut: GraphicsContext) {
            let r = CGRect(x: 0, y: 0, width: 510, height: 76)
            c.fill(Path(roundedRect: r, cornerRadius: 14), with: ink)
            var inner = cut
            inner.clip(to: Path(roundedRect: r.insetBy(dx: 12, dy: 12), cornerRadius: 5))
            for i in 0..<5 {
                let x = Double(i) * 102
                var st = Path(); st.addLines([pt(x - 6, 76), pt(x + 45, 0), pt(x + 96, 0), pt(x + 45, 76)]); st.closeSubpath()
                inner.fill(st, with: hole)
            }
        }
        var c1 = base, k1 = cut
        c1.translateBy(x: 257, y: 338); k1.translateBy(x: 257, y: 338)
        bar(c1, k1)
        cut.fill(Path(CGRect(x: 250, y: 414, width: 524, height: 11)), with: hole)
        var c2 = base, k2 = cut
        func tilt(_ c: inout GraphicsContext) {
            c.translateBy(x: 257 + 30.6, y: 252 + 45.9); c.rotate(by: .degrees(-14)); c.translateBy(x: -30.6, y: -45.9)
        }
        tilt(&c2); tilt(&k2)
        bar(c2, k2)
        // Gesicht: Augen, Brauen, Schnurrbart
        func f(_ x: Double, _ y: Double) -> CGPoint { pt(282 + x, 346 + y) }
        for x in [136.0, 324] { cut.fill(Path(ellipseIn: CGRect(x: 282 + x - 22, y: 346 + 176 - 22, width: 44, height: 44)), with: hole) }
        var brow = Path()
        brow.move(to: f(96, 142)); brow.addQuadCurve(to: f(170, 136), control: f(130, 110))
        brow.move(to: f(290, 136)); brow.addQuadCurve(to: f(364, 142), control: f(330, 110))
        cut.stroke(brow, with: hole, style: StrokeStyle(lineWidth: 20, lineCap: .round))
        var m = Path()
        func b(_ x: Double, _ y: Double) -> CGPoint { f(230 + x * 1.1, 216 + y * 1.1) }
        m.move(to: b(0, 0))
        m.addCurve(to: b(-62, 2), control1: b(-16, -20), control2: b(-46, -18))
        m.addCurve(to: b(-100, 2), control1: b(-74, 16), control2: b(-90, 14))
        m.addCurve(to: b(-34, 34), control1: b(-98, 32), control2: b(-62, 46))
        m.addCurve(to: b(0, 12), control1: b(-18, 28), control2: b(-6, 18))
        m.addCurve(to: b(34, 34), control1: b(6, 18), control2: b(18, 28))
        m.addCurve(to: b(100, 2), control1: b(62, 46), control2: b(98, 32))
        m.addCurve(to: b(62, 2), control1: b(90, 14), control2: b(74, 16))
        m.addCurve(to: b(0, 0), control1: b(46, -18), control2: b(16, -20))
        cut.fill(m, with: hole)
    }
}

struct ContentView: View {
    @EnvironmentObject var q: Queue
    @ObservedObject var updates = Updates.shared
    /// Breite der rechten Spalte: fest, nur die Filmliste gibt nach
    static let inspectorW: CGFloat = 360

    /// Film in der rechten Spalte: der markierte, sonst der laufende, sonst der erste
    var shown: Job? {
        q.jobs.first { q.selection.contains($0.id) } ?? q.jobs.first { $0.state == .running } ?? q.jobs.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if q.jobs.isEmpty {
                VStack(spacing: 14) {
                    ButlerMark().frame(width: 104, height: 109)
                    Text(tr("Filme oder Ordner hierher ziehen", "Drop videos or folders here")).font(.title2)
                    Button(tr("Filme hinzufügen…", "Add Videos…")) { q.openPanel() }.controlSize(.large)
                    QuickSettings()
                        .frame(width: 460)
                        .padding(.top, 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                topBar.padding(.horizontal, 14).padding(.vertical, 9)
                Divider()
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(q.jobs) { job in JobRow(job: job, shown: job.id == shown?.id) }
                        }
                        .padding(8)
                        // Klick ins Leere hebt die Auswahl auf
                        Color.clear.frame(height: 60).contentShape(Rectangle()).onTapGesture { q.selection = [] }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    Divider()
                    Group { if let j = shown { JobInspector(job: j).id(j.id) } }
                        .frame(width: Self.inspectorW)
                        .background(Color.primary.opacity(0.03))
                }
                .frame(maxHeight: .infinity)
            }
            Divider()
            bottomBar.padding(.horizontal, 14).padding(.vertical, 10)
        }
        .frame(minWidth: 900, minHeight: 520)
        .overlay(q.dropping ? RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 4).padding(4) : nil)
        .onDrop(of: [.fileURL], isTargeted: $q.dropping) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { q.add([url]) } }
                }
            }
            return true
        }
        .onAppear { q.restoreOnce() }
    }

    static let sortKeys = [("name", "Name"), ("dur", tr("Spielzeit", "Duration")), ("res", tr("Auflösung", "Resolution")), ("codec", tr("Typ", "Type")), ("size", tr("Größe", "Size"))]

    var topBar: some View {
        HStack(spacing: 10) {
            Button { q.openPanel() } label: { Label(tr("Hinzufügen", "Add"), systemImage: "plus") }
            Menu {
                ForEach(Self.sortKeys, id: \.0) { k, t in
                    Button { q.sortBy(k) } label: { Text(q.sortKey == k ? "\(t) \(q.sortAsc ? "↑" : "↓")" : t) }
                }
            } label: {
                Text(tr("Sortieren", "Sort") + (Self.sortKeys.first { $0.0 == q.sortKey }.map { ": \($0.1) \(q.sortAsc ? "↑" : "↓")" } ?? ""))
            }
            .fixedSize()
            .tip(tr("Erneut wählen kehrt um. Kodiert wird in dieser Reihenfolge.", "Choose again to reverse. Videos are encoded in this order."))
            Button(q.selection.count == q.jobs.count ? tr("Auswahl aufheben", "Deselect All") : tr("Alle auswählen", "Select All")) {
                if q.selection.count == q.jobs.count { q.selection = [] } else { q.selectAll() }
            }
            .tip(tr("⌘A alle, ⌘-Klick einzelne, ⇧-Klick Bereich", "⌘A all, ⌘-click single, ⇧-click range"))
            if q.jobs.contains(where: { if case .failed = $0.state { return true }; return $0.state == .done }) {
                Button(tr("Fertige entfernen", "Remove Finished")) { q.clearFinished() }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
    }

    var bottomBar: some View {
        let todo = q.jobs.filter { ($0.state == .waiting && q.included($0)) || $0.state == .running }
        return HStack(spacing: 10) {
            // Im Startfenster steht der Schalter schon oben, hier nur bei gefüllter Liste
            if !q.watchFolders.isEmpty && !q.jobs.isEmpty {
                Toggle(isOn: Binding(get: { q.watchingOn }, set: { q.setWatching($0) })) {
                    Text(tr("Ordner überwachen", "Watch folder"))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .fixedSize()
                .tip(tr("Neue Dateien automatisch kodieren: ", "Encode new files automatically: ") + q.watchFolders.map(\.path).joined(separator: ", "))
            }
            if case .loading = updates.state { Text(updates.text).foregroundStyle(.secondary).monospacedDigit().fixedSize() }
            Spacer()
            if q.running && !q.lowPowerNote.isEmpty {
                Label(q.lowPowerNote, systemImage: q.lowPowerNote.hasSuffix(tr("aus", "off")) ? "bolt" : "leaf")
                    .foregroundStyle(.secondary)
            }
            if q.batteryNow && (q.running || !todo.isEmpty) {
                Label(tr("Auf Akku", "On Battery"), systemImage: "battery.25")
                    .fixedSize()
                    .foregroundStyle(.orange)
            }
            if !todo.isEmpty {
                let known = todo.filter { !$0.fixedQuality }
                let open = todo.count - known.count
                let bytes = known.reduce(0) { $0 + ($1.remuxOnly ? Double($1.info?.fileSize ?? 0) : $1.targetBytes) }
                let sizeText = known.isEmpty ? tr(" · Größe variabel", " · variable size")
                    : tr(" · ca. \(gb(bytes))", " · about \(gb(bytes))") + (open > 0 ? tr(" + \(open) mit fester Qualität", " + \(open) at constant quality") : "")
                let rest = q.totalRemaining
                Text(tr("\(todo.count) \(todo.count == 1 ? "Film" : "Filme")", "\(todo.count) \(todo.count == 1 ? "video" : "videos")") + sizeText
                     + (rest > 0 ? (q.running ? tr(" · noch ", " · time left: ") : tr(" · Dauer der Kodierung ", " · encoding time: ")) + circa(rest) : ""))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .layoutPriority(1)
                    .tip(tr("Geschätzte Kodierdauer aller wartenden Filme", "Estimated encoding time of all waiting videos"))
            }
            Button {
                try? FileManager.default.createDirectory(at: q.outputDir, withIntermediateDirectories: true)
                NSWorkspace.shared.open(q.outputDir)
            } label: { Image(systemName: "folder") }
            .tip(tr("Ausgabeordner: \(q.outputDir.path)", "Output folder: \(q.outputDir.path)"))
            SettingsLink { Image(systemName: "gearshape") }
                .tip(tr("Einstellungen (⌘,)", "Settings (⌘,)"))
            if q.running {
                Button(q.paused ? tr("Fortsetzen", "Resume") : "Pause") { q.togglePause() }.disabled(q.current == nil)
                Button(tr("Stopp", "Stop")) { q.stop() }
            } else {
                let n = q.jobs.filter { $0.state == .waiting }.count
                Button(n > 1 ? tr("Stapel kodieren", "Encode All") : tr("Film kodieren", "Encode Video")) { q.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(n == 0)
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var q: Queue
    @ObservedObject var updates = Updates.shared
    @ObservedObject var tips = Tips.shared

    var body: some View {
        TabView {
            general.tabItem { Label(tr("Allgemein", "General"), systemImage: "gearshape") }
            PresetEditor().tabItem { Label(tr("Voreinstellungen", "Presets"), systemImage: "slider.horizontal.3") }
            WatchFolderEditor().tabItem { Label(tr("Überwachte Ordner", "Watched Folders"), systemImage: "folder.badge.gearshape") }
        }
        .frame(width: 620, height: SettingsView.height)
    }

    /// So hoch, dass auch die längste Seite (Voreinstellung, 611 Punkte) ohne Rollbalken passt; auf kleinen Bildschirmen weniger
    static var height: CGFloat { min(630, (NSScreen.main?.visibleFrame.height ?? 800) - 110) }

    var general: some View {
        Form {
            Section(tr("Ausgabe", "Output")) {
                LabeledContent(tr("Ordner", "Folder")) {
                    HStack {
                        Text(q.outputDir.path).lineLimit(1).truncationMode(.middle)
                        Button(tr("Ändern…", "Change…")) { q.chooseOutput() }.disabled(q.running)
                    }
                }
                Text(tr("Gilt nicht für überwachte Ordner.", "Doesn’t apply to watched folders."))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(tr("Voreinstellung für neue Filme", "Preset for new videos"), selection: $q.defaultPresetId) {
                    ForEach(q.presets) { p in Text(p.name).tag(p.id) }
                }
            }
            Section(tr("Schnitt", "Trim")) {
                Stepper(value: $q.fadeSeconds, in: Queue.fadeRange, step: 0.5) {
                    Text(tr("Ein- und Ausblenden: \(secondsText(q.fadeSeconds))", "Fade in and out: \(secondsText(q.fadeSeconds))")).monospacedDigit()
                }
            }
            Section(tr("Tempo", "Speed")) {
                Picker(selection: $q.lowPowerMode) {
                    Text(tr("Beim Start fragen", "Ask when starting")).tag("fragen")
                    Text(tr("Immer ausschalten", "Always turn off")).tag("aus")
                    Text(tr("Anlassen", "Leave On")).tag("an")
                } label: {
                    Text(tr("Energiesparmodus beim Kodieren", "Low Power Mode while encoding"))
                    Text(tr("Ausgeschaltet ca. 20 % schneller", "About 20% faster when off"))
                }
            }
            Section(tr("Bedienung", "Interface")) {
                Toggle(tr("Hilfetexte am Mauszeiger", "Show help tags on hover"), isOn: $tips.on)
            }
            Section("Updates") {
                Toggle(tr("Beim Start nach Updates suchen", "Check for updates at launch"), isOn: $updates.atStart)
                HStack {
                    Text(updates.text).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    Button(tr("Jetzt suchen", "Check Now")) { updates.search() }.disabled(updates.busy)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Die wichtigsten Einstellungen direkt im Startfenster
struct QuickSettings: View {
    @EnvironmentObject var q: Queue

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(tr("Voreinstellung", "Preset")).frame(width: 150, alignment: .leading)
                    .tip(tr("Für neue Filme", "For new videos"))
                Picker("", selection: $q.defaultPresetId) {
                    ForEach(q.presets) { p in Text(p.name).tag(p.id) }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
            }
            if let i = q.presets.firstIndex(where: { $0.id == q.defaultPresetId }), q.presets[i].mode == "festMB" {
                HStack {
                    Text(tr("Dateigröße", "File size")).frame(width: 150, alignment: .leading)
                    TextField("", value: Binding(get: { q.presets[i].targetMB }, set: { q.presets[i].targetMB = max(1, $0.rounded()) }),
                              format: .number.precision(.fractionLength(0)))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                    Text(tr("MB höchstens", "MB maximum"))
                    Spacer()
                }
            }
            if let i = q.presets.firstIndex(where: { $0.id == q.defaultPresetId }) {
                HStack {
                    Text(tr("Bildgröße", "Frame size")).frame(width: 150, alignment: .leading)
                    SizePicker(maxHeight: $q.presets[i].maxHeight, askCustom: { q.askCustomSize() })
                    Spacer()
                }
            }
            Text(tr("Wird in der Voreinstellung gesichert, gilt nicht für überwachte Ordner.", "Saved in the preset, doesn’t apply to watched folders."))
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 158)
            Divider()
            HStack {
                Text(tr("Ordner überwachen", "Watch folder"))
                Spacer()
                Toggle("", isOn: Binding(get: { q.watchingOn }, set: { q.setWatching($0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            if let w = q.watchFolders.first {
                HStack(spacing: 6) {
                    Image(systemName: FileManager.default.fileExists(atPath: w.path) ? "folder" : "externaldrive.badge.xmark")
                        .foregroundStyle(FileManager.default.fileExists(atPath: w.path) ? Color.secondary : Color.orange)
                    Text(w.url.lastPathComponent).lineLimit(1).truncationMode(.middle).tip(w.path)
                    if q.watchFolders.count > 1 { Text(tr("+ \(q.watchFolders.count - 1) weitere", "+ \(q.watchFolders.count - 1) more")).foregroundStyle(.secondary) }
                    Spacer()
                    SettingsLink { Text(tr("Ordner ändern…", "Change Folder…")) }
                }
                .font(.caption)
                HStack {
                    Text(tr("Voreinstellung Ordner", "Folder preset")).frame(width: 150, alignment: .leading)
                    Picker("", selection: $q.watchFolders[0].presetId) {
                        ForEach(q.presets) { p in Text(p.name).tag(p.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
                HStack {
                    Text(tr("Neue Dateien", "New files")).frame(width: 150, alignment: .leading)
                    Picker("", selection: $q.watchFolders[0].autoStart) {
                        Text(tr("sofort kodieren", "encode immediately")).tag(true)
                        Text(tr("nur in die Liste", "add to list only")).tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
                if !FileManager.default.fileExists(atPath: w.path) {
                    Text(tr("Ordner nicht erreichbar", "Folder not available")).font(.caption).foregroundStyle(.orange)
                }
            } else {
                Text(tr("Kein Ordner gewählt", "No folder selected"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
    }
}

/// Voreinstellungen bearbeiten: links die Liste, rechts die Werte
struct PresetEditor: View {
    @EnvironmentObject var q: Queue

    var index: Int? {
        q.presets.firstIndex { $0.id == q.editPresetId } ?? (q.presets.isEmpty ? nil : 0)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: Binding(get: { q.presets.isEmpty ? nil : q.presets[index ?? 0].id },
                                        set: { q.editPresetId = $0 })) {
                    ForEach(q.presets) { p in
                        HStack {
                            Text(p.name)
                            if p.id == q.defaultPresetId { Text(tr("Standard", "Default")).font(.caption2).foregroundStyle(.secondary) }
                        }
                        .tag(p.id)
                    }
                }
                HStack {
                    Button { q.duplicatePreset(index) } label: { Image(systemName: "plus") }
                        .tip(tr("Duplizieren", "Duplicate"))
                    Button { q.deletePreset(index) } label: { Image(systemName: "minus") }
                        .tip(tr("Löschen", "Delete"))
                        .disabled(q.presets.count <= 1)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(8)
            }
            .frame(width: 190)
            Divider()
            if let i = index {
                form(i)
            } else {
                Spacer()
            }
        }
    }

    func form(_ i: Int) -> some View {
        let p = $q.presets[i]
        return Form {
            TextField("Name", text: p.name)
            Picker(tr("Größe festlegen", "Set size by"), selection: p.mode) {
                Text(tr("nach Spielzeit (GB pro Stunde)", "duration (GB per hour)")).tag("proStunde")
                Text(tr("feste Obergrenze (MB)", "fixed limit (MB)")).tag("festMB")
                Text(tr("feste Qualität (Größe variabel)", "constant quality (variable size)")).tag("qualitaet")
            }
            switch q.presets[i].mode {
            case "festMB":
                LabeledContent(tr("Höchstens", "Maximum")) {
                    HStack(spacing: 4) {
                        TextField("", value: p.targetMB, format: .number.precision(.fractionLength(0)))
                            .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 70)
                        Text("MB")
                        Stepper("", value: p.targetMB, in: 1...20000, step: 1).labelsHidden()
                    }
                }
                Text(tr("Mit Analyse vor der Kodierung.", "With analysis before encoding.")).font(.caption).foregroundStyle(.secondary)
            case "qualitaet":
                Picker(tr("Qualität", "Quality"), selection: p.crf) {
                    Text(tr("höchste (CRF 14)", "highest (CRF 14)")).tag(14)
                    Text(tr("sehr hoch (CRF 16)", "very high (CRF 16)")).tag(16)
                    Text(tr("hoch (CRF 18)", "high (CRF 18)")).tag(18)
                    Text(tr("gut (CRF 20)", "good (CRF 20)")).tag(20)
                    Text(tr("mittel (CRF 23)", "medium (CRF 23)")).tag(23)
                }
                Text(tr("Größe hängt vom Inhalt ab", "Size depends on the content"))
                    .font(.caption).foregroundStyle(.secondary)
            default:
                Stepper(tr("\(num(q.presets[i].gbPerHour, 1)) GB pro Stunde Spielzeit", "\(num(q.presets[i].gbPerHour, 1)) GB per hour of video"), value: p.gbPerHour, in: 0.2...20, step: 0.1)
            }
            LabeledContent(tr("Bildgröße", "Frame size")) {
                SizePicker(maxHeight: p.maxHeight, askCustom: { q.askCustomSize() })
            }
            Toggle(tr("Mit Ton", "Include audio"), isOn: p.withAudio)
            if q.presets[i].withAudio {
                Picker(tr("Tonqualität (AAC Stereo)", "Audio quality (AAC stereo)"), selection: p.audioKbps) {
                    ForEach([128, 160, 192, 256, 320], id: \.self) { Text("\($0) kbit/s").tag($0) }
                }
            }
            TextField(tr("Zusatz im Dateinamen", "File name suffix"), text: p.suffix, prompt: Text(tr("z. B. „ - Vorschau“", "e.g. “ - Preview”")))
            Toggle(isOn: p.dedupe) {
                Text(tr("Doppelte Bilder entfernen", "Remove duplicate frames"))
            }
            HStack {
                Spacer()
                Button(tr("Als Standard für neue Filme", "Use as Default for New Videos")) { q.defaultPresetId = q.presets[i].id }
                    .disabled(q.defaultPresetId == q.presets[i].id)
            }
        }
        .formStyle(.grouped)
    }
}

/// Überwachte Ordner: neue Dateien darin werden automatisch umgewandelt
struct WatchFolderEditor: View {
    @EnvironmentObject var q: Queue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if q.watchFolders.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "folder.badge.gearshape").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text(tr("Noch kein überwachter Ordner", "No watched folder yet"))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach($q.watchFolders) { $w in
                        Section {
                            HStack {
                                Image(systemName: FileManager.default.fileExists(atPath: w.path) ? "folder" : "externaldrive.badge.xmark")
                                    .foregroundStyle(FileManager.default.fileExists(atPath: w.path) ? Color.secondary : Color.orange)
                                Text(w.path).lineLimit(1).truncationMode(.middle).tip(w.path)
                                Spacer()
                                Toggle(tr("aktiv", "active"), isOn: $w.enabled).toggleStyle(.switch).controlSize(.small)
                            }
                            if !FileManager.default.fileExists(atPath: w.path) {
                                Text(tr("Nicht erreichbar, wird bei Verbindung fortgesetzt.", "Not available, continues when connected."))
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            Picker(tr("Voreinstellung", "Preset"), selection: $w.presetId) {
                                ForEach(q.presets) { p in Text(p.name).tag(p.id) }
                            }
                            LabeledContent(tr("Fertige Dateien nach", "Save finished files to")) {
                                HStack {
                                    Text(w.outputPath.isEmpty ? tr("Unterordner „Komprimiert“", "Subfolder “Compressed”") : w.outputPath)
                                        .lineLimit(1).truncationMode(.middle)
                                    Button(tr("Ändern…", "Change…")) { q.chooseWatchOutput(w.id) }
                                    if !w.outputPath.isEmpty { Button(tr("Standard", "Default")) { w.outputPath = "" } }
                                }
                            }
                            Picker(tr("Neue Dateien", "New files"), selection: $w.autoStart) {
                                Text(tr("sofort kodieren", "encode immediately")).tag(true)
                                Text(tr("nur in die Liste", "add to list only")).tag(false)
                            }
                            Toggle(isOn: $w.trashSource) {
                                Text(tr("Original danach in den Papierkorb", "Move original to the Trash afterwards"))
                                Text(tr("Erst nach Prüfung der neuen Datei.", "Only after checking the new file."))
                            }
                            HStack {
                                Spacer()
                                Button(tr("Ordner nicht mehr überwachen", "Stop Watching Folder"), role: .destructive) {
                                    q.watchFolders.removeAll { $0.id == w.id }
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }
            Divider()
            HStack {
                Button { q.addWatchFolder() } label: { Label(tr("Ordner hinzufügen…", "Add Folder…"), systemImage: "plus") }
                Spacer()
                Text(tr("Vorhandene Dateien werden nicht kodiert.", "Existing files are not encoded."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
        }
    }
}

// MARK: - Hilfe (Menü Hilfe › Movie Butler Hilfe)

enum HelpItem {
    case text(String)
    case steps([String])
    /// Begriff und Erklärung
    case point(String, String)
    case keys([(String, String)])
}

struct HelpTopic: Identifiable {
    let id: Int
    let title: String, icon: String
    let items: [HelpItem]

    static let all: [HelpTopic] = [
        HelpTopic(id: 0, title: tr("Erste Schritte", "Getting Started"), icon: "play.circle", items: [
            .text(tr("Mit dem Movie Butler kannst du Filme schneiden, den Bildausschnitt festlegen und die Farben anpassen. Du kannst auch mehrere Filme oder Ausschnitte daraus zu einem neuen Film zusammenfügen. Das Ergebnis exportierst du als handliche MP4-Datei. Deine Originale werden dabei nie verändert. Fertige Filme sind immer MP4-Dateien (H.264), andere Ausgabeformate gibt es nicht.", "Movie Butler lets you trim and crop videos and adjust their colors. You can also join several videos, or clips from them, into a new one. The result is exported as a handy MP4 file. Your originals are never changed. Finished videos are always MP4 files (H.264); there are no other output formats.")),
            .steps([tr("Filme oder Ordner ins Fenster ziehen.", "Drag videos or folders into the window."), tr("Voreinstellung wählen.", "Choose a preset."), tr("„Film kodieren“ klicken.", "Click “Encode Video”.")]),
            .point(tr("Mehrere Filme", "Multiple videos"), tr("Auswählen, dann gelten Voreinstellung, Bildgröße und Analyse für alle. Kodiert wird in der Reihenfolge der Liste. Rechtsklick › „Nur diesen Film kodieren“ lässt die anderen warten.", "Select them and preset, frame size and analysis apply to all. Videos are encoded in list order. Right-click › “Encode Only This Video” leaves the others waiting.")),
            .point(tr("Ausgabeordner", "Output folder"), tr("Ordnersymbol unten rechts. Ändern in den Einstellungen (⌘,).", "Folder icon at the bottom right. Change it in Settings (⌘,).")),
        ]),
        HelpTopic(id: 1, title: tr("Größe und Qualität", "Size and Quality"), icon: "gauge.with.dots.needle.50percent", items: [
            .point(tr("Voreinstellung", "Preset"), tr("Legt Dateigröße, Bildgröße und Ton fest. Eigene Voreinstellungen in den Einstellungen (⌘,).", "Sets file size, frame size and audio. Create your own presets in Settings (⌘,).")),
            .point(tr("Bildgröße", "Frame size"), tr("Maximale Breite, bei Hochformat Höhe. Kein Hochskalieren.", "Maximum width, or height for portrait. No upscaling.")),
            .point(tr("Analyse", "Analysis"), tr("Zwei Durchgänge, trifft die Dateigröße genauer. Ohne Analyse ca. 30 % schneller.", "Two passes, more accurate file size. About 30% faster without analysis.")),
            .point(tr("Feste Qualität", "Constant quality"), tr("Die Dateigröße hängt vom Inhalt ab.", "The file size depends on the content.")),
        ]),
        HelpTopic(id: 2, title: tr("Schnitt", "Trim"), icon: "scissors", items: [
            .text(tr("Doppelklick auf den Film öffnet das Bearbeiten-Fenster.", "Double-click a video to open the edit window.")),
            .point(tr("Anfang und Ende", "Start and end"), tr("I und O setzen beide am Abspielkopf.", "I and O set them at the playhead.")),
            .point(tr("Bereich entfernen", "Remove section"), tr("Mit I und O eingrenzen, dann ⌫. Wiederherstellen im Reiter „Schnitt“.", "Mark it with I and O, then press ⌫. Restore it in the “Trim” tab.")),
            .point(tr("Bereich ändern", "Change section"), tr("In der Zeitleiste anklicken, dann I oder O.", "Click it in the timeline, then press I or O.")),
            .point(tr("Mehrere Folgen aus einer Aufnahme", "Several episodes from one recording"), tr("Rechtsklick › „Duplizieren“ (⌘D), dann das Duplikat schneiden.", "Right-click › “Duplicate” (⌘D), then trim the duplicate.")),
            .point(tr("Audio-Skimming", "Audio skimming"), tr("Ton beim Springen und Ziehen. Schalter neben Play.", "Sound while stepping and dragging. Switch next to Play.")),
            .point(tr("Blenden", "Fades"), tr("Im Reiter „Schnitt“, Dauer in den Einstellungen (⌘,).", "In the “Trim” tab, duration in Settings (⌘,).")),
            .point(tr("MKV und andere", "MKV and others"), tr("Vorschau über FFmpeg, höchstens 1280 Bildpunkte breit.", "Preview via FFmpeg, up to 1280 pixels wide.")),
        ]),
        HelpTopic(id: 3, title: tr("Zuschnitt", "Crop"), icon: "crop", items: [
            .point(tr("Rahmen ziehen", "Drag the frame"), tr("Skaliert um die Mitte. ⌥ nur die gezogene Seite, ⇧ proportional.", "Scales around the center. ⌥ dragged side only, ⇧ proportional.")),
            .point(tr("Schwarze Ränder", "Black bars"), tr("„Im ganzen Film“ beschneidet keine Szene. „In diesem Bild“ wertet nur das aktuelle Bild aus.", "“In Entire Video” crops no scene. “In This Frame” only looks at the current frame.")),
            .point(tr("Ausgabegröße", "Output size"), tr("Auto: wie Voreinstellung. 720p, 1080p und 4K: exakt diese Größe.", "Auto: as in the preset. 720p, 1080p and 4K: exactly this size.")),
            .point(tr("Einpassen oder strecken", "Fit or stretch"), tr("Einpassen verzerrt nicht, Strecken füllt das Format.", "Fit doesn’t distort, Stretch fills the format.")),
        ]),
        HelpTopic(id: 4, title: tr("Farbe", "Color"), icon: "slider.horizontal.3", items: [
            .point(tr("Weißabgleich", "White balance"), tr("Mit der Pipette eine weiße oder graue Stelle anklicken, der Regler bestimmt die Stärke.", "Click a white or gray spot with the eyedropper, the slider sets the strength.")),
            .point(tr("Mitten", "Midtones"), tr("Helligkeit, ohne Schwarz und Weiß zu verschieben.", "Brightness without shifting black and white.")),
            .point(tr("Kontrast", "Contrast"), tr("S-Kurve, Schwarz und Weiß bleiben.", "S-curve, black and white stay put.")),
            .point(tr("Sättigung, Wärme", "Saturation, warmth"), tr("Farbintensität und Farbtemperatur.", "Color intensity and color temperature.")),
            .point("Teal & Orange", tr("Schatten blaugrün, Lichter orange.", "Teal shadows, orange highlights.")),
            .point(tr("Zurücksetzen", "Reset"), tr("Doppelklick auf den Regler.", "Double-click the slider.")),
        ]),
        HelpTopic(id: 10, title: tr("Filter", "Filters"), icon: "wand.and.stars", items: [
            .point(tr("Schärfen", "Sharpen"), tr("Betont Kanten. Mit „200 %“ und „Vorschau an/aus“ prüfen.", "Emphasizes edges. Check with “200%” and “Preview On/Off”.")),
            .point(tr("Entrauschen", "Denoise"), tr("Mindert Rauschen und Filmkorn, kostet feine Details.", "Reduces noise and film grain, costs fine detail.")),
            .point(tr("Zeilensprung", "Interlacing"), tr("„Automatisch“ richtet sich nach der Datei. „An“ verdoppelt die Bildrate.", "“Automatic” follows the file. “On” doubles the frame rate.")),
            .point(tr("Vorschau", "Preview"), tr("Filter sind nur im Standbild sichtbar, nicht beim Abspielen.", "Filters are only visible in still frames, not during playback.")),
        ]),
        HelpTopic(id: 5, title: tr("Ausschnittliste", "Clip List"), icon: "square.stack.3d.up", items: [
            .text(tr("Verbindet mehrere Ausschnitte zu einem Film, auch aus verschiedenen Filmen.", "Joins several clips into one video, even from different videos.")),
            .steps([tr("Im Bearbeiten-Fenster Anfang (I) und Ende (O) setzen, dann ⌘K.", "Set start (I) and end (O) in the edit window, then press ⌘K."), tr("Für jeden Ausschnitt wiederholen.", "Repeat for each clip."), tr("Ausschnittliste öffnen (⇧⌘K), sortieren, „Kodieren“ klicken.", "Open the clip list (⇧⌘K), sort, click “Encode”.")]),
            .point(tr("Verbinden und bearbeiten", "Join and edit"), tr("Für Zuschnitt, Farbe und Schnitt am Gesamtfilm. Braucht mehr Zeit und Speicherplatz.", "To crop, color and trim the joined video. Needs more time and disk space.")),
            .point(tr("Sichern", "Save"), tr("⌘S sichert die Ausschnittliste als Datei, solange ihr Fenster vorn ist. Doppelklick auf die Datei lädt sie.", "⌘S saves the clip list as a file while its window is in front. Double-click the file to open it.")),
            .point(tr("Unterschiedliche Filme", "Different videos"), tr("Bildgröße, Bildrate und Ton richten sich nach dem Ausschnitt mit der blauen „Vorgabe“. HDR und normales Bild lassen sich nicht mischen.", "Frame size, frame rate and audio follow the clip with the blue “Reference”. HDR and SDR can’t be mixed.")),
        ]),
        HelpTopic(id: 11, title: tr("(De)Muxen", "(De)mux"), icon: "arrow.triangle.branch", items: [
            .text(tr("Trennt Bild und Ton oder fügt beides zusammen. Das Bild wird nur kopiert, nicht neu kodiert. Es gilt immer der ganze Film, Schnitt, Farbe und Filter wirken hier nicht.", "Separates video and audio or combines them. The video is only copied, not re-encoded. This always applies to the whole video; trim, color and filters have no effect here.")),
            .point(tr("Demuxen", "Demux"), tr("Sichert das Bild als MP4 ohne Ton und den Ton als WAV.", "Saves the video as MP4 without audio and the audio as WAV.")),
            .point(tr("Muxen", "Mux"), tr("Bild und Ton frei wählbar, auch aus verschiedenen Filmen. Der Ton kann aus jeder gängigen Tondatei kommen.", "Choose any video and audio, even from different videos. The audio can come from any common audio file.")),
            .point(tr("Tonformat", "Audio format"), tr("AAC wird unverändert übernommen, alles andere als AAC mit 320 kbit/s gesichert (Stereo).", "AAC is copied unchanged, anything else is saved as AAC at 320 kbit/s (stereo).")),
            .point(tr("Länge", "Length"), tr("Der Film endet mit dem Bild. Längerer Ton wird abgeschnitten.", "The result ends with the video. Longer audio is cut off.")),
        ]),
        HelpTopic(id: 6, title: tr("Filmeinstellungen sichern", "Save Video Settings"), icon: "square.and.arrow.down", items: [
            .point(tr("Sichern", "Save"), tr("⌘S sichert Schnitt, Zuschnitt, Farbe, Filter und Größe in „Filme › Movie Butler Einstellungen“. Der Film selbst ist nicht enthalten.", "⌘S saves trim, crop, color, filters and size in “Movies › Movie Butler Settings”. The video itself is not included.")),
            .point(tr("Öffnen", "Open"), tr("Doppelklick auf die Datei lädt den Film samt Filmeinstellungen.", "Double-click the file to open the video with its settings.")),
            .point(tr("Auf andere Filme übertragen", "Apply to other videos"), tr("Film auswählen, „Ablage › Filmeinstellungen laden…“. Schnitt und Zuschnitt werden nicht übertragen.", "Select a video, then “File › Open Video Settings…”. Trim and crop are not transferred.")),
        ]),
        HelpTopic(id: 7, title: tr("Überwachte Ordner", "Watched Folders"), icon: "folder.badge.gearshape", items: [
            .text(tr("Neue Dateien im Ordner werden automatisch kodiert, solange Movie Butler läuft. Einrichten in den Einstellungen (⌘,).", "New files in the folder are encoded automatically while Movie Butler is running. Set up in Settings (⌘,).")),
            .point(tr("Ausgabe", "Output"), tr("Unterordner „Komprimiert“, änderbar.", "Subfolder “Compressed”, can be changed.")),
            .point(tr("Vorhandene Dateien", "Existing files"), tr("Werden nicht kodiert.", "Are not encoded.")),
            .point(tr("Original in den Papierkorb", "Move original to the Trash"), tr("Optional, erst nach Prüfung der neuen Datei.", "Optional, only after checking the new file.")),
        ]),
        HelpTopic(id: 9, title: tr("Screencast vorbereiten", "Prepare Screencast"), icon: "record.circle", items: [
            .point(tr("Für 24/48, 25/50 oder 30/60 Bilder/s", "For 24/48, 25/50 or 30/60 fps"), tr("Stellt die Wiederholrate um, schaltet Hinweistöne und Energiesparmodus aus.", "Changes the refresh rate, turns off alert sounds and Low Power Mode.")),
            .point(tr("Ausgangszustand wiederherstellen", "Restore Original Settings"), tr("Setzt alles auf die vorherigen Werte.", "Sets everything back to the previous values.")),
        ]),
        HelpTopic(id: 8, title: tr("Tastenkürzel", "Shortcuts"), icon: "keyboard", items: [
            .point(tr("Liste", "List"), ""),
            .keys([("⌘O", tr("Filme hinzufügen", "add videos")), ("⌘A", tr("alle auswählen", "select all")), ("Esc", tr("Auswahl aufheben", "deselect all")),
                   ("⌫", tr("aus der Liste entfernen", "remove from list")), ("⌘Z", tr("Duplizieren oder Entfernen widerrufen", "undo duplicate or remove")), ("⌘S", tr("Filmeinstellungen sichern", "save video settings")),
                   ("⇧⌘S", tr("Filmeinstellungen sichern unter", "save video settings as")), ("⇧⌘O", tr("Filmeinstellungen laden", "open video settings")), ("⇧⌘K", tr("Ausschnittliste", "clip list")), ("⌘,", tr("Einstellungen", "settings"))]),
            .point(tr("Bearbeiten-Fenster", "Edit Window"), ""),
            .keys(ShortcutList().keys),
        ]),
    ]
}

final class HelpModel: ObservableObject {
    @Published var topic = 0
}

struct HelpWindowView: View {
    @ObservedObject var m: HelpModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 2) {
                ForEach(HelpTopic.all) { t in
                    let on = m.topic == t.id
                    Button { m.topic = t.id } label: {
                        HStack(spacing: 9) {
                            Image(systemName: t.icon).frame(width: 22).foregroundStyle(on ? Color.white : Color.secondary)
                            Text(t.title).foregroundStyle(on ? Color.white : Color.primary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.accentColor : Color.clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(width: 235)
            .background(Color.primary.opacity(0.04))
            Divider()
            ScrollView {
                page(HelpTopic.all.first { $0.id == m.topic } ?? HelpTopic.all[0])
                    .padding(.horizontal, 30).padding(.vertical, 26)
                    .frame(maxWidth: 640, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(m.topic)   // neues Thema beginnt oben
        }
        .frame(minWidth: 720, minHeight: 460)
    }

    func page(_ t: HelpTopic) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(t.title).font(.title.weight(.semibold))
            ForEach(Array(t.items.enumerated()), id: \.offset) { _, i in item(i) }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder func item(_ i: HelpItem) -> some View {
        switch i {
        case .text(let s):
            Text(s).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        case .steps(let list):
            VStack(alignment: .leading, spacing: 9) {
                ForEach(Array(list.enumerated()), id: \.offset) { n, s in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(n + 1).").fontWeight(.semibold).foregroundStyle(.secondary).monospacedDigit().frame(width: 18, alignment: .trailing)
                        Text(s).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .point(let a, let b):
            VStack(alignment: .leading, spacing: 4) {
                Text(a).fontWeight(.semibold)
                if !b.isEmpty { Text(b).lineSpacing(3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        case .keys(let list):
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 7) {
                ForEach(Array(list.enumerated()), id: \.offset) { _, k in
                    GridRow { Text(k.0).fontWeight(.medium); Text(k.1).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
            }
        }
    }
}

// MARK: - Über Movie Butler

struct AboutView: View {
    static let gitHub = URL(string: "https://github.com/Ralle2D/movie-butler")!
    static let licences = Bundle.main.resourceURL?.appendingPathComponent("Lizenzen")
    /// Fassung aus FFmpeg/ffmpeg-bauen.sh
    static let ffmpegVersion = "8.1.2"
    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 112, height: 112)
            Text("Movie Butler").font(.system(size: 22, weight: .bold)).padding(.top, 10)
            Text("Version \(appVersion)").font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 2)
            Text(tr("Schneidet, verbindet, verbessert und komprimiert deine Videos.\nStets zu Diensten.", "Trims, joins, enhances and compresses your videos.\nAt your service."))
                .font(.system(size: 13)).multilineTextAlignment(.center).fixedSize().padding(.top, 14)
            Text(tr("von Ralle", "by Ralle")).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 12)
            HStack(spacing: 10) {
                Button("GitHub") { NSWorkspace.shared.open(Self.gitHub) }
                Button(tr("Lizenzen", "Licenses")) { if let u = Self.licences { NSWorkspace.shared.open(u) } }
            }.padding(.top, 14)
            Divider().padding(.top, 18)
            Text(tr("Enthält FFmpeg \(Self.ffmpegVersion), x264 und dav1d.\nFreie Software unter der GPL 2.0.", "Includes FFmpeg \(Self.ffmpegVersion), x264 and dav1d.\nFree software under the GPL 2.0."))
                .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize().padding(.top, 14)
        }
        .padding(.horizontal, 32).padding(.top, 12).padding(.bottom, 18)
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

enum AboutController {
    private static var window: NSWindow?
    static func make() -> NSWindow {
        let v = NSHostingView(rootView: AboutView())
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: v.fittingSize), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = tr("Über Movie Butler", "About Movie Butler")
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.contentView = v
        return w
    }
    static func show() {
        if window == nil { window = make(); window?.center() }
        window?.makeKeyAndOrderFront(nil)
    }
}


final class HelpController: NSObject, NSWindowDelegate {
    static var current: HelpController?
    let window: NSWindow
    let model = HelpModel()

    static func show() {
        let c = current ?? HelpController()
        current = c
        c.window.makeKeyAndOrderFront(nil)
    }

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = tr("Movie Butler Hilfe", "Movie Butler Help")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: HelpWindowView(m: model))
        window.setFrameAutosaveName("Hilfe")
        if !window.setFrameUsingName("Hilfe") { window.center() }
    }

    func windowWillClose(_ notification: Notification) { HelpController.current = nil }
}

/// Knopf „Im Finder zeigen“ in der Mitteilung über fertige Filme
final class FinishedNote: NSObject, UNUserNotificationCenterDelegate {
    static let category = "fertig", show = "finder"
    static let shared = FinishedNote()

    /// muss beim Start laufen, damit der Knopf auch nach dem Beenden der App noch wirkt
    func register() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let b = UNNotificationAction(identifier: FinishedNote.show, title: tr("Im Finder zeigen", "Show in Finder"), options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: FinishedNote.category, actions: [b], intentIdentifiers: [])])
    }

    /// noch vorhandene Dateien markieren; ist keine mehr da, wenigstens den Ordner
    static func targets(_ paths: [String]) -> [URL] {
        let urls = paths.map { URL(fileURLWithPath: $0) }, fm = FileManager.default
        let there = urls.filter { fm.fileExists(atPath: $0.path) }
        if !there.isEmpty { return there }
        return urls.first.map { $0.deletingLastPathComponent() }.flatMap { fm.fileExists(atPath: $0.path) ? [$0] : nil } ?? []
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let paths = response.notification.request.content.userInfo["files"] as? [String] ?? []
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            if action == FinishedNote.show {
                let t = FinishedNote.targets(paths)
                if t.isEmpty { NSSound.beep() } else { NSWorkspace.shared.activateFileViewerSelecting(t) }
            }
            done()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Filme aufs Dock-Symbol gezogen oder per „Öffnen mit“: in die Liste
    func application(_ application: NSApplication, open urls: [URL]) {
        let films = urls.filter { videoExtensions.contains($0.pathExtension.lowercased()) }
        let saved = urls.filter { FilmSettings.isFile($0) }
        guard !films.isEmpty || !saved.isEmpty else { NSSound.beep(); return }
        if !films.isEmpty { sharedQueue.add(films) }
        for u in saved { sharedQueue.loadSettings(u, own: true) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillFinishLaunching(_ notification: Notification) { Tips.quicker(); FinishedNote.shared.register() }

    /// Falls die App beim letzten Mal mitten im Lauf beendet wurde oder abgestürzt ist: Energiesparmodus zurück
    func applicationDidFinishLaunching(_ notification: Notification) {
        Updates.shared.searchAtStart()
        sharedQueue.lowPowerResume()
        // ⌘A wählt alle Filme, Esc hebt die Auswahl auf (nicht beim Tippen in einem Feld, nicht im Bearbeiten-Fenster)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard let w = e.window, !(w.firstResponder is NSTextView),
                  !EditorController.open.values.contains(where: { $0.window === w }),
                  w !== HelpController.current?.window, w !== CollectorController.current?.window,
                  !MuxController.open.values.contains(where: { $0.window === w }),
                  !sharedQueue.jobs.isEmpty else { return e }
            if e.modifierFlags.contains(.command) && e.charactersIgnoringModifiers?.lowercased() == "a" {
                sharedQueue.selectAll(); return nil
            }
            if e.keyCode == 53 && !sharedQueue.selection.isEmpty { sharedQueue.selection = []; return nil }
            // ⌫ bzw. ⌘⌫: ausgewählte Filme aus der Liste nehmen (die Dateien bleiben unberührt)
            if (e.keyCode == 51 || e.keyCode == 117) && !sharedQueue.selection.isEmpty { sharedQueue.removeSelected(); return nil }
            return e
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let q = sharedQueue
        if q.running {
            let a = NSAlert()
            a.messageText = tr("Kodierung abbrechen und beenden?", "Cancel encoding and quit?")
            a.addButton(withTitle: tr("Weiterlaufen lassen", "Keep Encoding"))
            a.addButton(withTitle: tr("Beenden", "Quit"))
            if a.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        let open = q.unsavedJobs()
        if !open.isEmpty {
            switch q.unsavedAlert(open).runModal() {
            case .alertFirstButtonReturn:
                do {
                    let files = try q.saveAll(open)
                    if q.savedAlert(files).runModal() == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting(files) }
                } catch {
                    q.settingsAlert(tr("Sichern fehlgeschlagen", "Saving failed"), error.localizedDescription)
                    return .terminateCancel
                }
            case .alertSecondButtonReturn: break
            default: return .terminateCancel
            }
        }
        if q.running { q.stop() }
        MuxController.open.values.forEach { $0.m.abort() }
        Screencast.shared.askOnQuit()
        q.forgetUnfinishedWatchJobs()
        return .terminateNow
    }
}

let sharedQueue = Queue()

struct MovieButlerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var q = sharedQueue

    var body: some Scene {
        Window("Movie Butler", id: "main") {
            ContentView().environmentObject(q)
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(tr("Filme hinzufügen…", "Add Videos…")) { q.openPanel() }.keyboardShortcut("o")
                Divider()
                Button(q.collectorFront ? tr("Ausschnittliste laden…", "Open Clip List…") : tr("Filmeinstellungen laden…", "Open Video Settings…")) { q.openSettingsPanel() }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button(q.collectorFront ? tr("Ausschnittliste sichern", "Save Clip List") : tr("Filmeinstellungen sichern", "Save Video Settings")) { q.saveSettings(askName: false) }.keyboardShortcut("s")
                Button(q.collectorFront ? tr("Ausschnittliste sichern unter…", "Save Clip List As…") : tr("Filmeinstellungen sichern unter…", "Save Video Settings As…")) { q.saveSettings(askName: true) }.keyboardShortcut("s", modifiers: [.command, .shift])
                Menu(tr("Zuletzt gesichert", "Recently Saved")) {
                    if q.recentSettings.isEmpty { Text(tr("Noch keine", "None Yet")) }
                    ForEach(q.recentSettings, id: \.self) { u in
                        Button(u.deletingPathExtension().lastPathComponent) { q.loadSettings(u) }
                    }
                    if !q.recentSettings.isEmpty {
                        Divider()
                        Button(tr("Ordner im Finder zeigen", "Show Folder in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([Queue.settingsDir]) }
                    }
                }
            }
            CommandGroup(after: .pasteboard) {
                Button(tr("Film duplizieren", "Duplicate Video")) { if let j = q.jobs.first(where: { q.selection.contains($0.id) }) { q.duplicate(j) } }
                    .keyboardShortcut("d")
                    .disabled(q.selection.count != 1)
            }
            CommandGroup(before: .windowList) {
                Button(tr("Ausschnittliste", "Clip List")) { CollectorController.show() }.keyboardShortcut("k", modifiers: [.command, .shift])
                Divider()
            }
            CommandMenu(tr("Screencast vorbereiten", "Prepare Screencast")) { ScreencastMenu() }
            // Eigener Eintrag statt „Hilfe ist nicht verfügbar“ (die Menüleiste selbst nie anfassen, sonst reagieren die Fenster nicht mehr)
            CommandGroup(replacing: .help) {
                Button(tr("Movie Butler Hilfe", "Movie Butler Help")) { HelpController.show() }.keyboardShortcut("?")
            }
            CommandGroup(replacing: .appInfo) {
                Button(tr("Über Movie Butler", "About Movie Butler")) {
                    AboutController.show()
                }
            }
        }
        Settings {
            SettingsView().environmentObject(q)
        }
    }
}

// Testmodus ohne Fenster: "Movie Butler" --konvertieren <Datei> <Ausgabeordner> [GB]
let cli = CommandLine.arguments
// Testmodus: "Movie Butler" --raender <Film> [von bis]: schwarze Ränder suchen
if let i = cli.firstIndex(of: "--raender"), cli.count > i + 1 {
    let u = URL(fileURLWithPath: cli[i + 1])
    guard let inf = try? probe(u) else { print("Analyse fehlgeschlagen"); exit(1) }
    let a = cli.count > i + 3 ? Double(cli[i + 2]) ?? 0 : 0, b = cli.count > i + 3 ? Double(cli[i + 3]) ?? inf.duration : inf.duration
    // mit „hier“: einzelne Stellen in Sekunden, durch Komma getrennt
    if cli.contains("hier") {
        for t in cli[i + 2].split(separator: ",").compactMap({ Double($0) }) {
            let f = findBarsAt(u, inf, frame: Int(t * inf.fps), fps: inf.fps)
            print(Int(t), f.dark ? "zu dunkel" : f.box.map { "\($0.w)x\($0.h)+\($0.x)+\($0.y)" } ?? "keine")
        }
        exit(0)
    }
    print(findBars(u, inf, ranges: [(a, b)]).map { "\($0.w)x\($0.h) links \($0.x) oben \($0.y)" } ?? "keine Ränder")
    exit(0)
}
// Testmodus: "Movie Butler" --ueberbild <Bild.png> [hell]: zeichnet das Fenster „Über Movie Butler“
if let i = cli.firstIndex(of: "--ueberbild"), cli.count > i + 1 {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: cli.contains("hell") ? .aqua : .darkAqua)
    let win = AboutController.make(), v = win.contentView!
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
    v.cacheDisplay(in: v.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: cli[i + 1]))
    print(v.bounds.size, "Lizenzen:", FileManager.default.fileExists(atPath: AboutView.licences?.path ?? ""), "GitHub:", AboutView.gitHub)
    exit(0)
}
// Testmodus: "Movie Butler" --fensterbild <Film> <Ausgabeordner>: zeichnet Einstellungen, Hilfe, Ausschnittliste und Tastenkürzel
if let i = cli.firstIndex(of: "--fensterbild"), cli.count > i + 2 {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let out = URL(fileURLWithPath: cli[i + 2]), film = URL(fileURLWithPath: cli[i + 1])
    func draw(_ name: String, _ view: some View, _ w: Double, _ h: Double) {
        let v = NSHostingView(rootView: view.environmentObject(sharedQueue).background(Color(nsColor: .windowBackgroundColor)))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = v
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name + ".png"))
    }
    draw("einstellungen-1", SettingsView(), 620, 630)
    draw("einstellungen-2", PresetEditor(), 620, 630)
    var w = WatchFolder(path: "/Users/Shared", presetId: Preset.filmID); w.enabled = false
    let old = sharedQueue.watchFolders
    sharedQueue.watchFolders = [w]
    draw("einstellungen-3", WatchFolderEditor(), 620, 560)
    sharedQueue.watchFolders = old
    draw("kuerzel", ShortcutList(), 420, 380)
    let help = HelpModel()
    for k in HelpTopic.all.map(\.id) { help.topic = k; draw("hilfe-\(k)", HelpWindowView(m: help), 860, 620) }
    if let inf = try? probe(film) {
        let job = Job(source: film); job.info = inf; job.forCollecting = true
        let m = EditModel(job: job), c = Collector.shared, before = c.parts
        c.parts = []
        m.inF = 5; m.outF = 60; _ = c.add(from: m); m.inF = 70; m.outF = 120; _ = c.add(from: m)
        draw("ausschnitte", CollectorView(), 860, 420)
        c.parts = before
        let d = Muxer(.demux), x = Muxer(.mux); d.load(film, audio: false); x.load(film, audio: false)
        draw("demux", MuxView(m: d), 560, 230); draw("mux-leer", MuxView(m: x), 560, 230)
        x.load(cli.count > i + 3 ? URL(fileURLWithPath: cli[i + 3]) : film, audio: true); draw("mux", MuxView(m: x), 560, 230)
    }
    exit(0)
}
// Testmodus: "Movie Butler" --demux <Film> <Bild.mp4> <Ton.wav>
if let i = cli.firstIndex(of: "--demux"), cli.count > i + 3 {
    do {
        let s = try MuxSource(URL(fileURLWithPath: cli[i + 1]))
        let (st, tail) = Muxer.run(Muxer.demuxArgs(s, video: s.videoFits ? URL(fileURLWithPath: cli[i + 2]) : nil, audio: URL(fileURLWithPath: cli[i + 3])), duration: s.duration)
        print(st == 0 ? "OK" : "FEHLER", s.videoText, "|", s.audioText, "|", s.wavCodec, tail); exit(st)
    } catch { print("FEHLER", error.localizedDescription); exit(1) }
}
// Testmodus: "Movie Butler" --mux <Film> <Tondatei oder Film> <Ausgabe.mp4>
if let i = cli.firstIndex(of: "--mux"), cli.count > i + 3 {
    do {
        let m = Muxer(.mux); m.video = try MuxSource(URL(fileURLWithPath: cli[i + 1])); m.audio = try MuxSource(URL(fileURLWithPath: cli[i + 2]))
        guard m.ready else { print("FEHLER nicht bereit:", m.videoNote ?? "kein Ton"); exit(1) }
        let (st, tail) = Muxer.run(Muxer.muxArgs(m.video!, m.audio!, name: "Test", to: URL(fileURLWithPath: cli[i + 3])), duration: m.video!.videoLength)
        print(st == 0 ? "OK" : "FEHLER", m.audio!.audioText, "|", m.lengthNote?.0 ?? "", tail); exit(st)
    } catch { print("FEHLER", error.localizedDescription); exit(1) }
}
// Testmodus: "Movie Butler" --updatetest <Ordner>: Suche und Download mit der echten GitHub-Seite, ohne Dialoge
if let i = cli.firstIndex(of: "--updatetest"), cli.count > i + 1 {
    let u = Updates.shared, dir = URL(fileURLWithPath: cli[i + 1]), real = u.api
    func wait() { let e = Date().addingTimeInterval(60); repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) } while u.busy && Date() < e }
    print("Vergleich:", Updates.newer("1.10.0", than: "1.9.2"), Updates.newer("1.74.0", than: "1.75.0"), Updates.newer("1.75.0", than: "1.75.0"), Updates.newer("2.0", than: "1.75.0"))
    u.search(ask: false); wait(); print("jetzige Version:", u.text)
    u.installed = "1.0.0"; u.search(ask: false); wait(); print("alte Version:", u.text)
    if case .found(let r) = u.state {
        u.load(r, into: dir); wait(); print("Download:", u.text)
        u.load(r, into: dir); wait(); print("noch einmal:", u.text)
        var x = r; x.sha256 = String(repeating: "0", count: 64); u.load(x, into: dir); wait(); print("falsche Prüfsumme:", u.text)
        x = r; x.url = r.url.deletingLastPathComponent().appendingPathComponent("gibtsnicht.zip"); u.load(x, into: dir); wait(); print("fehlende Datei:", u.text)
    }
    u.api = URL(string: "https://api.github.com/repos/Ralle2D/gibtsnicht/releases/latest")!; u.search(ask: false); wait(); print("falsche Adresse:", u.text)
    u.api = URL(string: "https://gibtsnicht.invalid/")!; u.search(ask: false); wait(); print("ohne Verbindung:", u.text)
    u.search(quiet: true, ask: false); wait(); print("ohne Verbindung beim Start: „\(u.text)“")
    u.api = real; exit(0)
}
// Testmodus: "Movie Butler" --stromtest <Film> <Ausgabeordner>: Vorschau über FFmpeg messen (Takt, Blenden, Schnitt, Ton)
if let i = cli.firstIndex(of: "--stromtest"), cli.count > i + 2 {
    let job = Job(source: URL(fileURLWithPath: cli[i + 1])), dir = URL(fileURLWithPath: cli[i + 2])
    do { job.info = try probe(job.source) } catch { print("Fehler:", error.localizedDescription); exit(1) }
    let m = EditModel(job: job)
    func sec(_ s: Double) -> Int { Int((s * m.fps).rounded()) }
    func spin(_ s: Double, _ until: () -> Bool = { false }) { let e = Date().addingTimeInterval(s); while Date() < e && !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) } }
    if let item = m.player?.currentItem {
        // Gegenprobe für den normalen Player: Bild mitten in der Einblendung
        m.fadeSeconds = 1; m.inF = sec(2); m.fadeIn = true
        let g = AVAssetImageGenerator(asset: item.asset); g.videoComposition = item.videoComposition
        g.requestedTimeToleranceBefore = .zero; g.requestedTimeToleranceAfter = .zero
        if let c = try? g.copyCGImage(at: m.time(sec(2.5)), actualTime: nil) { try? NSBitmapImageRep(cgImage: c).representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("bild-\(sec(0.5)).png")) }
        print("macOS spielt diesen Film selbst ab"); exit(0)
    }
    print("\(m.frames) Bilder, \(m.fps) B/s, HDR \(m.info.hdr), Zeilensprung \(m.info.interlaced)")
    m.stream.volume = 0
    m.fadeSeconds = 1; m.inF = sec(2); m.outF = sec(16); m.fadeIn = true; m.fadeOut = true
    m.cuts = [sec(6)...(sec(8) - 1), sec(9)...(sec(12) - 1)]
    spin(0.4)
    let lock = NSLock(); var seen: [(Int, Double)] = [], pcm: [Int: [Float]] = [:]
    let marks: Set<Int> = [0, sec(0.5), sec(3), sec(4) + 2, sec(5) + 2, sec(8.5), sec(9) - 1]
    m.stream.tapVideo = { f, b, ahead in
        var img: CGImage?
        if marks.contains(f) { img = PreviewCompositor.context.createCGImage(CIImage(cvPixelBuffer: b), from: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(b), height: CVPixelBufferGetHeight(b)), format: .RGBA8, colorSpace: videoSpace) }
        lock.lock(); seen.append((f, ahead)); lock.unlock()
        if let img { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("bild-\(f).png")) }
    }
    m.stream.tapAudio = { at, x in lock.lock(); pcm[at] = x; lock.unlock() }
    m.cur = m.inF; spin(0.3)
    var t = Date(); m.togglePlay(); spin(30) { m.playing || !m.starting }
    let wait = Date().timeIntervalSince(t); t = Date()
    var jumps: [String] = [], old = m.cur
    spin(30) { if m.cur > old + 3 || m.cur < old { jumps.append("\(old)→\(m.cur)") }; old = m.cur; return !m.playing }
    lock.lock(); let s = seen, a = pcm.sorted { $0.key < $1.key }; lock.unlock()
    print(String(format: "Start nach %.2f s, lief %.2f s (soll 9.04), Halt bei Bild %d (soll %d), Sprünge %@", wait, Date().timeIntervalSince(t), m.cur, m.outF, jumps.joined(separator: " ")))
    print("Bilder gezeigt \(s.count), der Reihe nach: \(zip(s, s.dropFirst()).allSatisfy { $1.0 == $0.0 + 1 }), ausgelassen \(m.stream.dropped), Uhr angehalten \(m.stream.waits), knappster Vorlauf \(String(format: "%.2f", s.dropFirst(10).map(\.1).min() ?? 0)) s")
    var d = Data(); a.forEach { $0.value.withUnsafeBufferPointer { d.append(Data(buffer: $0)) } }
    print("Ton lückenlos: \(zip(a, a.dropFirst()).allSatisfy { abs($0.key + $0.value.count / 2 - $1.key) <= 2 }), \(String(format: "%.3f", Double(d.count) / 8 / 48000)) s")
    try? d.write(to: dir.appendingPathComponent("ton.pcm"))
    // Standbild zum Vergleich mit dem Bild beim Abspielen
    m.still = nil; m.cur = m.inF + sec(3); spin(10) { m.still != nil }
    try? m.still?.tiffRepresentation?.write(to: dir.appendingPathComponent("standbild-\(sec(3)).tiff"))
    // Anhalten, Abbrechen, Weiterspielen
    m.stream.tapVideo = nil; m.stream.tapAudio = nil
    m.cur = m.inF; m.togglePlay(); let s1 = m.starting; m.togglePlay(); print("Abbrechen:", s1, "->", m.starting, m.playing)
    m.togglePlay(); spin(10) { m.playing }; spin(1); m.togglePlay(); let c = m.cur; spin(1); print("Pause bei Bild \(c), steht: \(m.cur == c), Bild zurück an Standbild: \(!m.showCut)")
    m.togglePlay(); spin(10) { m.playing }; spin(0.5); print("weiter ab \(c): \(m.cur > c)"); m.stopStream(); spin(0.3)
    exit(0)
}
// Testmodus: "Movie Butler" --startbild <Bild.png> [hell]: zeichnet das leere Hauptfenster
if let i = cli.firstIndex(of: "--startbild"), cli.count > i + 1 {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: cli.contains("hell") ? .aqua : .darkAqua)
    let v = NSHostingView(rootView: ContentView().environmentObject(sharedQueue).background(Color(nsColor: .windowBackgroundColor)))
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
    win.contentView = v
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
    v.cacheDisplay(in: v.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: cli[i + 1]))
    exit(0)
}
// Testmodus: "Movie Butler" --hauptbild <Film> <Ausgabeordner> <Breite> <Höhe>: zeichnet das Hauptfenster in Bilddateien
if let i = cli.firstIndex(of: "--hauptbild"), cli.count > i + 4, let w = Double(cli[i + 3]), let h = Double(cli[i + 4]) {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: cli.contains("hell") ? .aqua : .darkAqua)
    let u = URL(fileURLWithPath: cli[i + 1])
    guard var inf = try? probe(u) else { print("Analyse fehlgeschlagen"); exit(1) }
    let real = inf
    inf.duration = 6960; inf.fileSize = 12_470_000_000
    let states: [JobState] = [.running, .waiting, .done, .failed("Beispielfehler: Datei nicht lesbar"), .waiting]
    sharedQueue.jobs = states.enumerated().map { k, st in
        let j = Job(source: u); j.info = real; j.loadThumb(); j.info = inf; j.name = ["Film A (2018)", "Ein Film mit einem ziemlich langen Titel und Untertitel (2022)", "Film C (2001)", "Film D (1999)", "Film E (2010)"][k]
        j.applyRecommendation(); j.state = st; j.progress = 0.38; j.eta = "noch ca. 46 Min"; j.phase = j.info?.encodingLabel ?? ""; j.elapsed = 5400
        if st == .done { j.output = u }
        if k == 1 { j.info?.fadeIn = true; j.info?.fadeOut = true; j.info?.cuts = [(600, 700), (1200, 1300)]; j.info?.trimIn = 60; j.info?.manualCrop = (1920, 798, 0, 140); j.loadedNote = "Einstellungen „Film A (2018)“ gesichert" }
        return j
    }
    for k in 0..<4 {
        sharedQueue.selection = k == 3 ? Set(sharedQueue.jobs.map(\.id).suffix(4)) : [sharedQueue.jobs[k].id]
        let v = NSHostingView(rootView: ContentView().environmentObject(sharedQueue).background(Color(nsColor: .windowBackgroundColor)))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = v
        v.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: cli[i + 2]).appendingPathComponent("haupt-\(k)-\(Int(w)).png"))
    }
    exit(0)
}
// Testmodus: "Movie Butler" --editorbild <Film> <Ausgabeordner> [Breite Höhe]: zeichnet das Bearbeiten-Fenster in Bilddateien
if let i = cli.firstIndex(of: "--editorbild"), cli.count > i + 2 {
    _ = NSApplication.shared
    NSApp.appearance = NSAppearance(named: cli.contains("hell") ? .aqua : .darkAqua)
    let u = URL(fileURLWithPath: cli[i + 1])
    guard let inf = try? probe(u) else { print("Analyse fehlgeschlagen"); exit(1) }
    let job = Job(source: u); job.info = inf
    let m = EditModel(job: job)
    let tr = Double(ProcessInfo.processInfo.environment["MB_RATIO"] ?? "") ?? 2.39
    if tr > 0 { m.setRatio(tr) }
    if ProcessInfo.processInfo.environment["MB_QUADRAT"] != nil {
        m.resetCrop(); m.autoCrop()
        while m.searchingBars { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        m.setShape(1); print("Quadrat nach Randsuche:", m.cropText)
    }
    m.shapeFromCrop(); m.exact = true; m.suggestKeep(); m.fadeIn = true; m.fadeOut = true; m.bright = 0.08; m.contr = 0.15
    m.cuts = [(m.frames / 5)...(m.frames / 4), (m.frames / 2)...(m.frames * 3 / 5)]
    m.inF = m.frames / 50; m.outF = m.frames * 49 / 50; m.cur = m.frames / 3
    let w = cli.count > i + 4 ? Double(cli[i + 3]) ?? 1320 : 1320, h = cli.count > i + 4 ? Double(cli[i + 4]) ?? 860 : 860
    for t in 0...2 {
        m.tab = t
        let v = NSHostingView(rootView: EditorView(m: m, close: {}).background(Color(nsColor: .windowBackgroundColor)))
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = v
        v.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: cli[i + 2]).appendingPathComponent("editor-\(t)-\(Int(w)).png"))
        print("Reiter \(t): \(v.bounds.size), Mindestgröße \(v.fittingSize)")
    }
    exit(0)
}
// Testmodus: "Movie Butler" --verbinden <Ausgabe.mov> <Datei> <ab Sek> <Länge Sek> [<Datei> <ab> <Länge> …]
if let i = cli.firstIndex(of: "--verbinden"), cli.count > i + 4 {
    let out = URL(fileURLWithPath: cli[i + 1])
    var parts: [CollectPart] = []
    var k = i + 2
    while k + 2 < cli.count {
        let u = URL(fileURLWithPath: cli[k])
        guard let inf = try? probe(u), let a = Double(cli[k + 1]), let l = Double(cli[k + 2]) else { print("Analyse fehlgeschlagen: \(u.path)"); exit(1) }
        parts.append(CollectPart(url: u, start: a, length: l, info: inf)); k += 3
    }
    Collector.shared.parts = []
    let c = Collector.shared; c.parts = parts
    print(c.check().text)
    let (st, tail) = Collector.runJoin(parts, out: out) { _ in }
    if st != 0 { print("FEHLER:", tail.suffix(600)) }
    c.parts = []
    exit(st)
}
if let i = cli.firstIndex(of: "--konvertieren"), cli.count > i + 2 {
    setvbuf(stdout, nil, _IOLBF, 0)
    let src = URL(fileURLWithPath: cli[i + 1]), out = URL(fileURLWithPath: cli[i + 2])
    // Voreinstellung für den Test: Umgebungsvariable MB_PRESET (Teil des Namens, z. B. "YouTube"), sonst Spielfilm
    let pName = ProcessInfo.processInfo.environment["MB_PRESET"] ?? ""
    let pr = Preset.builtIn.first { !pName.isEmpty && $0.name.localizedCaseInsensitiveContains(pName) } ?? Preset.builtIn[0]
    let job = Job(source: src, preset: pr)
    // Bildgröße für den Test: Umgebungsvariable MB_MAXH (0 = Original, 1080, 2160, …)
    let maxH = Int(ProcessInfo.processInfo.environment["MB_MAXH"] ?? "") ?? pr.maxHeight
    do { var i = try probe(src); scanPicture(src, &i); i.maxH = maxH; i.dedupe = pr.dedupe; job.info = i; job.maxHeight = maxH } catch { print("Analyse: \(error.localizedDescription)"); exit(1) }
    // Ausschnitt für den Test: MB_TRIM="von,bis" in Sekunden, MB_CROP="B:H:X:Y"
    let env = ProcessInfo.processInfo.environment
    if let t = env["MB_TRIM"]?.split(separator: ",").compactMap({ Double($0) }), t.count == 2 { job.info?.trimIn = t[0]; job.info?.trimOut = t[1] }
    if let c = env["MB_CROP"]?.split(separator: ":").compactMap({ Int($0) }), c.count == 4 { job.info?.manualCrop = (c[0], c[1], c[2], c[3]) }
    if env["MB_EXACT"] == "1" || env["MB_EXACT"] == "2" { job.info?.exactSize = true }
    if env["MB_EXACT"] == "2" { job.info?.exactKeepAspect = true }
    if let c = env["MB_COLOR"]?.split(separator: ",").compactMap({ Double($0) }), c.count >= 3 {
        job.info?.mids = c[0]; job.info?.curve = c[1]; job.info?.saturation = c[2]
        if c.count > 3 { job.info?.warmth = c[3] }
        if c.count > 4 { job.info?.look = c[4] }
    }
    if let c = env["MB_FILTER"]?.split(separator: ",").compactMap({ Double($0) }), c.count == 3 { job.info?.deint = Int(c[0]); job.info?.denoise = Int(c[1]); job.info?.sharpen = c[2] }
    if let c = env["MB_WHITE"]?.split(separator: ",").compactMap({ Double($0) }), c.count == 4 { job.info?.white = Array(c[0...2]); job.info?.whiteMix = c[3] }
    if env["MB_PASSES"] == "1" { job.passes = 1 }
    // alte Fassung ersetzen (Test): MB_REPLACE="Pfad"
    if let o = env["MB_REPLACE"] { job.oldOutput = OldOutput(URL(fileURLWithPath: o)) }
    // entfernte Bereiche für den Test: MB_CUTS="von-bis,von-bis" in Sekunden
    if let c = env["MB_CUTS"] { job.info?.cuts = c.split(separator: ",").compactMap { p in
        let v = p.split(separator: "-").compactMap { Double($0) }; return v.count == 2 ? (v[0], v[1]) : nil } }
    // Blenden für den Test: MB_FADE="1,1" (Anfang, Ende)
    if let f = env["MB_FADESEC"].flatMap(Double.init) { job.info?.fadeSeconds = f }
    if let f = env["MB_FADE"]?.split(separator: ","), f.count == 2 { job.info?.fadeIn = f[0] == "1"; job.info?.fadeOut = f[1] == "1" }
    job.applyRecommendation()
    if ProcessInfo.processInfo.environment["MB_TRASH"] == "1" { job.trashSource = true }
    if cli.count > i + 3, let g = Double(cli[i + 3]) { job.targetGB = g }
    let inf = job.info!
    print("Name: \(job.name) | \(inf.width)x\(inf.height) \(inf.videoCodec) hdr=\(inf.hdr) interlaced=\(inf.interlaced) fps=\(inf.fps) halbieren=\(inf.halveFps) crop=\(String(describing: inf.useCrop)) | Ton: \(inf.audioNote) | Voreinstellung \(pr.name) | Ausgabe \(inf.outSize.0)x\(inf.outSize.1) | Ziel \(job.targetGB) GB | umverpacken=\(job.remuxOnly) | \(Int(job.videoKbps)) kbit/s")
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let enc = Encoder(job: job, outputDir: out)
    enc.run { r in
        switch r {
        case .success(let u): print("OK: \(u.path)")
        case .failure(let e): print("FEHLER: \(e.localizedDescription)")
        }
        exit(0)
    }
    RunLoop.main.run()
}

MovieButlerApp.main()
