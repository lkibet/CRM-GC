"""Local entry point for the Greencom sales assistant.

The portal uses same-origin FastAPI routes under the presenter's Windows
identity. BC280 owns customer/item data, tasks, ETags and every quote number.
Python only coordinates inference. Start with python -m worker.agent on the
BC service host; the AL callback explicitly targets its loopback interface.
"""

import asyncio
import logging
import threading
import time
from contextlib import asynccontextmanager, suppress
from pathlib import Path
from uuid import UUID

import uvicorn
from fastapi import BackgroundTasks, FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse
from openai import APIStatusError
from pydantic import BaseModel, ConfigDict, Field
from starlette.middleware.trustedhost import TrustedHostMiddleware

if __package__:
    from . import bc, inference
else:  # Direct script invocation has worker/ on sys.path.
    import bc
    import inference

LOG = logging.getLogger("uvicorn.error")
PORT = int(bc.settings().get("PORT", "8010"))
PORTAL = Path(__file__).resolve().parent.parent / "portal" / "index.html"
active = set()
active_lock = threading.Lock()


def process(original):
    """Run one committed BC processing version. Duplicate webhook deliveries
    share an in-process claim. ETags are the cross-process/stale-result guard.
    A provider exception records a bounded error without exposing a key.
    """
    claim = (original["id"], original["@odata.etag"])
    with active_lock:
        if claim in active:
            return
        active.add(claim)
    started = time.monotonic()
    usage = {"inputTokens": 0, "outputTokens": 0}
    # The BC entry number links console events to the workbench without copying
    # prompts, financial data or provider credentials into a presentation log.
    LOG.info("Task %s started inference", original["entryNo"])
    try:
        try:
            result = inference.run(original, usage)
        except Exception as exc:
            if isinstance(exc, APIStatusError):
                message = f"LLM provider returned HTTP {exc.status_code}. Check the configured model, key and quota."
            elif isinstance(exc, HTTPException):
                message = f"Business Central lookup failed: {exc.detail}"
            elif isinstance(exc, RuntimeError):
                message = str(exc)
            else:
                message = f"Inference failed ({type(exc).__name__}). Check worker connectivity and the configured model."
            result = {"status": "Failed", "errorMessage": message[:500],
                      "proposedQuoteJson": "", "fieldJustificationsJson": "", "agentReasoning": "", "confidenceScore": 0}
        result.update(usage, inferenceLatencyMs=round((time.monotonic() - started) * 1000))
        bc.save_result(original, result)
        # Report the outcome only after BC accepts the conditional write so the
        # log distinguishes a saved result from an inference superseded by an edit.
        LOG.info("Task %s saved in BC: %s | %d ms | tokens in=%d out=%d",
                 original["entryNo"], result["status"], result["inferenceLatencyMs"],
                 usage["inputTokens"], usage["outputTokens"])
    except HTTPException as exc:
        # A conflict belongs to the newer reviewer. For a transport outage the
        # row remains Processing, ready for the recovery pass after BC returns.
        LOG.warning("Task %s result write returned HTTP %s", original["entryNo"], exc.status_code)
    finally:
        with active_lock:
            active.discard(claim)


async def recover_processing():
    """Recover a 202-acknowledged row after a worker restart or failed result
    write. Scan once per minute. AL still owns dispatch of new Queued rows.
    """
    while True:
        await asyncio.sleep(60)
        try:
            pending = await asyncio.to_thread(bc.rows, "agentTasks", **{"$filter": "status eq 'Processing'"})
            for row in pending:
                await asyncio.to_thread(process, row)
        except Exception as exc:
            LOG.warning("Processing recovery waiting for BC280 (%s)", type(exc).__name__)


@asynccontextmanager
async def lifespan(application):
    """Tie recovery to one local server lifetime and release it on shutdown."""
    recovery = asyncio.create_task(recover_processing())
    try:
        yield
    finally:
        recovery.cancel()
        with suppress(asyncio.CancelledError):
            await recovery


app = FastAPI(title="Greencom AI Sales & Quote Assistant", lifespan=lifespan)
app.add_middleware(TrustedHostMiddleware, allowed_hosts=["127.0.0.1", "localhost", "[::1]"])


@app.middleware("http")
async def same_origin_writes(request: Request, call_next):
    """Only the local portal may initiate browser writes using the user's SSPI
    identity. AL has no browser Origin header. The listener is loopback-only.
    """
    origin = request.headers.get("origin")
    if request.method == "POST" and origin and origin != str(request.base_url).rstrip("/"):
        return JSONResponse({"detail": "Open the local Greencom portal to change a task."}, status_code=403)
    return await call_next(request)


class NewTask(BaseModel):
    """Allow the browser to supply only intent, never a state, score or quote number."""
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    customerNo: str = Field(min_length=1, max_length=20, description="Existing BC customer key.")
    userPrompt: str = Field(min_length=1, max_length=1024, description="Original unmodified sales request.")


class Dispatch(BaseModel):
    """Mirror the AL webhook envelope. Re-read all business values by SystemId
    before inference: a webhook is a delivery notification, not an authoritative draft.
    """
    taskSystemId: UUID = Field(description="Committed staging SystemId.")
    entryNo: int = Field(description="Cross-check against the visible BC entry.")
    customerNo: str = Field(description="Customer on the dispatching row.")
    userPrompt: str = Field(description="Request snapshot for transport diagnostics.")
    humanOverrideNote: str = Field(description="Guidance snapshot for this delivery.")


