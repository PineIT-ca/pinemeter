import SwiftUI

struct AntigravityQuotaView: View {
    let appModel: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Google AI Pro quota")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(appModel.antigravityQuotaChecked ? "Refresh" : "Check local CLI") {
                    Task { await appModel.refreshAntigravityQuota() }
                }
                .disabled(appModel.isRefreshingAntigravityQuota)
                .accessibilityLabel(appModel.antigravityQuotaChecked ? "Refresh Google AI Pro quota" : "Check local Antigravity CLI")
            }
            Text("Signed-in Antigravity CLI usage on this Mac. No API key needed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // A running read keeps fresh bars on screen; the spinner shows
            // when there is nothing current to keep.
            if appModel.isRefreshingAntigravityQuota
                && (appModel.antigravityQuota?.isStale(at: Date()) ?? true) {
                ProgressView("Checking local Antigravity CLI…")
                    .controlSize(.small)
            } else if let error = appModel.antigravityQuotaError {
                Text(error)
                    .font(.caption)
            } else if let snapshot = appModel.antigravityQuota {
                TimelineView(.explicit(snapshot.displayUpdateDates)) { _ in
                    let now = Date()
                    if snapshot.isStale(at: now) {
                        Text("Antigravity quota is stale. Refresh for current usage.")
                            .font(.caption)
                    } else {
                        ForEach(snapshot.groups) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.name)
                                    .font(.subheadline.weight(.semibold))
                                ForEach(AntigravityQuotaSnapshot.Window.allCases, id: \.self) { window in
                                    quotaRow(window, bucket: snapshot.currentBucket(window, in: group, now: now))
                                }
                            }
                        }
                    }
                }
                .id(snapshot.sampledAt)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    private func quotaRow(_ window: AntigravityQuotaSnapshot.Window, bucket: AntigravityQuotaSnapshot.Bucket?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let bucket {
                ProgressView(value: bucket.remainingFraction) {
                    Text(window.title)
                } currentValueLabel: {
                    Text("\(bucket.remainingFraction.formatted(.percent.precision(.fractionLength(0...1)))) remaining")
                        .monospacedDigit()
                }
                .accessibilityLabel("\(window.title) quota remaining")
                Text("Resets \(bucket.resetAt.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary)
            } else {
                Text("\(window.title) · Remaining quota unavailable")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}
