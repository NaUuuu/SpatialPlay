import SwiftUI

struct RcloneManagerView: View {
    @EnvironmentObject var store: AppStore

    // Config form state
    @State private var editingConfigID: String = ""
    @State private var cfgName: String = ""
    @State private var cfgConfPath: String = ""
    @State private var cfgExePath: String = ""
    @State private var cfgProxy: String = ""
    @State private var detectedConfs: [String] = []
    @State private var isSaving: Bool = false

    // Cloud browser state
    @State private var browsingConfig: RcloneConfig? = nil
    @State private var remotes: [RcloneRemoteInfo] = []
    @State private var selectedRemote: String = ""
    @State private var currentPath: String = ""
    @State private var entries: [RcloneBrowseEntry] = []
    @State private var selectedPaths: [String: String] = [:] // remotePath -> displayName
    @State private var isBatchAdding: Bool = false
    @State private var isBrowsing: Bool = false
    @State private var browseError: String? = nil

    var body: some View {
        VStack(spacing: 14) {
            // Section 1: Rclone Configs with Independent Per-Config Proxy
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Rclone 网盘配置（独立代理）", systemImage: "icloud.and.arrow.down")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.86))
                    Spacer()
                    Button("探测本机配置") {
                        Task { await detectConfs() }
                    }
                    .font(.system(size: 12, weight: .semibold))
                }

                if !detectedConfs.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(detectedConfs, id: \.self) { p in
                                Button {
                                    cfgConfPath = p
                                    if cfgName.isEmpty {
                                        let base = (p as NSString).lastPathComponent
                                        cfgName = base.replacingOccurrences(of: ".conf", with: "")
                                    }
                                } label: {
                                    Text((p as NSString).lastPathComponent)
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                }

                VStack(spacing: 8) {
                    TextField("配置名称 (如: 海外GDrive / 阿里直连)", text: $cfgName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    TextField("rclone.conf 路径 (如 C:\\rclone\\rclone.conf)", text: $cfgConfPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("专属本地代理 (留空=直连，如 http://127.0.0.1:7890)", text: $cfgProxy)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("可选: 指定 rclone.exe 路径 (留空自动识别)", text: $cfgExePath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    HStack {
                        if !editingConfigID.isEmpty {
                            Button("取消编辑") { resetForm() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        Spacer()
                        Button(editingConfigID.isEmpty ? "添加 Rclone 配置" : "保存配置与代理") {
                            Task { await saveConfig() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isSaving || cfgConfPath.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                if !store.rcloneConfigs.isEmpty {
                    Divider().opacity(0.2)
                    ForEach(store.rcloneConfigs) { cfg in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(cfg.name)
                                    .font(.system(size: 13, weight: .bold))
                                Text(cfg.proxy.isEmpty ? "直连" : "代理: \(cfg.proxy)")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(cfg.proxy.isEmpty ? .white.opacity(0.7) : .green)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(.white.opacity(0.10)))
                                Spacer()
                            }
                            Text(cfg.configPath)
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                                .truncationMode(.middle)

                            HStack(spacing: 8) {
                                Button("浏览并选择目录") {
                                    Task { await openBrowser(for: cfg) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)

                                Button("改代理/路径") {
                                    editingConfigID = cfg.id
                                    cfgName = cfg.name
                                    cfgConfPath = cfg.configPath
                                    cfgExePath = cfg.rcloneExe
                                    cfgProxy = cfg.proxy
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)

                                Spacer()

                                Button("删除", role: .destructive) {
                                    Task { await deleteConfig(cfg.id) }
                                }
                                .font(.system(size: 11, weight: .semibold))
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.06)))
                    }
                }

                // Inline Cloud Folder Browser
                if let activeCfg = browsingConfig {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("浏览 · \(activeCfg.name)")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.cyan)
                            Spacer()
                            Button("收起") { browsingConfig = nil }
                                .font(.system(size: 11, weight: .semibold))
                        }

                        if !remotes.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(remotes) { r in
                                        Button {
                                            selectedRemote = r.name
                                            currentPath = ""
                                            selectedPaths.removeAll()
                                            Task { await loadDir("") }
                                        } label: {
                                            Text(r.type.isEmpty ? r.name : "\(r.name) (\(r.type))")
                                                .font(.system(size: 11, weight: .semibold))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(selectedRemote == r.name ? .blue : .gray.opacity(0.35))
                                        .controlSize(.mini)
                                    }
                                }
                            }
                        }

                        HStack {
                            Text("\(selectedRemote):/\(currentPath)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.8))
                                .lineLimit(1)
                                .truncationMode(.head)
                            Spacer()
                            if !currentPath.isEmpty {
                                Button("上级") {
                                    var comps = currentPath.split(separator: "/").map(String.init)
                                    comps.removeLast()
                                    Task { await loadDir(comps.joined(separator: "/")) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            Button("添加此目录") {
                                Task { await addSource(path: currentPath) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(selectedRemote.isEmpty)
                        }

                        if isBrowsing {
                            ProgressView("正在读取网盘目录...")
                                .font(.system(size: 12))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        } else if let err = browseError {
                            Text(err)
                                .font(.system(size: 11))
                                .foregroundStyle(.red.opacity(0.9))
                        } else if entries.isEmpty {
                            Text("当前目录无下级子文件夹，可直接点击上方「添加此目录」")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.vertical, 6)
                        } else {
                            let existingPaths = Set(
                                store.rcloneSources
                                    .filter { $0.configId == activeCfg.id && $0.remote == selectedRemote }
                                    .map { $0.remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
                            )
                            let selectable = entries.filter { !existingPaths.contains($0.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) }
                            let allChecked = !selectable.isEmpty && selectable.allSatisfy { selectedPaths[$0.path] != nil }

                            if !selectable.isEmpty || !selectedPaths.isEmpty {
                                HStack(spacing: 8) {
                                    if !selectable.isEmpty {
                                        Button(allChecked ? "取消本页" : "全选本页") {
                                            Haptics.selection()
                                            if allChecked {
                                                for e in selectable { selectedPaths.removeValue(forKey: e.path) }
                                            } else {
                                                for e in selectable { selectedPaths[e.path] = e.name }
                                            }
                                        }
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.cyan)
                                    }
                                    Spacer()
                                    if !selectedPaths.isEmpty {
                                        Button("清空") {
                                            selectedPaths.removeAll()
                                        }
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.65))

                                        Button {
                                            Task { await addSelectedSources() }
                                        } label: {
                                            Text(isBatchAdding ? "添加中..." : "批量添加(\(selectedPaths.count))")
                                                .font(.system(size: 11, weight: .bold))
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(.cyan)
                                        .controlSize(.mini)
                                        .disabled(isBatchAdding)
                                    }
                                }
                            }

                            ForEach(entries) { entry in
                                let normPath = entry.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                                let alreadyAdded = existingPaths.contains(normPath)
                                let isChecked = selectedPaths[entry.path] != nil
                                HStack(spacing: 8) {
                                    Button {
                                        guard !alreadyAdded else { return }
                                        Haptics.selection()
                                        if isChecked {
                                            selectedPaths.removeValue(forKey: entry.path)
                                        } else {
                                            selectedPaths[entry.path] = entry.name
                                        }
                                    } label: {
                                        Image(systemName: alreadyAdded ? "checkmark.circle.fill" : (isChecked ? "checkmark.circle.fill" : "circle"))
                                            .font(.system(size: 18))
                                            .foregroundStyle(alreadyAdded ? .green.opacity(0.75) : (isChecked ? .cyan : .white.opacity(0.42)))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(alreadyAdded)

                                    Button {
                                        Task { await loadDir(entry.path) }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: "folder.fill")
                                                .foregroundStyle(.cyan)
                                            Text(entry.name)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if alreadyAdded {
                                        Text("已选用")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.green)
                                    } else {
                                        Button("选用") {
                                            Task { await addSource(path: entry.path, customLabel: "\(activeCfg.name) · \(entry.name)") }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 10).fill(isChecked ? Color.cyan.opacity(0.14) : Color.white.opacity(0.06)))
                            }
                        }
                    }
                    .padding(11)
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(.black.opacity(0.35))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.cyan.opacity(0.35), lineWidth: 0.8))
                    )
                }
            }
            .padding(14)
            .sheetCardStyle(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.16)

            // Section 2: Selected Cloud Directories
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("已选网盘视频目录", systemImage: "icloud.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.86))
                    Spacer()
                    Button("刷新网盘视频") {
                        Task {
                            store.showToast("正在扫描网盘视频...")
                            try? await store.api.rescanRclone()
                            await store.refreshVideos(resetFeed: false, quick: true)
                            store.showToast("网盘视频已更新")
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                }

                if store.rcloneSources.isEmpty {
                    Text("尚未选择网盘视频目录")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
                } else {
                    ForEach(store.rcloneSources) { src in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(src.label)
                                    .font(.system(size: 12, weight: .semibold))
                                Text("\(src.remote):/\(src.remotePath)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                            Spacer()
                            Button("移除") {
                                Task {
                                    _ = try? await store.api.removeRcloneSource(id: src.id)
                                    try? await Task.sleep(nanoseconds: 500_000_000)
                                    await store.refreshVideos(resetFeed: false, quick: true)
                                }
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.red.opacity(0.9))
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.06)))
                    }
                }
            }
            .padding(14)
            .sheetCardStyle(cornerRadius: 20, tint: .white.opacity(0.07), borderOpacity: 0.16)
        }
    }

    private func resetForm() {
        editingConfigID = ""
        cfgName = ""
        cfgConfPath = ""
        cfgExePath = ""
        cfgProxy = ""
    }

    private func detectConfs() async {
        do {
            let res = try await store.api.detectRclone()
            detectedConfs = res.detectedConfs ?? []
            if detectedConfs.isEmpty {
                store.showToast(res.hasRclone ? "已识别 rclone.exe，请手动填入 .conf 路径" : "未探测到 rclone.exe")
            }
        } catch {
            store.showToast("探测失败")
        }
    }

    private func saveConfig() async {
        isSaving = true
        defer { isSaving = false }
        let action = editingConfigID.isEmpty ? "add" : "update"
        do {
            let res = try await store.api.saveRcloneConfig(
                action: action,
                id: editingConfigID,
                name: cfgName,
                rcloneExe: cfgExePath,
                configPath: cfgConfPath,
                proxy: cfgProxy
            )
            if res.ok == true {
                store.rcloneConfigs = res.configs ?? store.rcloneConfigs
                resetForm()
                store.showToast(action == "add" ? "已添加 Rclone 配置" : "配置与代理已更新")
            } else {
                store.showToast(res.error ?? "保存失败")
            }
        } catch {
            store.showToast("保存请求失败")
        }
    }

    private func deleteConfig(_ id: String) async {
        do {
            let res = try await store.api.deleteRcloneConfig(id: id)
            if res.ok == true {
                store.rcloneConfigs = res.configs ?? []
                store.rcloneSources = res.sources ?? []
                if browsingConfig?.id == id { browsingConfig = nil }
                await store.refreshVideos(resetFeed: false, quick: true)
                store.showToast("已删除 Rclone 配置")
            }
        } catch {}
    }

    private func openBrowser(for cfg: RcloneConfig) async {
        browsingConfig = cfg
        remotes = []
        entries = []
        selectedPaths.removeAll()
        selectedRemote = ""
        currentPath = ""
        browseError = nil
        isBrowsing = true
        defer { isBrowsing = false }

        do {
            let res = try await store.api.fetchRcloneRemotes(configId: cfg.id)
            if res.ok, let list = res.remotes, !list.isEmpty {
                remotes = list
                selectedRemote = list[0].name
                await loadDir("")
            } else {
                browseError = res.error ?? "配置文件中未找到网盘节点"
            }
        } catch {
            browseError = "读取配置节点失败"
        }
    }

    private func loadDir(_ path: String) async {
        guard let cfg = browsingConfig, !selectedRemote.isEmpty else { return }
        currentPath = path
        browseError = nil
        isBrowsing = true
        defer { isBrowsing = false }

        do {
            let res = try await store.api.browseRclone(configId: cfg.id, remote: selectedRemote, path: path)
            if res.ok {
                entries = res.entries ?? []
            } else {
                browseError = res.error ?? "读取目录失败"
                entries = []
            }
        } catch {
            browseError = "连接超时，请检查该配置的代理设置"
            entries = []
        }
    }

    private func addSelectedSources() async {
        guard let cfg = browsingConfig, !selectedRemote.isEmpty, !selectedPaths.isEmpty else { return }
        isBatchAdding = true
        defer { isBatchAdding = false }
        let items = selectedPaths.sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }
        var addedCount = 0
        for (path, name) in items {
            if let res = try? await store.api.addRcloneSource(
                configId: cfg.id,
                remote: selectedRemote,
                remotePath: path,
                label: "\(cfg.name) · \(name)"
            ), res.ok {
                store.rcloneSources = res.sources ?? store.rcloneSources
                addedCount += 1
            }
        }
        selectedPaths.removeAll()
        if addedCount > 0 {
            Haptics.success()
            store.showToast("已批量添加 \(addedCount) 个网盘目录，正在后台扫描...")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await store.refreshVideos(resetFeed: false, quick: true)
        } else {
            store.showToast("批量添加失败")
        }
    }

    private func addSource(path: String, customLabel: String? = nil) async {
        guard let cfg = browsingConfig, !selectedRemote.isEmpty else { return }
        let fallback = path.isEmpty ? "\(cfg.name) · \(selectedRemote)" : "\(cfg.name) · \((path as NSString).lastPathComponent)"
        do {
            let res = try await store.api.addRcloneSource(
                configId: cfg.id,
                remote: selectedRemote,
                remotePath: path,
                label: customLabel ?? fallback
            )
            if res.ok {
                store.rcloneSources = res.sources ?? store.rcloneSources
                store.showToast("已添加网盘目录，正在后台扫描...")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await store.refreshVideos(resetFeed: false, quick: true)
            } else {
                store.showToast(res.error ?? "添加失败")
            }
        } catch {
            store.showToast("添加网盘目录失败")
        }
    }
}
