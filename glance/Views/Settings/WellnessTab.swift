import SwiftUI

struct WellnessTab: View {
    @EnvironmentObject var settings: AppSettings
    @State private var reminderEditor: ReminderEditorState?

    var body: some View {
        Form {
            Section("Blink Reminder") {
                Toggle("Enable blink reminders", isOn: $settings.blinkReminderEnabled)
                    .onChange(of: settings.blinkReminderEnabled) {
                        Task { @MainActor in
                            WellnessManager.shared.builtInRemindersDidChange()
                        }
                    }

                if settings.blinkReminderEnabled {
                    HStack {
                        Text("Remind every")
                        Picker("Blink reminder interval", selection: $settings.blinkReminderInterval) {
                            Text("5 minutes").tag(5)
                            Text("10 minutes").tag(10)
                            Text("15 minutes").tag(15)
                            Text("20 minutes").tag(20)
                            Text("30 minutes").tag(30)
                        }
                        .labelsHidden()
                        .frame(width: 140)
                        .onChange(of: settings.blinkReminderInterval) {
                            Task { @MainActor in
                                WellnessManager.shared.builtInRemindersDidChange()
                            }
                        }
                    }

                    Text("Regular blinking helps prevent dry eyes and keeps your eyes comfortable during long screen sessions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Posture Reminder") {
                Toggle("Enable posture reminders", isOn: $settings.postureReminderEnabled)
                    .onChange(of: settings.postureReminderEnabled) {
                        Task { @MainActor in
                            WellnessManager.shared.builtInRemindersDidChange()
                        }
                    }

                if settings.postureReminderEnabled {
                    HStack {
                        Text("Remind every")
                        Picker("Posture reminder interval", selection: $settings.postureReminderInterval) {
                            Text("15 minutes").tag(15)
                            Text("20 minutes").tag(20)
                            Text("30 minutes").tag(30)
                            Text("45 minutes").tag(45)
                            Text("60 minutes").tag(60)
                        }
                        .labelsHidden()
                        .frame(width: 140)
                        .onChange(of: settings.postureReminderInterval) {
                            Task { @MainActor in
                                WellnessManager.shared.builtInRemindersDidChange()
                            }
                        }
                    }

                    Text("Good posture reduces back pain, neck strain, and tension headaches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            customRemindersSection

            Section("After Breaks") {
                Toggle("Reset wellness reminders after completing a break", isOn: $settings.resetWellnessAfterBreak)
                Text("When enabled, wellness reminder timers restart after each break so you won't get a reminder right after resting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Tips") {
                VStack(alignment: .leading, spacing: 8) {
                    tipRow(icon: "eye", text: "Follow the 20-20-20 rule: Every 20 minutes, look at something 20 feet away for 20 seconds.")
                    tipRow(icon: "hand.raised", text: "Position your screen at arm's length and slightly below eye level.")
                    tipRow(icon: "light.max", text: "Match your screen brightness to your surroundings to reduce strain.")
                    tipRow(icon: "drop", text: "Blink frequently — we blink 66% less while using screens.")
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $reminderEditor) { editor in
            CustomReminderEditorSheet(
                reminder: editor.reminder,
                isNew: editor.isNew,
                onSave: { saved in
                    updateCustomReminders { $0.upsert(saved) }
                    reminderEditor = nil
                },
                onDelete: editor.isNew ? nil : {
                    updateCustomReminders { list in list.removeAll { $0.id == editor.reminder.id } }
                    reminderEditor = nil
                },
                onCancel: { reminderEditor = nil }
            )
        }
    }

    // MARK: - Custom Reminders

    private var customRemindersSection: some View {
        let reminders = settings.customReminders
        let availablePresets = CustomReminder.Preset.allCases.filter { preset in
            !reminders.contains { $0.title.caseInsensitiveCompare(preset.title) == .orderedSame }
        }

        return Section("Custom Reminders") {
            ForEach(reminders) { reminder in
                customReminderRow(reminder)
            }

            if reminders.hasRoomForCustomReminder {
                if !availablePresets.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(availablePresets) { preset in
                            Button {
                                updateCustomReminders { $0.upsert(preset.makeReminder()) }
                            } label: {
                                Label(preset.title, systemImage: preset.icon)
                            }
                            .help("Add a \"\(preset.title)\" reminder")
                        }
                    }
                    .controlSize(.small)
                }

                Button("Add Custom Reminder…") {
                    reminderEditor = ReminderEditorState(reminder: CustomReminder(), isNew: true)
                }
            } else {
                Text("You can have up to \(CustomReminder.maxCount) custom reminders. Delete one to add another.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("Custom reminders count down only while you're working: they wait while Glance is paused or on a break, and start over after you step away or outside your schedule.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func customReminderRow(_ reminder: CustomReminder) -> some View {
        HStack(spacing: 10) {
            Image(systemName: reminder.icon)
                .foregroundStyle(reminder.enabled ? Color.accentColor : Color.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(reminder.displayTitle)
                Text(customReminderSubtitle(reminder))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                reminderEditor = ReminderEditorState(reminder: reminder, isNew: false)
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Edit reminder")
            .accessibilityLabel("Edit \(reminder.displayTitle)")

            Toggle("\(reminder.displayTitle) enabled", isOn: Binding(
                get: { reminder.enabled },
                set: { newValue in
                    var updated = reminder
                    updated.enabled = newValue
                    updateCustomReminders { $0.upsert(updated) }
                }
            ))
            .labelsHidden()
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Edit…") {
                reminderEditor = ReminderEditorState(reminder: reminder, isNew: false)
            }
            Button(reminder.enabled ? "Turn Off" : "Turn On") {
                var updated = reminder
                updated.enabled.toggle()
                updateCustomReminders { $0.upsert(updated) }
            }
            Divider()
            Button("Delete", role: .destructive) {
                updateCustomReminders { list in list.removeAll { $0.id == reminder.id } }
            }
        }
    }

    private func customReminderSubtitle(_ reminder: CustomReminder) -> String {
        var parts = [String(localized: "Every \(CustomReminder.intervalDescription(minutes: reminder.intervalMinutes))", comment: "How often a custom reminder repeats; argument is a duration like 30 minutes")]
        if let sound = reminder.soundName,
           let name = SoundManager.builtInSounds.first(where: { $0.id == sound })?.name {
            parts.append(name)
        }
        return parts.joined(separator: " · ")
    }

    private func updateCustomReminders(_ change: (inout [CustomReminder]) -> Void) {
        var reminders = settings.customReminders
        change(&reminders)
        settings.customReminders = reminders
        Task { @MainActor in
            WellnessManager.shared.customRemindersDidChange()
        }
    }

    private func tipRow(icon: String, text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Custom Reminder Editor

private struct ReminderEditorState: Identifiable {
    var reminder: CustomReminder
    var isNew: Bool
    var id: UUID { reminder.id }
}

struct CustomReminderEditorSheet: View {
    @State var reminder: CustomReminder
    let isNew: Bool
    let onSave: (CustomReminder) -> Void
    /// nil for a reminder that hasn't been added yet.
    let onDelete: (() -> Void)?
    let onCancel: () -> Void

    private let iconColumns = Array(repeating: GridItem(.fixed(34), spacing: 6), count: 6)

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Title", text: $reminder.title, prompt: Text("Drink water"))
                    TextField("Message", text: $reminder.message, prompt: Text("Optional"), axis: .vertical)
                        .lineLimit(1...3)
                }

                Section {
                    Stepper(
                        value: $reminder.intervalMinutes,
                        in: CustomReminder.intervalRange,
                        step: 5
                    ) {
                        LabeledContent(
                            "Remind every",
                            value: CustomReminder.intervalDescription(minutes: reminder.intervalMinutes)
                        )
                    }

                    Picker("Sound", selection: $reminder.soundName) {
                        Text("None").tag(String?.none)
                        ForEach(SoundManager.builtInSounds, id: \.id) { sound in
                            Text(sound.name).tag(String?.some(sound.id))
                        }
                    }
                    .onChange(of: reminder.soundName) {
                        if let sound = reminder.soundName {
                            SoundManager.shared.playSound(named: sound)
                        }
                    }
                }

                Section("Icon") {
                    LazyVGrid(columns: iconColumns, alignment: .leading, spacing: 6) {
                        ForEach(CustomReminder.iconChoices, id: \.self) { icon in
                            iconButton(icon)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if let onDelete {
                    Button("Delete Reminder", role: .destructive, action: onDelete)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    onSave(reminder)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(reminder.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
        }
        .frame(width: 480, height: 440)
    }

    private func iconButton(_ icon: String) -> some View {
        let selected = reminder.icon == icon
        return Button {
            reminder.icon = icon
        } label: {
            Image(systemName: icon)
                .font(.system(size: 15))
                .frame(width: 34, height: 30)
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(CustomReminder.iconAccessibilityName(icon))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
