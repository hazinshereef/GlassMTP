import SwiftUI

struct TransfersView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Transfers") {}
            if model.queue.isPlanning || !model.queue.transfers.isEmpty {
                TransferSummary(model: model).card().padding(.horizontal, 20)
                List(model.queue.transfers) { TransferRow(transfer: $0, queue: model.queue).padding(.vertical, 4) }
                    .scrollContentBackground(.hidden)
                    .panel().padding(20)
            } else {
                ContentUnavailableView("Nothing is copying", systemImage: "arrow.left.arrow.right",
                    description: Text("Files you copy between your Mac and phone appear here until you clear them or start a new copy."))
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// Overall progress, with what can be done about it.
struct TransferSummary: View {
    let model: AppModel

    private var queue: TransferQueue { model.queue }
    private var done: Int { queue.transfers.count { $0.state == .done } }
    private var failed: Int { queue.transfers.count(where: \.isFailed) }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title).fontWeight(.medium)
                    Spacer()
                    Text(detail).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                if queue.isRunning {
                    ProgressView(value: Double(min(queue.sentBytes, queue.totalBytes)), total: Double(max(1, queue.totalBytes)))
                        .animation(.smooth, value: queue.sentBytes)
                }
            }
            if failed > 0, !queue.isRunning { Button("Try Again") { queue.retryFailed() }.buttonStyle(.glassProminent) }
            if model.page != .transfers { Button("Show Transfers") { model.page = .transfers }.quietButton() }
            if queue.isRunning {
                Button("Stop") { queue.cancelAll() }.quietButton()
            } else if !queue.isPlanning {
                Button("Clear") { queue.clearFinished() }.quietButton()
            }
        }
    }

    private var title: String {
        if queue.isRunning { return "Copying \(done + 1) of \(queue.transfers.count { $0.isActive || $0.state == .done })" }
        if queue.isPlanning { return "Getting files ready…" }
        let stopped = queue.transfers.count { $0.state == .cancelled }
        return ["\(done) copied", failed > 0 ? "\(failed) failed" : nil, stopped > 0 ? "\(stopped) stopped" : nil]
            .compactMap(\.self).joined(separator: ", ")
    }

    private var detail: String {
        guard queue.isRunning, queue.speed > 0 else { return "" }
        let speed = Int64(queue.speed).formatted(.byteCount(style: .file)) + "/s"
        guard let left = queue.secondsLeft, left > 1 else { return speed }
        return speed + " · " + Duration.seconds(left).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)) + " left"
    }
}

struct TransferRow: View {
    let transfer: Transfer
    let queue: TransferQueue

    var body: some View {
        HStack {
            Image(systemName: transfer.toPhone ? "arrow.right" : "arrow.left").foregroundStyle(.secondary)
                .accessibilityLabel(transfer.toPhone ? "To phone" : "To Mac")
            Text(transfer.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            switch transfer.state {
            case .waiting: Text("Waiting").foregroundStyle(.secondary)
            case .running: ProgressView(value: Double(min(transfer.sent, transfer.entry.size)), total: Double(max(1, transfer.entry.size))).frame(width: 120)
            case .done: Label("Copied", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .cancelled: Text("Stopped").foregroundStyle(.secondary)
            case .failed(let reason): Text(reason).foregroundStyle(.red).lineLimit(1).help(reason)
            }
            if transfer.isActive {
                Button("Stop \(transfer.name)", systemImage: "xmark.circle") { queue.cancel(transfer) }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
        }
        .font(.callout)
    }
}
