import SwiftUI

/// The iPhone widget's card, also shown in the iPhone app. Here so the Mac tests can read and render it.
struct PhoneCard: View {
    var lines: PhoneLines
    /// Layer and filament, where there is room: the medium widget and the app.
    var showsExtra = false
    /// The finish time's size, which follows the iPhone's text size. The Mac has none, so it stays 28.
    @ScaledMetric(relativeTo: .title) private var heroSize: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(lines.title)
                .font(.headline)
                .lineLimit(1)
            if !lines.state.isEmpty {
                // The color goes on the symbol: orange words on white are too faint to read.
                HStack(spacing: 4) {
                    if let tint = lines.tint {
                        Image(systemName: lines.systemImage)
                            .foregroundStyle(tint.color)
                            .accessibilityHidden(true)
                    }
                    Text(lines.state)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .font(.subheadline)
            }
            Spacer(minLength: 2)
            if let hero = lines.hero {
                Text(hero)
                    .font(.system(size: heroSize, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            if let warning = lines.warning {
                Text(warning)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(3)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(2)
            } else if let detail = lines.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(showsExtra ? 3 : 2)
            }
            if let percent = lines.percent {
                HStack(spacing: 6) {
                    ProgressView(value: Double(min(max(percent, 0), 100)), total: 100)
                        .tint(lines.tint?.color ?? .primary)
                    Text("\(percent)%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if showsExtra {
                ForEach(lines.extra, id: \.self) { line in
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            if let footer = lines.footer {
                Text(footer)
                    .font(.caption2)
                    .foregroundStyle(.primary.opacity(0.8))
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

extension PhoneTint {
    /// The Mac card's colors: orange for Paused, red for Failed.
    var color: Color {
        switch self {
        case .paused: .orange
        case .failed: .red
        }
    }
}
