//
//  BrokerThresholdsCard.swift
//  Pinemeter
//
//  The quota ceilings every candidate is gated on. These were six terse
//  steppers ("Session", "Weekly", "Sonnet Weekly", …) with no statement of
//  what they do; a percentage with no sentence attached is unusable, because
//  the user cannot tell whether raising it is more aggressive or less.
//
//  Sliders, not steppers: these are proportions across a wide range, and
//  1%-per-click steppers made a 50→90 change forty clicks. The numeric readout
//  keeps the exact value visible, which is the one thing a slider alone loses.
//

import SwiftUI

struct BrokerThresholdsCard: View {
    @Bindable var appModel: AppModel

    private var thresholds: Binding<BrokerThresholds> {
        $appModel.settings.broker.policy.thresholds
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            BrokerSectionHeader(
                "Quota Ceilings",
                systemImage: "gauge.with.dots.needle.33percent",
                subtitle: "A lane stops being offered once its usage passes its ceiling. "
                    + "Lower is more cautious: the broker moves off that lane sooner and saves the rest. "
                    + "Credit reserve is a floor: higher keeps more credits.",
                help: .ceilings
            )

            VStack(spacing: 6) {
                thresholdRow(
                    "Claude session",
                    field: .session,
                    help: "Claude's rolling 5-hour session window."
                )
                thresholdRow(
                    "Claude weekly",
                    field: .weekly,
                    help: "Claude's all-model weekly window."
                )
                thresholdRow(
                    "Sonnet weekly",
                    field: .sonnetWeekly,
                    help: "Sonnet's own weekly window, which caps separately from the all-model one."
                )
                thresholdRow(
                    "Fable weekly",
                    field: .fableWeekly,
                    help: "Fable's own weekly window, which caps separately from the all-model one."
                )
                thresholdRow(
                    "ChatGPT weekly",
                    field: .chatgptWeekly,
                    help: "The ChatGPT plan window that gates the Codex and GPT lanes."
                )
                thresholdRow(
                    "Credit reserve",
                    field: .creditReserve,
                    help: "Share of the peak prepaid credit balance the broker keeps. "
                        + "Codex is refused at or below it until the capped window resets.",
                    accessibilityLabel: "ChatGPT credit reserve"
                )
            }

            Divider()
                .padding(.vertical, 2)

            expiringQuotaRow

            Divider()
                .padding(.vertical, 2)

            modelHealthRow

            Divider()
                .padding(.vertical, 2)

            stalenessRow
        }
        .brokerCard()
    }

    /// `UntickedSlider` rather than `Slider(step:)`: on macOS a stepped
    /// slider draws a tick per step, and fifty ticks under each row read as a
    /// dotted band.
    private func thresholdRow(
        _ title: String, field: BrokerSettings.QuotaLimit, help: String,
        accessibilityLabel: String? = nil
    ) -> some View {
        let broker = appModel.settings.broker
        let value = Binding<Double>(
            get: { appModel.settings.broker.effectivePolicy.thresholds[keyPath: field.path] },
            set: { appModel.settings.broker.setQuotaLimit(field, to: $0) }
        )
        let suggestion = broker.policy.thresholds[keyPath: field.path]
        return VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.callout)
                    .frame(width: 116, alignment: .leading)
                    .accessibilityHidden(true)

                // The slider is the one element VoiceOver visits and adjusts, so
                // it carries the row's label and value; the texts beside it would
                // only repeat them.
                UntickedSlider(value: value, range: field.range, step: 1)
                    .accessibilityLabel(accessibilityLabel ?? "\(title) ceiling")
                    .accessibilityValue("\(Int(value.wrappedValue)) percent")

                Text("\(Int(value.wrappedValue))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            if broker.localLimit(field) != nil {
                HStack {
                    Text("Local to this preset").font(.caption).foregroundStyle(.secondary)
                    Button("Use preset (\(suggestion.formatted())%)") {
                        appModel.settings.broker.resetQuotaLimit(field)
                    }
                    .controlSize(.small)
                    .help("Remove the local setting and follow future preset changes.")
                    .accessibilityLabel("Use preset for \(title), \(suggestion.formatted()) percent")
                }
            } else if broker.usesPresetLimits, let pin = broker.activeProfileRules,
                      pin.thresholds[keyPath: field.path] != suggestion, field.range.contains(suggestion) {
                Button("Keep locally") {
                    appModel.settings.broker.setQuotaLimit(field, to: suggestion)
                }
                .controlSize(.small)
                .help("Keep this edit when the preset updates.")
                .accessibilityLabel("Keep \(title) locally")
            }
        }
        .help(help)
    }

    // MARK: - Expiring quota

    /// Quota is use-it-or-lose-it, so the account whose window resets soonest
    /// is the one holding stock that is about to be thrown away.
    private var expiringQuotaRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Spend expiring quota first")
                    .font(.callout)
                Text("When two accounts can serve the same model, prefer the one whose "
                    + "window resets soonest, so quota is spent before it is lost. "
                    + "Off ranks on remaining headroom alone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: thresholds.preferExpiringQuota)
                .labelsHidden()
                .accessibilityLabel("Spend expiring quota first")
        }
    }

    // MARK: - Model health

    /// A saved policy value (OD-7), always enabled: it needs no broker and no
    /// health document. Layout copies `expiringQuotaRow`.
    private var modelHealthRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(BrokerQualityOrderPresentation.modelHealthToggleTitle)
                    .font(.callout)
                Text(BrokerQualityOrderPresentation.modelHealthToggleDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: thresholds.useModelHealth)
                .labelsHidden()
                .accessibilityLabel(BrokerQualityOrderPresentation.modelHealthToggleTitle)
        }
    }

    // MARK: - Staleness

    /// Presets rather than a free stepper: the value only matters as "how long
    /// before Pinemeter stops trusting its own usage reading", and every
    /// useful answer is a round number of minutes.
    private static let stalenessPresets: [TimeInterval] = [300, 600, 1200, 1800, 3600, 7200]

    private var stalenessRow: some View {
        let current = appModel.settings.broker.policy.thresholds.stalenessSeconds
        // A hand-edited or imported policy can carry a value off the preset
        // list; offering it as its own row keeps the picker from silently
        // rewriting it the moment this card renders.
        let options = Self.stalenessPresets.contains(current)
            ? Self.stalenessPresets
            : (Self.stalenessPresets + [current]).sorted()

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Usage data goes stale after")
                    .font(.callout)
                Text("Past this age the broker treats a reading as unknown and stops gating on it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Picker("", selection: thresholds.stalenessSeconds) {
                ForEach(options, id: \.self) { seconds in
                    Text(Self.stalenessLabel(seconds)).tag(seconds)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 118)
            .accessibilityLabel("Usage data staleness")
        }
    }

    static func stalenessLabel(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds.rounded())
        if whole < 60 { return "\(whole) sec" }
        if whole % 3600 == 0 {
            let hours = whole / 3600
            return hours == 1 ? "1 hour" : "\(hours) hours"
        }
        return "\(whole / 60) min"
    }
}
