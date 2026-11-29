import SwiftUI

struct ServerConnectView: View {
    @EnvironmentObject var store: AppStore
    @StateObject private var discovery = ServerDiscovery()
    @State private var manualAddress: String = ""
    @State private var isConnecting: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 8) {
                        Image(systemName: "play.rectangle.on.rectangle.fill")
                            .font(.system(size: 36, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 74, height: 74)
                            .liquidGlass(cornerRadius: 24, tint: .blue.opacity(0.28))

                        Text("连接 TikTokLAN 电脑服务端")
                            .font(.system(size: 19, weight: .bold))
                        Text("支持局域网自动发现 · 本地视频与 Rclone 网盘原画直出")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .padding(.top, 14)

                    // Auto-discovered Bonjour Servers
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("局域网自动发现", systemImage: "bonjour")
                                .font(.system(size: 13, weight: .bold))
                            Spacer()
                            if discovery.isSearching {
                                ProgressView().controlSize(.small)
                            }
                            Button("重新搜索") {
                                discovery.startSearching()
                            }
                            .font(.system(size: 12, weight: .semibold))
                        }

                        if discovery.servers.isEmpty {
                            Text("正在同一 Wi-Fi 下搜索 TikTokLAN 服务端...")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.vertical, 8)
                        } else {
                            ForEach(discovery.servers) { srv in
                                Button {
                                    connectTo(url: srv.baseURL, name: srv.name)
                                } label: {
                                    HStack {
                                        Image(systemName: "desktopcomputer")
                                            .font(.system(size: 18))
                                            .foregroundStyle(.cyan)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(srv.name)
                                                .font(.system(size: 14, weight: .bold))
                                                .foregroundStyle(.white)
                                            Text(srv.baseURL)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.white.opacity(0.65))
                                        }
                                        Spacer()
                                        Text("连接")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.cyan)
                                    }
                                    .padding(12)
                                    .background(RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.08)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.06), borderOpacity: 0.16)

                    // Manual IP Entry
                    VStack(alignment: .leading, spacing: 10) {
                        Label("手动输入地址", systemImage: "network")
                            .font(.system(size: 13, weight: .bold))

                        TextField("例如 192.168.1.100:25251", text: $manualAddress)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)

                        Button {
                            connectTo(url: manualAddress, name: "")
                        } label: {
                            HStack {
                                if isConnecting { ProgressView().tint(.white) }
                                Text(isConnecting ? "连接中..." : "连接服务端")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isConnecting || manualAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.06), borderOpacity: 0.16)
                }
                .padding(.horizontal, 16)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if store.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") { store.showServerConnect = false }
                    }
                }
            }
            .onAppear {
                manualAddress = store.serverURL
                discovery.startSearching()
            }
            .onDisappear {
                discovery.stopSearching()
            }
        }
    }

    private func connectTo(url: String, name: String) {
        isConnecting = true
        Task {
            _ = await store.connect(to: url, name: name)
            isConnecting = false
        }
    }
}
