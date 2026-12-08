import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct SPLReading: Codable, Identifiable {
    let id: UUID
    let date: Date
    let decibels: Double
    let weighting: String
    let response: String
    let source: String
    let operatorName: String?

    init(date: Date = Date(), decibels: Double, weighting: String = "A", response: String = "Slow", source: String = "CM170", operatorName: String? = nil) {
        self.id = UUID()
        self.date = date
        self.decibels = decibels
        self.weighting = weighting
        self.response = response
        self.source = source
        self.operatorName = operatorName
    }
}

@MainActor
final class SPLDataStore: ObservableObject {
    @Published var isRecording = false
    @Published var demoMode = false
    @Published var scheduleEnabled = UserDefaults.standard.object(forKey: "scheduleEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(scheduleEnabled, forKey: "scheduleEnabled") }
    }
    @Published var weighting = "A"
    @Published var response = "Slow"
    @Published var operatorName = UserDefaults.standard.string(forKey: "operatorName") ?? "" {
        didSet { UserDefaults.standard.set(operatorName, forKey: "operatorName") }
    }
    @Published var status = "Waiting for CM170"
    @Published var latestReading: SPLReading?
    @Published var todayCount = 0
    @Published var lastError: String?

    private var sampleTimer: Timer?
    private var scheduleTimer: Timer?
    private var sessionStartedAt: Date?
    private var activeOperatorName: String?
    private var lastScheduleCheck = Date()
    private let calendar = Calendar.current
    private let fileManager = FileManager.default

