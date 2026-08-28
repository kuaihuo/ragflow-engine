# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

RAGFlow is an open-source RAG (Retrieval-Augmented Generation) engine based on deep document understanding. It's a full-stack application with:

- Python backend (Flask-based API server)
- React/TypeScript frontend (built with vitejs)
- Microservices architecture with Docker deployment
- Multiple data stores (MySQL, Elasticsearch/Infinity, Redis, MinIO)

## Architecture

### Backend (`/api/`)

- **Main Server**: `api/ragflow_server.py` - Flask application entry point
- **Apps**: Modular Flask blueprints in `api/apps/` for different functionalities:
  - `kb_app.py` - Knowledge base management
  - `dialog_app.py` - Chat/conversation handling
  - `document_app.py` - Document processing
  - `canvas_app.py` - Agent workflow canvas
  - `file_app.py` - File upload/management
- **Services**: Business logic in `api/db/services/`
- **Models**: Database models in `api/db/db_models.py`

### Core Processing (`/rag/`)

- **Document Processing**: `deepdoc/` - PDF parsing, OCR, layout analysis
- **LLM Integration**: `rag/llm/` - Model abstractions for chat, embedding, reranking
- **RAG Pipeline**: `rag/flow/` - Chunking, parsing, tokenization
- **Graph RAG**: `rag/graphrag/` - Knowledge graph construction and querying

### Agent System (`/agent/`)

- **Components**: Modular workflow components (LLM, retrieval, categorize, etc.)
- **Templates**: Pre-built agent workflows in `agent/templates/`
- **Tools**: External API integrations (Tavily, Wikipedia, SQL execution, etc.)

### Frontend (`/web/`)

- React/TypeScript with vitejs framework
- shadcn/ui components
- State management with Zustand
- Tailwind CSS for styling

## Common Development Commands

### Backend Development

```bash
# Install Python dependencies
uv sync --python 3.13 --all-extras
uv run python3 download_deps.py
pre-commit install

# Start dependent services
docker compose -f docker/docker-compose-base.yml up -d

# Run backend (requires services to be running)
source .venv/bin/activate
export PYTHONPATH=$(pwd)
bash docker/launch_backend_service.sh

# Run tests
uv run pytest

# Linting
ruff check
ruff format
```

### Frontend Development

```bash
cd web
npm install
npm run dev        # Development server
npm run build      # Production build
npm run lint       # ESLint
npm run test       # Jest tests
```

### Docker Development

```bash
# Full stack with Docker
cd docker
docker compose -f docker-compose.yml up -d

# Check server status
docker logs -f ragflow-server

# Rebuild images
docker build --platform linux/amd64 -f Dockerfile -t infiniflow/ragflow:nightly .
```

### Split Deployment (this repo)

This repo carries a split stack: a slim API image that also runs the task
executors in-container (`--workers`, default 1), plus a MinerU API server. It has
**no web UI** by design — no nginx, no web bundle, no admin server (9381), no
reverse proxy. See `docker/README.md` ("Split deployment") for the full
reference.

```bash
docker build -f Dockerfile.api -t ragflow-api:v0.25.6 .      # add --build-arg NEED_MIRROR=1 in CN
docker build -f Dockerfile.mineru -t ragflow-mineru:2.6 .
cd docker
docker compose -f docker-compose-api.yml up -d --no-deps ragflow-api mineru-api
```

Two things to keep in mind when touching it:

- Always pass `--no-deps`. Editing `docker/.env` changes the `env_file` hash that
  Elasticsearch, MinIO and Redis are keyed on, so a plain `up -d` wants to recreate
  the base data stores.
- The repo is pinned to upstream `v0.25.6` on purpose. `Dockerfile.api` lifts the
  venv out of `infiniflow/ragflow:v0.25.6` while the Python sources come from the
  build context, so do not import a newer upstream release without bumping
  `RAGFLOW_BASE_IMAGE` (and `RAGFLOW_IMAGE` for any full-image executor
  containers) in the same step.

`docker/.env` is tracked upstream, but this repo deliberately commits no changes
to it — it is per-deployment. The `MINERU_*` variables it has to carry are listed
in the `docker-compose-api.yml` header and in `docker/README.md`.

The stack's purpose is RAGFlow as a headless **engine for other platforms**:
callers get onboarded with `docker/engine_bootstrap.sh` (user → API token →
embedding-model copy → optional dataset, no web UI) and reach it over the shared
`ragflow-engine` docker network at `http://ragflow-api:9380` using the
Bearer-token `/api/v1/retrieval` and dataset endpoints. Details and the
`REGISTER_ENABLED` caution are in `docker/README.md` ("Using it as an engine").

## Key Configuration Files

- `docker/.env` - Environment variables for Docker deployment
- `docker/service_conf.yaml.template` - Backend service configuration
- `docker/docker-compose-api.yml` - Split deployment: API (with in-container executors) + MinerU
- `pyproject.toml` - Python dependencies and project configuration
- `web/package.json` - Frontend dependencies and scripts

## Testing

- **Python**: pytest with markers (p1/p2/p3 priority levels)
- **Frontend**: Jest with React Testing Library
- **API Tests**: HTTP API and SDK tests in `test/` and `sdk/python/test/`

## Database Engines

RAGFlow supports switching between Elasticsearch (default) and Infinity:

- Set `DOC_ENGINE=infinity` in `docker/.env` to use Infinity
- Requires container restart: `docker compose down -v && docker compose up -d`

## Development Environment Requirements

- Python 3.10-3.13
- Node.js >=18.20.4
- Docker & Docker Compose
- uv package manager
- 16GB+ RAM, 50GB+ disk space

1. Think before acting. Read existing files before writing code.
2. Be concise in output but thorough in reasoning.
3. Prefer editing over rewriting whole files.
4. Do not re-read files you have already read.
5. Test your code before declaring done.
6. No sycophantic openers or closing fluff.
7. Keep solutions simple and direct.
8. User instructions always override this file.
