import SwiftUI

/// Standalone sheet wrapper for managing Mobile Direct Cloud accounts & folder selections.
struct DirectCloudSetupSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                DirectCloudManagerSection(onEnterDirectCloud: {
                    dismiss()
                })
                .environmentObject(store)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("外网直连网盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        store.showDirectCloudSetup = false
                        dismiss()
                    }
                    .font(.system(size: 14, weight: .semibold))
                }
            }
        }
    }
}

/// Reusable Direct Cloud Manager section (embeddable in ControlSheet Sources tab or DirectCloudSetupSheet).
struct DirectCloudManagerSection: View {
    @EnvironmentObject var store: AppStore
    var onEnterDirectCloud: (() -> Void)? = nil

    @State private var isImportingLAN: Bool = false
    @State private var importFeedback: String = ""
    @State private var testingAccountId: String? = nil
    @State private var showAddGoogleSheet: Bool = false
    @State private var showAddWebDAVSheet: Bool = false
    @State private var browsingAccount: DirectCloudAccount? = nil

    var body: some View {
        VStack(spacing: 14) {
            // Live scanning banner when Direct Cloud is actively scanning
            if store.isDirectScanning && !store.directScanStatus.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small).tint(.cyan)
                    Text(store.directScanStatus)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.cyan)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(12)
                .sheetCardStyle(cornerRadius: 16, tint: .cyan.opacity(0.16), borderOpacity: 0.32)
            }

            // 1-Tap LAN PC Import Banner (only shown when connected to LAN PC!)
            if store.activeRoute == .lan && store.isConnected {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("从电脑一键导入网盘凭证")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                            Text("直接读取电脑 rclone.conf 中的 Google Drive / WebDAV，免手动输入长 Token")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }

                    Button {
                        isImportingLAN = true
                        importFeedback = ""
                        Task {
                            let res = await store.importDirectAccountsFromLANPC()
                            importFeedback = res.message
                            isImportingLAN = false
                        }
                    } label: {
                        HStack {
                            if isImportingLAN { ProgressView().tint(.white).controlSize(.small) }
                            Image(systemName: "bolt.horizontal.icloud.fill")
                            Text(isImportingLAN ? "正在从局域网电脑读取..." : "一键导入电脑 rclone.conf 凭证")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .disabled(isImportingLAN)

                    if !importFeedback.isEmpty {
                        Text(importFeedback)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.cyan)
                    }
                }
                .padding(14)
                .sheetCardStyle(cornerRadius: 20, tint: .cyan.opacity(0.12), borderOpacity: 0.28)
            }

            // Accounts Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("直连网盘账号", systemImage: "externaldrive.badge.icloud")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Text("\(store.directAccounts.count) 个")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }

                if store.directAccounts.isEmpty {
                    Text("尚未添加外网直连账号。在局域网内可点击上方一键导入电脑 rclone.conf，或直接手动添加 Google Drive / 123网盘 WebDAV。")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.58))
                        .padding(.vertical, 4)
                } else {
                    ForEach(store.directAccounts) { acc in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Image(systemName: acc.kind.iconName)
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(acc.kind == .googleDrive ? .blue : .orange)
                                    .frame(width: 28)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(acc.name)
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(.white)
                                    Text(acc.subtitleText)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.white.opacity(0.58))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                            }

                            HStack(spacing: 8) {
                                Button {
                                    browsingAccount = acc
                                } label: {
                                    Label("选文件夹", systemImage: "folder.badge.plus")
                                        .font(.system(size: 11, weight: .bold))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button {
                                    testingAccountId = acc.id
                                    Task {
                                        let res = await DirectCloudClient.shared.testAccount(acc)
                                        testingAccountId = nil
                                        store.showToast(res.ok ? "\(acc.name)：\(res.message)" : "\(acc.name)失败：\(res.message)")
                                    }
                                } label: {
                                    if testingAccountId == acc.id {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text("测试连接")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(testingAccountId == acc.id)

                                Spacer()

                                Button(role: .destructive) {
                                    store.removeDirectAccount(id: acc.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.06)))
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        showAddGoogleSheet = true
                    } label: {
                        Label("添加 Google Drive", systemImage: "plus.circle.fill")
                            .font(.system(size: 12, weight: .bold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.blue)
                    .controlSize(.small)

                    Button {
                        showAddWebDAVSheet = true
                    } label: {
                        Label("添加 WebDAV", systemImage: "plus.circle.fill")
                            .font(.system(size: 12, weight: .bold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .controlSize(.small)
                }
            }
            .padding(14)
            .sheetCardStyle(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.16)

            // Pinned Playable Folders Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("外网播放目录（按需选定，保护手机性能）", systemImage: "folder.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    if !store.directFolders.isEmpty {
                        Button("刷新缓存") {
                            Task {
                                _ = await store.enterDirectCloudMode(forceRescan: true, showResultToast: true)
                            }
                        }
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.cyan)
                    }
                }

                if store.directFolders.isEmpty {
                    Text("请点击上方账号的「选文件夹」挑选外网常看的目录（如合集/剧集文件夹），避免在手机端扫描数万个文件。")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.58))
                        .padding(.vertical, 4)
                } else {
                    ForEach(store.directFolders) { folder in
                        let accName = store.directAccounts.first(where: { $0.id == folder.accountId })?.name ?? "网盘"
                        HStack(spacing: 10) {
                            Button {
                                store.toggleDirectFolder(id: folder.id)
                            } label: {
                                Image(systemName: folder.enabled ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(folder.enabled ? .cyan : .white.opacity(0.35))
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(folder.name)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(folder.enabled ? .white : .white.opacity(0.5))
                                    .lineLimit(1)
                                Text("\(accName) · \(folder.folderIdOrPath.isEmpty ? "根目录" : folder.folderIdOrPath)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.5))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer()

                            Button {
                                store.removeDirectFolder(id: folder.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.06)))
                    }
                }

                Text("在家连接局域网时，直连网盘完全休眠零开销；外出切到蜂窝或无电脑 Wi-Fi 时自动进入直连模式并优先读取本地磁盘缓存秒开。")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.48))

                if store.hasReadyDirectCloud {
                    Button {
                        Task {
                            store.routePreference = .forceDirectCloud
                            let ok = await store.enterDirectCloudMode(forceRescan: false, showResultToast: true)
                            if ok {
                                store.showControlSheet = false
                                store.showDirectCloudSetup = false
                                store.showServerConnect = false
                                onEnterDirectCloud?()
                            }
                        }
                    } label: {
                        HStack {
                            if store.isDirectScanning { ProgressView().tint(.white).controlSize(.small) }
                            Image(systemName: "play.circle.fill")
                            Text(store.activeRoute == .directCloud ? "重新加载直连播放列表" : "立即切换到外网直连网盘开刷")
                                .font(.system(size: 14, weight: .bold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(store.isDirectScanning)
                }
            }
            .padding(14)
            .sheetCardStyle(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.16)
        }
        .sheet(isPresented: $showAddGoogleSheet) {
            AddGoogleDriveAccountSheet()
                .environmentObject(store)
        }
        .sheet(isPresented: $showAddWebDAVSheet) {
            AddWebDAVAccountSheet()
                .environmentObject(store)
        }
        .sheet(item: $browsingAccount) { acc in
            DirectCloudFolderBrowserSheet(account: acc)
                .environmentObject(store)
        }
    }
}

// MARK: - On-Demand Folder Browser Sheet (Never Crawls Full Drive!)

private struct DirectCloudFolderBrowserSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let account: DirectCloudAccount

    @State private var stack: [(id: String, name: String)] = []
    @State private var items: [DirectCloudBrowseItem] = []
    @State private var selectedDirs: [String: String] = [:] // folderIdOrPath -> displayName (persists across subfolders!)
    @State private var isLoading: Bool = false
    @State private var errorMsg: String = ""

    private var currentId: String { stack.last?.id ?? "" }
    private var currentName: String { stack.last?.name ?? account.name }

    private var existingIds: Set<String> {
        Set(store.directFolders.filter { $0.accountId == account.id }.map(\.folderIdOrPath))
    }

    private var selectableInPage: [DirectCloudBrowseItem] {
        let existing = existingIds
        return items.filter { !existing.contains($0.id) }
    }

    private var allSelectableInPageChecked: Bool {
        let cands = selectableInPage
        return !cands.isEmpty && cands.allSatisfy { selectedDirs[$0.id] != nil }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                // Breadcrumb + Select All in Page bar
                HStack(spacing: 8) {
                    if !stack.isEmpty {
                        Button {
                            stack.removeLast()
                            loadCurrent()
                        } label: {
                            Label("上一级", systemImage: "chevron.left")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text(stack.isEmpty ? "\(account.name) 根目录" : stack.map(\.name).joined(separator: " / "))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()

                    if !selectableInPage.isEmpty {
                        Button(allSelectableInPageChecked ? "取消本页" : "全选本页") {
                            Haptics.selection()
                            let cands = selectableInPage
                            if allSelectableInPageChecked {
                                for d in cands { selectedDirs.removeValue(forKey: d.id) }
                            } else {
                                for d in cands { selectedDirs[d.id] = d.name }
                            }
                        }
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.cyan)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                if isLoading {
                    Spacer()
                    ProgressView("正在加载目录...")
                        .tint(.white)
                    Spacer()
                } else if !errorMsg.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.orange)
                        Text(errorMsg)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button("重试") { loadCurrent() }
                            .buttonStyle(.bordered)
                    }
                    Spacer()
                } else if items.isEmpty {
                    Spacer()
                    Text("此目录下没有子文件夹，可直接点击下方按钮添加当前目录")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.58))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Spacer()
                } else {
                    let existing = existingIds
                    List(items) { dir in
                        let alreadyAdded = existing.contains(dir.id)
                        let isChecked = selectedDirs[dir.id] != nil

                        HStack(spacing: 12) {
                            // Multi-select checkbox (does NOT navigate)
                            Button {
                                guard !alreadyAdded else { return }
                                Haptics.selection()
                                if isChecked {
                                    selectedDirs.removeValue(forKey: dir.id)
                                } else {
                                    selectedDirs[dir.id] = dir.name
                                }
                            } label: {
                                Image(systemName: alreadyAdded ? "checkmark.circle.fill" : (isChecked ? "checkmark.circle.fill" : "circle"))
                                    .font(.system(size: 22))
                                    .foregroundStyle(alreadyAdded ? .green.opacity(0.7) : (isChecked ? .cyan : .white.opacity(0.45)))
                                    .frame(width: 30, height: 30)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(alreadyAdded)

                            // Tap folder name to drill into subfolders
                            Button {
                                stack.append((dir.id, dir.name))
                                loadCurrent()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(isChecked ? .cyan : .blue.opacity(0.85))
                                    Text(dir.name)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Spacer()
                                    if alreadyAdded {
                                        Text("已添加")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.green)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(.green.opacity(0.16)))
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.4))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .listRowBackground(isChecked ? Color.cyan.opacity(0.12) : Color.white.opacity(0.06))
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }

                // Persistent Bottom Action Bar (Batch Add Selected OR Add Current Dir)
                VStack(spacing: 8) {
                    Divider().opacity(0.25)
                    if !selectedDirs.isEmpty {
                        HStack(spacing: 10) {
                            Button("清空(\(selectedDirs.count))") {
                                Haptics.light()
                                selectedDirs.removeAll()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)

                            Button {
                                Haptics.success()
                                let batch = selectedDirs
                                    .map { (idOrPath: $0.key, name: $0.value) }
                                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                                _ = store.addDirectFolders(accountId: account.id, folders: batch)
                                dismiss()
                            } label: {
                                Label("批量添加已选的 \(selectedDirs.count) 个目录", systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 14, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                        }
                    } else {
                        Button {
                            Haptics.success()
                            let targetId = currentId
                            let targetName = stack.isEmpty ? "\(account.name)（全部）" : currentName
                            store.addDirectFolder(accountId: account.id, name: targetName, folderIdOrPath: targetId)
                            dismiss()
                        } label: {
                            Label(
                                stack.isEmpty ? "直接添加根目录（或勾选上方多个子目录）" : "添加当前目录「\(currentName)」",
                                systemImage: "folder.badge.plus"
                            )
                            .font(.system(size: 13, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("选择播放目录（支持多选）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { loadCurrent() }
        }
    }

    private func loadCurrent() {
        isLoading = true
        errorMsg = ""
        let target = currentId
        Task {
            do {
                let list = try await DirectCloudClient.shared.browseFolders(account: account, parentIdOrPath: target)
                items = list
            } catch {
                errorMsg = error.localizedDescription
                items = []
            }
            isLoading = false
        }
    }
}

// MARK: - Add Google Drive Account Sheet (Manual or Paste rclone.conf)

private struct AddGoogleDriveAccountSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var pasteSnippet: String = ""
    @State private var name: String = "gdrive"
    @State private var clientId: String = ""
    @State private var clientSecret: String = ""
    @State private var refreshToken: String = ""
    @State private var rootFolderId: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("方式一：直接粘贴 rclone.conf 片段（推荐）") {
                    TextEditor(text: $pasteSnippet)
                        .frame(minHeight: 110)
                        .font(.system(size: 11, design: .monospaced))
                    Button("解析并保存粘贴内容") {
                        let parsed = DirectCloudClient.parseRcloneConfSnippet(pasteSnippet)
                        if parsed.isEmpty {
                            store.showToast("未识别到有效的 [drive] 或 [webdav] 配置")
                        } else {
                            for acc in parsed { store.saveDirectAccount(acc) }
                            store.showToast("已解析保存 \(parsed.count) 个网盘账号")
                            dismiss()
                        }
                    }
                    .disabled(pasteSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Section("方式二：手动填写 Google Drive OAuth2 凭证") {
                    TextField("显示名称（如 gdrive）", text: $name)
                    TextField("client_id", text: $clientId)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("client_secret", text: $clientSecret)
                    SecureField("refresh_token（已发布应用长期有效）", text: $refreshToken)
                    TextField("root_folder_id（可选）", text: $rootFolderId)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    Button("保存 Google Drive 账号") {
                        let acc = DirectCloudAccount(
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "gdrive" : name.trimmingCharacters(in: .whitespacesAndNewlines),
                            kind: .googleDrive,
                            clientId: clientId.trimmingCharacters(in: .whitespacesAndNewlines),
                            clientSecret: clientSecret.trimmingCharacters(in: .whitespacesAndNewlines),
                            refreshToken: refreshToken.trimmingCharacters(in: .whitespacesAndNewlines),
                            rootFolderId: rootFolderId.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                        store.saveDirectAccount(acc)
                        store.showToast("已保存 \(acc.name)")
                        dismiss()
                    }
                    .disabled(refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("添加 Google Drive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Add WebDAV Account Sheet (123网盘 / OpenList)

private struct AddWebDAVAccountSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = "123网盘"
    @State private var webdavURL: String = "https://webdav.123pan.cn/webdav"
    @State private var username: String = ""
    @State private var password: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("123网盘官方 WebDAV 或 OpenList WebDAV") {
                    TextField("显示名称（如 123网盘）", text: $name)
                    TextField("WebDAV 地址", text: $webdavURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("账号 / 邮箱 / 手机号", text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("WebDAV 应用密码", text: $password)
                }

                Section {
                    Button("保存 WebDAV 账号") {
                        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let acc = DirectCloudAccount(
                            name: cleanName.isEmpty ? "WebDAV" : cleanName,
                            kind: .webdav,
                            webdavURL: webdavURL.trimmingCharacters(in: .whitespacesAndNewlines),
                            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                            password: password
                        )
                        store.saveDirectAccount(acc)
                        store.showToast("已保存 \(acc.name)")
                        dismiss()
                    }
                    .disabled(webdavURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text("支持 123网盘官方 WebDAV（https://webdav.123pan.cn/webdav）以及任意自建 OpenList / Alist WebDAV 服务。")
                }
            }
            .navigationTitle("添加 WebDAV 网盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
