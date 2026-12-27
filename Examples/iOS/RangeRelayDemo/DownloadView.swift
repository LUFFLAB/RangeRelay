import SwiftUI

struct DownloadView: View {
    @ObservedObject var transfer: Transfer

    private var fraction: Double {
        transfer.state == .complete ? 1 : transfer.progress?.fractionCompleted ?? 0
    }

    private var detail: String {
        if transfer.state == .complete { return "Saved to Documents" }
        guard let progress = transfer.progress else { return "32 MiB" }
        let saved = Double(progress.savedBytes) / 1_048_576
        let total = progress.totalBytes / 1_048_576
        return "\(saved.formatted(.number.precision(.fractionLength(1)))) of \(total) MiB"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 36) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(transfer.destination.lastPathComponent, systemImage: "doc")
                            .font(.headline)
                        Text(transfer.source.absoluteString)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    ZStack {
                        Circle().stroke(.quaternary, lineWidth: 12)
                        Circle()
                            .trim(from: 0, to: fraction)
                            .stroke(.tint, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: 6) {
                            Text(fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.system(size: 48, weight: .semibold, design: .rounded))
                            Text(detail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .monospacedDigit()
                    }
                    .frame(width: 236, height: 236)

                    VStack(spacing: 12) {
                        action
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .buttonBorderShape(.capsule)
                        if let message = transfer.errorMessage {
                            Text(message)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("RangeRelay")
        }
    }

    @ViewBuilder private var action: some View {
        switch transfer.state {
        case .ready:
            Button("Download", action: transfer.start)
        case .downloading:
            Button("Pause", action: transfer.pause)
        case .pausing:
            Button("Pausing…", action: transfer.pause).disabled(true)
        case .paused:
            Button("Resume", action: transfer.start)
        case .failed:
            Button("Retry", action: transfer.start)
        case .stale:
            Button("Discard Partial File", role: .destructive, action: transfer.removeFile)
        case .complete:
            Button("Remove File", role: .destructive, action: transfer.removeFile)
        }
    }
}
