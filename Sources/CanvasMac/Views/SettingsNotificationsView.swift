import Work
import SwiftUI

/// Edits `NotificationPolicy`.
struct NotificationsSettingsView: View {
    @State private var policy = AppSettings.notificationPolicy

    var body: some View {
        SettingsPageScroll(page: .notifications) {
            SettingsSection(title: "Also interrupt me",
                            subtitle: "The side panel always shows everything. With no call, Bicycle never speaks: "
                                + "away from the board, Speak shows a banner.") {
                grid
            }

            SettingsSection(title: "How it sounds") {
                SettingItem(label: "Spoken style", anchor: "notificationStyle") {
                    Picker("Spoken style", selection: $policy.style) {
                        Text("One line").tag(NotificationPolicy.SpokenStyle.oneLine)
                        Text("The gist").tag(NotificationPolicy.SpokenStyle.gist)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                    Consequence(policy.style == .oneLine
                                ? "Bicycle says the first line of the result."
                                : "Bicycle says the result, plus whether it finished and what blocked it.")
                }
            }

            SettingsSection(title: "Quiet hours",
                            subtitle: "With no call, only a question shows a banner between these times.") {
                SettingItem(label: "Use quiet hours", anchor: "quietHours") {
                    Toggle("Use quiet hours", isOn: $policy.quietHours.enabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                if policy.quietHours.enabled {
                    HStack(spacing: Space.lg) {
                        DatePicker("From", selection: minutes(\.start), displayedComponents: .hourAndMinute)
                        DatePicker("To", selection: minutes(\.end), displayedComponents: .hourAndMinute)
                    }
                    .frame(maxWidth: 360)
                }
            }

            SettingsSection(title: "Muted boards") {
                Consequence("To mute one board, right-click it in the sidebar and choose Mute notifications. "
                            + "A muted board only shows in the side panel. Questions on it still show a banner.")
                if !policy.mutedBoards.isEmpty {
                    Button("Unmute all \(policy.mutedBoards.count) boards") { policy.mutedBoards = [] }
                }
            }
        }
        .onChange(of: policy) { _, new in AppSettings.setNotificationPolicy(new) }
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: Space.lg, verticalSpacing: Space.md) {
            GridRow {
                Text("")
                ForEach(NotificationPolicy.Place.allCases, id: \.self) { place in
                    Text(Self.title(place)).font(Typography.body).foregroundStyle(.secondary)
                }
            }
            ForEach(NotificationPolicy.Event.configurable, id: \.self) { event in
                GridRow {
                    Text(Self.title(event)).font(Typography.body)
                    ForEach(NotificationPolicy.Place.allCases, id: \.self) { place in
                        Picker(Self.title(event), selection: channel(event, place)) {
                            ForEach(NotificationPolicy.Channel.allCases, id: \.self) {
                                Text(Self.title($0)).tag($0)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 170)
                    }
                }
            }
        }
    }

    private func channel(_ event: NotificationPolicy.Event,
                         _ place: NotificationPolicy.Place) -> Binding<NotificationPolicy.Channel> {
        Binding(get: { policy.channel(for: event, at: place) },
                set: { policy.set($0, for: event, at: place) })
    }

    private func minutes(_ key: WritableKeyPath<NotificationPolicy.QuietHours, Int>) -> Binding<Date> {
        let midnight = Calendar.current.startOfDay(for: Date())
        return Binding(
            get: { midnight.addingTimeInterval(TimeInterval(policy.quietHours[keyPath: key] * 60)) },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                policy.quietHours[keyPath: key] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            })
    }

    private static func title(_ event: NotificationPolicy.Event) -> String {
        switch event {
        case .needsYou: "Needs my answer"
        case .result: "Result is ready"
        case .failed: "Something failed"
        case .progress: "Progress"
        }
    }

    private static func title(_ place: NotificationPolicy.Place) -> String {
        switch place {
        case .onBoard: "On the board"
        case .away: "Away"
        }
    }

    private static func title(_ channel: NotificationPolicy.Channel) -> String {
        switch channel {
        case .sidePanel: "Side panel only"
        case .banner: "Banner"
        case .speak: "Speak"
        }
    }
}
