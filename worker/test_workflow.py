"""Offline regression checks for presentation-critical BC280 decisions.

Fixture reads model only the BC fields consumed by the worker. They never write
to the live company or contact a provider. The tests protect the human boundary
where a stock/credit exception can become a draft, and a draft can be approved.
Run from the workspace with python -m unittest worker.test_workflow.
"""

import json
import unittest
from unittest.mock import patch

from fastapi import HTTPException
from openai.types.chat import ChatCompletion

from . import agent, bc, inference


class WorkflowTests(unittest.TestCase):
    """Exercise the same decision and review functions used by the HTTP routes."""

    def setUp(self):
        """One available item and one customer make every threshold explicit.
        Changing a single field simulates the master data changing between runs.
        """
        self.customer = {"no": "C", "name": "Test customer", "balanceLcy": 50,
                         "creditLimitLcy": 100, "blocked": "_x0020_"}
        self.item = {"no": "I", "description": "Test item", "unitPrice": 10,
                     "inventory": 5, "blocked": False, "salesBlocked": False}
        self.task = {"id": "00000000-0000-0000-0000-000000000001", "entryNo": 1,
                     "customerNo": "C", "userPrompt": "Quote 1 base units of item [I].",
                     "humanOverrideNote": "", "@odata.etag": 'W/"version-1"'}
        self.enterContext(patch.object(inference, "customer_record", return_value=self.customer))
        self.catalog = self.enterContext(patch.object(bc, "rows", return_value=[self.item]))

    def evaluate(self, qty=1, score=0.80, missing=()):
        """Build exactly the proposal payload accepted by the finalization tool."""
        decision = inference.Decision(proposal={"customerNo": "C", "externalDocumentNo": "",
                                      "workDescription": "Reviewed scope", "lines": [{"itemNo": "I", "quantity": qty}]},
                                      confidence=score, summary="Verified customer and catalog item.", question="")
        return inference.gated_result(self.task, decision, {"I"}, missing)

    def test_threshold_and_credit(self):
        """An exact 0.80 is reviewable. Credit and uncertainty each independently pause."""
        self.assertEqual(self.evaluate()["status"], "PendingReview")
        self.assertEqual(self.evaluate(score=.7999)["status"], "InterventionRequired")
        self.customer["creditLimitLcy"] = 59
        self.assertIn("exceeds", self.evaluate()["agentReasoning"])
        self.customer["creditLimitLcy"] = 0
        self.assertEqual(self.evaluate()["status"], "PendingReview")

    def test_exception_and_revised_quantity(self):
        """An override may reduce scope. A note alone cannot waive insufficient inventory."""
        self.task["userPrompt"] = "Quote 6 base units of item [I]."
        self.customer["creditLimitLcy"] = 0
        self.assertIn("available", self.evaluate(qty=6)["agentReasoning"])
        self.assertEqual(self.evaluate(qty=1)["status"], "InterventionRequired")
        self.task["humanOverrideNote"] = "Quote just one unit."
        self.assertEqual(self.evaluate(qty=6)["status"], "InterventionRequired")
        result = self.evaluate(qty=1)
        self.assertEqual(result["status"], "PendingReview")
        self.assertEqual(json.loads(result["proposedQuoteJson"])["lines"][0]["quantity"], 1)
        self.assertIn("lines[0].quantity", json.loads(result["fieldJustificationsJson"]))

    def test_unresolved_blocked_or_missing_item(self):
        """Omitting a missing line from a different, feasible draft cannot clear the pause."""
        self.assertEqual(self.evaluate(missing=["[I]"])["status"], "PendingReview")
        self.task["userPrompt"] = "Quote one unit each of I and missing SKU."
        self.assertEqual(self.evaluate(missing=["missing SKU"])["status"], "InterventionRequired")
        self.item["salesBlocked"] = True
        self.assertEqual(self.evaluate()["status"], "InterventionRequired")
        self.catalog.return_value = []
        self.assertIn("could not be confirmed", self.evaluate()["agentReasoning"])

    def test_review_version_and_bound_action(self):
        """A stale UI cannot invoke the executor. The valid path sends an exact
        If-Match and dependsOn for the edit before calling the native action.
        """
        self.task.update(status="PendingReview", proposedQuoteJson=self.evaluate()["proposedQuoteJson"])
        with patch.object(bc, "task", return_value=self.task), patch.object(bc, "company_id", return_value=self.task["id"]):
            with patch.object(bc, "request", return_value={"responses": [{"id": "edit", "status": 200},
                                                                           {"id": "decision", "status": 204}]}) as send:
                with self.assertRaises(HTTPException) as conflict:
                    agent.approve(self.task["id"], agent.Approval(etag='W/"old"'))
                self.assertEqual(conflict.exception.status_code, 409)
                send.assert_not_called()
                agent.approve(self.task["id"], agent.Approval(etag=self.task["@odata.etag"]))
                kwargs = send.call_args.kwargs
                edit, action = kwargs["json"]["requests"]
                self.assertEqual(kwargs["headers"]["Isolation"], "snapshot")
                self.assertEqual(edit["headers"]["If-Match"], self.task["@odata.etag"])
                self.assertEqual(action["dependsOn"], [edit["id"]])
                self.assertTrue(action["url"].endswith("/Microsoft.NAV.approveAndCreateQuote"))

    def test_save_draft_keeps_approval_separate(self):
        """Editing may persist only a reviewed draft. A stale editor cannot
        overwrite it, and saving never invokes the native quote executor.
        """
        draft = self.evaluate()["proposedQuoteJson"]
        self.task.update(status="PendingReview", proposedQuoteJson=draft)
        with patch.object(bc, "task", return_value=self.task), patch.object(bc, "save_result") as save, \
             patch.object(bc, "human_action") as execute:
            agent.save_draft(self.task["id"], agent.Approval(etag=self.task["@odata.etag"], proposedQuoteJson=draft))
            save.assert_called_once_with(self.task, {"proposedQuoteJson": draft})
            with self.assertRaises(HTTPException) as stale:
                agent.save_draft(self.task["id"], agent.Approval(etag='W/"outdated"', proposedQuoteJson=draft))
            self.assertEqual(stale.exception.status_code, 409)
            self.assertEqual(save.call_count, 1)
            execute.assert_not_called()

    def test_provider_tool_loop_and_usage(self):
        """Rehearse both OpenAI-compatible turns using SDK response objects.
        This exercises function argument decoding, tool result messages, usage
        accumulation and the same final BC checks as a cloud or local run.
        """
        def completion(calls):
            """Build the provider's wire envelope without transmitting company data."""
            tools = [{"id": f"call-{n}", "type": "function",
                      "function": {"name": name, "arguments": json.dumps(args)}}
                     for n, (name, args) in enumerate(calls)]
            return ChatCompletion.model_validate({
                "id": "rehearsal", "object": "chat.completion", "created": 1, "model": "fixture",
                "choices": [{"index": 0, "finish_reason": "tool_calls",
                             "message": {"role": "assistant", "content": None, "tool_calls": tools}}],
                "usage": {"prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30}})

        final = {"proposal": json.loads(self.evaluate()["proposedQuoteJson"]), "summary": "Verified item.",
                 "confidence": 0.91, "question": ""}
        with patch.object(inference, "provider_settings", return_value=("http://localhost", "local", "LOCAL", True)), \
             patch.object(inference, "OpenAI") as provider, patch.object(bc, "item_search", return_value=[self.item]):
            create = provider.return_value.__enter__.return_value.chat.completions.create
            create.side_effect = [completion([("lookup_customer", {}), ("search_items", {"query": "I"})]),
                                  completion([("finalize_quote_proposal", final)])]
            usage = {"inputTokens": 0, "outputTokens": 0}
            result = inference.run(self.task, usage)
            self.assertEqual(result["status"], "PendingReview")
            self.assertEqual(usage, {"inputTokens": 40, "outputTokens": 20})
            replies = [m for m in create.call_args.kwargs["messages"] if m["role"] == "tool"]
            self.assertEqual([m["tool_call_id"] for m in replies], ["call-0", "call-1"])
            self.assertEqual(json.loads(replies[1]["content"])[0]["no"], self.item["no"])


if __name__ == "__main__":
    # Standard unittest discovery also supports running just one regression.
    unittest.main()
