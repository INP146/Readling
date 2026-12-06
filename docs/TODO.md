# 暂缓的改进与已知缺口

记录已经想清楚、但现在还不值得做的改进，以及已知还没做或没验证的地方。做掉一项就删掉一项。

## 已知缺口

- **分页模式缺少 VoiceOver 自定义操作**：“选择上一个/下一个单词、查词、收藏、上一章/下一章”只在上下滚动模式里有（`Reader/Scroll/ReadingSurfaceCoordinator.swift`），分页模式没有。也还没有用 VoiceOver 实际朗读测试过。
- **EPUB 正文没有用工具测过内存和发热**：只在真机上快速翻完一整本书，没有明显发热和卡顿。没有测过：长时间阅读时 App 与网页进程（`com.apple.WebKit.WebContent`）的内存是否随章节增长、图多的章节、后台被系统回收内存后回来。可用 Instruments 的 Activity Monitor 模板（`xcrun xctrace record --template 'Activity Monitor' --device <设备>`）录整机各进程，不需要挂调试器。
- **网页进程被系统杀掉后不恢复**：没有处理 `webViewWebContentProcessDidTerminate`，内存紧张或长时间在后台后，正在显示的那一章会变成白页，要关掉书重开。应在回调里重新装入这一章并回到原位置。
- **导出的 EPUB 没用 epubcheck 校验**：往返测试只证明本 App 能原样读回（见 `docs/import-export.md`）。

## 暂缓的改进

### 把纯逻辑拆成本地 Swift Package

**内容**：把不依赖界面的部分拆成工程内的本地 SPM 包，应用 target 依赖它们。候选（按依赖从底到顶）：

- `ReadlingCore`：`Library/Models.swift` 里的持久化模型、`App/SettingsKeys.swift`
- `ReadlingImport`：`Import/` 整个目录（依赖 ZIPFoundation、Core）
- `ReadlingDictionary`：`Dictionary/WordDictionary.swift`（SQLite 查询，不含下载界面）
- `ReadlingPersistence`：`Persistence/Snapshots/`、`Persistence/Migrations/`（快照与迁移步骤本来就要求不引用现行模型，天然适合独立成包；`Migrator` 若仍需现行模型就留在应用 target）

阅读页（`Reader/`）与各设置界面留在应用 target。

**好处**：模块边界由编译器保证（例如迁移步骤不可能误引用现行模型、导入代码不可能依赖 UIKit）；改界面时不必重编导入与词典；纯逻辑的测试可以 `swift test` 在 macOS 上跑，不用启动模拟器。

**为什么暂缓**：目前应用约 1.2 万行，增量编译不慢，文件夹分组已足够看清结构；拆包需要给跨模块使用的类型和成员加 `public`、调整测试 target 的依赖与 `@testable import`，改动面大，收益现在不明显。

**什么时候做**（满足其一）：

- 增量编译明显变慢，或改一处界面就要等导入/词典重编
- 出现第二个使用这些逻辑的 target（例如 Share Extension、Widget、macOS 版）
- 出现越层依赖的实际问题（例如迁移步骤引用了现行模型、导入代码引用了 UIKit），需要编译器来挡

**做法提示**：从 `ReadlingPersistence` 或 `ReadlingImport` 开始，一次只拆一个包，每拆一个跑完整测试；拆完更新 `AGENTS.md` 的结构说明。