    private var rootFolder: URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CM170 Monitor", isDirectory: true)
    }

    private var readingsFolder: URL {
        rootFolder.appendingPathComponent("Readings", isDirectory: true)
    }

    private var todayFile: URL {
        readingsFolder.appendingPathComponent("\(Self.dayKey(Date())).jsonl")
    }

    init() {
        do {
            try fileManager.createDirectory(at: readingsFolder, withIntermediateDirectories: true)
            refreshTodayCount()
        } catch {
            lastError = error.localizedDescription
            status = "Storage unavailable"
        }
        scheduleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSchedule() }
        }
    }

    var dataFolderURL: URL { rootFolder }

    /// Receives a decoded physical-meter sample. Live values update the menu
    /// even while idle; they are persisted only during an active non-demo session.
    func receiveMeterReading(_ decibels: Double, weighting: String, response: String, source: String) {
        guard decibels.isFinite, (0...200).contains(decibels), !demoMode else { return }
        let reading = SPLReading(
            decibels: decibels,
            weighting: weighting,
            response: response,
            source: source,
            operatorName: activeOperatorName
        )
        latestReading = reading
        if isRecording {
            append(reading)
            status = "Recording live CM-170 readings"
        } else {
            status = "Live CM-170 reading · not recording"
        }
    }

    func startRecording(isScheduled: Bool = false) {
        guard !isRecording else { return }
        isRecording = true
        sessionStartedAt = Date()
        let selectedOperator = operatorName.trimmingCharacters(in: .whitespacesAndNewlines)
        activeOperatorName = selectedOperator.isEmpty ? nil : selectedOperator
        status = demoMode ? "Recording demo data" : (isScheduled ? "Scheduled session · waiting for CM170" : "Session active · waiting for CM170")
        sampleTimer?.invalidate()
        sampleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.generateDemoReadingIfEnabled() }
        }
        if demoMode { generateDemoReadingIfEnabled() }
    }

    func stopRecording() {
        guard isRecording else { return }
        sampleTimer?.invalidate()
        sampleTimer = nil
        isRecording = false
        sessionStartedAt = nil
        activeOperatorName = nil
        status = latestReading == nil ? "Stopped · no readings received" : "Stopped · data saved"
    }

    func generateSampleSession() {
        guard !isRecording else {
            showMessage("Stop recording first", detail: "End the current session before generating a separate sample dataset.")
            return
        }
        do {
            try fileManager.createDirectory(at: readingsFolder, withIntermediateDirectories: true)
            let start = calendar.date(bySettingHour: 7, minute: 0, second: 0, of: Date()) ?? Date()
            let sampleCount = 241 // two hours, sampled every 30 seconds
            for index in 0..<sampleCount {
                let elapsed = Double(index) * 30
                let time = start.addingTimeInterval(elapsed)
                let broadMovement = sin(Double(index) / 19) * 5.0
                let songMovement = sin(Double(index) / 5.7) * 2.4
                let occasionalPeak = (index % 47 == 0 || index % 47 == 1) ? 5.5 : 0
                let quietGap = (index % 83 >= 65 && index % 83 <= 70) ? -11.0 : 0
                let value = min(99, max(58, 78 + broadMovement + songMovement + occasionalPeak + quietGap + Double.random(in: -1.8...1.8)))
                append(SPLReading(date: time, decibels: value, weighting: "A", response: "Slow", source: "DEMO SAMPLE", operatorName: operatorName.isEmpty ? nil : operatorName))
            }
            demoMode = false
            status = "Sample session generated · simulated data only"
            showMessage("Sample data added", detail: "Added 241 clearly labeled simulated readings covering 7:00–9:00 AM at 30-second intervals. Export today's Excel report or CSV to test the files.")
        } catch {
            lastError = error.localizedDescription
            showMessage("Could not generate sample data", detail: error.localizedDescription)
        }
    }

    func setDemoMode(_ enabled: Bool) {
        demoMode = enabled
        if isRecording {
            status = enabled ? "Recording demo data" : "Session active · waiting for CM170"
            if enabled { generateDemoReadingIfEnabled() }
        }
    }

    // Hardware integration will call this after the CM170 protocol is identified.
    func receiveMeterReading(_ decibels: Double, weighting: String = "A", response: String = "Slow") {
        guard isRecording, decibels.isFinite, (0...160).contains(decibels) else { return }
        append(SPLReading(decibels: decibels, weighting: weighting, response: response, operatorName: activeOperatorName))
    }

    func exportTodayWorkbook() {
        let readings = loadReadings(for: Date())
        guard !readings.isEmpty else {
            showMessage("No readings to export", detail: "There are no saved readings for today yet.")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
        panel.nameFieldStringValue = "Booth-SPL-Reference-\(Self.dayKey(Date())).xlsx"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try XLSXReport.write(readings: readings, to: url)
            showMessage("Report exported", detail: "Saved \(readings.count) readings to \(url.lastPathComponent).")
        } catch {
            lastError = error.localizedDescription
            showMessage("Export failed", detail: error.localizedDescription)
        }
    }

    func exportCombinedReport() {
        let openPanel = NSOpenPanel()
        openPanel.title = "Select Daily Reading Files"
        openPanel.message = "Choose the daily .jsonl files to combine into one report."
        openPanel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .data]
        openPanel.allowsMultipleSelection = true
        openPanel.canChooseDirectories = false
        openPanel.canChooseFiles = true
        guard openPanel.runModal() == .OK, !openPanel.urls.isEmpty else { return }

        let selectedURLs = openPanel.urls
        let readings = selectedURLs.flatMap { url -> [SPLReading] in
            guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return contents.split(separator: "\n").compactMap { line in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return try? JSONDecoder().decode(SPLReading.self, from: data)
            }
        }.sorted { $0.date < $1.date }

        guard !readings.isEmpty else {
            showMessage("No readings found", detail: "The selected files did not contain any readable CM170 records.")
            return
        }

        let firstDay = Self.dayKey(readings.first!.date)
        let lastDay = Self.dayKey(readings.last!.date)
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
        savePanel.nameFieldStringValue = "CM170-Combined-Report-\(firstDay)-to-\(lastDay).xlsx"
        guard savePanel.runModal() == .OK, let destination = savePanel.url else { return }

        do {
            try XLSXReport.write(readings: readings, to: destination)
            showMessage("Combined report exported", detail: "Combined \(selectedURLs.count) files and \(readings.count) readings into \(destination.lastPathComponent).")
        } catch {
            lastError = error.localizedDescription
            showMessage("Combined report failed", detail: error.localizedDescription)
        }
    }

    func exportTodayCSV() {
        let readings = loadReadings(for: Date())
        guard !readings.isEmpty else {
            showMessage("No readings to export", detail: "There are no saved readings for today yet.")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Booth-SPL-Raw-\(Self.dayKey(Date())).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let formatter = ISO8601DateFormatter()
        var rows = ["Date,Timestamp,Level_dB,Weighting,Response,Source,Operator"]
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH:mm:ss"
        rows += readings.map {
            "\(dateFormatter.string(from: $0.date)),\(timeFormatter.string(from: $0.date)),\(String(format: "%.2f", $0.decibels)),\($0.weighting),\($0.response),\($0.source),\"\(($0.operatorName ?? "").replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        _ = formatter
        do {
            try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            showMessage("CSV exported", detail: "Saved \(readings.count) readings to \(url.lastPathComponent).")
        } catch {
            lastError = error.localizedDescription
            showMessage("Export failed", detail: error.localizedDescription)
        }
    }

    func openDataFolder() {
        do {
            try fileManager.createDirectory(at: rootFolder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(rootFolder)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func installLaunchAgent() {
        let alert = NSAlert()
        alert.messageText = "Enable automatic startup?"
        alert.informativeText = "This installs one LaunchAgent in ~/Library/LaunchAgents so CM170 Monitor opens when you log in. It does not start Sunday recording unless the app is running."
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            let agentFolder = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            try fileManager.createDirectory(at: agentFolder, withIntermediateDirectories: true)
            let plistURL = agentFolder.appendingPathComponent("com.howens1333.cm170monitor.plist")
            let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/CM170Monitor").path
            let plist: [String: Any] = [
                "Label": "com.howens1333.cm170monitor",
                "ProgramArguments": [executable],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            try runLaunchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
            showMessage("Automatic startup enabled", detail: "The LaunchAgent is installed. You can remove it from this menu at any time.")
        } catch {
            lastError = error.localizedDescription
            showMessage("Could not install startup item", detail: error.localizedDescription)
        }
    }

    func uninstallLaunchAgent() {
        let agentFolder = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let plistURL = agentFolder.appendingPathComponent("com.howens1333.cm170monitor.plist")
        do {
            if fileManager.fileExists(atPath: plistURL.path) {
                try? runLaunchctl(["bootout", "gui/\(getuid())", plistURL.path])
                try fileManager.removeItem(at: plistURL)
            }
            showMessage("Automatic startup removed", detail: "The CM170 Monitor LaunchAgent has been removed. Saved recordings were not touched.")
        } catch {
            lastError = error.localizedDescription
            showMessage("Could not remove startup item", detail: error.localizedDescription)
        }
    }

    private func runLaunchctl(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: data, encoding: .utf8) ?? "launchctl returned an error"
            if !message.localizedCaseInsensitiveContains("already bootstrapped") &&
               !message.localizedCaseInsensitiveContains("could not find specified service") {
                throw NSError(domain: "CM170LaunchAgent", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
    }

    private func checkSchedule() {
        let now = Date()
        defer { lastScheduleCheck = now }
        guard scheduleEnabled else { return }
        let components = calendar.dateComponents([.weekday], from: now)
        guard components.weekday == 1 else { return }

        let start = Self.todayAt(hour: 7, minute: 0, calendar: calendar)
        let end = Self.todayAt(hour: 12, minute: 15, calendar: calendar)
        if now >= end && isRecording {
            stopRecording()
            status = "Sunday session completed"
            return
        }

        // Only trigger at the scheduled boundary. This prevents a late app launch or wake
        // from silently starting a recording hours after the service began.
        let crossedStart = lastScheduleCheck < start && now >= start
        if crossedStart && now.timeIntervalSince(lastScheduleCheck) <= 60 && !isRecording {
            startRecording(isScheduled: true)
        }
    }

    private func generateDemoReadingIfEnabled() {
        guard isRecording, demoMode else { return }
        let drift = sin(Date().timeIntervalSince1970 / 17) * 2.5
        let value = min(105, max(55, 78 + drift + Double.random(in: -3.5...3.5)))
        append(SPLReading(decibels: value, weighting: weighting, response: response, source: "DEMO", operatorName: activeOperatorName))
        status = "Recording demo data · not a real measurement"
    }

    private func append(_ reading: SPLReading) {
        do {
            try fileManager.createDirectory(at: readingsFolder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(reading)
            let line = data + Data([0x0A])
            if fileManager.fileExists(atPath: todayFile.path) {
                let handle = try FileHandle(forWritingTo: todayFile)
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
                try handle.close()
            } else {
                try line.write(to: todayFile, options: .atomic)
            }
            latestReading = reading
            todayCount += 1
        } catch {
            lastError = error.localizedDescription
            status = "Storage error"
        }
    }

    private func loadReadings(for date: Date) -> [SPLReading] {
        let url = readingsFolder.appendingPathComponent("\(Self.dayKey(date)).jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = String(line).data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(SPLReading.self, from: data)
        }
    }

    private func refreshTodayCount() {
        let existing = loadReadings(for: Date())
        todayCount = existing.count
        latestReading = existing.last
    }

    private func showMessage(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func todayAt(hour: Int, minute: Int, calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: Date())
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
    }

    deinit {
        sampleTimer?.invalidate()
        scheduleTimer?.invalidate()
    }
}

enum XLSXReport {
    static func write(readings: [SPLReading], to destination: URL) throws {
        let values = readings.map(\.decibels).sorted()
        guard let high = values.last, let low = values.first else { throw CocoaError(.fileReadNoSuchFile) }
        let average = values.reduce(0, +) / Double(values.count)
        let duration = (readings.last!.date.timeIntervalSince(readings.first!.date))
        let metrics: [(String, String)] = [
            ("Average", String(format: "%.2f dB", average)),
            ("Highest", String(format: "%.2f dB", high)),
            ("Lowest", String(format: "%.2f dB", low)),
            ("Range", String(format: "%.2f dB", high - low)),
            ("L10", String(format: "%.2f dB", percentile(values, 0.90))),
            ("L50", String(format: "%.2f dB", percentile(values, 0.50))),
            ("L90", String(format: "%.2f dB", percentile(values, 0.10))),
            ("Duration", formatDuration(duration)),
            ("Total samples", "\(readings.count)"),
            ("Operator", Set(readings.compactMap(\.operatorName)).sorted().joined(separator: ", ").isEmpty ? "Not recorded" : Set(readings.compactMap(\.operatorName)).sorted().joined(separator: ", ")),
            ("Measurement location", "Booth SPL Reference"),
            ("Data source", Set(readings.map(\.source)).sorted().joined(separator: ", "))
        ]

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "MM/dd/yy"
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "h:mm:ss a"

        var rows: [String] = []
        rows.append("<row r=\"1\">\(inlineCell("A1", "Date", style: 1))\(inlineCell("B1", "Timestamp", style: 1))\(inlineCell("C1", "Level (dB)", style: 1))\(inlineCell("D1", "Operator", style: 1))\(inlineCell("E1", "Weighting", style: 1))\(inlineCell("F1", "Key Metrics", style: 1))\(inlineCell("G1", "Value", style: 1))</row>")
        for (index, reading) in readings.enumerated() {
            let row = index + 2
            var xml = "<row r=\"\(row)\">"
            xml += inlineCell("A\(row)", dateFormatter.string(from: reading.date))
            xml += inlineCell("B\(row)", timeFormatter.string(from: reading.date))
            xml += numberCell("C\(row)", reading.decibels, style: 2)
            xml += inlineCell("D\(row)", reading.operatorName ?? "Not recorded")
            xml += inlineCell("E\(row)", reading.weighting)
            if index < metrics.count {
                xml += inlineCell("F\(row)", metrics[index].0)
                xml += inlineCell("G\(row)", metrics[index].1)
            }
            xml += "</row>"
            rows.append(xml)
        }

        let sheet = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>
          <cols><col min="1" max="1" width="13" customWidth="1"/><col min="2" max="2" width="17" customWidth="1"/><col min="3" max="3" width="12" customWidth="1"/><col min="4" max="4" width="22" customWidth="1"/><col min="5" max="5" width="12" customWidth="1"/><col min="6" max="6" width="22" customWidth="1"/><col min="7" max="7" width="22" customWidth="1"/></cols>
          <sheetData>\(rows.joined())</sheetData>
          <autoFilter ref="A1:E\(readings.count + 1)"/>
        </worksheet>
        """

        let styles = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <fonts count="2"><font><sz val="11"/><name val="Aptos"/></font><font><b/><color rgb="FFFFFFFF"/><sz val="11"/><name val="Aptos"/></font></fonts>
          <fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF245A9B"/><bgColor indexed="64"/></patternFill></fill></fills>
          <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
          <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
          <cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFill="1" applyFont="1"/><xf numFmtId="2" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs>
        </styleSheet>
        """

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CM170-XLSX-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("xl/worksheets", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("xl/_rels", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("_rels", isDirectory: true), withIntermediateDirectories: true)
        try writeXML(sheet, to: folder.appendingPathComponent("xl/worksheets/sheet1.xml"))
        try writeXML(styles, to: folder.appendingPathComponent("xl/styles.xml"))
        try writeXML("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/></Types>", to: folder.appendingPathComponent("[Content_Types].xml"))
        try writeXML("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>", to: folder.appendingPathComponent("_rels/.rels"))
        try writeXML("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets><sheet name=\"SPL Readings\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>", to: folder.appendingPathComponent("xl/workbook.xml"))
        try writeXML("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet1.xml\"/><Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/></Relationships>", to: folder.appendingPathComponent("xl/_rels/workbook.xml.rels"))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", folder.path, destination.path]
        try process.run()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: folder)
        if process.terminationStatus != 0 {
            throw NSError(domain: "CM170XLSX", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Could not package the Excel workbook."])
        }
    }

    private static func inlineCell(_ reference: String, _ value: String, style: Int? = nil) -> String {
        let styleAttribute = style.map { " s=\"\($0)\"" } ?? ""
        return "<c r=\"\(reference)\" t=\"inlineStr\"\(styleAttribute)><is><t xml:space=\"preserve\">\(escape(value))</t></is></c>"
    }

    private static func numberCell(_ reference: String, _ value: Double, style: Int? = nil) -> String {
        let styleAttribute = style.map { " s=\"\($0)\"" } ?? ""
        return "<c r=\"\(reference)\"\(styleAttribute)><v>\(value)</v></c>"
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func writeXML(_ content: String, to url: URL) throws {
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * fraction).rounded())))
        return sorted[index]
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%dh %02dm %02ds", total / 3600, (total % 3600) / 60, total % 60)
    }
}
