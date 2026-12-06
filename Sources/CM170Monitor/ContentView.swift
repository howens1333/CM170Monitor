import SwiftUI

struct MenuContentView: View {
    @EnvironmentObject private var store: SPLDataStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "waveform.path")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("CM170 Monitor").font(.headline)
                    Text("BOOTH SPL REFERENCE").font(.caption2).tracking(0.8).foregroundStyle(.secondary)
                }
                Spacer()
                Circle()
                    .fill(store.isRecording ? .red : .secondary)
                    .frame(width: 8, height: 8)
            }

            Divider()

            VStack(alignment: .leading, spacing: 5) {
                Text(store.status).font(.subheadline.weight(.medium))
                if let reading = store.latestReading {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(String(format: "%.1f", reading.decibels))
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("dB\(reading.weighting)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(reading.date.formatted(date: .omitted, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("No meter readings received").font(.caption).foregroundStyle(.secondary)
                }
                Text("\(store.todayCount) readings saved today")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            HStack {
                if store.isRecording {
                    Button {
                        store.stopRecording()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        store.startRecording()
                    } label: {
                        Label("Start Recording", systemImage: "record.circle")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            Button {
                store.exportTodayWorkbook()
            } label: {
                Label("Export Today's Excel Report…", systemImage: "tablecells")
            }
            .disabled(store.todayCount == 0)

            Button {
                store.exportTodayCSV()
            } label: {
                Label("Export Raw CSV…", systemImage: "doc.text")
            }
            .disabled(store.todayCount == 0)

            Button {
                store.openDataFolder()
            } label: {
                Label("Open Data Folder", systemImage: "folder")
            }

            Button {
                store.generateSampleSession()
            } label: {
                Label("Generate 2-Hour Sample Data…", systemImage: "chart.xyaxis.line")
            }
            .disabled(store.isRecording)

            Divider()

            Toggle("Sunday schedule (7:00 AM–12:15 PM)", isOn: $store.scheduleEnabled)
                .font(.caption)

            Toggle("Demo mode (simulated readings)", isOn: Binding(
                get: { store.demoMode },
                set: { store.setDemoMode($0) }
            ))
            .font(.caption)

            Menu("Automatic startup…") {
                Button("Install LaunchAgent at Login…") {
                    store.installLaunchAgent()
                }
                Button("Remove LaunchAgent") {
                    store.uninstallLaunchAgent()
                }
            }

            if let error = store.lastError {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(3)
            }

            Divider()

            HStack {
                Text("Local storage · no cloud connection")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 330)
    }
}
