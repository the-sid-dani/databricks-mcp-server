"""
Cloud Run entry point for the Databricks MCP Server.

Serves the MCP server over streamable HTTP with health/debug endpoints,
suitable for deployment on Google Cloud Run.
"""

import json
import logging
import os
import sys
from typing import Any, Dict

import uvicorn
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Route

from databricks_mcp.server.databricks_mcp_server import DatabricksMCPServer

logger = logging.getLogger(__name__)


def _configure_logging() -> None:
    """Configure logging for Cloud Run (stdout/stderr, no file)."""
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
        stream=sys.stderr,
        force=True,
    )


def _validate_environment() -> Dict[str, Any]:
    """Validate required environment variables are present."""
    results: Dict[str, Any] = {"valid": True, "errors": [], "warnings": [], "auth_method": "unknown"}

    host = os.getenv("DATABRICKS_HOST")
    if not host:
        results["valid"] = False
        results["errors"].append("DATABRICKS_HOST is required")

    client_id = os.getenv("DATABRICKS_CLIENT_ID")
    client_secret = os.getenv("DATABRICKS_CLIENT_SECRET")
    token = os.getenv("DATABRICKS_TOKEN")

    if client_id and client_secret:
        results["auth_method"] = "service_principal"
    elif token:
        results["auth_method"] = "personal_access_token"
    else:
        results["valid"] = False
        results["errors"].append(
            "Either DATABRICKS_CLIENT_ID+DATABRICKS_CLIENT_SECRET or DATABRICKS_TOKEN must be set"
        )

    if not os.getenv("DATABRICKS_WAREHOUSE_ID"):
        results["warnings"].append("DATABRICKS_WAREHOUSE_ID not set — SQL tools will be unavailable")

    if not results["valid"]:
        for err in results["errors"]:
            logger.error("Environment validation failed: %s", err)

    for warn in results["warnings"]:
        logger.warning("Environment warning: %s", warn)

    logger.info("Auth method: %s", results["auth_method"])
    return results


async def _health_check(_request: Request) -> JSONResponse:
    """Health check endpoint for Cloud Run."""
    return JSONResponse({"status": "healthy", "service": "databricks-mcp"})


async def _debug_environment(_request: Request) -> JSONResponse:
    """Show environment validation results (no secrets)."""
    results = _validate_environment()
    return JSONResponse(results)


async def _debug_config(_request: Request) -> JSONResponse:
    """Show masked configuration."""
    from databricks_mcp.core.config import settings

    host = settings.DATABRICKS_HOST
    auth_method = (
        "service_principal"
        if settings.DATABRICKS_CLIENT_ID and settings.DATABRICKS_CLIENT_SECRET
        else "personal_access_token"
    )
    return JSONResponse({
        "host": host,
        "auth_method": auth_method,
        "warehouse_id_set": bool(settings.DATABRICKS_WAREHOUSE_ID),
        "client_id_set": bool(settings.DATABRICKS_CLIENT_ID),
        "token_set": bool(settings.DATABRICKS_TOKEN and settings.DATABRICKS_TOKEN != "dapi_token_placeholder"),
    })


async def _debug_api_test(_request: Request) -> JSONResponse:
    """Test Databricks API connectivity by listing clusters."""
    try:
        from databricks_mcp.core.utils import make_api_request

        result = await make_api_request("GET", "/api/2.0/clusters/list")
        cluster_count = len(result.get("clusters", []))
        return JSONResponse({"status": "ok", "cluster_count": cluster_count})
    except Exception as e:
        return JSONResponse({"status": "error", "error": str(e)}, status_code=500)


def create_application():
    """Create the Starlette application with MCP + health/debug routes."""
    validation_results = _validate_environment()
    if not validation_results["valid"]:
        logger.error("Environment validation failed — server may not work correctly")

    mcp = DatabricksMCPServer()
    mcp_app = mcp.streamable_http_app()

    # Append health and debug routes
    mcp_app.router.routes.append(Route("/health", _health_check))
    mcp_app.router.routes.append(Route("/healthz", _health_check))
    mcp_app.router.routes.append(Route("/debug/environment", _debug_environment))
    mcp_app.router.routes.append(Route("/debug/config", _debug_config))
    mcp_app.router.routes.append(Route("/debug/api-test", _debug_api_test))

    logger.info("Databricks MCP Cloud Run application created")
    return mcp_app


def main() -> None:
    """Main entry point for Cloud Run."""
    _configure_logging()
    logger.info("Starting Databricks MCP server for Cloud Run")

    app = create_application()

    # DATABRICKS_APP_PORT for Databricks Apps, PORT for Cloud Run, default 8000
    port = int(os.getenv("DATABRICKS_APP_PORT", os.getenv("PORT", "8000")))
    uvicorn.run(
        app,
        host="0.0.0.0",
        port=port,
        log_level="info",
        access_log=True,
    )


if __name__ == "__main__":
    main()