class Review(BaseModel):
    """The card's original ETag identifies exactly what the presenter reviewed."""
    etag: str = Field(min_length=1, description="Opaque @odata.etag captured when the card was rendered.")


class Approval(Review):
    """A reviewer may edit the proposal. Absence preserves the staged JSON."""
    proposedQuoteJson: str | None = Field(default=None, description="Edited document text, when supplied.")


class Intervention(Review):
    """Require actionable guidance before AL is allowed to schedule another run."""
    model_config = ConfigDict(str_strip_whitespace=True)
    humanOverrideNote: str = Field(min_length=1, max_length=1024, description="Latest human clarification.")


@app.post("/webhook/gc-task", status_code=202)
def webhook(delivery: Dispatch, background: BackgroundTasks):
    """Acknowledge quickly after resolving the committed row. Inference runs
    after the 202 response so BC's dispatcher never waits on model latency.
    """
    row = bc.task(delivery.taskSystemId)
    if row["entryNo"] != delivery.entryNo or row["customerNo"] != delivery.customerNo:
        raise HTTPException(409, "Dispatch and company task do not match.")
    if row["status"] == "Processing":
        background.add_task(process, row)
    return {"accepted": True}


@app.get("/", response_class=FileResponse)
def portal():
    """Serve one HTML document locally; the browser needs no BC or provider password."""
    return FileResponse(PORTAL, media_type="text/html", headers={"Cache-Control": "no-store"})


@app.get("/api/health")
def health():
    """Probe the actual custom task endpoint so an uninstalled extension does
    not produce a green connection light. Report provider configuration separately.
    """
    _, _, mode, ready = inference.provider_settings()
    status = {"bcConnected": False, "llmMode": mode, "llmConfigured": ready,
              "model": bc.settings()["LLM_MODEL"]}
    try:
        bc.rows("agentTasks", **{"$top": 1, "$select": "id"})
        status["bcConnected"] = True
    except HTTPException as exc:
        status["detail"] = exc.detail
    return status


@app.get("/api/portal/customers")
def customers():
    """Read company customers for scenario selection, including the ledger credit fields."""
    return bc.rows("customers", **{"$orderby": "no"})


@app.get("/api/portal/items")
def items():
    """Select demonstration items from actual sellable stock and base prices in BC."""
    return bc.rows("items", **{"$orderby": "no"})


@app.get("/api/portal/quotes")
def quotes():
    """Fetch native sales documents projected by the quote-only AL page."""
    return bc.rows("salesQuotes", **{"$orderby": "documentDate desc,no desc"})


@app.get("/api/portal/tasks")
def tasks():
    """Return the latest staging rows with BC-issued ETags for editable cards."""
    return bc.rows("agentTasks", **{"$orderby": "entryNo desc", "$top": 50})


@app.post("/api/portal/tasks", status_code=201)
def create_task(body: NewTask):
    """Insert only a request. AL initializes Queued and schedules the webhook."""
    if not inference.provider_settings()[3]:
        raise HTTPException(503, "Set LLM_API_KEY in worker/.env to run a sales request.")
    return bc.request("POST", bc.resource("agentTasks"), json=body.model_dump())


def reviewed_draft(id: UUID, body: Approval):
    """Validate the version, immutable customer and item quantities for both
    manual save and approval. A subsequent BC write still enforces If-Match.
    """
    current = bc.task(id)
    if current["@odata.etag"] != body.etag or current["status"] != "PendingReview":
        raise HTTPException(409, "The task changed. Refresh and review the current proposal.")
    draft = body.proposedQuoteJson if body.proposedQuoteJson is not None else current["proposedQuoteJson"]
    try:
        checked = inference.Proposal.model_validate_json(draft)
    except ValueError as exc:
        raise HTTPException(422, "Check the proposal fields, item numbers and positive quantities.") from exc
    if not checked.lines or checked.customerNo != current["customerNo"]:
        raise HTTPException(422, "Use the original customer and at least one item line.")
    if len({line.itemNo.upper() for line in checked.lines}) != len(checked.lines):
        raise HTTPException(422, "Combine repeated items into one line per item.")
    return current, draft


@app.post("/api/portal/tasks/{id}/draft")
def save_draft(id: UUID, body: Approval):
    """Save an editor's changes in BC for another reviewer or a later visit.
    This route writes only the draft BLOB and leaves the task pending approval.
    """
    current, draft = reviewed_draft(id, body)
    bc.save_result(current, {"proposedQuoteJson": draft})
    return bc.task(id)


@app.post("/api/portal/tasks/{id}/approve")
def approve(id: UUID, body: Approval):
    """Bind the reviewed draft to the human decision in one BC transaction.
    AL rechecks stock, credit, status and native validation for each approval.
    """
    _, draft = reviewed_draft(id, body)
    return bc.human_action(id, body.etag, {"proposedQuoteJson": draft}, "approveAndCreateQuote")


@app.post("/api/portal/tasks/{id}/intervene")
def intervene(id: UUID, body: Intervention):
    """Patch the note with the card's ETag and invoke AL's requeue action in
    the same batch. A note can revise scope; all evidence gates run again.
    """
    return bc.human_action(id, body.etag, {"humanOverrideNote": body.humanOverrideNote}, "submitInterventionReply")


if __name__ == "__main__":
    # The host is intentional: both BC and the presentation browser are local.
    uvicorn.run(app, host="127.0.0.1", port=PORT)
