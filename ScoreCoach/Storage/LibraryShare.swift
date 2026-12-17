import Foundation
import SwiftUI
import UIKit
import MultipeerConnectivity

/// 设备之间共享的乐谱数据
struct SharedScore: Codable {
    var title: String
    var xml: String
}

/// 收到连接邀请，等待本机用户确认
struct IncomingLinkRequest: Identifiable {
    let id = UUID()
    let peerName: String
}

/// 收到对方发来的乐谱，等待本机用户确认后再导入曲库
struct PendingImport: Identifiable {
    let id = UUID()
    let fromName: String
    let items: [SharedScore]
}

/// 附近设备之间共享曲库（MultipeerConnectivity：同一 Wi-Fi / 蓝牙附近直连，不经过服务器）
@MainActor
final class LibraryShareManager: NSObject, ObservableObject {

    static let serviceType = "scorecoach"

    @Published private(set) var peers: [MCPeerID] = []
    @Published private(set) var connectedPeers: [MCPeerID] = []
    @Published private(set) var status: String = "正在查找附近设备…"
    @Published private(set) var receivedCount = 0
    @Published private(set) var incomingRequest: IncomingLinkRequest?
    @Published private(set) var pendingImport: PendingImport?

    private let myPeerID = MCPeerID(displayName: UIDevice.current.name)
    private var session: MCSession!
    private var advertiser: MCNearbyServiceAdvertiser!
    private var browser: MCNearbyServiceBrowser!
    private var isStarted = false

    /// 等待用户在邀请弹窗中确认的回应闭包
    private var pendingInvitationHandler: ((Bool, MCSession?) -> Void)?
    /// 用户已确认要发给某台设备的乐谱（连接建立后才真正发送）
    private var pendingOutgoing: [MCPeerID: (data: Data, count: Int)] = [:]

    override init() {
        super.init()
        session = MCSession(peer: myPeerID, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        advertiser = MCNearbyServiceAdvertiser(peer: myPeerID,
                                               discoveryInfo: ["app": "ScoreCoach"],
                                               serviceType: Self.serviceType)
        advertiser.delegate = self
        browser = MCNearbyServiceBrowser(peer: myPeerID, serviceType: Self.serviceType)
        browser.delegate = self
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        status = "正在查找附近设备…"
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        session.disconnect()
        pendingOutgoing.removeAll()
        pendingInvitationHandler = nil
        incomingRequest = nil
        pendingImport = nil
        peers = []
        connectedPeers = []
    }

    /// 用户确认分享的乐谱后，向指定设备发起连接；连上后只发送用户选择的部分
    func sendLibrary(to peer: MCPeerID, scoreIDs: Set<String>) {
        let selected = ScoreLibrary.shared.scores.filter { scoreIDs.contains($0.id) }
        guard !selected.isEmpty else {
            status = "没有选择要分享的乐谱"
            return
        }
        guard let data = Self.encode(selected) else {
            status = "读取所选乐谱失败，未发送"
            return
        }
        pendingOutgoing[peer] = (data, selected.count)
        status = "正在连接 \(peer.displayName)…（已选 \(selected.count) 首）"
        browser.invitePeer(peer, to: session, withContext: nil, timeout: 20)
    }

    private static func encode(_ scores: [StoredScore]) -> Data? {
        var payload: [SharedScore] = []
        for score in scores {
            guard let xml = try? String(contentsOf: score.url, encoding: .utf8) else { continue }
            payload.append(SharedScore(title: score.title, xml: xml))
        }
        guard !payload.isEmpty else { return nil }
        return try? JSONEncoder().encode(payload)
    }

    // MARK: 连接请求确认

    func respondToInvitation(accept: Bool) {
        guard let handler = pendingInvitationHandler else {
            incomingRequest = nil
            return
        }
        pendingInvitationHandler = nil
        let name = incomingRequest?.peerName ?? "对方"
        incomingRequest = nil
        if accept {
            status = "已接受 \(name) 的连接，对方选择乐谱后会先请你确认"
            handler(true, session)
        } else {
            status = "已拒绝 \(name) 的连接请求"
            handler(false, nil)
        }
    }

    // MARK: 发送 / 接收

    private func send(_ payload: (data: Data, count: Int), to peer: MCPeerID) {
        do {
            try session.send(payload.data, toPeers: [peer], with: .reliable)
            status = "已发送 \(payload.count) 首乐谱给 \(peer.displayName)"
        } catch {
            status = "发送失败：\(error.localizedDescription)"
        }
    }

    private func receive(_ data: Data, from peer: MCPeerID) {
        guard let items = try? JSONDecoder().decode([SharedScore].self, from: data), !items.isEmpty else { return }
        if let existing = pendingImport {
            pendingImport = PendingImport(fromName: peer.displayName, items: existing.items + items)
        } else {
            pendingImport = PendingImport(fromName: peer.displayName, items: items)
        }
        status = "收到 \(peer.displayName) 发来的 \(items.count) 首乐谱，等待你确认后导入"
    }

    /// 用户确认后，只导入勾选的乐谱（与曲库已有内容一致的自动跳过）
    func confirmImport(selectedIndices: [Int]) {
        guard let pending = pendingImport else { return }
        pendingImport = nil
        let chosen = selectedIndices.compactMap { pending.items.indices.contains($0) ? pending.items[$0] : nil }
        guard !chosen.isEmpty else {
            status = "未选择任何乐谱，未导入"
            return
        }
        var imported = 0
        var skipped = 0
        for item in chosen {
            let exists = ScoreLibrary.shared.scores.contains { score in
                guard score.title == item.title else { return false }
                let existingXML = (try? String(contentsOf: score.url, encoding: .utf8)) ?? ""
                return existingXML == item.xml
            }
            if exists {
                skipped += 1
                continue
            }
            if ScoreLibrary.shared.save(xml: item.xml, title: item.title) != nil {
                imported += 1
            }
        }
        receivedCount += imported
        if imported > 0 {
            status = "已从 \(pending.fromName) 接收 \(imported) 首乐谱" + (skipped > 0 ? "（跳过 \(skipped) 首重复）" : "")
        } else {
            status = "收到的 \(skipped) 首乐谱与曲库重复，已跳过"
        }
    }

    func declineImport() {
        guard let pending = pendingImport else { return }
        pendingImport = nil
        status = "已忽略来自 \(pending.fromName) 的 \(pending.items.count) 首乐谱"
    }
}

// MARK: - MultipeerConnectivity 回调

extension LibraryShareManager: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                                didReceiveInvitationFromPeer peerID: MCPeerID,
                                withContext context: Data?,
                                invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        Task { @MainActor in
            // 不自动接受：先记录邀请并弹出确认，由用户决定是否接受
            guard self.pendingInvitationHandler == nil, self.incomingRequest == nil else {
                invitationHandler(false, nil)
                return
            }
            self.pendingInvitationHandler = invitationHandler
            self.incomingRequest = IncomingLinkRequest(peerName: peerID.displayName)
            self.status = "\(peerID.displayName) 请求连接，等待你确认"
        }
    }
}

