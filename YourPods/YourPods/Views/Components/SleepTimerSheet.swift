import SwiftUI

/// Compact sheet for setting a sleep timer with presets and custom duration.
struct SleepTimerSheet: View {
    @Environment(SleepTimerManager.self) private var sleepTimer
    @Environment(SettingsManager.self) private var settings
    @Environment(\.dismiss) private var dismiss
    
    /// Whether the DriftOff preset (stop when the episode ends) is offered. A moment or topic that owns the player has no episode
    /// end to wait for, so its presenters turn it off while one plays.
    var offersEndOfEpisode: Bool = true

    @State private var customMinutes: Int = 45
    @State private var showCustom = false
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    // Tip 4 (the automatic sleep timer), right above the link it is about. Empty while it is not showing.
                    AutomaticSleepTimerTipRow()
                    NavigationLink {
                        Form {
                            AutomaticSleepTimerSettingsSection(settings: settings)
                        }
                        .formStyle(.grouped)
                        .navigationTitle(Text(AutomaticSleepTimerSettingsSection.title))
                    } label: {
                        Label {
                            Text(AutomaticSleepTimerSettingsSection.title)
                        } icon: {
                            Image(systemName: "moon.zzz")
                        }
                    }
                    .accessibilityIdentifier("sleepTimer.automaticSettings")
                    if sleepTimer.isActive || sleepTimer.stopAfterCurrentEpisode {
                        activeTimerView
                    } else {
                        presetView
                    }
                }
                .padding()
            }
            .navigationTitle("Sleep Timer")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
        }
    }
    
    // MARK: - Active Timer
    
    private var activeTimerView: some View {
        VStack(spacing: 20) {
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 48))
                .foregroundStyle(.indigo)
            
            if sleepTimer.stopAfterCurrentEpisode {
                // DriftOff Mode
                Text("DriftOff Mode")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.primary)
                
                Text("Playback will stop when\nthe current episode finishes")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                // Countdown timer mode
                Text(sleepTimer.formattedRemaining)
                    .font(.system(size: 48, weight: .bold, design: .monospaced))
                    .foregroundStyle(.primary)
                
                Text(String(localized: "player.sleep.remaining",
                            defaultValue: "remaining",
                            comment: "Caption under the large countdown clock on the sleep-timer sheet, reading as '12:30 / remaining'. The number is rendered separately above, so this stands alone — German 'verbleibend', Spanish 'restantes'."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                
                HStack(spacing: 16) {
                    Button {
                        sleepTimer.extend(minutes: 5)
                    } label: {
                        Label("+5 min", systemImage: "plus.circle")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .yourPodsGlass(role: .control, cornerRadius: 20)
                            .clipShape(Capsule())
                    }
                    
                    Button {
                        sleepTimer.extend(minutes: 15)
                    } label: {
                        Label("+15 min", systemImage: "plus.circle")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .yourPodsGlass(role: .control, cornerRadius: 20)
                            .clipShape(Capsule())
                    }
                }
            }
            
            Button(role: .destructive) {
                sleepTimer.cancelByUser()
            } label: {
                Text("Cancel Timer")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.red.opacity(0.15))
                    .foregroundColor(.red)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
    }
    
    // MARK: - Presets
    
    private var presetView: some View {
        VStack(spacing: 16) {
            Image(systemName: "moon.zzz")
                .font(.system(size: 40))
                .foregroundStyle(.indigo)
            
            Text("Stop playing after")
                .font(.headline)
            
            // Preset buttons
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                // "DriftOff Mode" option
                if offersEndOfEpisode {
                    Button {
                        sleepTimer.startEndOfEpisode()
                        TipsCenter.shared.record(.sleepTimerStartedFromSheet)
                        dismiss()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "stop.circle")
                                .font(.title3)
                            Text("DriftOff\nMode")
                                .font(.subheadline.bold())
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.indigo.opacity(0.25))
                        .foregroundColor(.indigo)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                
                ForEach(SleepTimerManager.presets, id: \.self) { minutes in
                    Button {
                        sleepTimer.start(minutes: minutes)
                        TipsCenter.shared.record(.sleepTimerStartedFromSheet)
                        dismiss()
                    } label: {
                        Text("\(minutes) min")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(Color.indigo.opacity(0.15))
                            .foregroundColor(.indigo)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            
            Divider()
            
            // Custom duration
            VStack(spacing: 12) {
                Text("Custom Duration")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                
                HStack {
                    Button {
                        customMinutes = max(1, customMinutes - 5)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.title2)
                    }
                    .accessibilityLabel("Decrease duration by 5 minutes")
                    .macTooltip("Decrease duration by 5 minutes")
                    
                    Text("\(customMinutes) min")
                        .font(.title2.bold().monospacedDigit())
                        .frame(minWidth: 80)
                    
                    Button {
                        customMinutes = min(480, customMinutes + 5)
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                    }
                    .accessibilityLabel("Increase duration by 5 minutes")
                    .macTooltip("Increase duration by 5 minutes")
                }
                .foregroundStyle(.indigo)
                
                Button {
                    sleepTimer.start(minutes: customMinutes)
                    TipsCenter.shared.record(.sleepTimerStartedFromSheet)
                    dismiss()
                } label: {
                    Text("Start Custom Timer")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.indigo)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }
}

struct AutomaticSleepTimerSettingsSection: View {
    static let title = LocalizedStringResource("sleepTimer.auto.title", defaultValue: "Automatic Sleep Timer",
                                               comment: "Sleep timer settings link, switch, and screen title.")
    private static var clockCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    @Bindable var settings: SettingsManager

    var body: some View {
        Section {
            Toggle(isOn: $settings.sleepTimerAutoEnabled) { Text(Self.title) }
                .accessibilityIdentifier("sleepTimer.auto.enabled")

            if settings.sleepTimerAutoEnabled {
                DatePicker(selection: clockTime($settings.sleepTimerAutoStartMinute), displayedComponents: .hourAndMinute) {
                    Text(LocalizedStringResource("sleepTimer.auto.from", defaultValue: "From",
                                                 comment: "Start time of the automatic sleep timer window."))
                }
                .environment(\.timeZone, Self.clockCalendar.timeZone)
                .accessibilityIdentifier("sleepTimer.auto.start")

                DatePicker(selection: clockTime($settings.sleepTimerAutoEndMinute), displayedComponents: .hourAndMinute) {
                    Text(LocalizedStringResource("sleepTimer.auto.until", defaultValue: "Until",
                                                 comment: "End time of the automatic sleep timer window."))
                }
                .environment(\.timeZone, Self.clockCalendar.timeZone)
                .accessibilityIdentifier("sleepTimer.auto.end")

                Picker(selection: $settings.sleepTimerAutoMode) {
                    Text(LocalizedStringResource("sleepTimer.auto.duration", defaultValue: "Duration",
                                                 comment: "Sleep timer mode that counts down a set number of minutes."))
                        .tag(SettingsManager.AutoSleepMode.minutes)
                    Text(LocalizedStringResource("sleepTimer.auto.endOfEpisode", defaultValue: "End of episode",
                                                 comment: "Sleep timer mode that stops when the playing item ends."))
                        .tag(SettingsManager.AutoSleepMode.endOfEpisode)
                } label: {
                    Text(LocalizedStringResource("sleepTimer.auto.stopAfter", defaultValue: "Stop after",
                                                 comment: "Label for choosing when the automatic sleep timer stops playback."))
                }
                .accessibilityIdentifier("sleepTimer.auto.mode")

                if settings.sleepTimerAutoMode == .minutes {
                    Stepper(value: $settings.sleepTimerAutoMinutes, in: SettingsManager.sleepTimerAutoDurationRange) {
                        Text("\(settings.sleepTimerAutoMinutes) min")
                    }
                    .accessibilityIdentifier("sleepTimer.auto.minutes")
                }
            }
        } footer: {
            if settings.sleepTimerAutoEnabled && settings.sleepTimerAutoStartMinute == settings.sleepTimerAutoEndMinute {
                Text(LocalizedStringResource("sleepTimer.auto.emptyWindow",
                                             defaultValue: "Choose different start and end times to start a timer automatically.",
                                             comment: "Shown when an automatic sleep timer window has identical start and end times."))
            } else {
                Text(LocalizedStringResource("sleepTimer.auto.footer",
                                             defaultValue: "A sleep timer starts when you listen during these hours.",
                                             comment: "Explains the automatic sleep timer schedule."))
            }
        }
    }

    /// The picker edits hours and minutes only. A fixed UTC day can represent
    /// every wall-clock time, including times skipped by daylight saving.
    private func clockTime(_ minute: Binding<Int>) -> Binding<Date> {
        Binding {
            Date(timeIntervalSince1970: TimeInterval(minute.wrappedValue * 60))
        } set: { date in
            let time = Self.clockCalendar.dateComponents([.hour, .minute], from: date)
            if let hour = time.hour, let minuteOfHour = time.minute {
                minute.wrappedValue = hour * 60 + minuteOfHour
            }
        }
    }
}

/// A short status notice when the timer starts from the schedule.
struct AutomaticSleepTimerNotice: ViewModifier {
    @Environment(SleepTimerManager.self) private var sleepTimer
    @State private var notice: LocalizedStringResource?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let notice {
                    Label {
                        Text(notice)
                    } icon: {
                        Image(systemName: "moon.zzz")
                    }
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                }
            }
            .task(id: sleepTimer.isAutomaticallyArmed) {
                guard sleepTimer.isAutomaticallyArmed else {
                    notice = nil
                    return
                }
                let message = armedMessage
                notice = message
                AccessibilityNotification.Announcement(String(localized: message)).post()
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { notice = nil }
            }
    }

    private var armedMessage: LocalizedStringResource {
        if sleepTimer.stopAfterCurrentEpisode {
            return LocalizedStringResource("sleepTimer.auto.armedEnd",
                                           defaultValue: "Sleep timer on: End of episode",
                                           comment: "Notice when the schedule starts a timer that stops at the end of the current item.")
        }
        let duration = DurationFormatting.spoken(sleepTimer.selectedMinutes * 60)
        return LocalizedStringResource("sleepTimer.auto.armedDuration", defaultValue: "Sleep timer on: \(duration)",
                                       comment: "Notice when the schedule starts a countdown. The argument is a formatted duration such as '30 minutes'.")
    }
}
