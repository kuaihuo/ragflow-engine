# ragflow-engine

[English](./README.md) | **简体中文**

基于 [RAGFlow](https://github.com/infiniflow/ragflow) `v0.25.6` 构建的**无头 RAG 引擎**。
RAGFlow 在此作为中间件运行:其他平台持有自己的用户、界面和对话,通过 REST API 调用本引擎
完成文档解析、索引和检索。

**本部署没有 web UI** —— 没有 nginx、没有前端资源、没有管理后台、没有反向代理。
对外交付物就是 Bearer 认证的 REST API。

- 部署参考:[`docker/README.md`](./docker/README.md)
- 调用方接入脚本:[`docker/engine_bootstrap.sh`](./docker/engine_bootstrap.sh)

---

## 目录

- [架构](#架构)
- [第一部分 —— 引擎运维](#第一部分--引擎运维)(构建、启动、接入、扩容、日志)
- [第二部分 —— 调用引擎](#第二部分--调用引擎)(调用操作指导:端点、解析生命周期、约束、排障)
- [与上游 RAGFlow 的关系](#与上游-ragflow-的关系)
- [许可](#许可)

## 架构

```
                        docker network: ragflow-engine
调用方平台 ────────────────────────────────────────────┐
(maxkb / new-api / ...)        http://ragflow-api:9380 │
                                                       ▼
                            ┌─────────────────────────────────┐
                            │  ragflow-api  (瘦身镜像)         │
                            │  · api/ragflow_server.py (PID 1)│
                            │  · task_executor workers (WS)   │
                            │    切块 · 向量化 · 索引          │
                            └───────┬──────────┬──────────┬───┘
                                    │          │          │
             ┌──────────────────────┼──────────┼──────────┼───────────────┐
             ▼                      ▼          ▼          ▼               ▼
        mysql (用户、         elasticsearch redis     minio         mineru-api
        数据集、任务、        (chunk +    (任务       (源文件、      (PDF 版面
        进度)                 向量索引)    队列)       图片)          解析/OCR,GPU
                                                                   可选)
```

- `ragflow-api` —— [`Dockerfile.api`](./Dockerfile.api) 构建的瘦身镜像
  (约 6.5GB,上游完整镜像 17.5GB)。携带完整 venv(含 torch)和 deepdoc ONNX
  权重,因此同时运行 HTTP API **和**任务执行器(`--workers`,默认 1)。相对发布镜像
  砍掉:web bundle + nginx、texlive、JDK + tika、chrome —— 老 `.doc`/`.ppt`
  回退和网页抓取降级为警告。需要时,可在旁边用完整镜像再挂执行器容器
  (`entrypoint.sh --disable-webserver`),Redis 消费者组会自动分配任务。
- `mineru-api` —— 独立的 MinerU 2.6 服务([`Dockerfile.mineru`](./Dockerfile.mineru)),
  引擎经 HTTP 访问 `http://mineru-api:8000`;GPU 可选。
- 基础存储(MySQL、Elasticsearch、Redis、MinIO)来自共享的
  `docker-compose-base.yml`,与上游一致。

---

# 第一部分 —— 引擎运维

## 快速开始

```bash
# 1. 构建(国内加 --build-arg NEED_MIRROR=1)
docker build -f Dockerfile.api -t ragflow-api:v0.25.6 .
docker build -f Dockerfile.mineru -t ragflow-mineru:2.6 .

# 2. 启动(基础存储没起就先起;注意 --no-deps)
cd docker
docker compose -f docker-compose-base.yml up -d
docker compose -f docker-compose-api.yml up -d --no-deps ragflow-api mineru-api

# 3. 接入调用方 —— 注册租户、铸 API token、复制可用的 embedding 模型,
#    可选创建数据集
./engine_bootstrap.sh caller@example.com 'a-password' caller --dataset caller-kb
# -> 输出 Bearer token 和数据集 id

# 4. 首次检索
curl -s localhost:9380/api/v1/retrieval \
  -H "Authorization: Bearer ragflow-..." \
  -H 'Content-Type: application/json' \
  -d '{"question": "...", "dataset_ids": ["<dataset-id>"]}'
```

`docker/.env` 需要 MinerU 客户端变量(`MINERU_APISERVER=http://mineru-api:8000`、
`MINERU_BACKEND`、`MINERU_MODEL_SOURCE`),接入期间 `REGISTER_ENABLED=1`,
接入完成后改回 0。

## 运维速查

```bash
docker compose -f docker-compose-api.yml up -d --no-deps ragflow-api   # 应用变更
WS=2 docker compose -f docker-compose-api.yml up -d --no-deps ragflow-api   # 执行器并发
docker logs docker-ragflow-api-1 2>&1 | grep heartbeat | tail -1       # 队列: pending/lag/current
curl -s localhost:9380/api/v1/system/healthz                           # 依赖健康
```

- 解析队列健康:执行器心跳里的 `pending`(积压)、`lag`(滞后)、`current`
  (进行中任务)一眼可见摄取是否卡住。
- 日志落在 `docker/ragflow-logs/`(API:`ragflow_logs/`,解析:`task_executor_*.log`)。
- 解析失败不自动重试:修好原因后重新触发 `parse`,未变化的页段会复用旧结果。
- `docker/.env` 属于单部署配置,本仓库刻意不提交;所需变量见
  `docker-compose-api.yml` 头部注释。
- 新租户注册依赖 `REGISTER_ENABLED=1`;调用方接入完成后改回 0 并
  `up -d --no-deps ragflow-api`。

---

# 第二部分 —— 调用引擎

调用操作指导书。以下内容面向已运行的引擎和已铸出的 Bearer token;所有示例均已在当前
部署(v0.25.6,API + 进程内执行器 + MinerU)上实测通过。

## 1. 基本信息

| 项 | 值 |
|---|---|
| 服务地址(宿主机) | `http://<引擎主机>:9380` |
| 服务地址(同主机容器) | `http://ragflow-api:9380`(需接入 `ragflow-engine` docker 网络) |
| 认证方式 | 每个端点 `Authorization: Bearer <API token>`(healthz 除外) |
| 健康检查 | `GET /api/v1/system/healthz`(免认证;500 = 依赖故障) |
| API 前缀 | `/api/v1` |
| 返回格式 | JSON:`{"code": <0 或错误码>, "message": "...", "data": ...}` |

一个 token = 一个租户。数据集、文档、chunk 都归属该租户,租户之间完全隔离。
**每个调用方平台使用独立 token,不要共用。**

## 2. 接入(每个调用方一次)

在引擎主机上执行(需要 jq / openssl / curl / docker,以及引擎 MySQL 容器的访问权):

```bash
./engine_bootstrap.sh <email> <password> <nickname> [--dataset <名称>]
```

脚本依次完成:

1. `POST /api/v1/users` 注册用户(密码 RSA 加密,与 web UI 发送方式一致;
   "already registered" 视为成功)
2. `POST /api/v1/auth/login` 登录拿 session
3. `POST /api/v1/system/tokens` 铸 API token —— **这就是后续所有调用的 Bearer 凭证**
4. 复制一份可用的 embedding 模型配置到新租户(直连 MySQL;REST 无此能力)
5. 可选:创建数据集

环境变量:`RAGFLOW_API`(默认 `http://127.0.0.1:9380`)、`EMBED_MODEL`(默认自动选
本部署中支撑数据集最多的 embedding 模型)、`MYSQL_CONTAINER`(默认 `docker-mysql-1`)。

记下输出的 `api token` 和 `dataset id`。**Token 等同于该租户的全部数据权限,请按密码
标准保管**;遗失可重新执行脚本(会铸新 token),或让引擎管理员吊销旧的。

## 3. 五分钟跑通闭环

从零到检索出结果的可复制脚本(需 `jq`):

```bash
API=http://127.0.0.1:9380

# --- ① 一次性接入(引擎主机上执行) ---
cd /path/to/ragflow-engine
out=$(RAGFLOW_API=$API bash docker/engine_bootstrap.sh \
        my-app@corp.local 'A-Secret-Passw0rd' my-app --dataset my-app-kb)
TOKEN=$(echo "$out" | grep 'api token' | awk '{print $NF}')   # ragflow-xxxx
KB=$(echo "$out"   | grep '^dataset'        | awk '{print $NF}')

# --- ② 上传文档 ---
cat > /tmp/faq.txt <<'EOF'
报销流程:登录 OA 后在"财务中心"提交报销单,发票需为当年有效发票。
报销审批时长一般为 3 个工作日,超过 5 个工作日请联系财务专员。
EOF
DOC=$(curl -s -X POST "$API/api/v1/datasets/$KB/documents" \
  -H "Authorization: Bearer $TOKEN" -F "file=@/tmp/faq.txt" \
  | jq -r '.data[0].id')

# --- ③ 触发解析 ---
curl -s -X POST "$API/api/v1/datasets/$KB/documents/parse" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d "{\"document_ids\": [\"$DOC\"]}"

# --- ④ 轮询(run=DONE 即可检索;FAIL 见排障) ---
until [ "$(curl -s "$API/api/v1/datasets/$KB/documents?id=$DOC" \
  -H "Authorization: Bearer $TOKEN" | jq -r '.data.docs[0].run')" = "DONE" ]; do
  sleep 3
done

# --- ⑤ 检索 ---
curl -s "$API/api/v1/retrieval" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d "{\"question\": \"报销要多久审批完?\", \"dataset_ids\": [\"$KB\"]}" \
  | jq '.data.chunks[0].content'
```

## 4. 端点手册

### 4.1 数据集(datasets)

**创建** `POST /api/v1/datasets`

```json
{
  "name": "my-app-kb",
  "description": "可选",
  "embedding_model": "Qwen3-Embedding-8B___OpenAI-API@OpenAI-API-Compatible",
  "chunk_method": "naive",
  "parser_config": { "chunk_token_num": 512, "delimiter": "\\n!?;。;！?;" }
}
```

| 字段 | 必填 | 说明 |
|---|---|---|
| `name` | ✅ | 租户内唯一 |
| `embedding_model` | — | 省略用租户默认模型。**创建后不可换**;一次检索的多个数据集必须同模型 |
| `chunk_method` | — | `naive`(默认)/`book`/`laws`/`manual`/`paper`/`table`/`picture`/`one` 等 |
| `parser_config` | — | 切块参数;`naive` 常用 `chunk_token_num`(默认 512)、`delimiter`、`auto_keywords`、`auto_questions` |

返回 `data.id` 即数据集 id。

**其他**:列表 `GET /api/v1/datasets?page=1&page_size=30&name=...`;单个
`GET /api/v1/datasets/<id>`;更新 `PUT /api/v1/datasets/<id>`(name / description /
parser_config);删除 `DELETE /api/v1/datasets`,body `{"ids": ["..."]}`(连带删除
其下文档与索引)。

### 4.2 文档(documents)

**上传** `POST /api/v1/datasets/<dataset_id>/documents` —— multipart 字段 `file`。
常用格式:pdf、docx、xlsx、pptx、txt、md、json、csv、图片。大小上限默认 128MB。
返回 `data[].id` 即文档 id。

**列表** `GET /api/v1/datasets/<dataset_id>/documents`

| 参数 | 说明 |
|---|---|
| `id` | 按 document_id 精确查询(可逗号分隔多个) |
| `keywords` | 按文件名模糊过滤 |
| `page` / `page_size` | 默认 1 / 30 |
| `orderby` / `desc` | 默认 `create_time` 降序 |
| `suffix` | 按后缀过滤,如 `["pdf","txt"]` |

返回 `data.docs[]`,每项含 `id`、`name`、`chunk_count`、`run`(解析状态)、
`progress`、`progress_msg`(解析日志/错误信息)、`create_date`。

**单个**:`GET /api/v1/datasets/<id>/documents/<doc_id>`;**删除**:
`DELETE /api/v1/datasets/<id>/documents`,body `{"ids": [...]}`。

### 4.3 解析(异步,必读)

**触发** `POST /api/v1/datasets/<dataset_id>/documents/parse`

```json
{ "document_ids": ["<doc_id>", "<doc_id>"] }
```

body 字段是 `document_ids`(不是 `id`)。返回
`{"code":0,"data":{"success_count":N}}`。

**停止** `POST /api/v1/datasets/<dataset_id>/documents/stop`,body 同上(仅 RUNNING
状态可停;引擎会清理已写入的部分索引)。

解析是异步的:任务进入 Redis 队列,由执行器消费。轮询文档列表的 `run` 字段:

| run 值 | 含义 |
|---|---|
| `UNSTART` / `0` | 排队中 |
| `RUNNING` / `1` | 解析中(`progress` 0~1) |
| `CANCEL` / `2` | 已取消 |
| `DONE` / `3` | 成功,可检索 |
| `FAIL` / `4` | 失败,看 `progress_msg` 尾部(带 `[ERROR]` 前缀) |

小文本通常秒级完成;大 PDF(走 MinerU)按页数耗时。轮询间隔 3~5 秒;FAIL 时把
`progress_msg` 反馈给引擎管理员。

### 4.4 检索(核心)

**`POST /api/v1/retrieval`**

```json
{
  "question": "报销审批要多久?",
  "dataset_ids": ["<dataset_id>"],
  "document_ids": ["<可选:限定在指定文档内>"],
  "page": 1,
  "page_size": 30,
  "similarity_threshold": 0.2,
  "vector_similarity_weight": 0.3,
  "top_k": 1024,
  "highlight": false
}
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `question` | 必填 | 查询文本 |
| `dataset_ids` | 必填 | 数据集列表,**必须使用同一 embedding 模型** |
| `document_ids` | — | 限定检索范围到指定文档 |
| `page` / `page_size` | 1 / 30 | 对最终结果分页 |
| `similarity_threshold` | 0.2 | 相似度阈值,低于此值不返回;调低 = 召回多 |
| `vector_similarity_weight` | 0.3 | 向量得分权重(词面得分 = 1 − 该值);语义场景调高,精确匹配场景调低 |
| `top_k` | 1024 | 参与排序的候选数 |
| `highlight` | false | 是否在 `content` 中加 `<em>` 高亮 |
| `rerank_id` | — | 重排模型 id(需租户已配置) |
| `keyword` | false | `true` 时先用 LLM 抽取查询关键词扩写再检索(更准但更慢) |
| `cross_languages` | — | 跨语言检索,如 `["en"]` 先把查询译成英文再检 |
| `use_kg` / `toc_enhance` | false | GraphRAG / 目录增强,需数据集启用对应特性 |

返回 `data`:

```json
{
  "total": 5,
  "chunks": [
    {
      "id": "chunk_id",
      "content": "chunk 原文",
      "content_ltks": "(内部字段,可忽略)",
      "document_id": "...",
      "dataset_id": "...",
      "document_keyword": "来源文件名",
      "important_keywords": ["..."],
      "similarity": 0.83,
      "vector_similarity": 0.91,
      "term_similarity": 0.75,
      "highlight": "..."
    }
  ],
  "doc_aggs": { "doc_id": { "doc_name": "faq.txt", "count": 2 } }
}
```

按 `similarity` 降序。典型 RAG 用法:取 `page_size` 条 chunk 拼进自己的 prompt。

**Dify 兼容**:使用 Dify 外部知识库协议的平台改调 `POST /api/v1/dify/retrieval`
(同样 Bearer 认证)。

### 4.5 Chunks(可选,精细化管理)

- 列某文档全部分块:`GET /api/v1/datasets/<id>/documents/<doc_id>/chunks?page=1&page_size=30`
- 手工加分块(不经解析):`POST /api/v1/datasets/<id>/documents/<doc_id>/chunks`,
  body `{"content": "...", "important_keywords": [...]}`
- 改/删分块:`PUT` / `DELETE` 同路径带 `/<chunk_id>`

手工加的 chunk 自动向量化入索引,立即可检索。

## 5. 约束清单

1. **一次检索的多个数据集必须用同一 embedding 模型**,否则报
   "Datasets use different embedding models";数据集的模型创建后不可更换,要换只能重建。
2. 上传为单文件 multipart;批量请循环或并发调用。文件上限默认 128MB。
3. 解析失败不自动重试;修正问题后重新触发 parse 即可,未变化的页段会复用旧结果。
4. 分页默认 `page=1, page_size=30`;检索的 `page_size` 建议不超过 200。
5. Token 权限等同租户全部数据,按密钥管理;泄露请立即让管理员吊销。
6. 引擎不提供对话补全能力(调用方自带 LLM);`/openai/...` 兼容端点走 session
   认证,不属于引擎开放面。

## 6. 常见问题排查

| 现象 | 原因与处理 |
|---|---|
| `code=109` / 401 | token 错误或已吊销;检查头格式 `Bearer ragflow-...` |
| `code=102` "You don't own the dataset" | 数据集不属于该 token 的租户,或 id 拼错 |
| `code=102` "`dataset_ids` is required" 等 | 请求体字段名/类型不对(parse 要 `document_ids` **数组**) |
| 解析一直 `UNSTART`/`RUNNING` 不动 | 执行器未运行或队列堆积 —— 把文档 id + 时间点交给管理员(看 API 容器日志里心跳的 `pending/lag/current`) |
| `run=FAIL` | 读该文档 `progress_msg` 尾部:常见为文件损坏、格式不支持、embedding 服务不可达 |
| 检索返回 0 条 | ①`run` 还没到 DONE;②`similarity_threshold` 过高;③问题与文档语言差异大(试 `cross_languages` 或调低阈值) |
| healthz 500 | 引擎依赖(MySQL/ES/Redis/MinIO)异常,联系管理员,非调用方问题 |

---

## 与上游 RAGFlow 的关系

Python 与前端源码**与上游 `v0.25.6` 标签逐字节一致** —— 零补丁。本仓库新增的全部
内容是打包、部署和接入:

| 新增 | 用途 |
|---|---|
| `Dockerfile.api`(+ dockerignore) | 瘦身 API 镜像;venv 从发布镜像抽取 |
| `Dockerfile.mineru`(+ dockerignore) | MinerU 2.6 API 服务镜像 |
| `docker/docker-compose-api.yml` | 分层部署编排 |
| `docker/entrypoint_api.sh` | API 容器入口(`--workers`、`--skip-db-init`、`--enable-mcpserver` 等) |
| `docker/engine_bootstrap.sh` | 无头调用方接入 |
| `CLAUDE.md`、本 README、`docker/README.md` | 文档 |

本仓库**有意钉死在 `v0.25.6`**:`Dockerfile.api` 从 `infiniflow/ragflow:v0.25.6`
抽取 venv,而 Python 源码来自本检出。引入更新的上游版本时,必须同一步 bump
`RAGFLOW_BASE_IMAGE`(以及任何完整镜像执行器的 `RAGFLOW_IMAGE`)。

上游 README —— 功能介绍、web UI、全家桶部署、社区 —— 描述的是本仓库的来源产品而非
本部署;见 [infiniflow/ragflow](https://github.com/infiniflow/ragflow) 或本仓库
git 历史。

## 许可

Apache-2.0,与上游一致。见 [LICENSE](./LICENSE)。
