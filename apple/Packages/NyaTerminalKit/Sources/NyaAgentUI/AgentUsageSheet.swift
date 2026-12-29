import Foundation
import NyaCore
import SwiftUI

/// Inline TUI `/usage` drawer displaying context fill, cumulative tokens, breakdown,
/// and 5h/7d account quota windows directly above the composer.
struct AgentUsageSheet: View {
    let controller: AgentSessionController
    let store: FleetStore
    var onDismiss: (() -> Void)? = nil

    @Environment(\.agentIsCompact) private var isCompact

    private var usage: AgentUsageStateModel {
        controller.cachedUsage
    }

    private var quota: AgentQuotaStateModel? {
        controller.cachedQuota
    }

    var body: some View {
        let maxScrollH: CGFloat = isCompact ? 185 : 210
        let drawerContent = Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 8) {
                    tokensColumn
                    if hasQuotaContent {
                        quotaColumn
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .top, spacing: 24) {
                    tokensColumn
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if hasQuotaContent {
                        quotaColumn
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: isCompact ? 6 : 8) {
            headerRow

            ViewThatFits(in: .vertical) {
                drawerContent
                ScrollView(.vertical, showsIndicators: true) {
                    drawerContent
                }
                .frame(height: maxScrollH)
            }
            .frame(maxHeight: maxScrollH)
        }
        .padding(.horizontal, isCompact ? 10 : 14)
        .padding(.vertical, isCompact ? 8 : 10)
        .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(AgentTheme.hairline, lineWidth: 1)
        )
        .padding(.horizontal, AgentTheme.horizontalInset(isCompact: isCompact))
        .padding(.bottom, 6)
    }

    private var hasQuotaContent: Bool {
        quota != nil || controller.capabilities.supportsQuota
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("/usage")
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .semibold))
                    .foregroundStyle(AgentTheme.fg)
                Text("· Context, Tokens & Quota")
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.fgDim)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)

            if controller.capabilities.supportsQuota {
                Button {
                    Task {
                        await controller.refreshQuota(store: store)
                    }
                } label: {
                    Text(controller.isRefreshingQuota ? "…" : "↻")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.fgSoft)
                        .padding(.horizontal, isCompact ? 8 : 6)
                        .padding(.vertical, isCompact ? 3 : 1)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(controller.isRefreshingQuota)
                .help("Refresh account quota")
            }

            if let onDismiss {
                Button(action: onDismiss) {
                    Text("✕")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.fgSoft)
                        .padding(.horizontal, isCompact ? 8 : 6)
                        .padding(.vertical, isCompact ? 3 : 1)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Close /usage")
            }
        }
    }

    // MARK: - Left Column: Context & Tokens

    private var tokensColumn: some View {
        let fraction = usage.contextFillFraction
        let contextLabel: String = {
            if usage.contextWindow > 0 {
                return "\(AgentFormatters.tokens(usage.contextUsed)) / \(AgentFormatters.tokens(usage.contextWindow)) (\(AgentFormatters.percent(fraction)))"
            }
            return "\(AgentFormatters.tokens(usage.contextUsed)) tok"
        }()

        let cum = usage.cumulative
        let inCacheOut = "\(AgentFormatters.tokens(cum.inputTokens)) / \(AgentFormatters.tokens(cum.cachedReadTokens)) / \(AgentFormatters.tokens(cum.outputTokens))"
        let detailSummary: String? = {
            var parts: [String] = []
            if cum.reasoningTokens > 0 {
                parts.append("reasoning \(AgentFormatters.tokens(cum.reasoningTokens))")
            }
            if let cost = usage.costUsd {
                parts.append(AgentFormatters.costUSD(cost))
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()

        return VStack(alignment: .leading, spacing: 4) {
            metricRow(label: "Context", value: contextLabel)
            flatBar(fraction: fraction, color: AgentTheme.contextMeterColor(fraction: fraction))

            metricRow(label: "In / Cache / Out", value: inCacheOut)

            if let detailSummary {
                metricRow(label: "Detail", value: detailSummary)
            }

            if !usage.breakdown.isEmpty {
                let summary = usage.breakdown
                    .prefix(4)
                    .map { "\($0.category) \(AgentFormatters.tokens($0.tokens))" }
                    .joined(separator: " · ")
                Text(summary)
                    .font(AgentTheme.mono(10.5))
                    .foregroundStyle(AgentTheme.fgDim)
                    .lineLimit(2)
                    .padding(.top, 1)
            }
        }
    }

    // MARK: - Right Column: Account Quotas

    private var quotaColumn: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let buckets = quota?.buckets, !buckets.isEmpty {
                ForEach(buckets) { bucket in
                    let clamped = min(max(bucket.usedFraction, 0), 1)
                    let resetSuffix: String = {
                        guard let reset = bucket.resetTime, !reset.isEmpty else { return "" }
                        return " (\(AgentFormatters.resetTimeDisplay(reset)))"
                    }()
                    let title = bucket.window.isEmpty
                        ? "\(bucket.name)\(resetSuffix)"
                        : "\(bucket.window) · \(bucket.name)\(resetSuffix)"

                    VStack(alignment: .leading, spacing: 3) {
                        metricRow(label: title, value: AgentFormatters.percent(clamped))
                        flatBar(fraction: clamped, color: AgentTheme.meterColor(fraction: clamped))
                    }
                }
            } else {
                Text(controller.isRefreshingQuota ? "Fetching account quota…" : "No quota windows reported yet (press ↻ to query).")
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.fgDim)
            }

            if let credits = quota?.creditsSummary, !credits.isEmpty {
                metricRow(label: "Plan / Credits", value: credits)
            }
        }
    }

    private func metricRow(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                .foregroundStyle(AgentTheme.fgSoft)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            Text(value)
                .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(AgentTheme.fg)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func flatBar(fraction: Double, color: Color) -> some View {
        let clamped = min(max(fraction, 0), 1)
        return ZStack(alignment: .leading) {
            Rectangle()
                .fill(AgentTheme.hairline)
            if clamped > 0 {
                Rectangle()
                    .fill(color)
                    .scaleEffect(x: max(0.02, clamped), y: 1, anchor: .leading)
            }
        }
        .frame(height: 5)
        .padding(.bottom, 2)
    }
}
