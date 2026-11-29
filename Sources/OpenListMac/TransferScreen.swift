import DesktopCore
import SwiftUI

struct TransferScreen: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            PageHeading(title: L("传输"), detail: nil) {
                Button { Task { await model.refreshFinderQueue() } } label: {
                    Label("刷新 Finder 状态", systemImage: "arrow.clockwise")
                }.labelStyle(.iconOnly)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.transferring.isEmpty && model.preferences.profiles.isEmpty {
                        ContentUnavailableView("暂无传输记录", systemImage: "arrow.up.arrow.down")
                    }
                    fileSection("进行中", entries: model.transferring.filter { $0.phase.running })
                    finderSection
                    fileSection("已完成", entries: model.transferring.filter { !$0.phase.running && $0.phase != .failed })
                    fileSection("失败", entries: model.transferring.filter { $0.phase == .failed })
                }.padding(22).frame(maxWidth: 1050)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .task {
            while !Task.isCancelled {
                await model.refreshFinderQueue()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    @ViewBuilder private func fileSection(_ title: String, entries: [Transfer]) -> some View {
        if !entries.isEmpty {
            Surface {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L(title)).font(.headline)
                    ForEach(entries) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.name).fontWeight(.medium).lineLimit(1)
                                Text(L(entry.action)).foregroundStyle(.secondary)
                                if let detail = entry.detail, !detail.isEmpty {
                                    Text(L(detail)).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                            Spacer(minLength: 12)
                            progress(entry.phase.running, fraction: entry.fraction, bytes: entry.bytes, total: entry.total)
                            Text(L(entry.phase.rawValue)).foregroundStyle(entry.phase == .failed ? Color.red : Color.secondary)
                                .frame(minWidth: 72, alignment: .trailing)
                        }.font(.callout)
                    }
                }
            }
        }
    }

    @ViewBuilder private var finderSection: some View {
        let mounts = model.preferences.profiles.filter { !$0.readOnly && model.status.mounts[$0.id]?.mounted == true }
        if !mounts.isEmpty {
            Surface {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Finder 写回").font(.headline)
                    ForEach(mounts) { mount in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(mount.name).fontWeight(.medium)
                            if let queue = model.finderQueues[mount.id] {
                                if queue.isEmpty { Text("写回队列空闲").foregroundStyle(.secondary) }
                                ForEach(queue) { item in
                                    HStack {
                                        Text(item.name).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 14)
                                        let fraction = item.bytesWritten.map { Double($0) / Double(max(1, item.size)) }
                                        progress(item.uploading, fraction: fraction, bytes: item.bytesWritten, total: item.size)
                                        Text(L(item.uploading ? "上传中" : item.tries > 0 ? "等待重试" : "待上传"))
                                            .foregroundStyle(item.tries > 0 && !item.uploading ? Color.orange : Color.secondary)
                                            .frame(minWidth: 72, alignment: .trailing)
                                    }
                                }
                            } else { Text("等待 Finder 写回状态").foregroundStyle(.secondary) }
                        }.font(.callout)
                    }
                }
            }
        }
    }

    @ViewBuilder private func progress(_ active: Bool, fraction: Double?, bytes: Int64?, total: Int64?) -> some View {
        if active || bytes != nil || total != nil {
            VStack(alignment: .trailing, spacing: 4) {
                if active {
                    if let fraction { ProgressView(value: fraction).frame(width: 115) }
                    else { ProgressView().controlSize(.small) }
                }
                if let bytes, let total, total > 0 {
                    Text("\(formatBytes(bytes)) / \(formatBytes(total))")
                } else if let amount = bytes ?? total, amount >= 0 {
                    Text(formatBytes(amount))
                }
            }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}