extension LibraryShareManager: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser,
                             foundPeer peerID: MCPeerID,
                             withDiscoveryInfo info: [String: String]?) {
        Task { @MainActor in
            if !self.peers.contains(peerID) {
                self.peers.append(peerID)
            }
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            self.peers.removeAll { $0 == peerID }
            self.connectedPeers.removeAll { $0 == peerID }
        }
    }
}

extension LibraryShareManager: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        Task { @MainActor in
            switch state {
            case .connected:
                if !self.connectedPeers.contains(peerID) {
                    self.connectedPeers.append(peerID)
                }
                // 只有用户明确选过乐谱要发给对方时才发送，不再自动把整份曲库发出去
                if let payload = self.pendingOutgoing.removeValue(forKey: peerID) {
                    self.send(payload, to: peerID)
                } else {
                    self.status = "已连接 \(peerID.displayName)，等待对方选择要分享的乐谱"
                }
            case .connecting:
                self.status = "正在连接 \(peerID.displayName)…"
            case .notConnected:
                self.connectedPeers.removeAll { $0 == peerID }
                if self.pendingOutgoing.removeValue(forKey: peerID) != nil {
                    self.status = "未能连接 \(peerID.displayName)（对方可能拒绝或超时）"
                } else if self.status.contains(peerID.displayName) {
                    self.status = "已断开 \(peerID.displayName)"
                }
            @unknown default:
                break
            }
        }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        Task { @MainActor in
            self.receive(data, from: peerID)
        }
    }

    nonisolated func session(_ session: MCSession, didReceive stream: InputStream,
                             withName streamName: String, fromPeer peerID: MCPeerID) {}

    nonisolated func session(_ session: MCSession,
                             didStartReceivingResourceWithName resourceName: String,
                             fromPeer peerID: MCPeerID, with progress: Progress) {}

    nonisolated func session(_ session: MCSession,
                             didFinishReceivingResourceWithName resourceName: String,
                             fromPeer peerID: MCPeerID,
                             at localURL: URL?, withError error: Error?) {}
}

// MARK: - 共享面板

struct LibraryShareView: View {
    @EnvironmentObject private var library: ScoreLibrary
    @StateObject private var manager = LibraryShareManager()
    @Environment(\.dismiss) private var dismiss
    @State private var pickerPeer: PeerSelection?

    private struct PeerSelection: Identifiable {
        let id = UUID()
        let peer: MCPeerID
    }

