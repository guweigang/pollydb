# PollyTree S3 Multipart Upload 开发设计

本文说明 multipart 接口、持久化协议和 MinIO 验收步骤。Multipart 支持以下五个接口。客户端可在同一 S3 仓库的两台 `pollyd` 间续传，所有分片通过 `CompleteMultipartUpload` 一次发布为一个 PollyTree 提交。上传过程中，分支继续提供原对象或返回对象不存在。

## 首版接口

下表中的对象路径为 `/<bucket>/branches/<branch>/<key>`。`bucket` 对应通过 `[s3_api]` 发布的 PollyTree 库。

| S3 操作 | HTTP 请求 | 首版行为 |
| --- | --- | --- |
| `CreateMultipartUpload` | `POST <对象路径>?uploads` | 创建会话，保存仓库、分支、key、上传者和对象元数据，返回 `UploadId` |
| `UploadPart` | `PUT <对象路径>?partNumber=N&uploadId=ID` | 持久化分片后返回该片的 ETag。同一片号可以重传，以最后一次成功登记的分片为准 |
| `ListParts` | `GET <对象路径>?uploadId=ID` | 按片号返回已登记的片号、长度和 ETag，支持 `part-number-marker`、`max-parts` 和续页标记 |
| `CompleteMultipartUpload` | `POST <对象路径>?uploadId=ID` | 校验 XML 提交的有序片号与 ETag，发布完整对象。成功返回对象 ETag，并通过 `x-polly-commit` 返回提交 CID |
| `AbortMultipartUpload` | `DELETE <对象路径>?uploadId=ID` | 取消开放的会话，安排回收。已进入完成流程的会话返回冲突 |

沿用 path-style 和请求头 SigV4。各请求都要匹配会话绑定的仓库、分支、key 及上传者，并检查当前权限。实际发布前重新检查写权限和分支策略。历史提交地址只读。客户端可以保存 `uploadId`，也可以通过 bucket 的 `ListMultipartUploads` 查询自己仍在进行的上传，再通过 `ListParts` 恢复分片进度。`UploadPartCopy` 留待后续。

