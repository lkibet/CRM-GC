"""BC280 integration boundary for the local portal and inference worker.

The browser delegates to Python. Python delegates durable reads, writes and both
human decisions to AL. Only the company GUID is cached, never master data or
drafts. All URLs carrying Windows credentials stay under the configured BC API.
"""

import os
import threading
import time
from functools import lru_cache
from pathlib import Path
from urllib.parse import urlsplit
from uuid import UUID

import requests
from dotenv import dotenv_values
from fastapi import HTTPException
from requests_negotiate_sspi import HttpNegotiateAuth

# Resolve settings next to the worker so launching from VS Code, the project
# root or a terminal under the interactive Windows account selects the same BC.
ENV_FILE = Path(__file__).with_name(".env")


def settings():
    """Read local settings per inference so the presenter can activate a key
    without restarting the listener. Explicit process variables take precedence.
    """
    return {**dotenv_values(ENV_FILE), **os.environ}


SERVER = settings()["BC_SERVER"].rstrip("/")
API = f"{SERVER}/api/greencom/salesAgent/v1.0"
_transport = threading.local()


def session():
    """Reuse negotiated HTTP connections within one worker thread. Polling three
    projections every five seconds should not repeat a Windows logon for every
    read. Requests sessions stay thread-local to isolate authentication state.
    """
    if not hasattr(_transport, "client"):
        _transport.client = requests.Session()
        _transport.client.auth = HttpNegotiateAuth()
    return _transport.client


def request(method, url, **kwargs):
    """Negotiate SSPI as the Windows user running the worker.

    BC280 uses ClientServicesCredentialType=Windows. SSPI negotiates the
    current login without storing a password. Refuse redirects and pagination
    outside the BC service root to keep this authority on the configured host.
    """
    if not url.startswith(SERVER + "/api/") or urlsplit(url).netloc != urlsplit(SERVER).netloc:
        raise ValueError("Unexpected BC API URL.")
    try:
        response = session().request(method, url, timeout=(5, 35), allow_redirects=False, **kwargs)
        # BC can briefly lock Access Control while resolving a Windows session
        # after publication. Only replay a read. An uncertain POST/PATCH outcome
        # must be reconciled from the task rather than retried as a new decision.
        if method == "GET" and response.status_code == 409 and "Access Control" in response.text:
            time.sleep(0.5)
            response = session().get(url, timeout=(5, 35), allow_redirects=False, **kwargs)
    except requests.RequestException as exc:
        raise HTTPException(503, "BC280 is unreachable. Check the service and Windows session.") from exc
    if not 200 <= response.status_code < 300:
        try:
            detail = response.json()["error"]["message"]
        except (ValueError, KeyError, TypeError):
            detail = f"BC280 returned HTTP {response.status_code}."
        raise HTTPException(response.status_code if response.status_code >= 400 else 502, detail)
    return response.json() if response.content else {}


@lru_cache(maxsize=1)
def company_id():
    """Resolve one unambiguous company lazily. Require an explicit GUID when
    multiple companies are accessible so a scenario cannot cross company books.
    """
    selected = settings().get("BC_COMPANY_ID")
    if selected:
        return str(UUID(selected))
    rows = request("GET", SERVER + "/api/v2.0/companies", params={"$select": "id", "$top": 2})["value"]
    if len(rows) != 1:
        raise HTTPException(503, "Set BC_COMPANY_ID in worker/.env to select a BC company.")
    return str(UUID(rows[0]["id"]))


def resource(path):
    """Pin the path to the immutable company identity used by all four AL pages."""
    return f"{API}/companies({company_id()})/{path}"


def rows(entity, **params):
    """Follow server-driven pagination so a valid item is visible on later pages."""
    page = request("GET", resource(entity), params=params)
    result = list(page["value"])
    while page.get("@odata.nextLink"):
        page = request("GET", page["@odata.nextLink"])
        result.extend(page["value"])
    return result


def literal(value):
    """Escape apostrophes for the OData string grammar. Requests encodes the URL."""
    return "'" + value.replace("'", "''") + "'"


def item_search(query):
    """Prefer exact numbers. BC restricts OR filters spanning multiple fields,
    so description search is a separate bounded query after an exact miss.
    """
    query = query.strip()
    if not query:
        return []
    exact = rows("items", **{"$filter": f"no eq {literal(query)}", "$top": 1})
    return exact or rows("items", **{"$filter": f"contains(description,{literal(query)})", "$top": 12})


def task_path(task_id):
    """Format the AL API's ODataKeyFields=SystemId key, never an entry/document number."""
    return f"agentTasks({UUID(str(task_id))})"


def task(task_id):
    """Read the authoritative row and its ETag together for one review/inference pass."""
    return request("GET", resource(task_path(task_id)))


def match(etag):
    """Require the exact weak ETag returned by BC. A wildcard would silently
    replace a newer intervention or a proposal another human already approved.
    """
    if not etag or etag == "*":
        raise HTTPException(428, "Refresh this task to obtain its current BC version.")
    return {"If-Match": etag}


def save_result(original, changes):
    """Use the original processing version. Retrying with a newly fetched ETag
    could commit the output of an older inference pass over the presenter's reply.
    """
    return request("PATCH", resource(task_path(original["id"])),
                   headers=match(original["@odata.etag"]), json=changes)


def human_action(task_id, etag, changes, action):
    """Use BC's transactional OData batch to bind the reviewed version, edit and
    action together. Even an unedited approval includes a conditional PATCH:
    two reviewers cannot approve different snapshots between HTTP requests.
    """
    path = f"companies({company_id()})/{task_path(task_id)}"
    headers = {"Content-Type": "application/json", **match(etag)}
    operations = [
        {"id": "edit", "method": "PATCH", "url": path, "headers": headers, "body": changes},
        {"id": "decision", "dependsOn": ["edit"], "method": "POST", "url": path + "/Microsoft.NAV." + action,
         "headers": {"Content-Type": "application/json"}, "body": {}},
    ]
    result = request("POST", API + "/$batch", headers={"Isolation": "snapshot"},
                     json={"requests": operations})
    for response in result["responses"]:
        if response["status"] >= 400:
            detail = response.get("body", {}).get("error", {}).get("message", "BC declined this decision.")
            raise HTTPException(response["status"], detail)
    if {r["id"] for r in result["responses"]} != {"edit", "decision"}:
        raise HTTPException(502, "BC did not acknowledge both review operations. Refresh the task.")
    return task(task_id)
