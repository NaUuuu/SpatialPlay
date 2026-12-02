import SwiftUI

struct ServerConnectView: View {
    @EnvironmentObject var store: AppStore
    @StateObject private var discovery = ServerDiscovery()
    @State private var lanAddress: String = ""
    @State private var remoteAddress: String = ""
    @State private var isConnecting: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 8) {
                        Image(systemName: "play.rectangle.on.rectangle.fill")
                            .font(.system(size: 36, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 72, height: 72)
                            .liquidGlass(cornerRadius: 24, tint: .blue.opacity(0.28))

                        Text("连接 TikTokLAN 电脑服务端")
                            .font(.system(size: 19, weight: .bold))
                        Text("局域网原画直连 · 外出自动切换 FRP 外网流畅模式")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .padding(.top, 10)

                    // Auto-discovered LAN Servers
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
                            Text("同一 Wi-Fi 下自动搜索电脑端；在外网可直接填写下方 FRP 地址")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.vertical, 6)
                        } else {
                            ForEach(discovery.servers) { srv in
                                Button {
                                    lanAddress = srv.baseURL
                                    connectDirectLAN(url: srv.baseURL, name: srv.name)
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
                                        Text("直连")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(.cyan)
                                    }
                                    .padding(11)
                                    .background(RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.08)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.06), borderOpacity: 0.16)

                    // Dual LAN + Remote FRP Addresses & Route Selector
                    VStack(alignment: .leading, spacing: 12) {
                        Label("双线路地址配置（局域网 + 外网 FRP）", systemImage: "network")
                            .font(.system(size: 13, weight: .bold))

                        VStack(alignment: .leading, spacing: 4) {
                            Text("局域网地址（家内优先 · 原画直出）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.cyan)
                            TextField("例如 192.168.1.100:25251", text: $lanAddress)
                                .textFieldStyle(.roundedBorder)
                                .keyboardType(.URL)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("外网 FRP 地址（外出自动切换 · 可选）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.orange)
                            TextField("例如 https://video.example.com 或 http://vps:端口", text: $remoteAddress)
                                .textFieldStyle(.roundedBorder)
                                .keyboardType(.URL)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("线路选择模式")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.75))
                            Picker("线路模式", selection: $store.routePreference) {
                                ForEach(RoutePreference.allCases) { pref in
                                    Text(pref.title).tag(pref)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("外网默认画质（适配 50M 家宽上行）")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.75))
                                Spacer()
                                Text(store.remoteQuality.title)
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.orange)
                            }
                            Picker("外网画质", selection: $store.remoteQuality) {
                                ForEach(RemoteQualityPreset.allCases) { preset in
                                    Text(preset.shortTitle).tag(preset)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        Button {
                            saveAndConnect()
                        } label: {
                            HStack {
                                if isConnecting { ProgressView().tint(.white) }
                                Text(isConnecting ? "智能测速连接中..." : "保存并智能连接")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isConnecting || (lanAddress.trimmingCharacters(in: .whitespaces).isEmpty && remoteAddress.trimmingCharacters(in: .whitespaces).isEmpty))
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.06), borderOpacity: 0.16)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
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
                lanAddress = store.lanServerURL.isEmpty ? store.serverURL : store.lanServerURL
                remoteAddress = store.remoteServerURL
                discovery.startSearching()
            }
            .onDisappear {
                discovery.stopSearching()
            }
        }
    }

    private func connectDirectLAN(url: String, name: String) {
        isConnecting = true
        Task {
            store.remoteServerURL = APIClient.normalize(remoteAddress)
            _ = await store.connect(to: url, name: name, asRoute: .lan)
            isConnecting = false
        }
    }

    private func saveAndConnect() {
        isConnecting = true
        Task {
            _ = await store.saveServerAddresses(lan: lanAddress, remote: remoteAddress)
            isConnecting = false
        }
    }
}