片号范围为 1 到 10,000。除最后一片外，每片至少 5 MiB。每页 `ListParts` 最多返回 1,000 片。当前单片上限 128 MiB，完整对象上限 5 GiB。现有 `PutObject` 的 8 MiB 上限继续适用。部署和验收使用固定长度、带负载签名的请求。HTTP 入口以有界缓冲接收上传分片，同时计算校验和并写入临时文件。验证后以最多 8 MiB 的内容块写入持久存储。下载响应逐块写到连接，Range 在仓库缓存中只访问覆盖范围的块。S3 节点的冷缓存仍按仓库快照恢复到磁盘。[S3 Multipart 流程](https://docs.aws.amazon.com/AmazonS3/latest/userguide/mpuoverview.html) · [S3 分片规格](https://docs.aws.amazon.com/AmazonS3/latest/userguide/qfacts.html)

## 持久化布局

| 数据 | 本地仓库 | S3 后端仓库 |
| --- | --- | --- |
| 暂存内容块 | `multipart/parts/<uploadId>/<sha256>` | 仓库前缀下的 `multipart/parts/<uploadId>/<sha256>` |
| 已发布内容块 | 仓库内按 SHA-256 寻址的 blob 目录 | 仓库前缀下复用 `objects/<sha256>` |
| 上传会话 | 仓库内独立的 `multipart/uploads/` 目录，更新时加仓库级会话锁并原子落盘 | 仓库前缀下的 `multipart/uploads/<uploadId>.json`，创建使用 `If-None-Match: *`，更新使用上一版本的 ETag |
| 已发布的分片清单 | 不可变内容对象，由 PollyTree 对象目录引用 | 同样由对象目录引用，随仓库 HEAD 发布 |
| 完成回执 | 仓库级回执索引，与分支头同一次提交日志发布 | 回执索引存于仓库 catalog，manifest 同时引用 catalog 和分支头，通过同一次仓库 HEAD 条件更新生效 |

会话保存仓库 ID、目标分支、key、稳定的上传者标识、对象元数据、创建时间、状态和分片映射。每条分片记录包含片号、长度、客户端 ETag、校验和和有序内容块引用。两个节点的认证配置需要将同一客户端凭据映射到同一个稳定的上传者标识。

`UploadPart` 将客户端分片顺序写入多个固定上限的内容块，并校验请求负载。块持久化并通过校验后，才更新会话并向客户端确认。并发上传不同片号时，节点遇到会话版本冲突后重新读取并合并更新。被冻结的会话拒绝登记新分片，迟到写入的内容块按孤立块处理。上传会话独立于分支历史和仓库快照。

`CompleteMultipartUpload` 生成带版本号的不可变清单，记录总长度及各片和内容块的有序范围。对象目录保留现有单 blob 记录的读取路径，并增加 multipart 清单引用。读取端按清单流式输出，`Range` 只读取与请求范围重叠的块。Polly-Link 组间同步传输已发布清单及目标缺失的内容块。进行中的会话留在原仓库。两台节点各用独立本地磁盘时，上传会话不会跨节点续传。

## 完成与重试协议

1. **冻结会话。** 校验完成请求的片号顺序、ETag、大小和完整性约束。对检查过的同一会话版本执行条件更新，将 `OPEN` 切到 `COMPLETING`。一起保存冻结的分片清单和完成请求摘要，摘要包括 `If-Match` 或 `If-None-Match`。相同请求可以续跑，修改片列表或条件的请求返回冲突。
2. **查回执并检查目标分支。** 从同一份已发布仓库快照读取回执索引和分支头。如果存在同一请求摘要的成功回执，直接重放原对象 ETag 和提交 CID。如果没有回执，就针对这份快照上的对象检查条件、确认所引用的块都已持久化，并构建候选提交。
3. **原子发布。** 以预期的分支头和仓库发布版本为条件，同时发布对象目录变更和回执。S3 后端先持久化候选提交、清单和携带回执索引的 catalog，再用既有的仓库 HEAD ETag 做 CAS。每次 HEAD 竞争失败都从步骤 2 继续。SQL、分支管理、Polly-Link 等其他发布路径必须保留最新回执索引。
4. **处理明确失败与未知结果。** 对象条件失效时，用同一版本检查记录终止结果并返回 `412 Precondition Failed`，不生成对象提交。发布结果未知时保留 `COMPLETING`，重读仓库回执后再决定是否执行发布。工作进程退出不影响接手，冻结的会话内容在后续节点上仍然可读。

回执属于仓库，分支覆盖、删除或重置后仍能重放。会话状态回写可以在发布成功后补做，成功的判据是 HEAD 可达的回执。`Abort` 和冻结操作竞争同一个会话版本，先成功的一方决定后续走取消还是完成。回执保留期至少覆盖该 `uploadId` 的可重试期，过期 ID 必须拒绝重放，避免清理回执后再次提交。回收内容块时须保留活动会话、冻结会话及所有保留提交引用的块。[S3 完成上传的条件请求](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CompleteMultipartUpload.html)

## 会话过期与回收

`[s3_api].multipart_ttl_seconds` 设置新上传从创建到进入完成流程的有效期，默认 86,400 秒。`multipart_gc_interval_seconds` 设置后台扫描间隔，默认 300 秒。过期会话立即从上传列表隐藏，继续上传或查询会返回 `NoSuchUpload`。即使客户端从未请求 `AbortMultipartUpload`，后台也会回收该会话的暂存目录。S3 后端凭据需能列出上传会话并删除仓库 `multipart/parts/` 前缀内的暂存对象。

暂存目录按 `uploadId` 隔离。Complete 将内容提升至可供仓库历史引用的持久地址，再发布清单及回执。扫描只删除已经取消、已经过期或已有终止回执的会话暂存目录。其他会话即使上传了相同的内容，也有自己的暂存引用。已发布内容、分片清单和已完成回执继续供历史读与幂等重放使用。升级前写入旧地址的分片按历史格式保留。

会话冻结后有一小时完成宽限期。仍未发布的冻结会话超过宽限期后，由扫描器尝试通过与 Complete 相同的仓库条件发布写入过期回执，成功后才清理暂存。并发 Complete 如果已先发布，则以原成功回执为准。为了识别暂存格式和过期回执，启用新版本前先升级共用该仓库的所有 `pollyd`。


## MinIO 双节点验收

使用 `scripts/pgwire_s3_multipart.py`。运行前提供 `POLLY_SMOKE_S3_ENDPOINT`、`POLLY_SMOKE_S3_BUCKET` 和访问 MinIO 的 AWS 凭据。脚本调用 `build/polly`、`build/pollyd` 与 `psql`，可通过 `POLLY_SMOKE_POLLY` 和 `POLLY_SMOKE_POLLYD` 指定二进制路径。不提供 endpoint 时，脚本使用同一磁盘上的共享本地仓库测试相同的提交协议。

### 搭建

- 启动一个本地 MinIO 实例，创建测试 bucket。按 [S3 后端部署指南](pollytree_s3.md#部署两台-pollyd-共享一个-aws-s3-仓库) 导入一个有初始提交的 `objects` 库。
- 启动 A、B 两台 `pollyd`。两份 `[s3]` 使用相同的 MinIO endpoint、bucket、仓库前缀和库名，各自使用独立 `cache_dir` 和 Meta 目录。两份 `[s3_api]` 用不同监听端口，并配置相同的客户端凭据和上传者映射。可参照 [S3 API 配置](pollytree_s3_api.md#启动)。
- 在 A 的 S3 API 前加一次性故障注入代理，只拦截指定 `uploadId` 的首次 Complete 响应。代理保留 SigV4 签名中的 Host、路径、查询和请求数据。通过两台节点共用的 MinIO 请求追踪记录仓库 `HEAD` 对象的 PUT 和状态。客户端关闭自动重试，测试期间暂停对 `main` 的其他写入。
- 为本次测试选择一个尚不存在的对象 key。准备三个内容不同的分片，大小分别为 32 MiB、32 MiB 和 1 MiB。记录拼接后对象的 SHA-256。通过 `POLLY_BRANCHES()` 记录 `main` 的初始提交 `H0`。

### A 上传，B 续传

1. 向 A 发起 `CreateMultipartUpload`，保存 `uploadId`。把第 1、2 片上传到 A，保存两片的 ETag。
2. 停止 A。向 B 请求同一个 `uploadId` 的 `ListParts`。断言 B 返回第 1、2 片且 ETag 相同。只向 B 上传第 3 片。
3. 通过 B 验证 `HeadObject` 仍返回 `404`，分支头仍是 `H0`。重新启动 A，向 A 请求同一会话，确认三片均可见。这一步结束时保留同一个未完成上传，进入下一用例。

### Complete 成功后丢响应，再换节点重试

1. 将同一份 Complete XML 发给 A 的代理，包含三片按顺序排列的 `PartNumber` 和 `ETag`。代理等待 A 返回完整且可解析的 `CompleteMultipartUploadResult`，记录对象 ETag 和 `x-polly-commit`，再关闭客户端连接，丢弃整份响应。断言客户端只收到传输错误，代理记录的上游 Complete 请求只有一次。
2. 在重试前，通过 B 查询 `main` 的 HEAD，断言其等于代理记录的提交 `H1`，且 `H1` 的父提交是 `H0`。停止 A，向 B 重发相同 `uploadId`、XML 和条件头，不重新创建上传。
3. 断言 B 成功返回相同的对象 ETag 和 `H1`。再查分支头仍为 `H1`，通过 `POLLY_LOG('main', 2)` 确认最近两条提交依次为 `H1`、`H0`。对比 MinIO 追踪记录，确认重试期间没有为这次上传再次条件更新仓库 HEAD。
4. 从 B 下载完整对象并核对 SHA-256。再验证跨分片边界的 `Range` 返回正确字节，并可通过 `commits/<H1>/<key>` 读取同一对象。

补充并发用例在新会话上并行向 A、B 发起相同 Complete。两个成功结果应对应同一 ETag 和提交 CID。若另一个写入先改变了目标对象，使 Complete 的 `If-Match` 失效，应返回 `412`，目标对象保持并发写入后的内容。


### 删除已发布的 multipart 对象

用该对象的完整 ETag 从 A 调用 `DeleteObject`。在 B 上验证当前分支的 `GetObject` 和 `HeadObject` 返回 `404`，列表不再包含该 key；通过原提交 CID 仍可读取跨分片范围。重复无条件删除返回 `204`，仓库 HEAD 保持原位。重试原 Complete 仍返回原提交 CID，删除后的分支不会重新出现该对象。

### 流式传输、凭据轮换与回收

运行 `scripts/pgwire_s3_ops.py`。环境变量与前面的 MinIO 脚本一致。测试上传三个各 96 MiB 的分片，逐块校验下载的 288 MiB 对象以及跨分片 Range。在两台节点运行时替换密钥文件和凭据清单，验证单独轮换、撤销和旧预签名 URL 失效。最后等待短周期上传过期，验证 MinIO 的会话暂存块被清除，已删除对象的历史提交仍可读取。
