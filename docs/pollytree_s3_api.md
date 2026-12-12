# PollyTree S3 API

`pollyd` 可以同时提供 GitHub REST、Polly-Link 和 S3 API。S3 API 用独立地址监听，默认关闭。`[s3_api]` 配置客户端访问的入口，`[s3]` 配置 PollyTree 仓库使用的后端存储。S3 API 可以发布本地或通过 `[s3]` 挂载的 PollyTree 库。

## 启动

先用 `pollyd auth-bootstrap ADMIN` 初始化 PollyHub。给 S3 服务账号分配需要曝光的库权限，然后为它配置一组专用的 SigV4 凭据。配置中的 `user` 是 PollyHub 用户名，`access_key_id` 是 S3 客户端使用的访问密钥 ID。查询需要库的读权限，上传需要写权限及目标分支的直接写权限。限制为只读或只能合并的分支会拒绝上传。当前 SQL 的 `ALTER BRANCH … SET WRITE_MODE` 使用本地仓库路径，S3 挂载库上的这项管理操作尚不可用。

```toml
pg_port = 5432
http_addr = "127.0.0.1:19191"

[[databases]]
name = "objects"
engine = "pollytree"
path = "./objects"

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
pollyd --config ./pollyd.toml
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
