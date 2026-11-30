# 暂缓的工程改进

记录已经想清楚、但现在还不值得做的改进，写明为什么暂缓、什么时候该做。

## 把纯逻辑拆成本地 Swift Package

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
