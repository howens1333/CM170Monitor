import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct SPLReading: Identifiable {
    let id = UUID()
    let date: Date
    let decibels: Double
}

struct SPLSession: Identifiable {
    let id = UUID()
    let startedAt: Date
    let endedAt: Date
    let peak: Double
    let average: Double
    let minimum: Double
    let count: Int
}

@MainActor
final class SPLDataStore: ObservableObject {
    @Published var current: Double = 82.4
    @Published var peak: Double = 0
    @Published var average: Double = 0
    @Published var minimum: Double = 0
    @Published var readings: [SPLReading] = []
    @Published var sessions: [SPLSession] = []
    @Published var isRecording = false
    @Published var weighting = "A"
    @Published var response = "Slow"
    @Published var interval = 1.0

    private var timer: Timer?
    private var sessionStart: Date?
    private var values: [Double] = []

    func start() {
        guard !isRecording else { return }
        isRecording = true
        sessionStart = Date()
        values = []
        peak = 0
        minimum = 0
        average = 0
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.generateDemoReading() }
        }
        generateDemoReading()
    }

    func stop() {
        guard isRecording else { return }
        timer?.invalidate()
        timer = nil
        isRecording = false
        if let start = sessionStart, !values.isEmpty {
            sessions.insert(
                SPLSession(
                    startedAt: start,
                    endedAt: Date(),
                    peak: values.max() ?? 0,
                    average: values.reduce(0, +) / Double(values.count),
                    minimum: values.min() ?? 0,
                    count: values.count
                ),
                at: 0
            )
        }
        sessionStart = nil
    }

    private func generateDemoReading() {
        // Simulated values only. Replace with CM170 readings after USB protocol discovery.
        let drift = sin(Date().timeIntervalSince1970 / 13) * 3.0
        let transient = Double.random(in: -5.5...5.5)
        current = min(110, max(45, 82 + drift + transient))
        readings.append(SPLReading(date: Date(), decibels: current))
        if readings.count > 240 { readings.removeFirst(readings.count - 240) }
        guard isRecording else { return }
        values.append(current)
        peak = values.max() ?? current
        minimum = values.min() ?? current
        average = values.reduce(0, +) / Double(values.count)
    }

    func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "CM170-session-\(Date.now.formatted(.iso8601.year().month().day())).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rows = ["timestamp,decibels,weighting,response"] + readings.map {
            "\($0.date.ISO8601Format()),\(String(format: "%.2f", $0.decibels)),\(weighting),\(response)"
        }
        do {
            try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            print("CSV export failed: \(error)")
        }
    }

    deinit { timer?.invalidate() }
}
