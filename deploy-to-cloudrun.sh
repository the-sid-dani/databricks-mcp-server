#!/usr/bin/env bash
# deploy-to-cloudrun.sh — Build and deploy the Databricks MCP server to Cloud Run.
#
# Usage:
#   ./deploy-to-cloudrun.sh [--project PROJECT_ID] [--region REGION]
#
# Required GCP secrets (in Secret Manager):
#   DATABRICKS_HOST, DATABRICKS_CLIENT_ID, DATABRICKS_CLIENT_SECRET
# Optional:
#   DATABRICKS_WAREHOUSE_ID

set -euo pipefail

# ── Defaults ───────────────────────────────────────────────────────
PROJECT_ID="${GCP_PROJECT_ID:-}"
REGION="${GCP_REGION:-us-central1}"
SERVICE_NAME="databricks-mcp"
REPO_NAME="mcp-servers"
IMAGE_NAME="databricks-mcp"
RUNTIME_SERVICE_ACCOUNT="${RUNTIME_SERVICE_ACCOUNT:-}"

# ── Parse flags ────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --project) PROJECT_ID="$2"; shift 2 ;;
        --region)  REGION="$2";     shift 2 ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
done

if [[ -z "$PROJECT_ID" ]]; then
    PROJECT_ID="$(gcloud config get-value project 2>/dev/null)"
    if [[ -z "$PROJECT_ID" ]]; then
        echo "ERROR: No project specified. Use --project or set GCP_PROJECT_ID."
        exit 1
    fi
fi

FULL_IMAGE="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REPO_NAME}/${IMAGE_NAME}:latest"

echo "═══════════════════════════════════════════════════════════════"
echo "  Deploying ${SERVICE_NAME} to Cloud Run"
echo "  Project: ${PROJECT_ID}"
echo "  Region:  ${REGION}"
echo "  Image:   ${FULL_IMAGE}"
echo "═══════════════════════════════════════════════════════════════"

# ── 1. Pre-deployment validation ──────────────────────────────────
echo ""
echo "▸ Checking required secrets..."
REQUIRED_SECRETS=("DATABRICKS_HOST" "DATABRICKS_CLIENT_ID" "DATABRICKS_CLIENT_SECRET")
OPTIONAL_SECRETS=("DATABRICKS_WAREHOUSE_ID")

for secret in "${REQUIRED_SECRETS[@]}"; do
    if gcloud secrets describe "$secret" --project="$PROJECT_ID" &>/dev/null; then
        echo "  ✓ $secret"
    else
        echo "  ✗ $secret — MISSING (create with: gcloud secrets create $secret --project=$PROJECT_ID)"
        exit 1
    fi
done

for secret in "${OPTIONAL_SECRETS[@]}"; do
    if gcloud secrets describe "$secret" --project="$PROJECT_ID" &>/dev/null; then
        echo "  ✓ $secret (optional)"
    else
        echo "  ⚠ $secret — not found (optional, skipping)"
    fi
done

# ── 2. Enable required APIs ───────────────────────────────────────
echo ""
echo "▸ Enabling required APIs..."
gcloud services enable \
    artifactregistry.googleapis.com \
    run.googleapis.com \
    cloudbuild.googleapis.com \
    secretmanager.googleapis.com \
    --project="$PROJECT_ID" --quiet

# ── 3. Create Artifact Registry repo if needed ────────────────────
echo ""
echo "▸ Ensuring Artifact Registry repo exists..."
if ! gcloud artifacts repositories describe "$REPO_NAME" \
    --location="$REGION" --project="$PROJECT_ID" &>/dev/null; then
    gcloud artifacts repositories create "$REPO_NAME" \
        --repository-format=docker \
        --location="$REGION" \
        --project="$PROJECT_ID" \
        --description="MCP server container images"
    echo "  Created ${REPO_NAME}"
else
    echo "  Already exists"
fi

# ── 4. Build & push ──────────────────────────────────────────────
echo ""
echo "▸ Building container image..."
gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet

docker buildx build \
    --platform linux/amd64 \
    -f Dockerfile.cloudrun \
    -t "$FULL_IMAGE" \
    --push \
    .

echo "  Pushed ${FULL_IMAGE}"

