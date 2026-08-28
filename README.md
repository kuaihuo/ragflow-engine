# ragflow-engine

**[English](./README.md)** | [简体中文](./README_zh.md)

A headless RAG engine built from [RAGFlow](https://github.com/infiniflow/ragflow)
`v0.25.6`. RAGFlow runs here as a middleware service: other platforms own their
users, UI and chat, and call this engine over its REST API for document parsing,
indexing and retrieval.

**There is no web UI in this deployment** — no nginx, no web bundle, no admin
server, no reverse proxy. The product surface is the Bearer-token REST API.

- Deployment reference: [`docker/README.md`](./docker/README.md)
- Caller onboarding script: [`docker/engine_bootstrap.sh`](./docker/engine_bootstrap.sh)

---

## Contents

- [Architecture](#architecture)
- [Part I — Operating the engine](#part-i--operating-the-engine)
  (build, start, onboard, scale, logs)
- [Part II — Calling the engine](#part-ii--calling-the-engine)
  (the caller operations guide: endpoints, parsing lifecycle, constraints, troubleshooting)
- [Relationship to upstream RAGFlow](#relationship-to-upstream-ragflow)
- [License](#license)

## Architecture

```
                        docker network: ragflow-engine
calling platforms ─────────────────────────────────────┐
(maxkb / new-api / ...)        http://ragflow-api:9380 │
                                                       ▼
                            ┌─────────────────────────────────┐
                            │  ragflow-api  (slim image)      │
                            │  · api/ragflow_server.py (PID 1)│
                            │  · task_executor workers (WS)   │
                            │    chunking · embedding · index │
                            └───────┬──────────┬──────────┬───┘
                                    │          │          │
             ┌──────────────────────┼──────────┼──────────┼───────────────┐
             ▼                      ▼          ▼          ▼               ▼
        mysql (users,        elasticsearch redis     minio         mineru-api
        datasets, tasks,     (chunk +     (task      (source       (PDF layout
        progress)            vector idx)  queue)     files,        & OCR, GPU
                                                                   optional)
```

- `ragflow-api` — slim image built by [`Dockerfile.api`](./Dockerfile.api)
  (~6.5GB vs 17.5GB upstream). Carries the full venv (torch included) and the
  deepdoc ONNX weights, so it runs both the HTTP API **and** the task executors
  (`--workers`, default 1). Dropped vs the release image: web bundle + nginx,
  texlive, JDK + tika, chrome — legacy `.doc`/`.ppt` fallback and web crawling
  degrade with a warning. Need them? Run a full-image executor container
  (`entrypoint.sh --disable-webserver`) alongside; the Redis consumer group
  distributes tasks across all executors.
- `mineru-api` — standalone MinerU 2.6 service ([`Dockerfile.mineru`](./Dockerfile.mineru)),
  reached over HTTP at `http://mineru-api:8000`; GPU optional.
- Base stores (MySQL, Elasticsearch, Redis, MinIO) come from the shared
  `docker-compose-base.yml`, unchanged from upstream.

---

# Part I — Operating the engine

## Quick start

```bash
# 1. build (add --build-arg NEED_MIRROR=1 behind the GFW)
docker build -f Dockerfile.api -t ragflow-api:v0.25.6 .
docker build -f Dockerfile.mineru -t ragflow-mineru:2.6 .

# 2. start (base stores first if not already up; then — mind the --no-deps)
cd docker
docker compose -f docker-compose-base.yml up -d
docker compose -f docker-compose-api.yml up -d --no-deps ragflow-api mineru-api

# 3. onboard a caller — registers the tenant, mints the API token,
#    copies a working embedding model into it, optionally creates a dataset
./engine_bootstrap.sh caller@example.com 'a-password' caller --dataset caller-kb
# -> prints the Bearer token and dataset id

# 4. first retrieval
curl -s localhost:9380/api/v1/retrieval \
  -H "Authorization: Bearer ragflow-..." \
  -H 'Content-Type: application/json' \
  -d '{"question": "...", "dataset_ids": ["<dataset-id>"]}'
```

`docker/.env` needs the MinerU client vars (`MINERU_APISERVER=http://mineru-api:8000`,
`MINERU_BACKEND`, `MINERU_MODEL_SOURCE`) and `REGISTER_ENABLED=1` while
onboarding; flip registration back to 0 afterwards.

## Operations cheat-sheet

```bash
docker compose -f docker-compose-api.yml up -d --no-deps ragflow-api   # apply changes
WS=2 docker compose -f docker-compose-api.yml up -d --no-deps ragflow-api   # executor concurrency
docker logs docker-ragflow-api-1 2>&1 | grep heartbeat | tail -1       # queue: pending/lag/current
curl -s localhost:9380/api/v1/system/healthz                           # dependency health
```

- Parsing queue health: the executor heartbeat's `pending` (backlog), `lag`
  (behindness) and `current` (tasks in flight) tell you at a glance whether
  ingestion is stuck.
- Logs land in `docker/ragflow-logs/` (`ragflow_logs/` for the API,
  `task_executor_*.log` for parsing).
- A parse failure is not auto-retried: fix the cause and re-trigger `parse`;
  unchanged page ranges are reused from the previous run.
- `docker/.env` is per-deployment and deliberately uncommitted here; the
  variables this stack needs are listed in the `docker-compose-api.yml` header.
- New-tenant registration requires `REGISTER_ENABLED=1`; flip it back to 0 and
  `up -d --no-deps ragflow-api` once callers are onboarded.

---

# Part II — Calling the engine

The caller operations guide. Everything here works against a running engine and
a minted Bearer token; all examples were verified against this deployment
(v0.25.6, API + in-container executors + MinerU).

## 1. Basics

| Item | Value |
|---|---|
| Base URL (host) | `http://<engine-host>:9380` |
| Base URL (containers on the same host) | `http://ragflow-api:9380` (join the `ragflow-engine` docker network) |
| Auth | `Authorization: Bearer <API token>` on every endpoint except healthz |
| Health check | `GET /api/v1/system/healthz` (unauthenticated; 500 = a dependency is down) |
| API prefix | `/api/v1` |
| Response envelope | JSON: `{"code": <0 or error code>, "message": "...", "data": ...}` |

One token = one tenant. Datasets, documents and chunks belong to that tenant
and are fully isolated across tenants. **Use one token per calling platform;
never share.**

## 2. Onboarding (once per caller)

Run on the engine host (needs jq / openssl / curl / docker, and access to the
engine's MySQL container):

```bash
./engine_bootstrap.sh <email> <password> <nickname> [--dataset <name>]
```

The script, in order:

1. `POST /api/v1/users` — register the user (password RSA-encrypted exactly
   like the web UI would send it; "already registered" counts as success)
2. `POST /api/v1/auth/login` — log in for a session
3. `POST /api/v1/system/tokens` — mint the API token: **this is the Bearer
   credential for everything that follows**
4. Copy a working embedding-model config into the new tenant (direct MySQL
   insert — the REST API has no headless way to hand a custom model to a fresh
   tenant)
5. Optionally create a dataset

Env vars: `RAGFLOW_API` (default `http://127.0.0.1:9380`), `EMBED_MODEL`
(default: auto — the embedding model backing the most datasets in this
deployment), `MYSQL_CONTAINER` (default `docker-mysql-1`).

Keep the printed `api token` and `dataset id`. **The token carries the
tenant's full data permissions — treat it like a password.** If lost, rerun the
script (it mints a new token) or have the operator revoke the old one.

## 3. End-to-end in five minutes

Copy-paste loop from nothing to a retrieval hit (needs `jq`):

```bash
API=http://127.0.0.1:9380

# --- ① one-time onboarding (on the engine host) ---
cd /path/to/ragflow-engine
out=$(RAGFLOW_API=$API bash docker/engine_bootstrap.sh \
        my-app@corp.local 'A-Secret-Passw0rd' my-app --dataset my-app-kb)
TOKEN=$(echo "$out" | grep 'api token' | awk '{print $NF}')   # ragflow-xxxx
KB=$(echo "$out"   | grep '^dataset'        | awk '{print $NF}')

# --- ② upload a document ---
cat > /tmp/faq.txt <<'EOF'
Expense claims: submit the form in "Finance Center" after logging into the OA;
invoices must still be valid in the current year.
Approval usually takes 3 working days; contact finance if it exceeds 5.
EOF
DOC=$(curl -s -X POST "$API/api/v1/datasets/$KB/documents" \
  -H "Authorization: Bearer $TOKEN" -F "file=@/tmp/faq.txt" \
  | jq -r '.data[0].id')

# --- ③ trigger parsing ---
curl -s -X POST "$API/api/v1/datasets/$KB/documents/parse" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d "{\"document_ids\": [\"$DOC\"]}"

# --- ④ poll (run=DONE means retrievable; FAIL → see troubleshooting) ---
until [ "$(curl -s "$API/api/v1/datasets/$KB/documents?id=$DOC" \
  -H "Authorization: Bearer $TOKEN" | jq -r '.data.docs[0].run')" = "DONE" ]; do
  sleep 3
done

# --- ⑤ retrieve ---
curl -s "$API/api/v1/retrieval" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d "{\"question\": \"How long does expense approval take?\", \"dataset_ids\": [\"$KB\"]}" \
  | jq '.data.chunks[0].content'
```

## 4. Endpoint reference

### 4.1 Datasets

**Create** `POST /api/v1/datasets`

```json
{
  "name": "my-app-kb",
  "description": "optional",
  "embedding_model": "Qwen3-Embedding-8B___OpenAI-API@OpenAI-API-Compatible",
  "chunk_method": "naive",
  "parser_config": { "chunk_token_num": 512, "delimiter": "\\n!?;。;！?;" }
}
```

| Field | Required | Notes |
|---|---|---|
| `name` | ✅ | unique within the tenant |
| `embedding_model` | — | defaults to the tenant's model. **Fixed at creation**; all datasets in one retrieval must share it |
| `chunk_method` | — | `naive` (default) / `book` / `laws` / `manual` / `paper` / `table` / `picture` / `one` ... |
| `parser_config` | — | chunking options; `naive` commonly uses `chunk_token_num` (default 512), `delimiter`, `auto_keywords`, `auto_questions` |

The response's `data.id` is the dataset id.

**Others**: list `GET /api/v1/datasets?page=1&page_size=30&name=...`; single
`GET /api/v1/datasets/<id>`; update `PUT /api/v1/datasets/<id>` (name /
description / parser_config); delete `DELETE /api/v1/datasets` with body
`{"ids": ["..."]}` (removes its documents and indexes too).

### 4.2 Documents

**Upload** `POST /api/v1/datasets/<dataset_id>/documents` — multipart field
`file`. Common formats: pdf, docx, xlsx, pptx, txt, md, json, csv, images.
Default size cap 128MB. The response's `data[].id` is the document id.

**List** `GET /api/v1/datasets/<dataset_id>/documents`

| Param | Notes |
|---|---|
| `id` | exact document_id lookup (comma-separated for several) |
| `keywords` | fuzzy match on file name |
| `page` / `page_size` | defaults 1 / 30 |
| `orderby` / `desc` | default `create_time`, descending |
| `suffix` | filter by extension, e.g. `["pdf","txt"]` |

Response `data.docs[]` items carry `id`, `name`, `chunk_count`, `run` (parse
status), `progress`, `progress_msg` (parse log / error text), `create_date`.

**Single**: `GET /api/v1/datasets/<id>/documents/<doc_id>`; **delete**:
`DELETE /api/v1/datasets/<id>/documents` with body `{"ids": [...]}`.

### 4.3 Parsing (async — read this)

**Trigger** `POST /api/v1/datasets/<dataset_id>/documents/parse`

```json
{ "document_ids": ["<doc_id>", "<doc_id>"] }
```

The body field is `document_ids` (not `id`). Response:
`{"code":0,"data":{"success_count":N}}`.

**Stop** `POST /api/v1/datasets/<dataset_id>/documents/stop`, same body (only
valid while RUNNING; the engine cleans up partial indexes).

Parsing is asynchronous: the task goes to a Redis queue and is consumed by the
executor. Poll the document list's `run` field:

| run | Meaning |
|---|---|
| `UNSTART` / `0` | queued |
| `RUNNING` / `1` | parsing (`progress` 0~1) |
| `CANCEL` / `2` | cancelled |
| `DONE` / `3` | success — retrievable |
| `FAIL` / `4` | failed — read the tail of `progress_msg` (prefixed `[ERROR]`) |

Small texts finish in seconds; large PDFs (MinerU route) scale with page count.
Poll every 3-5s; on FAIL forward `progress_msg` to the engine operator.

### 4.4 Retrieval (the core)

**`POST /api/v1/retrieval`**

```json
{
  "question": "How long does expense approval take?",
  "dataset_ids": ["<dataset_id>"],
  "document_ids": ["<optional: restrict to these documents>"],
  "page": 1,
  "page_size": 30,
  "similarity_threshold": 0.2,
  "vector_similarity_weight": 0.3,
  "top_k": 1024,
  "highlight": false
}
```

| Param | Default | Notes |
|---|---|---|
| `question` | required | the query |
| `dataset_ids` | required | datasets — **must share one embedding model** |
| `document_ids` | — | restrict the search scope |
| `page` / `page_size` | 1 / 30 | paginate the final result |
| `similarity_threshold` | 0.2 | chunks below this are dropped; lower = more recall |
| `vector_similarity_weight` | 0.3 | vector score weight (term weight = 1 − this); raise for semantics, lower for exact-match |
| `top_k` | 1024 | candidate pool size before ranking |
| `highlight` | false | wrap matches in `<em>` inside `content` |
| `rerank_id` | — | rerank model id (tenant must have one configured) |
| `keyword` | false | `true`: LLM extracts query keywords first — more precise, slower |
| `cross_languages` | — | e.g. `["en"]`: translate the query before searching |
| `use_kg` / `toc_enhance` | false | GraphRAG / TOC enhancement; dataset must have them enabled |

Response `data`:

```json
{
  "total": 5,
  "chunks": [
    {
      "id": "chunk_id",
      "content": "chunk text",
      "content_ltks": "(internal field, ignorable)",
      "document_id": "...",
      "dataset_id": "...",
      "document_keyword": "source file name",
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

Sorted by `similarity`, descending. Typical RAG usage: take `page_size` chunks
and splice them into your own prompt.

**Dify compatibility**: platforms speaking Dify's external-knowledge protocol
call `POST /api/v1/dify/retrieval` instead (same Bearer auth).

### 4.5 Chunks (optional, fine-grained control)

- List a document's chunks: `GET /api/v1/datasets/<id>/documents/<doc_id>/chunks?page=1&page_size=30`
- Add a chunk manually (no parsing): `POST /api/v1/datasets/<id>/documents/<doc_id>/chunks`
  with body `{"content": "...", "important_keywords": [...]}`
- Update / delete a chunk: `PUT` / `DELETE` on the same path + `/<chunk_id>`

Manually added chunks are embedded and indexed automatically — immediately
retrievable.

## 5. Constraints

1. **All datasets in one retrieval must share one embedding model**, otherwise:
   "Datasets use different embedding models". A dataset's model is fixed at
   creation; rebuild the dataset to change it.
2. Upload is one file per multipart request; loop or parallelize for batches.
   Cap: 128MB by default.
3. Parse failures are not auto-retried; re-trigger after fixing the cause.
   Unchanged page ranges reuse previous results.
4. Pagination defaults `page=1, page_size=30`; keep retrieval `page_size` ≤ 200.
5. A token equals full access to the tenant's data — manage it like a secret;
   report leaks to the operator for revocation.
6. The engine does not serve chat completions (bring your own LLM); the
   `/openai/...` compat surface uses session auth and is not part of the
   engine's API.

## 6. Troubleshooting

| Symptom | Cause / action |
|---|---|
| `code=109` / 401 | wrong or revoked token; check the header format `Bearer ragflow-...` |
| `code=102` "You don't own the dataset" | dataset belongs to another tenant, or a bad id |
| `code=102` "`dataset_ids` is required" etc. | wrong field name/type in the body (parse wants a `document_ids` **array**) |
| parse stuck at `UNSTART`/`RUNNING` | executor down or queue backlogged — hand the doc id + timestamp to the operator (they check the heartbeat's `pending/lag/current` in the API container logs) |
| `run=FAIL` | read the document's `progress_msg` tail: usually a corrupt file, unsupported format, or unreachable embedding service |
| retrieval returns 0 hits | ① `run` not yet DONE; ② `similarity_threshold` too high; ③ query/document language mismatch (try `cross_languages` or a lower threshold) |
| healthz 500 | an engine dependency (MySQL/ES/Redis/MinIO) is down — operator issue, not caller-side |

---

## Relationship to upstream RAGFlow

The Python and frontend sources are **byte-identical to the upstream `v0.25.6`
tag** — no patches. Everything this repo adds is packaging, deployment and
onboarding:

| Added | Purpose |
|---|---|
| `Dockerfile.api` (+ dockerignore) | slim API image; venv lifted out of the release image |
| `Dockerfile.mineru` (+ dockerignore) | MinerU 2.6 API-server image |
| `docker/docker-compose-api.yml` | the split stack |
| `docker/entrypoint_api.sh` | API-container entrypoint (`--workers`, `--skip-db-init`, `--enable-mcpserver`, ...) |
| `docker/engine_bootstrap.sh` | headless caller onboarding |
| `CLAUDE.md`, this README, `docker/README.md` | docs |

The repo is **pinned to `v0.25.6` on purpose**: `Dockerfile.api` lifts the venv
out of `infiniflow/ragflow:v0.25.6` while the Python sources come from this
checkout. Importing a newer upstream release requires bumping
`RAGFLOW_BASE_IMAGE` (and `RAGFLOW_IMAGE` for any full-image executors) in the
same step.

The upstream README — features, web UI, full-stack deployment, community —
applies to the product this repo is derived from, not to this deployment;
find it at [infiniflow/ragflow](https://github.com/infiniflow/ragflow) or in
this repo's git history.

## License

Apache-2.0, as upstream. See [LICENSE](./LICENSE).
