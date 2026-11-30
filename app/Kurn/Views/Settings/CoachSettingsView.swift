//
//  CoachSettingsView.swift
//  Kurn
//
//  The meeting coach: on/off, account and monthly spend, the name it uses, and
//  how often it may show cards. Moved out of the Recording screen so the coach
//  is the first thing in Settings. The speaker model has its own screen
//  (`SpeakerLabelsSettingsView`).
//

import SwiftUI

struct CoachSettingsView: View {
    @Environment(AppSettings.self) private var settings
    /// Monthly usage status and sign-out for the coach account.
    @State private var coachServer = CoachServerSettingsController()

    var body: some View {
        Form {
            meetingCoachSection
        }
        .navigationTitle(NSLocalizedString("settings.meeting_coach", comment: "Meeting coach"))
        .onAppear { coachServer.load(settings: settings) }
        .onDisappear { coachServer.disappear() }
        .errorAlert($coachServer.error)
    }

    // MARK: - Meeting coach

    @ViewBuilder
    private var meetingCoachSection: some View {
        Section {
            Toggle(
                NSLocalizedString("settings.meeting_coach", comment: "Meeting coach"),
                isOn: Binding(get: { settings.meetingCoachEnabled }, set: { settings.meetingCoachEnabled = $0 })
            )
            let signedIn = CoachSignIn.isSignedIn(settings: settings)
            if signedIn {
                LabeledContent(
                    NSLocalizedString("settings.meeting_coach_account", comment: "Who is signed in to the coach"),
                    value: CoachSignIn.accountLabel(settings: settings)
                )
                if let usageText = coachServer.usage.text {
                    LabeledContent(NSLocalizedString("settings.meeting_coach_usage", comment: "This month's coach spend"), value: usageText)
                }
            }
            // A rejected token (signed out elsewhere, blocked, invite dropped) offers a fresh sign-in.
            if !signedIn || coachServer.usage == .unauthorized {
                CoachSignInButton { coachServer.load(settings: settings) }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }
            if signedIn {
                Button(NSLocalizedString("settings.meeting_coach_sign_out", comment: "Sign out of the coach"), role: .destructive) {
                    Task { await coachServer.signOut(settings: settings) }
                }
            }
            LabeledContent(NSLocalizedString("settings.meeting_coach_name", comment: "Your name, used by the coach")) {
                TextField(
                    NSLocalizedString("settings.meeting_coach_name", comment: "Your name, used by the coach"),
                    text: Binding(get: { settings.coachUserName }, set: { settings.coachUserName = $0 })
                )
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
            Stepper(
                value: Binding(get: { settings.coachBudgetUSD }, set: { settings.coachBudgetUSD = $0 }),
                in: 1...100,
                step: 1
            ) {
                Text(String(format: NSLocalizedString("settings.meeting_coach_budget", comment: "Spend warning threshold"), settings.coachBudgetUSD))
            }
            Toggle(
                NSLocalizedString("settings.meeting_coach_show_live_cost", comment: "Show the estimated AI spend while recording"),
                isOn: Binding(get: { settings.coachShowsLiveCost }, set: { settings.coachShowsLiveCost = $0 })
            )
            .accessibilityIdentifier("settings.coach.showLiveCost")
            Toggle(
                NSLocalizedString("settings.pencil_squeeze_asks_coach", comment: "Squeeze Apple Pencil to ask what to say"),
                isOn: Binding(get: { settings.pencilSqueezeAsksCoach }, set: { settings.pencilSqueezeAsksCoach = $0 })
            )
            .accessibilityIdentifier("settings.coach.pencilSqueeze")
            Stepper(
                value: Binding(get: { settings.coachCooldownSeconds }, set: { settings.coachCooldownSeconds = $0 }),
                in: 30...600,
                step: 30
            ) {
                Text(String(format: NSLocalizedString("settings.meeting_coach_cooldown", comment: "Minimum seconds between automatic cards"),
                            Int(settings.coachCooldownSeconds)))
            }
            Stepper(
                value: Binding(get: { settings.coachMaxCardsPerWindow }, set: { settings.coachMaxCardsPerWindow = $0 }),
                in: 1...10
            ) {
                Text(String(format: NSLocalizedString("settings.meeting_coach_max_cards", comment: "Most automatic cards per 10 minutes"),
                            settings.coachMaxCardsPerWindow))
            }
        } header: {
            Text(NSLocalizedString("settings.meeting_coach", comment: "Meeting coach"))
        } footer: {
            Text(NSLocalizedString("settings.meeting_coach_footer", comment: "Explains the coach sends audio through the server"))
        }
    }
}
