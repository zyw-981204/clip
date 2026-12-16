import SwiftUI

@MainActor
struct CloudSyncView: View {
    @ObservedObject var session: SyncSession
    @State private var address = ""
    @State private var token = ""
    @State private var password = ""
    @State private var confirmBackfill = false

    var body: some View {
        Form {
            TextField("服务器地址", text: $address)
                .help("自托管剪贴板同步服务的 HTTPS 地址")
            SecureField("访问密钥", text: $token)
            SecureField("同步密码", text: $password)
            Button(session.connecting ? "正在连接…" : "连接") {
                session.connect(address: address, token: token, password: password)
            }
            .disabled(session.connecting || address.trimmed.isEmpty || token.trimmed.isEmpty || password.isEmpty)

            if session.connected {
                Divider()
                Toggle("启用同步", isOn: Binding(get: { session.enabled }, set: { session.setEnabled($0) }))
                Text("待发送 \(session.pending) 条")
                if let at = session.lastSuccess {
                    Text("最近成功：\(at.formatted(date: .abbreviated, time: .shortened))")
                }
                HStack {
                    Button("重试") { session.retry() }.disabled(!session.enabled)
                    Button("同步本机现有历史…") { confirmBackfill = true }.disabled(!session.enabled)
                }
            }
            Text(session.message).font(.callout).textSelection(.enabled)
            Text("内容在设备上加密。小于等于 2 MiB 的图片完整同步；更大图片仅保存在本机。删除会同步到其他设备。暂停期间新复制的内容不会自动补传。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .onAppear { address = session.address }
        .onChange(of: session.connectionRevision) { _ in
            password = ""; token = ""
        }
        .alert("同步本机现有历史？", isPresented: $confirmBackfill) {
            Button("同步") { session.backfill() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("未标记为仅本机且符合大小限制的历史会加入同步，包括暂停期间的新内容。服务器留存规则仍然适用；已经删除的远端条目不会被自动恢复。")
        }
    }
}
