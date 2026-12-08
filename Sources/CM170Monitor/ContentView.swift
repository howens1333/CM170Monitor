import AppKit
import SwiftUI

struct MenuContentView: View {
    @EnvironmentObject private var store: SPLDataStore
    @EnvironmentObject private var hardware: CM170HIDMonitor

    var body: some View {
        Text("CM170 Monitor")
            .font(.headline)

        Text("BOOTH SPL REFERENCE")
            .font(.caption)
            .foregroundStyle(.secondary)
            .disabled(true)

        Divider()

        Label {
            Text(hardware.status)
                .lineLimit(3)
                .textSelection(.enabled)
        } icon: {
            Image(systemName: hardware.isConnected ? "cable.connector" : "cable.connector.slash")
                .foregroundStyle(hardware.isConnected ? .green : .secondary)
        }
        .help("Holtek USB bridge detection and meter-protocol handshake status.")

        Text(hardware.lastResponse)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(2)

        Text(hardware.hidDiagnostics)
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(6)

        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(hardware.copyableDiagnostics, forType: .string)
        } label: {
            Label("Copy Diagnostics", systemImage: "doc.on.doc")
        }
        .help("Copy the current status, error, last response, and recent raw USB reports.")

        if hardware.isConnected {
            if hardware.isMonitoring {
                Button {
                    hardware.stopLiveMonitoring()
                } label: {
                    Label("Stop Live Monitoring", systemImage: "pause.circle")
                }
            } else if hardware.communicationPaused {
                Label("USB communication paused", systemImage: "pause.circle")
                    .foregroundStyle(.secondary)
                    .help(hardware.communicationPauseReason)
            } else if hardware.isIdentified {
                Button {
                    hardware.startLiveMonitoring()
                } label: {
                    Label("Start Live Monitoring", systemImage: "waveform.path")
                }
            } else {
                Button {
                    hardware.identifyMeter()
                } label: {
                    Label("Identify Meter", systemImage: "checkmark.seal")
                }
                Button {
                    hardware.identifyMeter(withRecovery: true)
                } label: {
                    Label("Recover & Identify (sends q first)", systemImage: "arrow.triangle.2.circlepath")
                }
                .help("Use only if plain Identify gets no reply. Sends q to leave logger-download mode, drains stale data, then sends K.")
            }
        }

        Text(store.status)
            .disabled(true)

        if let transportError = hardware.lastTransportError {
            Text("USB: \(transportError)")
                .font(.caption2)
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }

        if let reading = store.latestReading {
            Text("\(String(format: "%.1f", reading.decibels)) dB\(reading.weighting) · \(reading.date.formatted(date: .omitted, time: .shortened))")
                .disabled(true)
        } else {
            Text("No meter readings received")
                .foregroundStyle(.secondary)
                .disabled(true)
        }

        Text("\(store.todayCount) readings saved today")
            .foregroundStyle(.secondary)
            .disabled(true)

        Divider()

        TextField("Operator for this session", text: $store.operatorName)
            .frame(minWidth: 190)

        Divider()

        if store.isRecording {
            Button {
                store.stopRecording()
            } label: {
                Label("Stop Recording", systemImage: "stop.fill")
            }
        } else {
            Button {
                store.startRecording()
            } label: {
                Label("Start Recording", systemImage: "record.circle")
            }
        }

        Menu("Export") {
            Button("Today's Excel Report…", systemImage: "tablecells") {
                store.exportTodayWorkbook()
            }
            .disabled(store.todayCount == 0)

            Button("Raw CSV…", systemImage: "doc.text") {
                store.exportTodayCSV()
            }
            .disabled(store.todayCount == 0)

            Divider()

            Button("Combine Selected Days into Annual Report…", systemImage: "calendar") {
                store.exportCombinedReport()
            }
        }

        Button("Open Data Folder", systemImage: "folder") {
            store.openDataFolder()
        }

        Button("Generate 2-Hour Sample Data…", systemImage: "chart.xyaxis.line") {
            store.generateSampleSession()
        }
        .disabled(store.isRecording)

        Divider()

        Toggle("Sunday schedule (7:00 AM–12:15 PM)", isOn: $store.scheduleEnabled)

        Toggle("Demo mode (simulated readings)", isOn: Binding(
            get: { store.demoMode },
            set: { store.setDemoMode($0) }
        ))

        Menu("Automatic startup") {
            Button("Install LaunchAgent at Login…") {
                store.installLaunchAgent()
            }
            Button("Remove LaunchAgent") {
                store.uninstallLaunchAgent()
            }
        }

        if let error = store.lastError {
            Divider()
            Text("Error: \(error)")
                .foregroundStyle(.red)
                .disabled(true)
        }

        Divider()

        Button("Quit CM170 Monitor", systemImage: "power") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
