# PollyTree S3 API

`pollyd` 可以同时提供 GitHub REST、Polly-Link 和 S3 API。S3 API 用独立地址监听，默认关闭。`[s3_api]` 配置客户端访问的入口，`[s3]` 配置 PollyTree 仓库使用的后端存储。S3 API 可以发布本地或通过 `[s3]` 挂载的 PollyTree 库。

## 本地数据库与 S3 Blob Store

`[blob_store]` 只改变文件和 SQL BLOB 内容的存放位置。表、行、分支、提交历史、对象目录、上传会话和提交回执仍由本地 PollyTree 管理。`[s3]` 用于整库挂载，不能与 `[blob_store]` 同时选择同一个库。`[s3_api]` 是客户端入口，Studio 文件管理器和 BLOB 上传仍走原有的 vhttpd Proxy 与该入口。

以下示例以 `pollyd --config pollyd.toml --db studio=pollytree:./studio` 启动。Studio 的 Meta 托管模式请参阅 [Studio 部署说明](../pollydb-studio/README.md#meta-managed-deployments)。

```toml
[blob_store]
backend = "s3"
bucket = "pollydb-assets"
prefix = "production/blobs/"
region = "ap-southeast-1"
databases = ["studio"]
# cache_dir = "./blob-cache"
# cache_max_bytes = 1073741824
# gc_grace_seconds = 86400
# endpoint = "http://127.0.0.1:9000"
```

- 可用 `uri = "s3://pollydb-assets/production/blobs"` 代替 `bucket` 和 `prefix`。省略 `databases` 时选择所有显式指定的本地库，混合引擎请指定名称。单个位置参数指定仓库时省略此项。Meta 托管模式使用独立的存储绑定。
- 预先创建桶，为进程设置 `AWS_ACCESS_KEY_ID`、`AWS_SECRET_ACCESS_KEY` 和可选的 `AWS_SESSION_TOKEN`。后端需要读取对象和条件写入对象的权限。与整库 S3 后端使用同一组 AWS 环境变量，和前端 `[s3_api]` 签名凭据分离。默认使用 AWS 区域端点，现有客户端只接受回环地址作为自定义 endpoint，可用于本机 MinIO。
- 省略配置或单独设置 `backend = "local"` 保持本地模式。开启 S3 后不会自动迁移或删除旧的本地内容。备份和恢复时必须保留本地仓库、已有的本地 `object-blobs`、对应 S3 前缀及其配置。直接关闭配置不会把远端内容复制回本地。访问同一库的所有 pollyd 进程须配置相同的后端，不带该配置的离线工具无法直接读取远端块。
- 内容块和大文件清单按 SHA-256 写入 `<prefix>/object-blobs/<digest>`，同一前缀内共享相同内容。分片持久化后才确认，文件完成上传或 SQL 绑定票据时先写清单再发布引用。传输会话绑定端点、桶和前缀，切换后端前应先完成或取消上传。
- 默认不缓存。设置 `cache_dir` 后，路径相对配置文件，每个端点、桶和前缀组合共用一份容量预算。`cache_max_bytes` 默认 1 GiB，必须为正整数，只有启用缓存后才能设置。计入的是内容文件的字节数，不含临时文件和文件系统开销。更换前缀后旧缓存不计入新预算。
- 启动时按限额清理，写入缓存前按最近访问时间从旧到新淘汰，时间精度为秒。单块超过限额时直接返回数据。命中时校验 SHA-256，损坏时重新获取。Range 只读取覆盖区间的块，并校验完整块。缓存淘汰不影响仓库中的本地原件或 S3 对象。

### 在线迁移和后台自动回收

在已有的 `[blob_store]` 配置之后按需添加下面的表。两个任务默认关闭，可以单独开启。配置在启动时读取，首次启用需要重启一次 `pollyd`。后台任务运行期间可以继续读写、提交和上传，不需要为每轮维护停服。

```toml
[blob_store.migration]
enabled = true
concurrency = 2
max_bytes_per_second = 52428800
prune_local = false
prune_after_seconds = 86400

[blob_store.gc]
enabled = true
exclusive_prefix = true
interval_seconds = 21600
grace_seconds = 86400
quarantine_seconds = 86400
batch_size = 1000
```

**仅当该实例独占非空前缀、管理全部引用库并且没有其他写入者时，才设置 `exclusive_prefix = true` 并启用自动回收。** 不可与其他主机、旧版服务、离线同步工具或依赖相同前缀的独立备份共用。启用任一后台任务时，必须使用已初始化的本地库。进程会独占这些库的维护锁，其他使用该锁的实例和手动维护命令无法同时进入。此锁不覆盖其他机器或绕过锁的程序。自动 GC 需要 List、Get 和支持 If-Match 的 Delete 权限，迁移需要 Get 和条件 Put 权限。

**在线迁移**按摘要排序，以 1 至 16 个并发任务分批复制。示例按每秒 50 MiB 的源文件字节数进行批间限速，短时流量和回读校验流量可能更高。新写入直接进入 S3。文件管理器和 SQL BLOB 继续优先读取本地原件，本地原件清理后转到 S3 和缓存。

- 每批成功后原子更新各库 `.pollydb/blob-jobs/<后端标识>/migration.json`，记录最后一个摘要、文件数、字节数、验证完成时间和清理状态。失败后重试，重启后从已完成批次继续。任务完成后退出，不持续监听外部新增的本地文件。
- 在目标仓库创建空文件 `.pollydb/blob-jobs/pause` 暂停该库迁移，删除该标记恢复。正在执行的批次会先完成。此标记不影响 GC。
- 默认保留原件。开启 `prune_local` 前请独立备份。每个库全部验证完成并等待 `prune_after_seconds` 后才进入清理阶段，每块删除前再次读取远端并核对本地 SHA-256。已完成的删除无法通过暂停撤回。

**自动 GC** 启动后立即扫描，后续每轮结束后等待 `interval_seconds`。它与下方手动回收使用相同的历史和会话扫描规则。旧配置 `blob_store.gc_grace_seconds` 仍可用，不要和 `blob_store.gc.grace_seconds` 同时设置。

1. 先按 S3 修改时间排除保护期内的对象。将其余未引用对象的摘要、ETag 和首次发现时间保存到首个库的 `.pollydb/blob-jobs/<后端标识>/<库组标识>/quarantine.json`。隔离期间对象仍在原处。
2. 后续轮次重新扫描引用。只有隔离期已满、ETag 未变且仍无引用的对象才允许删除，每轮最多删除 `batch_size` 个。扫描失败时跳过当轮删除。条件删除失败时停止本轮，下一轮重查。
3. 事务、上传和迁移会登记正在使用的摘要。扫描期间即使事务已结束，本轮也会跳过相关块。若同一摘要已经进入删除阶段，写入等待删除请求结束后再执行条件写入。重启后从本地隔离清单继续，仍须重新扫描。

### Studio 在线操作

管理端「存储管理」通过服务端签名的 `POST /<库名>/_storage?action=...` 发送命令。需要该库的管理员权限，多库共用前缀时需要系统管理员权限。访客入口不提供这些功能。管理端使用配置的服务账号，请限制对管理端监听地址的访问。以下操作不修改 TOML。

- `start`、`pause`、`resume` 分别启动、暂停、恢复当前库的迁移。关闭自动迁移时仍能手动启动，手动任务保留本地原件。启动请求和暂停标记持久化，暂停在批次边界生效。
- `clear-cache` 清理当前后端缓存目录中以摘要命名的普通文件。共用该缓存的其他库也会受到影响。清理不删除原件或远端对象，后续读取会重新填充缓存。
- `gc` 异步执行一轮在线回收，使用与自动 GC 相同的引用保护、隔离期、条件删除和批量上限。必须满足上面的独占条件并设置 `exclusive_prefix = true`，即使关闭定时任务也会在启动时获取维护独占锁并开启写入保护。任务互斥。关闭自动 GC 后，新进入隔离的对象需在隔离期满后再次手动触发才可能被删除。

### 手动存量迁移

维护命令通过 `--db` 和 `[blob_store]` 选择本地库。共享前缀时需逐一提供所有引用库。先备份仓库、S3 数据和配置。未启用后台任务和独占前缀时可在服务运行中预览，手动命令执行写操作前须停止所有相关服务、离线写入工具和其他主机上的写入者。新版混合模式守护进程持有本地共享锁，维护命令执行写操作时需要独占全部选中仓库。

```sh
# 预览本地文件数、去重后块数和原始字节数
build/pollyd blob-migrate --config pollyd.toml --db studio=pollytree:./studio
# 复制并校验，保留原件
build/pollyd blob-migrate --config pollyd.toml --db studio=pollytree:./studio --apply
# 可选，确认备份和远端可用后再执行
build/pollyd blob-migrate --config pollyd.toml --db studio=pollytree:./studio --apply --prune-local
```

迁移扫描本地 `object-blobs` 中以 SHA-256 命名的所有块和清单，包括历史内容和可能已无引用的块。预览只校验本地文件。执行时逐块读取远端，缺失时条件写入并回读校验。已存在的块也要通过哈希检查。全部验证成功才进入可选的本地清理阶段，清理前再次检查每个本地文件。中断后可重跑，已完成的写入和删除不会回滚。迁移不改写表、提交或分支。

### 手动回收 S3 未引用内容

```sh
# 预览候选摘要、数量和字节数
build/pollyd blob-gc --config pollyd.toml --db studio=pollytree:./studio
# 仅在确认下述条件后执行
build/pollyd blob-gc --config pollyd.toml --db studio=pollytree:./studio --apply --exclusive-prefix
```

**仅对独占且非空的前缀执行回收。** `--exclusive-prefix` 表示操作者确认已列出共享该前缀的全部仓库，且扫描期间没有其他写入者。本地锁无法检查其他主机、未配置的库或离线备份。若备份仍依赖同一前缀，请先独立备份所需对象。预览和执行需要列举桶及读取对象的权限，执行还需支持带 `If-Match` 的删除和相应权限。

回收会重新扫描全部保留的提交、日志中的提交、文件记录、SQL BLOB、清单及有效上传会话。删行、覆盖文件或删除分支后，只要历史提交还在引用，内容仍会保留。扫描出错或清单缺失会停止回收。只有 `<prefix>/object-blobs/` 下名称为合法摘要且不再被引用的对象才参与筛选。`gc_grace_seconds` 默认为 86400，必须为正整数，按对象最后修改时间计算，并非从失去引用时起算。分页扫描结束后按 ETag 条件删除，失败时停止，先前已完成的删除不会回滚。手动命令不等待后台任务的隔离期。不要对整个内容前缀设置按时间过期的规则。

本地集成测试使用临时仓库和 HTTP S3 模拟服务，运行 `python3 scripts/pgwire_blob_s3.py`，依赖已构建的 `build/polly`、`build/pollyd`、支持 SigV4 的 curl 和 psql。

## 启动

先用 `pollyd auth-bootstrap ADMIN` 初始化 PollyHub。给 S3 服务账号分配需要曝光的库权限，然后为它配置一组专用的 SigV4 凭据。配置中的 `user` 是 PollyHub 用户名，`access_key_id` 是 S3 客户端使用的访问密钥 ID。查询需要库的读权限，上传需要写权限及目标分支的直接写权限。限制为只读或只能合并的分支会拒绝上传。当前 SQL 的 `ALTER BRANCH … SET WRITE_MODE` 使用本地仓库路径，S3 挂载库上的这项管理操作尚不可用。

```toml
pg_port = 5432
http_addr = "127.0.0.1:19191"

[s3_api]
addr = "127.0.0.1:19192"
region = "us-east-1"
access_key_id = "polly-objects"
secret_env = "POLLY_S3_API_SECRET"
user = "object-service"
databases = ["objects"]
```

```sh
export POLLY_S3_API_SECRET='replace-with-your-secret'
pollyd --config ./pollyd.toml --db objects=pollytree:./objects
```

`databases` 也可以设为 `"*"`，公布服务账号可读的已挂载 PollyTree 库。可以在同一进程中挂载 file 和 memory 库。部署到网络时，在监听地址前配置 TLS 反向代理，并让代理保留参与签名的 Host、路径和查询参数。S3 API 的凭据与后端 S3 的凭据分别配置。

### 多客户端凭据

多个客户端使用 `credentials_file`。在 `[s3_api]` 中保留 `addr`、`region` 和 `databases`，并设置 `credentials_file = "./s3-clients.toml"`。每个 access key 映射到一个 PollyHub 用户。

```toml
# s3-clients.toml
[[credentials]]
access_key_id = "importer"
user = "import-service"
secret_file = "./private/importer.key"

[[credentials]]
access_key_id = "exporter"
user = "export-service"
secret_file = "./private/exporter.key"
```

每个 secret 文件只保存对应的原始密钥，路径相对此文件。密钥文件可以用原子替换更新，下一次鉴权就会使用新密钥。吊销时原子替换凭据清单并移除该条目；如需吊销所有条目，清单内容设为 `credentials = []`。轮换或吊销会同时使对应的旧预签名 URL 失效，其他凭据继续可用。多台 `pollyd` 要分别部署最新配置，或者读取同一份共享配置。使用旧式 `access_key_id`、`secret_env` 和 `user` 的单凭据部署可继续使用，仍在启动时加载密钥。


## 对象地址与行为

| 操作 | 对象或库的地址 |
| --- | --- |
| `ListBuckets` | `GET /` |
| `HeadBucket` | `HEAD /<database>` |
| `CreateBucket` | `PUT /<database>`，在 Meta 中创建托管 PollyTree 库 |
| `GetBucketLocation` | `GET /<database>?location` |
| `DeleteBucket` | `DELETE /<database>`，归档空的 S3 托管库并释放名称 |
| `ListObjectsV2` | `GET /<database>?list-type=2&prefix=branches/main/` |
| `HeadObject` | `HEAD /<database>/branches/<branch>/<key>` |
| `GetObject` | `GET /<database>/branches/<branch>/<key>`，支持单段 `Range` |
| `PutObject` | `PUT /<database>/branches/<branch>/<key>`，一次请求写入完整对象 |
| `DeleteObject` | `DELETE /<database>/branches/<branch>/<key>`，从当前分支删除对象 |
| `DeleteObjects` | `POST /<database>?delete`，按 XML 列表删除多个 key |
| `ListMultipartUploads` | `GET /<database>?uploads`，分页列出当前用户的进行中上传 |

- Bucket 名是已发布的库名。对象地址中的 `branches/<branch>/` 指向分支当前提交。分支名中的斜杠在逻辑对象 key 中写成 `%2F`，再交给客户端处理 HTTP URL 编码。
- `PutObject`、`HeadObject` 和 `GetObject` 返回 `x-polly-commit`。通过 `commits/<cid>/<key>` 可以读取该提交中的对象。使用 `prefix=commits/<cid>/` 可以列出历史快照对象。
- 列表请求可以按 prefix 和 delimiter 筛选。不指定版本前缀时会列出默认分支的对象。翻页使用同一个提交，请求间的新上传不会改变后续页。
- PollyTree 提交记录对象目录及内容哈希、大小、类型、ETag 等元数据。文件内容按 SHA-256 单独保存。对象先落盘，再提交分支。S3 后端通过仓库 HEAD 的条件更新发布。两个请求冲突时会返回 `409`，重试时会重新判断条件。条件已失效时返回 `412`。
- 支持 path-style 和请求头 SigV4。单次 `PutObject` 上限为 8 MiB。使用请求头鉴权上传时，需要签名实际负载的 SHA-256。支持 `Content-MD5` 和 CRC32、CRC32C、SHA-1、SHA-256 校验头。AWS `aws-chunked` 逐块签名、Bucket Policy、ACL 和版本控制配置留待后续。

单次上传和已完成的 multipart 对象都可以调用 `DeleteObject`。成功返回 `204`。删除已有对象会产生一次分支提交，并通过 `x-polly-commit` 返回提交 CID。无条件删除已不存在的 key 也返回 `204`，分支头保持原位。可以传 `If-Match` 按 ETag 删除，`*` 则要求对象存在。条件不满足时，ETag 不匹配返回 `412`，对象不存在返回 `404`。历史提交继续引用原对象、分片清单和内容块，因此仍可通过 `commits/<cid>/<key>` 读取。进行中的上传可以通过带 `uploadId` 的 `AbortMultipartUpload` 取消。[S3 条件删除](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-deletes.html)

批量删除一次最多接收 1,000 个 key，键名仍包括 `branches/<branch>/` 前缀。请求提供 `Content-MD5` 或受支持的校验头，可以在每项的 XML `ETag` 字段指定条件。同一分支上的成功删除一起提交，跨分支按各自的分支提交。响应逐项返回删除结果或失败原因，`Quiet` 模式只列失败项。[S3 批量删除](https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteObjects.html)

`ListMultipartUploads` 支持 `prefix`、`delimiter` 以及 `key-marker`、`upload-id-marker` 续页。列表只展示当前 PollyHub 用户在该库尚未终止的上传。客户端拿到 `uploadId` 后可以继续使用 `ListParts` 续传。[S3 上传列表](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListMultipartUploads.html)

可用 multipart 上传大对象，单片上限 128 MiB，完整对象上限 5 GiB。
单片上传以固定 `Content-Length` 流式写入临时文件，并在验证后按内容块存储；完整下载和 Range 下载逐块输出。五个接口、跨节点续传条件和 MinIO 测试见 [Multipart Upload 开发设计](pollytree_s3_multipart.md)。

两组 S3 后端之间的 Polly-Link 同步会一起传输提交及其引用的对象内容。本地仓库之间的旧版同步协议尚未传输这些对象内容。

### Bucket 生命周期

`CreateBucket` 和 `DeleteBucket` 适用于 **Meta 自动发现模式**。在 `[s3_api].databases` 中用 `"*"` 暴露新库，或预先列出可创建的库名。建桶需要 PollyHub 系统管理员，删桶需要库的管理员权限。名称使用 3 至 63 个小写字母、数字或连字符，以字母或数字开头和结尾。可在创建 XML 中提供与入口区域一致的 `LocationConstraint`。

创建先分配独立的 PollyTree 仓库，再在当前 Meta 发布 bucket 名。匹配 `[s3].databases` 的新库使用已配置的 S3 仓库前缀，其余新库使用本地 Meta 管理目录。后端的实体 AWS S3 或 MinIO bucket 由部署方预先创建。API 创建的库由当前 Meta 发现，重启后可继续访问。使用独立 Meta 的节点只会从同一个 S3 前缀发现经 `s3-import` 发布的共享库名绑定。[共享仓库部署](pollytree_s3.md)

删除仅适用于本 API 创建的库。任何分支仍有当前对象、存在用户 SQL 表，或仍有未完成的 multipart 上传，都会返回 `BucketNotEmpty`。删除会归档 Meta 绑定，并保留原仓库及提交历史。同名重建会获得新的仓库身份。已挂载的其他 PollyTree 库原有对象操作和 `GetBucketLocation` 保持可用。

```sh
endpoint=http://127.0.0.1:19192
aws --endpoint-url "$endpoint" s3api create-bucket --bucket documents
aws --endpoint-url "$endpoint" s3api get-bucket-location --bucket documents
aws --endpoint-url "$endpoint" s3api delete-bucket --bucket documents
```

运行 `python3 scripts/pgwire_s3_buckets.py` 验证 Meta 生命周期。使用 MinIO 时设置 `POLLY_SMOKE_S3_ENDPOINT`、`POLLY_SMOKE_S3_BUCKET` 和对应的 AWS 后端凭据。[Amazon S3 CreateBucket](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CreateBucket.html) · [Amazon S3 DeleteBucket](https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteBucket.html)


### 预签名 URL

使用该 S3 入口的 SigV4 凭据和实际访问地址在客户端签名。入口验证查询参数签名，支持 `GET`、`HEAD` 和 `PUT`，有效期为 1 秒至 7 天。接收方用签名时指定的方法、URL 和已签名的请求头发请求，权限仍由发起签名的 PollyHub 用户决定。预签名 PUT 默认允许接收方选择上传内容；可以签入 `X-Amz-Content-Sha256` 绑定内容，或签入 `If-None-Match`、`If-Match` 约束对象的创建或覆盖。带有预签名参数和请求头 Authorization 的混合鉴权会被拒绝。

## 调用示例

用 AWS CLI 时设置 path-style。以下命令使用底层 `s3api` 操作验证上传、查询、下载和删除。

```sh
export AWS_ACCESS_KEY_ID=polly-objects
export AWS_SECRET_ACCESS_KEY="$POLLY_S3_API_SECRET"
export AWS_DEFAULT_REGION=us-east-1
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required
aws configure set default.s3.addressing_style path
aws configure set default.s3.payload_signing_enabled true

endpoint=http://127.0.0.1:19192
aws --endpoint-url "$endpoint" s3api list-buckets
aws --endpoint-url "$endpoint" s3api head-bucket --bucket objects
aws --endpoint-url "$endpoint" s3api put-object --bucket objects \
  --key branches/main/report.csv --body ./report.csv --content-type text/csv --if-none-match '*'
aws --endpoint-url "$endpoint" s3api list-objects-v2 --bucket objects --prefix branches/main/
aws --endpoint-url "$endpoint" s3api head-object --bucket objects --key branches/main/report.csv
aws --endpoint-url "$endpoint" s3api get-object --bucket objects \
  --key branches/main/report.csv --range bytes=0-63 ./first-64-bytes
aws --endpoint-url "$endpoint" s3 presign s3://objects/branches/main/report.csv --expires-in 900
aws --endpoint-url "$endpoint" s3api list-multipart-uploads --bucket objects --prefix branches/main/
aws --endpoint-url "$endpoint" s3api delete-objects --bucket objects \
  --delete '{"Objects":[{"Key":"branches/main/report.csv"}]}'
aws --endpoint-url "$endpoint" s3api delete-object --bucket objects --key branches/main/report.csv
```

也可用支持 SigV4 的 curl。用 `--data-binary` 从文件读取上传负载，让 curl 计算签名所需的哈希。

```sh
curl --aws-sigv4 'aws:amz:us-east-1:s3' \
  --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
  --request PUT --data-binary @report.csv \
  --header 'Content-Type: text/csv' \
  "$endpoint/objects/branches/main/report.csv"
```

运行 `python3 scripts/pgwire_s3_api.py` 测试本地仓库。脚本使用 `build/polly` 和 `build/pollyd`，可通过 `POLLY_SMOKE_POLLY` 和 `POLLY_SMOKE_POLLYD` 指定二进制文件。测试 MinIO 后端时另设 `POLLY_SMOKE_S3_ENDPOINT`、`POLLY_SMOKE_S3_BUCKET` 及访问该 Bucket 的 AWS 凭据。

### Studio 分片代理

Studio 使用签名的 `PUT /<bucket>/_parts?partNumber=N&uploadId=ID` 上传原始二进制分片。
该入口只在 UploadPart 操作中解析上传会话。pollyd 验证 SigV4 和实际载荷摘要，
按数据库、上传 ID 和发起用户解析原始目标，再检查分支写权限与任务状态。
原有 S3 客户端仍可通过对象路径上传分片。

Workbench 仅为各自的 bucket 配置精确匹配的 PUT 代理。签名包含上游 Host、
Content-Length 和分片 SHA-256。代理应保留查询参数与签名头，并将 Host 设置为上游地址。

### Studio 分段下载

本地 PollyTree 仓库支持签名的 GET 和 HEAD 请求，路径为
`/<bucket>/_download`。请求必须绑定一个不可变的 commit，并且只指定
一个对象来源。文件使用十六进制编码的文件键 file。BLOB 使用 SQL 从真实
字段生成的临时凭据 blob。凭据绑定服务进程、数据库目录、提交与字段内容引用，
重启 pollyd 后需重新申请。服务端仍检查 S3 签名及数据库读取权限。

Studio 生成的链接有效期为五分钟。持有链接的人在有效期内可以下载该版本，
请勿记录完整查询串。响应强制作为附件返回，并禁用 MIME 嗅探和缓存。
GET 支持单段 Range，包括开放区间与后缀区间。范围有效时返回 206，
越界返回 416 和总长度。If-Range 不匹配时返回完整的 200 响应。
HEAD 返回总长度、ETag、Accept-Ranges 和 x-polly-commit。
