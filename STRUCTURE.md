# zig-winrt 目录结构说明

> 本文件位于仓库根目录，是 [README.md](README.md) 的补充：集中说明每个目录和文件是做什么的。
> 项目定位、所有权边界与 fact layer 机制以 `README.md` 为准。

## 1. 这个仓库装了什么

zig-winrt 是通用的 **WinRT 投影生成器 + COM 基础原语**库，基于
[`marlersoft/zigwin32`](https://github.com/marlersoft/zigwin32)。

本仓库**只拥有**两类资产：

- `gen/` — 生成器实现（宿主可执行文件，不内置输入输出路径）
- `src/winrt/` — 底层 WinRT 投影原语

本仓库**不拥有**任何项目清单与生成产物：`whitelist.txt`、
`whitelist.facts.txt`、`controls.txt`、`controls.facts.txt` 和所有
`generated*.zig` 都属于消费方 `zig-winui-reactor`，由消费方的 `build.zig`
把路径作为参数传进来。

## 2. 目录树

```text
zig-winrt/
├── README.md            # 项目定位、所有权边界、fact layer 机制
├── STRUCTURE.md         # 本文件：目录结构说明（根目录文档）
├── build.zig            # 库 + 生成器可执行 + 测试入口
├── build.zig.zon        # 包元数据与 win32 依赖固定版本
├── .gitignore           # 忽略缓存、构建产物、日志等
├── src/                 # 运行时库源码（zig-winrt 模块根）
│   ├── root.zig         # 公共模块出口 + WINAPPSDK_VERSION 版本锁
│   ├── log.zig          # 跨层日志开关
│   └── winrt/           # 手写 COM / WinRT 原语（9 个模块）
├── gen/                 # 生成器实现（不被 src/ 模块导入）
│   ├── main.zig / emit.zig / whitelist_facts.zig
│   ├── graph_main.zig / graph_ir.zig / winmd_graph.zig
│   ├── winmd.zig / model.zig / sig.zig
│   ├── check_main.zig / guid_probe.zig / method_probe.zig
│   ├── whitelist_entry.zig / compressed.zig / name_util.zig  # 共享小工具
│   └── zigwinui_core.zig
├── .git/                # Git 元数据（版本管理）
├── .flowly/             # Flowly 看板项目配置（.gitignore、project.json）
├── .zig-cache/          # Zig 编译缓存（由 .gitignore 忽略，可重建）
├── zig-out/             # zig build 安装目录：lib + bin（可重建）
└── zig-pkg/             # 拉取的 win32 依赖包（可重建）
```

## 3. 根目录文件

| 文件 | 职责 |
| --- | --- |
| `README.md` | 项目定位、布局概览、构建命令、fact layer 归属说明 |
| `STRUCTURE.md` | 本文件：完整目录树、各目录/文件职责、构建入口 |
| `build.zig` | 定义 `zig-winrt` 库模块、6 个生成器可执行、测试步骤 |
| `build.zig.zon` | 包名 `zig-winrt`、最低 Zig 版本 0.17.0、`win32` 依赖 pin |
| `.gitignore` | 忽略 `.zig-cache/`、`zig-out/`、`zig-pkg/`、日志与编辑器噪声 |

## 4. `src/` — 运行时原语库

`src/root.zig` 是 `zig-winrt` 模块的根，把下列原语统一导出；`src/winrt/` 各模块
都只依赖 `win32` 与彼此，不依赖 WinAppSDK / XAML。

| 文件 | 职责 |
| --- | --- |
| `src/root.zig` | 公共模块出口、类型别名、`WINAPPSDK_VERSION` 版本锁；显式导入各原语以触发单测 |
| `src/log.zig` | 跨层日志开关（图形示例的三档日志门控） |
| `src/winrt/abi.zig` | WinRT / COM ABI 核心：`Guid`、`HRESULT`、`HSTRING`、`ComPtr`，复用 zigwin32 的布局与调用约定 |
| `src/winrt/hstring.zig` | HSTRING 包装：UTF-8 ↔ UTF-16，拥有句柄并需 `deinit()` |
| `src/winrt/activation.zig` | WinRT 公寓初始化与激活工厂查找（class id 为 UTF-16 HSTRING） |
| `src/winrt/delegate.zig` | WinRT 委托（事件处理）COM 对象：`TypedEventHandler` 与 `EventRevoker` |
| `src/winrt/piid.zig` | 参数化委托 PIID 的编译期签名推导（SHA-1 / RFC 4122 v5 风格） |
| `src/winrt/async_op.zig` | `IAsyncOperation<T>` 完成回调桥，把异步结果送回 UI 线程 |
| `src/winrt/collections.zig` | `IVector<T>` / `IVectorView<T>` 最小 ABI，供 `Append` 等操作使用 |
| `src/winrt/string_vector.zig` | 自托管的 `IVector<IInspectable>` 集合，供 `ItemsSource` 使用 |
| `src/winrt/extras.zig` | WinMD 中不存在的手写 COM 接口（如 `IWindowNative`） |

## 5. `gen/` — 生成器实现

`gen/` 在 `src/` 模块根之外，因此**不能**被 `src/root.zig` 导入；`build.zig`
把每个 `gen/*.zig` 注册为独立的测试模块。生成器都是宿主目标可执行，输入输出
全部由消费方提供。

### 5.1 生成器入口

| 文件 | 职责 |
| --- | --- |
| `gen/main.zig` | `zigwinrt-gen`：graph JSON → Zig binding 的主生成器 |
| `gen/emit.zig` | whitelist 驱动的绑定发射器：IID、Vtbl、`ComPtr` 别名、class id、factory 提示 |
| `gen/whitelist_facts.zig` | `zigwinrt-gen-whitelist-facts`：生成 whitelist 的 fact layer |
| `gen/graph_main.zig` | `zigwinrt-graph-gen`：构建可查询的 WinUI 3 类型图（JSON 输出 / `--query`） |
| `gen/check_main.zig` | `zigwinrt-check`：生成结果与基线逐字节比对（`OK` / `STALE`） |

### 5.2 WinMD / 图 IR 基础层

| 文件 | 职责 |
| --- | --- |
| `gen/winmd.zig` | ECMA-335 元数据读取器：TypeDef / TypeRef / MethodDef / GuidAttribute 等 |
| `gen/model.zig` | WinMD 语义模型：类型名、IID、方法、继承关系 |
| `gen/sig.zig` | ECMA-335 签名 blob 解码原语（不负责翻译成 Zig 类型） |
| `gen/winmd_graph.zig` | 一次遍历构建类型关系图（extends / interfaces / 属性 / 方法 / 枚举成员） |
| `gen/graph_ir.zig` | 图 IR 的共享 JSON 读取层，供生成器 ①②④ 复用 |
| `gen/whitelist_entry.zig` | whitelist `Kind`/`Entry` 与 `{kindName} {name}` key 的唯一实现 |
| `gen/compressed.zig` | ECMA-335 压缩整数解码，metadata 行游标与签名 blob 游标共用 |
| `gen/name_util.zig` | `A.B.C` → `C` 短名切片，经 `zigwinui_core` 导出给消费方生成器 |

### 5.3 诊断工具与对外门面

| 文件 | 职责 |
| --- | --- |
| `gen/guid_probe.zig` | 打印指定类型的 GuidAttribute IID（委托 PIID 推导辅助） |
| `gen/method_probe.zig` | 按 vtable 顺序打印指定类型的方法（临时诊断工具） |
| `gen/zigwinui_core.zig` | 门面：重新导出 IR 类型（`graph_ir`、`sig`、`model`、`winmd`）与 `name_util` 给消费方 UI 生成器 |

## 6. 非源码目录（不纳入版本管理）

| 目录 | 用途 |
| --- | --- |
| `.git/` | Git 仓库元数据 |
| `.flowly/` | Flowly 看板的项目配置（`.gitignore`、`project.json`） |
| `.zig-cache/` | Zig 编译缓存，可由 `build.zig` / `build.zig.zon` 重建 |
| `zig-out/` | `zig build` 产物：`bin/` 下 6 个生成器 exe，`lib/` 下 `zig-winrt.lib` |
| `zig-pkg/` | `zigwin32` 依赖的本地拉取副本（由 `build.zig.zon` 固定 hash） |

> 以上目录均由 `.gitignore` 忽略或在版本管理之外；不要手工编辑其中的文件。

## 7. 构建与测试入口

```sh
zig build                    # 构建库 + 全部生成器可执行（安装到 zig-out/）
zig build test --summary all # 运行全部单元测试
```

- 库模块：`zig-winrt`，根文件 `src/root.zig`，依赖 `win32` 模块。
- 生成器可执行：`zigwinrt-gen`、`zigwinrt-gen-graph`、
  `zigwinrt-gen-whitelist-facts`、`zigwinrt-gen-check`、
  `zigwinrt-gen-guid-probe`、`zigwinrt-gen-method-probe`。
- 测试：`src/root.zig` 的 `test` 块显式导入各原语以触发其单测；`gen/*.zig`
  因位于模块根之外，由 `build.zig` 逐个注册为独立测试模块。

## 8. 所有权边界与版本约定

- **fact / manifest 归消费方**：`whitelist*.txt`、`controls*.txt` 与
  `generated*.zig` 不在本仓库，详见 `README.md` 第 4 节。
- **WinAppSDK 版本锁**：固定为 `2.6.5.0`，同时写在 `build.zig`
  （`winappsdk_version`）与 `src/root.zig`（`WINAPPSDK_VERSION`）。
  消费方必须保持相同 pin，否则 WinMD 与绑定不一致。
- **zigwin32 依赖**：`build.zig.zon` 中锁定 `marlersoft/zigwin32` 的
  `fb2645891520f3e99931db17a7eba04057e87e89`，最低 Zig 版本 `0.17.0`。

## 9. 相关文档

- [README.md](README.md) — 项目定位、布局、构建与 fact layer 机制
- `zig-winui-reactor/docs/generator/15-generators.md` §4.3.1 / §8.1 — 生成器与 fact layer 完整机制（消费方仓库）
