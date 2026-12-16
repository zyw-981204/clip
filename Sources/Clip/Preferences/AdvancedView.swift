import SwiftUI
import AppKit
import GRDB

/// Advanced preferences:
/// - Clear all history (NSAlert confirm → DELETE FROM items).
/// - Reveal the SQLite file in Finder.
///
/// Uses PreferencesContainer.shared for the live HistoryStore + db path.
struct AdvancedView: View {
    @State private var errorText: String?
    @State private var infoText: String?

    var body: some View {
        Form {
            VStack(alignment: .leading, spacing: 8) {
                Button("清理本机历史", role: .destructive) {
                    confirmAndClearAll()
                }
                Text("包含本机钉住的条目。不会删除服务器副本；已有待发送记录保留，之后可能重新同步回来。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider().padding(.vertical, 6)

            VStack(alignment: .leading, spacing: 8) {
                Button("打开数据库目录") { revealDB() }
                if let path = PreferencesContainer.shared.dbPath {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
            }
            if let infoText {
                Text(infoText).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }

    private func confirmAndClearAll() {
        let alert = NSAlert()
        alert.messageText = "确认清理本机剪贴板历史？"
        alert.informativeText = "本机条目（包括钉住的）会被清理。服务器副本和已有待发送记录保留；仅本机且未同步的内容将无法恢复。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let store = PreferencesContainer.shared.store else {
            errorText = "Store 不可用。"
            return
        }
        do {
            try store.pool.write { db in
                try db.execute(sql: "DELETE FROM items; DELETE FROM clip_blobs;")
            }
            errorText = nil
            infoText = "已清理本机历史，服务器副本未改变。"
        } catch {
            errorText = "清空失败：\(error.localizedDescription)"
        }
    }

    private func revealDB() {
        guard let path = PreferencesContainer.shared.dbPath else {
            errorText = "数据库路径未知。"
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