    var body: some View {
        NavigationStack {
            List {
                Section("本机") {
                    LabeledContent("设备名称", value: UIDevice.current.name)
                    LabeledContent("曲库", value: "\(library.scores.count) 首")
                }

                Section("附近的设备") {
                    Text("两台设备都打开本页并处于同一 Wi-Fi / 蓝牙附近。点“分享乐谱”选择要发送的曲目；对方接受连接并确认后才会导入曲库。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if manager.peers.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在搜索附近设备…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(manager.peers, id: \.self) { peer in
                            HStack {
                                Image(systemName: "iphone")
                                Text(peer.displayName)
                                    .lineLimit(1)
                                Spacer()
                                if manager.connectedPeers.contains(peer) {
                                    Text("已连接")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                                Button("分享乐谱") {
                                    pickerPeer = PeerSelection(peer: peer)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(library.scores.isEmpty)
                            }
                        }
                    }
                }

                Section("状态") {
                    Text(manager.status)
                        .font(.footnote)
                    if manager.receivedCount > 0 {
                        Text("本次已接收 \(manager.receivedCount) 首乐谱")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("共享曲库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { manager.start() }
            .onDisappear { manager.stop() }
            .sheet(item: $pickerPeer) { selection in
                ShareScorePicker(peerName: selection.peer.displayName, scores: library.scores) { ids in
                    manager.sendLibrary(to: selection.peer, scoreIDs: ids)
                }
            }
            .sheet(isPresented: Binding(get: { manager.pendingImport != nil },
                                         set: { presented in
                                             if !presented, manager.pendingImport != nil {
                                                 manager.declineImport()
                                             }
                                         })) {
                if let pending = manager.pendingImport {
                    IncomingScorePicker(pending: pending,
                                        onImport: { indices in manager.confirmImport(selectedIndices: indices) },
                                        onDecline: { manager.declineImport() })
                }
            }
            .alert("来自「\(manager.incomingRequest?.peerName ?? "")」的连接请求",
                   isPresented: Binding(get: { manager.incomingRequest != nil },
                                        set: { presented in
                                            if !presented, manager.incomingRequest != nil {
                                                manager.respondToInvitation(accept: false)
                                            }
                                        })) {
                Button("拒绝", role: .cancel) { manager.respondToInvitation(accept: false) }
                Button("接受") { manager.respondToInvitation(accept: true) }
            } message: {
                Text("接受后对方会选择要分享的乐谱发给你；收到后仍需你确认才会导入曲库。")
            }
        }
    }
}

/// 发送端：勾选要分享给某台设备的乐谱（默认全选，可只选部分）
private struct ShareScorePicker: View {
    let peerName: String
    let scores: [StoredScore]
    let onSend: (Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(scores) { score in
                        Button {
                            if selection.contains(score.id) {
                                selection.remove(score.id)
                            } else {
                                selection.insert(score.id)
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(score.title)
                                        .foregroundStyle(.primary)
                                    Text("\(score.measureCount) 小节 · \(score.noteCount) 个音")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: selection.contains(score.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selection.contains(score.id) ? Color.accentColor : Color.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("发给「\(peerName)」· 已选 \(selection.count)/\(scores.count) 首")
                }

                Section {
                    Button(selection.count == scores.count ? "取消全选" : "全选") {
                        selection = selection.count == scores.count ? [] : Set(scores.map(\.id))
                    }
                }
            }
            .navigationTitle("选择要分享的乐谱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送 \(selection.count) 首") {
                        let ids = selection
                        dismiss()
                        onSend(ids)
                    }
                    .disabled(selection.isEmpty)
                }
            }
            .onAppear {
                if selection.isEmpty {
                    selection = Set(scores.map(\.id))
                }
            }
        }
    }
}

/// 接收端：展示对方发来的乐谱，用户确认勾选后才导入曲库
private struct IncomingScorePicker: View {
    let pending: PendingImport
    let onImport: ([Int]) -> Void
    let onDecline: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<Int> = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(pending.items.enumerated()), id: \.offset) { index, item in
                        Button {
                            if selection.contains(index) {
                                selection.remove(index)
                            } else {
                                selection.insert(index)
                            }
                        } label: {
                            HStack {
                                Text(item.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: selection.contains(index) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selection.contains(index) ? Color.accentColor : Color.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("来自「\(pending.fromName)」· 已选 \(selection.count)/\(pending.items.count) 首")
                } footer: {
                    Text("确认后才会写入本机曲库；与曲库已有内容一致的乐谱会自动跳过。")
                }

                Section {
                    Button(role: .destructive) {
                        onDecline()
                        dismiss()
                    } label: {
                        Text("全部忽略")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .navigationTitle("收到乐谱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("忽略") {
                        onDecline()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入 \(selection.count) 首") {
                        onImport(Array(selection).sorted())
                        dismiss()
                    }
                    .disabled(selection.isEmpty)
                }
            }
            .onAppear {
                if selection.isEmpty {
                    selection = Set(pending.items.indices)
                }
            }
        }
    }
}
