import SwiftUI

struct ServerConnectView: View {
    @EnvironmentObject var store: AppStore
    @StateObject private var discovery = ServerDiscovery()
    @State private var lanAddress: String = ""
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

                        Text("连接 TikTokLAN / 直连网盘")
                            .font(.system(size: 19, weight: .bold))
                        Text("在家自动连局域网电脑 · 外出自动切手机直连网盘")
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
                            Text("同一 Wi-Fi 下自动发现电脑端 TikTokLAN；外出无电脑时可使用下方「手机直连网盘」")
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

                    // LAN Address & Adaptive Route Picker
                    VStack(alignment: .leading, spacing: 12) {
                        Label("局域网电脑端配置（家内优先 · 原画直出）", systemImage: "network")
                            .font(.system(size: 13, weight: .bold))

                        TextField("例如 192.168.1.100:25251", text: $lanAddress)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("线路自动识别模式")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.75))
                            Picker("线路模式", selection: $store.routePreference) {
                                ForEach(RoutePreference.allCases) { pref in
                                    Text(pref.title).tag(pref)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        Button {
                            saveAndConnect()
                        } label: {
                            HStack {
                                if isConnecting { ProgressView().tint(.white) }
                                Text(isConnecting ? "智能识别连接中..." : "保存并智能连接")
                                    .font(.system(size: 15, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isConnecting || (lanAddress.trimmingCharacters(in: .whitespaces).isEmpty && !store.hasReadyDirectCloud))
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .white.opacity(0.06), borderOpacity: 0.16)

                    // Direct Cloud Mode Card (Google Drive + 123/OpenList WebDAV)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("外网直连网盘（免电脑 · 免公网服务器）", systemImage: "icloud.and.arrow.down.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.orange)
                            Spacer()
                            Text("\(store.directAccounts.count) 账号 · \(store.directFolders.filter(\.enabled).count) 目录")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.6))
                        }

                        Text("支持 Google Drive API 直连与 123网盘 / OpenList WebDAV。在家局域网内零开销休眠，外出自动接管播放。")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.62))

                        HStack(spacing: 10) {
                            Button {
                                store.showDirectCloudSetup = true
                            } label: {
                                Label("管理直连网盘", systemImage: "slider.horizontal.3")
                                    .font(.system(size: 13, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)

                            if store.hasReadyDirectCloud {
                                Button {
                                    isConnecting = true
                                    Task {
                                        store.routePreference = .forceDirectCloud
                                        _ = await store.enterDirectCloudMode(forceRescan: false, showResultToast: true)
                                        isConnecting = false
                                    }
                                } label: {
                                    Label("直接进入直连", systemImage: "play.fill")
                                        .font(.system(size: 13, weight: .bold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .disabled(isConnecting)
                            }
                        }
                    }
                    .padding(14)
                    .liquidGlass(cornerRadius: 20, tint: .orange.opacity(0.10), borderOpacity: 0.24)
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
                discovery.startSearching()
            }
            .onDisappear {
                discovery.stopSearching()
            }
            .sheet(isPresented: $store.showDirectCloudSetup) {
                DirectCloudSetupSheet()
                    .environmentObject(store)
            }
        }
    }

    private func connectDirectLAN(url: String, name: String) {
        isConnecting = true
        Task {
            _ = await store.connect(to: url, name: name)
            isConnecting = false
        }
    }

    private func saveAndConnect() {
        isConnecting = true
        Task {
            _ = await store.saveLANAddress(lanAddress)
            isConnecting = false
        }
    }
}