# ── 5. Deploy to Cloud Run ────────────────────────────────────────
echo ""
echo "▸ Deploying to Cloud Run..."

# Build secrets flags
SECRETS_FLAGS=(
    "--set-secrets=DATABRICKS_HOST=DATABRICKS_HOST:latest"
    "--set-secrets=DATABRICKS_CLIENT_ID=DATABRICKS_CLIENT_ID:latest"
    "--set-secrets=DATABRICKS_CLIENT_SECRET=DATABRICKS_CLIENT_SECRET:latest"
)

# Add optional secrets if they exist
if gcloud secrets describe DATABRICKS_WAREHOUSE_ID --project="$PROJECT_ID" &>/dev/null; then
    SECRETS_FLAGS+=("--set-secrets=DATABRICKS_WAREHOUSE_ID=DATABRICKS_WAREHOUSE_ID:latest")
fi

DEPLOY_CMD=(
    gcloud run deploy "$SERVICE_NAME"
    --image "$FULL_IMAGE"
    --project "$PROJECT_ID"
    --region "$REGION"
    --port 8080
    --memory 2Gi
    --cpu 2
    --timeout 3600
    --concurrency 80
    --min-instances 0
    --max-instances 10
    --no-allow-unauthenticated
    "${SECRETS_FLAGS[@]}"
)

if [[ -n "$RUNTIME_SERVICE_ACCOUNT" ]]; then
    DEPLOY_CMD+=(--service-account "$RUNTIME_SERVICE_ACCOUNT")
fi

"${DEPLOY_CMD[@]}"

# ── 6. Post-deployment validation ─────────────────────────────────
echo ""
echo "▸ Running post-deployment checks..."

SERVICE_URL=$(gcloud run services describe "$SERVICE_NAME" \
    --project="$PROJECT_ID" --region="$REGION" \
    --format="value(status.url)")

echo "  Service URL: ${SERVICE_URL}"

TOKEN=$(gcloud auth print-identity-token 2>/dev/null || true)

if [[ -n "$TOKEN" ]]; then
    echo ""
    echo "  Testing /health..."
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
        -H "Authorization: Bearer ${TOKEN}" \
        "${SERVICE_URL}/health" 2>/dev/null || echo "000")
    if [[ "$HTTP_CODE" == "200" ]]; then
        echo "    ✓ Health check passed"
    else
        echo "    ✗ Health check returned HTTP ${HTTP_CODE}"
    fi

    echo "  Testing /debug/environment..."
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
        -H "Authorization: Bearer ${TOKEN}" \
        "${SERVICE_URL}/debug/environment" 2>/dev/null || echo "000")
    if [[ "$HTTP_CODE" == "200" ]]; then
        echo "    ✓ Environment debug passed"
    else
        echo "    ✗ Environment debug returned HTTP ${HTTP_CODE}"
    fi

    echo "  Testing /mcp (tools/list)..."
    MCP_RESPONSE=$(curl -s -w "\n%{http_code}" \
        -X POST \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "Content-Type: application/json" \
        -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' \
        "${SERVICE_URL}/mcp" 2>/dev/null || echo -e "\n000")
    MCP_HTTP_CODE=$(echo "$MCP_RESPONSE" | tail -1)
    if [[ "$MCP_HTTP_CODE" == "200" ]]; then
        echo "    ✓ MCP endpoint responded"
    else
        echo "    ✗ MCP endpoint returned HTTP ${MCP_HTTP_CODE}"
    fi
else
    echo "  ⚠ Could not get identity token — skipping endpoint tests"
fi

echo ""
echo "═══════════════════════════════════════════════════════════════"
echo "  ✓ Deployment complete!"
echo ""
echo "  Service URL: ${SERVICE_URL}"
echo ""
echo "  Manual debugging:"
echo "    curl -H \"Authorization: Bearer \$(gcloud auth print-identity-token)\" ${SERVICE_URL}/health"
echo "    curl -H \"Authorization: Bearer \$(gcloud auth print-identity-token)\" ${SERVICE_URL}/debug/config"
echo "    curl -H \"Authorization: Bearer \$(gcloud auth print-identity-token)\" ${SERVICE_URL}/debug/api-test"
echo "═══════════════════════════════════════════════════════════════"
