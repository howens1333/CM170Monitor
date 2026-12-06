import SwiftUI
import Charts

struct ContentView: View {
    @EnvironmentObject private var store: SPLDataStore
    @State private var selectedTab = "Dashboard"

    private let tabs = ["Dashboard", "Sessions", "Settings"]

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                header
                Divider()
                Group {
                    switch selectedTab {
                    case "Sessions": sessionsView
                    case "Settings": settingsView
                    default: dashboard
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .preferredColorScheme(nil)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.blue)
                    .frame(width: 38, height: 38)
                    .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 2) {
                    Text("CM170 Monitor").font(.headline)
                    Text("SOUND LEVEL").font(.caption2).tracking(1.2).foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 22)

            ForEach(tabs, id: \.self) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    Label(tab, systemImage: icon(for: tab))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 10)
                        .background(selectedTab == tab ? Color.accentColor.opacity(0.13) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selectedTab == tab ? Color.accentColor : Color.primary)
            }
            Spacer()
            HStack(spacing: 7) {
                Circle().fill(.orange).frame(width: 7, height: 7)
                Text("Demo data").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.bottom, 6)
        }
        .padding(16)
        .frame(width: 205)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var header: some View {
        HStack {
            Text(selectedTab).font(.title2.weight(.semibold))
            Spacer()
            Label("CM170 not connected", systemImage: "cable.connector")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary, in: Capsule())
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 17)
    }

    private var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    metricCard(title: "CURRENT LEVEL", value: store.current, suffix: "dB(\(store.weighting))", prominent: true)
                    metricCard(title: "SESSION PEAK", value: store.peak, suffix: "dB(\(store.weighting))")
                    metricCard(title: "SESSION AVERAGE", value: store.average, suffix: "dB(\(store.weighting))")
                }
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Live level").font(.headline)
                        Text("Recent readings · updates every second").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(store.isRecording ? "● RECORDING" : "● PREVIEW")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(store.isRecording ? .red : .secondary)
                }
                .padding(.top, 4)

                Chart(store.readings) { reading in
                    LineMark(
                        x: .value("Time", reading.date),
                        y: .value("Level", reading.decibels)
                    )
                    .interpolationMethod(.catmullRom)
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                }
                .chartYScale(domain: 45...110)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [50, 60, 70, 80, 90, 100, 110])
                }
                .frame(height: 235)
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))

                HStack(spacing: 14) {
                    detailCard("MINIMUM", value: store.minimum)
                    detailCard("READINGS", text: store.isRecording ? "Live" : "Preview")
                    detailCard("WEIGHTING", text: "A-weighted")
                    detailCard("RESPONSE", text: store.response)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Measurement session").font(.headline)
                        Text(store.isRecording ? "Recording simulated readings" : "Start a session to collect readings")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Export CSV", systemImage: "square.and.arrow.up") {
                        store.exportCSV()
                    }
                    .disabled(store.readings.isEmpty)
                    if store.isRecording {
                        Button("Stop", systemImage: "stop.fill", role: .destructive) { store.stop() }
                            .keyboardShortcut(.space, modifiers: [])
                    } else {
                        Button("Start session", systemImage: "record.circle.fill") { store.start() }
                            .keyboardShortcut(.space, modifiers: [])
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))

                Text("DEMO MODE — these values are generated by the app and are not measurements from the CM170.")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 2)
            }
            .padding(24)
        }
    }

    private func metricCard(title: String, value: Double, suffix: String, prominent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.caption2.weight(.semibold)).tracking(0.8).foregroundStyle(.secondary)
            Text(String(format: "%.1f", value))
                .font(.system(size: prominent ? 42 : 31, weight: .medium, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(suffix).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }

    private func detailCard(_ title: String, value: Double) -> some View {
        detailCard(title, text: value == 0 ? "—" : String(format: "%.1f dB", value))
    }

    private func detailCard(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(text).font(.system(size: 15, weight: .medium, design: .rounded))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private var sessionsView: some View {
        VStack(alignment: .leading, spacing: 16) {
            if store.sessions.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "waveform.path").font(.system(size: 30)).foregroundStyle(.secondary)
                    Text("No saved sessions").font(.headline)
                    Text("Completed recording sessions will appear here.").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Spacer()
            } else {
                List(store.sessions) { session in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(session.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                        HStack {
                            Text("Peak \(session.peak, specifier: "%.1f") dB")
                            Text("Average \(session.average, specifier: "%.1f") dB")
                            Text("\(session.count) readings")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                }
            }
        }
        .padding(24)
    }

    private var settingsView: some View {
        Form {
            Section("Measurement preferences") {
                Picker("Weighting", selection: $store.weighting) {
                    Text("A-weighted").tag("A")
                    Text("C-weighted").tag("C")
                }
                Picker("Response", selection: $store.response) {
                    Text("Slow").tag("Slow")
                    Text("Fast").tag("Fast")
                }
                Picker("Demo update interval", selection: $store.interval) {
                    Text("1 second").tag(1.0)
                    Text("2 seconds").tag(2.0)
                    Text("5 seconds").tag(5.0)
                }
            }
            Section("Device") {
                LabeledContent("Meter", value: "Galaxy Audio CM170")
                LabeledContent("Connection", value: "Not connected")
                Text("USB support will be added after the meter is detected over a data-capable USB cable and its communication protocol is identified.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("About demo mode") {
                Text("All displayed readings are simulated. They must not be used as real sound-level measurements.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding(24)
    }

    private func icon(for tab: String) -> String {
        switch tab {
        case "Sessions": return "clock"
        case "Settings": return "gearshape"
        default: return "waveform"
        }
    }
}
