#!/usr/bin/env bash
# Onboard a caller onto the RAGFlow engine API -- the headless path this split
# deployment exists for. No web UI involved:
#
#   1. register a user              POST /api/v1/users
#   2. password login               POST /api/v1/auth/login        -> session
#   3. mint an API token            POST /api/v1/system/tokens      -> Bearer
#   4. copy a working embedding model into the new tenant (tenant_llm)
#   5. optionally create a dataset  POST /api/v1/datasets
#
#   ./engine_bootstrap.sh <email> <password> <nickname> [--dataset NAME]
#
# Env:
#   RAGFLOW_API       base URL, default http://127.0.0.1:9380
#   EMBED_MODEL       "model@factory" to copy from an existing tenant. Default:
#                     auto -- the embedding model backing the most datasets in
#                     this deployment.
#   MYSQL_CONTAINER   default docker-mysql-1
#
# Why the MySQL hop in step 4: the REST API has no headless way to hand a
# tenant_llm row (model + api_key + api_base) to a fresh tenant -- set_api_key
# only knows repo-seeded factory models, and custom models like
# "Qwen3-Embedding-8B___OpenAI-API" were added through the web UI. Copying the
# row is the same data the UI would have written.
#
# The password travels RSA-encrypted exactly like the web UI sends it:
# base64 -> RSA-encrypt with conf/public.pem -> base64. The key pair is
# repo-shipped, so the checkout's public.pem opens the running server's
# private.pem.
#
# Requires: jq, openssl, curl, docker.
set -euo pipefail

usage() { sed -n '2,12p' "$0"; exit 1; }
[ $# -ge 3 ] || usage
EMAIL=$1; PASSWORD=$2; NICKNAME=$3; shift 3
DATASET=""
while [ $# -gt 0 ]; do
  case $1 in
    --dataset) DATASET=$2; shift 2 ;;
    *) usage ;;
  esac
done

API=${RAGFLOW_API:-http://127.0.0.1:9380}
MYSQL_CONTAINER=${MYSQL_CONTAINER:-docker-mysql-1}
ROOT=$(cd "$(dirname "$0")/.." && pwd)

# Same shape the backend enforces (user_api.py), but with explicit character
# classes: POSIX grep -E does not honour \w inside brackets the way Python re does.
echo "$EMAIL" | grep -qE '^[A-Za-z0-9._-]+@([A-Za-z0-9_-]+\.)+[A-Za-z0-9-]{2,}$' || { echo "bad email: $EMAIL"; exit 1; }

# --- 0. helpers ---------------------------------------------------------------
CIPHER=$(printf %s "$PASSWORD" | base64 -w0 | openssl pkeyutl -encrypt -pubin -inkey "$ROOT/conf/public.pem" | base64 -w0)

MYSQL_PW=$(grep -E '^MYSQL_PASSWORD=' "$ROOT/docker/.env" | head -1 | cut -d= -f2-)
[ -n "$MYSQL_PW" ] || { echo "MYSQL_PASSWORD not found in docker/.env"; exit 1; }
mysql_exec() { docker exec "$MYSQL_CONTAINER" mysql -uroot -p"$MYSQL_PW" -N -e "$1" 2>/dev/null; }

code_of() { jq -r '.code // -1'; }

# --- 1. register (tolerate "already registered") ------------------------------
resp=$(curl -sS -X POST "$API/api/v1/users" -H 'Content-Type: application/json' \
  -d "$(jq -n --arg n "$NICKNAME" --arg e "$EMAIL" --arg p "$CIPHER" '{nickname:$n, email:$e, password:$p}')" || echo '{"code":-1}')
if [ "$(code_of <<<"$resp")" != 0 ]; then
  msg=$(jq -r '.message' <<<"$resp")
  case "$msg" in *"already registered"*) echo "· user exists, continuing" ;;
    *) echo "register failed: $msg"; exit 1 ;;
  esac
else
  echo "· registered $EMAIL"
fi

