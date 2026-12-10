# PollyTree 跨平台构建复盘

日期：2026-08-04  
范围：macOS、Linux、Windows x64；V、USearch、SQLite3、xxHash；GitHub Actions

## 结论

这次工作的结果不是简单地“给 macOS 项目补两个 CI runner”，而是把 PollyTree 的原生依赖、批量 I/O、索引恢复、原子替换和持久化路径拆成了共享语义与平台实现两层。

最终状态如下：

| 平台 | 工具链与依赖 | 存储关键路径 | CI 结果 |
| --- | --- | --- | --- |
| macOS | 默认 V 工具链；Homebrew SQLite3、xxHash；源码构建 USearch | `mmap`、`writev`、`fsync`、原子替换 | 通过 |
| Linux | 默认 V 工具链；APT SQLite3、xxHash；源码构建 USearch | 新增 `mmap`、`writev`、`fsync`、原子替换 | 通过 |
| Windows x64 | V + MSVC；vcpkg SQLite3/FTS5、xxHash；静态 USearch | Win32 staging/append/flush/replace；普通读取重建索引 | 通过 |

最终的 Windows 定向 AgentView 构建通过 33 个测试；Windows 全量构建成功生成两个 CLI，并通过全部 24 个测试文件。对应的验证记录是：

- [Windows AgentView 定向验证](https://github.com/guweigang/pollydb/actions/runs/30868329348)
- [Windows 全量验证](https://github.com/guweigang/pollydb/actions/runs/30868575696)
- [Node 24 MSVC action 验证](https://github.com/guweigang/pollydb/actions/runs/30868961085)

## 背景与目标

原先高吞吐存储路径明显偏向 macOS：索引重建使用 `mmap`，批量追加使用 `writev`，原生依赖也主要按本机环境组织。此次目标是：

1. 为 Linux 补齐等价的高吞吐存储实现。
2. 让 Windows 在 MSVC 下能够构建、链接并运行完整测试。
3. 在三个平台统一启用 USearch、SQLite3 和 xxHash，而不是通过关闭功能换取 CI 通过。
4. 让元数据替换、追加写和 checkpoint 在各平台保留相同的上层语义。
5. 建立可定向运行 Windows 测试的工作流，避免每次诊断都消耗完整三平台矩阵。

从提交 `8fef733` 到 `b402614`，这项工作涉及 28 个文件，新增 821 行、删除 84 行。多数迭代集中在 Windows，因为“能编译”之后才暴露出文件共享、追加与持久化语义的差异。

## 问题分层

### 1. CI 启动与 V 模块环境

最早的一组失败发生在业务代码运行之前：

- V 在 Windows 上需要用 MSVC bootstrap，并额外链接 `bcrypt`。
- `vmarkdown` 不是标准安装状态，模块路径在不同 shell 和 runner 中解析不一致。
- 把模块写入全局位置会污染 runner 环境，也不利于定位实际使用的版本。
- `vmarkdown` 的 C callback 在 MSVC 下缺少合适的导出兼容处理。

最终做法是把 `VMODULES` 设置为 runner 临时目录，在运行时写入 `GITHUB_ENV`，再把 `vmarkdown` 独立 staging 到该目录。Windows 构建期间对 callback 头文件增加 `VV_EXP` fallback。V 本身在 Windows 使用 `makev.bat -msvc` 构建，并补入 `-lbcrypt`。

经验是：跨平台 CI 要先固定“编译器、模块目录、shell、临时目录”四个环境边界，再处理项目代码。否则同一个报错可能来自模块未找到、错误版本被加载或 shell 展开差异。

### 2. 原生依赖不是同一种交付物

三个依赖在不同平台的安装和链接形态并不相同：

- Linux 和 macOS 上，SQLite3 与 xxHash 优先通过 `pkg-config` 解析；USearch 从 `v2.26.0` 源码构建 C 接口动态库。
- Windows 上，SQLite3 和 xxHash 由 vcpkg 提供 import library、头文件及运行时 DLL；SQLite 必须显式安装 `sqlite3[fts5]:x64-windows`。
- Windows 的 USearch C 静态库实际产物名是 `libusearch_static_c.lib`，不能套用 Unix 动态库名称。
- SQLite 不能只复制一个头文件，CI 需要 staging `sqlite3*.h`，以免遗漏扩展头。

因此项目约定统一的 staging 布局，而不是假设系统安装位置：

```text
thirdparty/native/include/
thirdparty/native/lib/
thirdparty/native/bin/
```

这层目录只表达 PollyTree 的编译输入契约，平台包管理器的目录差异被 CI 吸收。详细布局见 [`thirdparty/README.md`](../thirdparty/README.md)。

### 3. Linux 的问题是补齐能力，Windows 的问题是语义适配

Linux 与 macOS 都有 POSIX 风格接口，因此 Linux 实现基本可以复用相同设计：

- [`chunk_store_mmap_linux.c.v`](../storage/chunk_store_mmap_linux.c.v) 使用 `mmap` 重建索引。
- [`chunk_store_writev_linux.c.v`](../storage/chunk_store_writev_linux.c.v) 使用 `writev` 批量追加，并使用 `fsync` 做 checkpoint。

Windows 没有可直接替换 `writev` 的低成本等价接口。`WriteFileGather` 要求页对齐缓冲区和 overlapped I/O，会把实现复杂度扩散到上层。因此 Windows 采用有界 coalescing buffer：先把同一批记录组装为连续内存，再执行一次追加写。索引恢复则使用普通分段读取，而不是强行模拟 `mmap`。

这保留了文件格式和上层行为，同时允许底层策略因平台而异。

## Windows `0 bytes written` 的根因

最后、也是耗时最多的问题出现在 AgentView fixture 写入和 ChunkStore 持续追加时。最初的全量 Windows CI 已经能完成编译、链接和大部分测试，但 `agentview/agentview_test.v` 仍会 panic：

```text
0 bytes written
```

问题不是磁盘空间不足，也不是单纯的临时文件竞争，而是以下边界叠加：

```text
V os.File
  -> MSVC CRT stream (fdopen/fwrite/O_APPEND)
    -> CRT file descriptor
      -> Win32 HANDLE
```

在 hosted runner 上，长生命周期的 append stream 可能从 `fwrite` 返回零字节。失败之后，CRT stream 的错误状态可能保持不变，所以在同一个 stream 上 sleep 后重试仍然无法前进。

我们依次验证了几个看似合理但不完整的方案：

| 尝试 | 结果 | 原因 |
| --- | --- | --- |
| 对 `file.write` 的零字节结果做重试 | 仍可能持续失败 | 重试的是同一个已经进入错误状态的 CRT stream |
| 对 `fdopen` 已接管的 fd 直接调用 `_write` | `errno 22` / `EINVAL` | 混用了 CRT stream 与低层 descriptor 写路径，所有权和状态不再可靠 |
| 从 fd 取 HANDLE 后直接 `WriteFile` | 能写，但会破坏追加语义 | 绕过 CRT 后，CRT 的 `O_APPEND` 不会自动作用于 Win32 HANDLE；文件指针不保证在末尾 |
| 在 V 中声明 `WriteFile` 返回整数并和 `0` 比较 | 编译失败 | V 的 Windows C interop 将该调用视为布尔结果，应使用 `!C.WriteFile(...)` |

最终的追加路径位于 [`storage/c/file_write_windows.h`](../storage/c/file_write_windows.h) 和 [`storage/file_write.v`](../storage/file_write.v)：

1. 用 `_get_osfhandle(fd)` 从 V/CRT 文件描述符取得底层 HANDLE。
2. 每次写入前调用 `SetFilePointerEx(..., FILE_END)`，显式恢复 append 语义。
3. 用 `WriteFile` 写入，并处理 short write 与零进展。
4. 保持上层 `storage_file_write` 接口不变，非 Windows 仍走 `os.File.write`。

测试 fixture 也改为平台 helper。Windows 使用独立 `CreateFileW`/`WriteFile` 路径，Unix 继续使用 `os.write_file`，避免测试准备阶段先于被测代码触发同一 CRT 问题。

这里最重要的教训是：绕过一层抽象时，必须主动重建那层抽象提供的语义。只把 `fwrite` 换成 `WriteFile` 并不等价；`O_APPEND`、缓冲、错误状态和 flush 行为都需要重新审视。

## 原子写与持久化

跨平台支持不能只保证“写完后文件存在”，还要避免元数据只写了一半或替换中断。

当前原子写流程是：

```text
生成同目录临时文件
  -> 写完整 payload
  -> flush staging file
  -> 原子替换目标文件
```

Unix staging 使用 `os.File`、flush 和 `fsync`，然后通过同目录 rename/move 替换。Windows staging 使用 [`atomic_write_stage_windows.c.v`](../storage/atomic_write_stage_windows.c.v) 中的 `CreateFileW`、`WriteFile` 和 `FlushFileBuffers`；替换使用 [`atomic_replace_windows.c.v`](../storage/atomic_replace_windows.c.v) 中的 `MoveFileExW(REPLACE_EXISTING | WRITE_THROUGH)`，并针对 sharing violation/access denied 做有界重试。

Windows checkpoint 会先 flush CRT buffer，再尝试 `FlushFileBuffers`。当前实现对 `ERROR_ACCESS_DENIED` 做兼容处理，因为 V 经 MSVC CRT 打开的某些 handle 不具备该 API 所需的访问权；原子元数据路径则始终使用原生 staging flush 和 write-through replace。

因此当前保证应准确描述为：

- 文件格式、原子替换与恢复行为在三平台一致。
- Windows 元数据持久化走完整的原生 flush/replace 路径。
- Windows 长生命周期数据文件的 checkpoint 是基于 CRT flush 加可用时的 `FlushFileBuffers`，并非逐字等同于 POSIX `fsync`。

这个差异应该保留在后续 durability 测试与文档中，不能仅凭 CI 通过就隐藏掉。

## CI 诊断与成本控制

一开始每次 push 都运行 Linux、macOS、Windows 全矩阵。Windows 已经进入运行时问题后，这种反馈环成本高，而且前两个平台重复通过并没有增加诊断信息。

工作流现在支持三个手动 scope：

| scope | 用途 |
| --- | --- |
| `full` | 三平台完整构建与测试，也是普通 push/PR 的默认路径 |
| `windows-agentview` | 只运行 Windows，并用 `-stats` 执行单个 AgentView 测试文件 |
| `windows-full` | 只运行 Windows，但构建两个 CLI 并运行完整测试目录 |

诊断时的推荐顺序是：

```sh
gh workflow run ci.yml --ref master -f scope=windows-agentview
gh workflow run ci.yml --ref master -f scope=windows-full
```

只有两个 Windows scope 都通过后，再依赖下一次普通 push/PR 验证完整矩阵。诊断提交可以使用 GitHub Actions 支持的 `[skip ci]`，然后手动触发上述定向 scope，避免重复消耗 Linux 和 macOS runner。

`-stats` 也很关键。最初日志只能看到 AgentView 文件失败；定向执行后才精确定位到第 5 个 fixture 测试，并区分出编译错误、fixture 写入错误和存储追加错误是三个先后独立的问题。

## Action 运行时告警

原工作流使用的 MSVC setup action 声明 Node 20。即使设置强制 Node 24 的环境变量，GitHub 仍会按 action metadata 产生弃用告警。最终改用声明 Node 24 的 [`TheMrMilchmann/setup-msvc-dev@v4`](https://github.com/TheMrMilchmann/setup-msvc-dev)，而不是只隐藏或绕过告警。

这类问题的处理原则是检查 action 自身的 `action.yml`，而不是只调整 runner 环境。GitHub 的迁移背景见 [Node 20 actions runner 弃用公告](https://github.blog/changelog/2025-09-19-deprecation-of-node-20-on-github-actions-runners/)。

## 失败过程中的关键转折

| 阶段 | 现象 | 定位结果 | 落地方案 |
| --- | --- | --- | --- |
| CI bootstrap | V、模块或 shell 路径失败 | runner 环境未隔离，MSVC bootstrap 缺库 | 临时 `VMODULES`、MSVC 构建补 `bcrypt` |
| 原生依赖 | 头文件、符号或库名失败 | Unix 与 Windows 交付物名称/特性不同 | 统一 staging；SQLite FTS5；Windows 静态 USearch |
| 首次运行测试 | temp/runtime 与文件共享错误 | Windows 路径长度和 sharing semantics 不同 | 短 `VTMP`；原生 replace；有界 sharing retry |
| AgentView 全量 | `0 bytes written` | MSVC CRT stream 写入进入错误状态 | 缩小到单文件、单测试，分离 fixture 与存储问题 |
| `_write` 方案 | `errno 22` | 不应混用 `fdopen` stream 与低层 descriptor 写 | 通过 `_get_osfhandle` 转到 Win32 HANDLE |
| 初版 `WriteFile` | 追加位置不正确 | 绕过 CRT 同时绕过了 `O_APPEND` | 每次写入前显式 seek 到 EOF |
| 收尾 | Node 20 warning | action metadata 仍声明旧 runtime | 换用原生 Node 24 action |

## 当前实现地图

- CI 与依赖 staging：[`ci.yml`](../.github/workflows/ci.yml)
- 统一原子写入口：[`atomic_write.v`](../storage/atomic_write.v)
- Windows staging 写：[`atomic_write_stage_windows.c.v`](../storage/atomic_write_stage_windows.c.v)
- Windows 原子替换：[`atomic_replace_windows.c.v`](../storage/atomic_replace_windows.c.v)
- 统一追加写入口：[`file_write.v`](../storage/file_write.v)
- Windows fd/HANDLE bridge：[`file_write_windows.h`](../storage/c/file_write_windows.h)
- Linux `mmap` 索引恢复：[`chunk_store_mmap_linux.c.v`](../storage/chunk_store_mmap_linux.c.v)
- Linux `writev` 批量写：[`chunk_store_writev_linux.c.v`](../storage/chunk_store_writev_linux.c.v)
- Windows coalesced batch write：[`chunk_store_writev_windows.c.v`](../storage/chunk_store_writev_windows.c.v)
- Windows AgentView fixture 写：[`test_file_write_windows.c.v`](../agentview/test_file_write_windows.c.v)

## 以后新增或修改跨平台能力的检查清单

### 构建与依赖

- [ ] 明确每个平台的编译器和 ABI，不假设 GCC/Clang/MSVC 产物可互换。
- [ ] 核对实际库文件名、动态/静态链接方式和运行时 DLL。
- [ ] 核对可选特性是否真的启用，例如 SQLite FTS5。
- [ ] staging 完整的配套头文件，而不只复制主头文件。
- [ ] 固定关键源码依赖版本；不要在同一轮诊断中同时漂移 V、USearch 和 runner image。
- [ ] V 模块使用隔离目录，并在具体 shell 中验证环境变量展开。

### 文件与持久化语义

- [ ] 同时测试 create、truncate、append、replace、reopen 和 crash-recovery 路径。
- [ ] 绕过 CRT/标准库时，重新确认 append、sharing、flush 和错误传播语义。
- [ ] 所有写循环都处理 short write 和零进展，错误中包含平台错误码。
- [ ] 原子临时文件与目标文件位于同一目录/卷。
- [ ] 长生命周期 handle 与一次性 staging handle 分开测试。
- [ ] Windows 测试覆盖 sharing violation、长路径/临时路径和已存在目标文件替换。

### CI 与诊断

- [ ] 先跑最小复现 scope，再跑单平台全量，最后跑完整矩阵。
- [ ] 测试框架输出精确到测试函数，而不是只显示失败目录。
- [ ] 保留失败的原始错误码；不要用无限重试掩盖确定性错误。
- [ ] workflow 提供手动的单平台 scope，并设置 timeout 与 concurrency cancellation。
- [ ] 检查第三方 action 的 runtime metadata 和维护状态。
- [ ] 对 `windows-latest` 的 runner image 变化保持警惕；需要可重复发布时应考虑固定 image，并单独跟踪 latest。

## 后续建议

1. 增加一个 Windows append 回归测试：同一文件多轮写入、关闭、重开后校验每条记录的 offset 和 payload，专门防止遗漏 `FILE_END` seek。
2. 为持久化错误补充 path、offset、fd/HANDLE 和 Win32 error code 上下文，减少只能从 `0 bytes written` 反推的情况。
3. 增加 durability fault-injection 测试，分别覆盖 staging 写失败、replace 前中断、replace sharing violation 和 checkpoint flush 失败。
4. 定期检查 `vmarkdown` 是否已经上游兼容 MSVC；一旦上游修复，移除 CI 中的临时 patch。
5. 评估是否将 GitHub Actions 固定到 commit SHA，并在独立维护任务中更新，以提高供应链与构建可重复性。

## 可复用原则

这次最值得保留的不是某一段 Win32 调用，而是以下四条原则：

1. **共享格式与业务语义，隔离平台 plumbing。** 平台代码应该停留在窄边界文件中。
2. **测试运行时语义，不满足于编译通过。** 文件追加、替换和 flush 的差异只有在真实测试中才会出现。
3. **一次只缩小一个变量。** 从三平台矩阵缩到 Windows，再缩到一个测试文件和一个 fixture。
4. **原生 API 是边界工具，不是默认答案。** 使用它时必须补回上层抽象原来承担的全部语义。

