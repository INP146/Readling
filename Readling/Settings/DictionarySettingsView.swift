import SwiftUI

struct DictionarySettingsView: View {
    @AppStorage(SettingsKeys.dictionaryExpandByDefault) private var expandByDefault = false
    @AppStorage(SettingsKeys.dictionaryAccent) private var accent = "en-US"
    private let downloads = DictionaryDownloads.shared

    var body: some View {
        SettingsList {
            let updates = downloads.updates
            if !updates.isEmpty, let release = downloads.catalog?.release {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("词典 \(release) 可更新")
                            Text(ByteCountFormatter.string(fromByteCount: updates.reduce(0) { $0 + $1.size }, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if downloads.isUpdating {
                            ProgressView()
                        } else {
                            Button("更新") { Task { await downloads.updateAll() } }
                                .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                        }
                    }
                } footer: {
                    Text("核心词典和已下载的词典包一起更新，下载新词典包时也会顺带更新，以免各包收录的词条对不上。")
                }
            }
            Section {
                if let core = downloads.dictionary.core {
                    if let pack = downloads.packs.first(where: { $0.id == core.id }) {
                        row(pack)
                    } else {
                        packLabel(core.title, details: [Self.count(core.entryCount), core.version])
                    }
                }
            } header: { Text("已内置") } footer: {
                Text("常用词、它们的变形和通用短语（含短语动词），不联网也能用。")
            }
            if downloads.packs.isEmpty {
                Section {
                    if downloads.isRefreshing {
                        HStack { Text("正在获取词典列表…").foregroundStyle(.secondary); Spacer(); ProgressView() }
                    } else if let error = downloads.catalogError {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试") { Task { await downloads.refresh() } }
                    }
                }
            } else {
                group("vocabulary", title: "词汇", footer: "其余的普通单词和短语，多为生僻词。")
                group("field", title: "学科",
                      footer: "只收全部义项都属于该学科的词条；常用词即使带学科义项，也已在核心词典里。")
                group("names", title: "专有名词", footer: "人名、地名、机构名和生物学名。")
            }
            Section("单词卡") {
                Toggle("默认展开", isOn: $expandByDefault)
                Picker("朗读口音", selection: $accent) {
                    Text("美音").tag("en-US")
                    Text("英音").tag("en-GB")
                }
            }
            Section {
            } footer: {
                Text("词典数据来自 ECDICT（MIT 许可），各词典包可以任意组合。应用每天最多自动检查一次词典更新，此外只有打开此页或下载词典时才会联网。")
            }
        }
        .navigationTitle("词典")
        .navigationBarTitleDisplayMode(.inline)
        .task { await downloads.refresh() }
        .refreshable { await downloads.refresh() }
    }

    @ViewBuilder
    private func group(_ group: String, title: LocalizedStringKey, footer: LocalizedStringKey) -> some View {
        let packs = downloads.packs.filter { $0.group == group }
        if !packs.isEmpty {
            Section {
                ForEach(packs) { pack in row(pack) }
            } header: { Text(title) } footer: { Text(footer) }
        }
    }

    private func row(_ pack: DictionaryCatalog.Pack) -> some View {
        let status = downloads.status(of: pack)
        let installed = downloads.installed(pack.id)
        let isCore = pack.id == DictionaryPack.coreID
        // The installed version's figures until it is updated.
        var details = [Self.count(installed?.entryCount ?? pack.entries)]
        if !isCore {
            details.append(ByteCountFormatter.string(fromByteCount: installed == nil ? pack.size : pack.installedSize, countStyle: .file))
        }
        details.append(installed?.version ?? pack.version)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                packLabel(pack.title, details: details)
                if case .failed(let message) = status {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            }
            Spacer()
            switch status {
            case .notInstalled, .failed:
                Button(status == .notInstalled ? "下载" : "重试") { Task { await downloads.download(pack) } }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
            case .updateAvailable:
                Text("可更新").foregroundStyle(.secondary)
            case .downloading(let fraction):
                Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
                Button { downloads.cancel(pack) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("取消下载")
            case .installing:
                ProgressView()
            case .installed:
                if !isCore { Text("已安装").foregroundStyle(.secondary) }
            }
        }
        .swipeActions {
            if installed != nil && !isCore {
                Button("删除", role: .destructive) { downloads.remove(pack) }
            }
        }
        .contextMenu {
            if installed != nil && !isCore {
                Button("删除", systemImage: "trash", role: .destructive) { downloads.remove(pack) }
            }
        }
    }

    private func packLabel(_ title: String, details: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(verbatim: details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// "23.1 万条", "8,412 条".
    static func count(_ entries: Int) -> String {
        entries >= 10_000 ? String(localized: "\(Double(entries) / 10_000, format: .number.precision(.fractionLength(1))) 万条")
            : String(localized: "\(entries) 条")
    }
}
