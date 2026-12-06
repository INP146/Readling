# 书的导入、存储与导出

记录导入支持什么、拒绝什么，每本书在磁盘上怎么存，以及导出能保证到什么程度。数据版本与迁移见 `docs/data-versioning.md`。改了这里描述的行为，要在同一次提交里更新本文。

## 支持的格式

- **EPUB**（重排版）。无 DRM 的书可以导入，包括只做了字体混淆的书（IDPF / Adobe 的混淆算法，见 `BookBuilder.swift` 的 `obfuscationAlgorithms`）。
- **TXT**：编码按 BOM 判断 UTF-16，否则先试 UTF-8，再退回 Windows-1252。会识别 `CHAPTER I.` 这类章节标题（可带一行短副标题），合并硬换行，保留诗歌分行，去掉 Gutenberg 的 `*** START OF` / `*** END OF` 首尾声明（`ChapterLayout.swift` 的 `PlainTextLayout`）。
- TXT 中超过 6 万字符的章节会在段落边界拆开（`ChapterLayout.maximumLength`）。EPUB 不拆，一个 spine 文档就是一章。

**不支持**：DRM（`encryption.xml` 里有真正加密的正文时拒绝）、固定版式（`rendition:layout` 为 `pre-paginated`）、PDF、MOBI。

## 容错与拒绝

能读就读：

- 严格 XML 解析失败的章节，改用宽松解析（`LenientHTML.tree`，由 SwiftSoup 按 HTML 标准建树）建成树，显示时写成合法的 XHTML。
- 缺失或不是 XHTML 的 spine 项直接跳过，不会因此拒绝整本书。
- 目录（nav/NCX）损坏只影响章节标题。

仍然拒绝：DTD 内部子集与实体声明、路径穿越、CRC 错误、超出下列上限、DRM、固定版式。

**上限**（`BookImporter.swift`）：文件 1 GB，解压后合计 2 GB，单个条目 512 MB，最多 2 万个条目；解压后超过 8 MB、压缩比又超过 100:1 的条目视为压缩炸弹，直接拒绝；导入前还要检查剩余空间。

**导入过程**：指纹边读边算；非章节文件逐块解压到暂存目录 `<uuid>.partial`，全部完成后整体改名上线。中断留下的暂存目录在下次启动时清掉。

## 正文里显示什么

- **EPUB**：章节在 WKWebView 里显示，就是书里的 XHTML 和 CSS（设计见 `docs/epub-webview-design.md`）。
  - 阅读设置覆盖书里相应的样式：字体、字号、行距、段距、配色。其余样式照书显示。
  - 书本自带的脚本不运行，也不发出任何网络请求。
  - 链接：网址用浏览器打开；书内链接和脚注跳到锚点，之后可以“回到我读到的地方”。
- **TXT**（以及示例书）：由 `ChapterTextBuilder` 生成“纯文本 + 样式区间”，用 TextKit 排版。

## 每本书的存储

每本书一个目录 `books/<uuid>/`（`BookPackage.swift`）：

| 文件 | 内容 | 类别 |
|---|---|---|
| `book.json` | 原容器的文件清单：路径、顺序、去向 | 源数据 |
| `docs/<n>.json` | 章节文档的 XML 树：保留带前缀的名字、全部属性（含 class/id/epub:type）、命名空间声明、注释、处理指令、doctype | 源数据 |
| `res/<n>` | 其余全部文件，逐字节原样：OPF、nav/NCX、CSS、字体、图片、音视频…… | 源数据 |
| `content.json` | 阅读用正文：EPUB 是每个文档的文本（只用来计算位置）、锚点与来源文档；TXT 是纯文本 + 样式区间 | 派生数据 |
| `cover.jpg` | 书架缩略图 | 派生数据 |

TXT 只把原文件存成 `res/0`。宽松解析才读得了的章节，按原字节存进 `res/`。示例书的正文由代码生成，不写到磁盘上。

## 导出

书架“…”菜单或长按封面，选“导出书籍”，会弹出系统分享面板（`BookExporter.swift`）。

- EPUB 导出为完整的 EPUB：`mimetype` 放第一个且不压缩，其余文件按原顺序写回；章节文档由 XML 树序列化，其余文件原样拷贝。出版社的 CSS、字体、元数据、目录都会保留。
- 章节 XHTML 不保证逐字节一致：实体会被展开，属性顺序会被规范化，XML 声明统一写成 UTF-8。
- TXT 导出的就是原文件。
- 导出的 EPUB 还没有用 epubcheck 校验过：往返测试只证明本 App 能原样读回。