# --- 2. login (session cookie) ------------------------------------------------
JAR=$(mktemp); trap 'rm -f "$JAR"' EXIT
resp=$(curl -sS -c "$JAR" -X POST "$API/api/v1/auth/login" -H 'Content-Type: application/json' \
  -d "$(jq -n --arg e "$EMAIL" --arg p "$CIPHER" '{email:$e, password:$p}')")
[ "$(code_of <<<"$resp")" = 0 ] || { echo "login failed: $(jq -r '.message' <<<"$resp")"; exit 1; }
echo "· logged in"

# --- 3. API token -------------------------------------------------------------
resp=$(curl -sS -b "$JAR" -X POST "$API/api/v1/system/tokens?name=$NICKNAME")
TOKEN=$(jq -r '.data.token // empty' <<<"$resp")
[ -n "$TOKEN" ] || { echo "token creation failed: $resp"; exit 1; }
echo "· token minted"

# --- 4. copy the embedding model into the new tenant --------------------------
TENANT_ID=$(mysql_exec "SELECT id FROM rag_flow.user WHERE email='$EMAIL';")
[ -n "$TENANT_ID" ] || { echo "no tenant row for $EMAIL"; exit 1; }

EMBED_MODEL=${EMBED_MODEL:-$(mysql_exec "SELECT embd_id FROM rag_flow.knowledgebase GROUP BY embd_id ORDER BY COUNT(*) DESC LIMIT 1;")}
if [ -z "$EMBED_MODEL" ]; then
  echo "! no datasets in this deployment to source an embedding model from;"
  echo "  set EMBED_MODEL=model@factory and rerun, or configure one via the UI"
else
  MODEL=${EMBED_MODEL%@*}; FACTORY=${EMBED_MODEL##*@}
  n=$(mysql_exec "SELECT COUNT(*) FROM rag_flow.tenant_llm WHERE tenant_id='$TENANT_ID' AND llm_factory='$FACTORY' AND llm_name='$MODEL';")
  if [ "$n" = 0 ]; then
    # id is INT AUTO_INCREMENT -- leave it out and let MySQL assign it.
    mysql_exec "INSERT INTO rag_flow.tenant_llm
      (tenant_id, llm_factory, model_type, llm_name, api_key, api_base, max_tokens, used_tokens, status, create_time, create_date, update_time, update_date)
      SELECT '$TENANT_ID', t.llm_factory, t.model_type, t.llm_name, t.api_key, t.api_base, t.max_tokens, 0, t.status, t.create_time, t.create_date, t.update_time, t.update_date
      FROM rag_flow.tenant_llm t
      WHERE t.llm_factory='$FACTORY' AND t.llm_name='$MODEL' AND t.model_type='embedding' LIMIT 1;"
    echo "· embedding model copied: $EMBED_MODEL"
  else
    echo "· embedding model already present: $EMBED_MODEL"
  fi
fi

# --- 5. optional dataset ------------------------------------------------------
DATASET_ID=""
if [ -n "$DATASET" ]; then
  resp=$(curl -sS -X POST "$API/api/v1/datasets" \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "$(jq -n --arg n "$DATASET" --arg m "$EMBED_MODEL" '{name:$n, embedding_model:$m}')")
  DATASET_ID=$(jq -r '.data.id // empty' <<<"$resp")
  [ -n "$DATASET_ID" ] || { echo "dataset creation failed: $resp"; exit 1; }
  echo "· dataset created: $DATASET ($DATASET_ID)"
fi

# --- summary ------------------------------------------------------------------
cat <<EOF

tenant id : $TENANT_ID
api token : $TOKEN
EOF
[ -n "$DATASET_ID" ] && echo "dataset   : $DATASET_ID"
cat <<EOF

Retrieval, as the calling platform does it:
  curl -s $API/api/v1/retrieval \\
    -H "Authorization: Bearer $TOKEN" \\
    -H 'Content-Type: application/json' \\
    -d '{"question": "...", "dataset_ids": ["${DATASET_ID:-<dataset-id>}"]}'
EOF
