import SwiftUI

struct AboutView: View {
    let store: LibraryStore

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    var body: some View {
        SettingsList {
            Section {
                VStack(spacing: 6) {
                    Image(systemName: "book.pages")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.accent)
                        .padding(.bottom, 4)
                    Text(verbatim: "Readling").font(.title3.weight(.semibold))
                    Text("离线阅读英文书，点词即查，生词随读随记。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }
            Section {
                LabeledContent("版本", value: version)
                NavigationLink { DataStatusView(store: store) } label: {
                    LabeledContent("数据与升级") { DataStatusSummary(store: store) }
                }
            }
            Section {
                Text("书籍、阅读位置和生词都只保存在这台设备上，不会上传。删除应用会一并删除。")
                Text("应用每天最多自动检查一次词典更新；此外只有在打开“词典”设置或下载词典时才会联网。")
                Text("选用 DeepL 或 AI 服务翻译后，查不到的词和选中的句子（连同所在的句子）会发给你选择的服务；书的其余内容和生词本不会上传。默认的 Apple 本机翻译不联网。")
            } header: { Text("数据") }
            Section {
                Text("释义来自离线英汉词典 ECDICT（MIT 许可）。")
                Text("示例书节选自 Project Gutenberg 的公版《爱丽丝梦游仙境》。")
            } header: { Text("致谢") }
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}
