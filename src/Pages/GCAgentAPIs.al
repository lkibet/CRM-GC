// OData boundary between the portal's Python proxy and BC280. Lookup pages are
// read-only projections. The task page accepts draft data and exposes the two
// human decisions as bound actions on a specific, company-scoped SystemId.
page 50200 "GC Agent Task API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'salesAgent';
    APIVersion = 'v1.0';
    // A GUID survives document renaming and avoids composite type/number URLs.
    ODataKeyFields = SystemId;
    EntityName = 'agentTask';
    EntitySetName = 'agentTasks';
    SourceTable = "GC Agent Staging";
    DelayedInsert = true;
    DeleteAllowed = false;

    layout
    {
        area(content)
        {
            // Text projections carry complete JSON values through OData. Exposing a
            // raw BLOB would give consumers binary/media semantics instead.
            repeater(Task)
            {
                // All worker callbacks and review actions address this durable ID.
                field(id; Rec.SystemId) { Editable = false; }
                // BC allocates a presenter-friendly sequence. Gaps after a rollback are normal.
                field(entryNo; Rec."Entry No.") { Editable = false; }
                // Anchor the request to the BC customer chosen by the presenter before inference.
                field(customerNo; Rec."Customer No.") {}
                // Keep the original instructions for comparison with the eventual human-approved draft.
                field(userPrompt; Rec."User Prompt") {}
                // Persist the workflow in the company database so the portal and workbench agree.
                field(status; Rec."Status") {}
                // Use a fraction from zero to one. Display precision must preserve the 0.80 review threshold.
                field(confidenceScore; Rec."Confidence Score") {}
                // Store a concise evidence-based decision summary or a specific question for the presenter.
                field(agentReasoning; Rec."Agent Reasoning") {}
                // Carry the latest clarification into the next inference pass alongside the original prompt.
                field(humanOverrideNote; Rec."Human Override Note") {}
                // Store arbitrarily sized multi-line proposals in UTF-8. Fixed Text fields would truncate a document.
                field(proposedQuoteJson; ProposalText)
                {
                    // Track field presence: an unrelated PATCH must preserve the existing BLOB.
                    trigger OnValidate()
                    begin
                        ProposalProvided := true;
                    end;
                }
                // Keep explanations alongside the exact proposal that the reviewer sees, including non-ASCII item names.
                field(fieldJustificationsJson; JustificationsText)
                {
                    // Track field presence: an unrelated PATCH must preserve the existing BLOB.
                    trigger OnValidate()
                    begin
                        JustificationsProvided := true;
                    end;
                }
                // Only the executor assigns the number returned by the native sales document series.
                field(createdQuoteNo; Rec."Created Quote No.") { Editable = false; }
                // Record provider-reported prompt usage for this inference pass.
                field(inputTokens; Rec."Input Tokens") {}
                // Record completion tokens across all tool calls in this pass.
                field(outputTokens; Rec."Output Tokens") {}
                // Capture elapsed worker time including BC lookups so delays are visible in the workbench.
                field(inferenceLatencyMs; Rec."Inference Latency Ms") {}
                // Keep a bounded diagnostic separate from the business question in Agent Reasoning.
                field(errorMessage; Rec."Error Message") {}
            }
        }
    }

    // Hydrate unbounded text only when reading a row. CalcFields fetches BLOB
    // contents that are otherwise loaded lazily by the BC runtime.
    trigger OnAfterGetRecord()
    begin
        Rec.CalcFields("Proposed Quote JSON", "Field Justifications JSON");
        ProposalText := Rec.ReadBlobText(Rec.FieldNo("Proposed Quote JSON"));
        JustificationsText := Rec.ReadBlobText(Rec.FieldNo("Field Justifications JSON"));
    end;

    // An API POST enters through the same queue as a native staging insert.
    trigger OnInsertRecord(BelowxRec: Boolean): Boolean
    begin
        Rec.TestField(Status, Rec.Status::Queued);
        Rec.TestField("Customer No.");
        Rec.TestField("User Prompt");
        SaveProvidedDocuments();
        exit(true);
    end;

    // Enforce workflow transitions even for direct OData clients. Changes of
    // status that require a human decision belong to the bound actions below.
    trigger OnModifyRecord(): Boolean
    var
        Previous: Record "GC Agent Staging";
    begin
        Previous.Get(Rec."Entry No.");
        Rec.TestField("Customer No.", Previous."Customer No.");
        Rec.TestField("User Prompt", Previous."User Prompt");
        case Previous.Status of
            Previous.Status::Processing:
                if not (Rec.Status in [Rec.Status::InterventionRequired, Rec.Status::PendingReview, Rec.Status::Failed]) then
                    Error('An inference result must finish the processing pass.');
            Previous.Status::PendingReview, Previous.Status::InterventionRequired:
                Rec.TestField(Status, Previous.Status);
            else
                Error('This task is not available for editing.');
        end;
        SaveProvidedDocuments();
        exit(true);
    end;

    // OData issues normal record writes after the page trigger; doing a second
    // Modify here would advance the ETag twice and fire subscribers twice.
    local procedure SaveProvidedDocuments()
    begin
        if ProposalProvided then
            Rec.WriteBlobText(Rec.FieldNo("Proposed Quote JSON"), ProposalText);
        if JustificationsProvided then
            Rec.WriteBlobText(Rec.FieldNo("Field Justifications JSON"), JustificationsText);
    end;

    // Both interfaces use the same locked, atomic executor. The action itself
    // cannot accept a customer, line price or quote number from the caller.
    [ServiceEnabled]
    procedure ApproveAndCreateQuote(var ActionContext: WebServiceActionContext)
    var
        Executor: Codeunit "GC Quote Proposal Executor";
    begin
        Executor.CreateSalesQuoteFromStaging(Rec);
        ReturnTask(ActionContext);
    end;

    // A clarification requeues the same task. Its immutable original request
    // remains available to the worker and the event subscriber schedules a new run.
    [ServiceEnabled]
    procedure SubmitInterventionReply(var ActionContext: WebServiceActionContext)
    begin
        Rec.LockTable();
        Rec.Get(Rec."Entry No.");
        Rec.RequeueWithReply();
        ReturnTask(ActionContext);
    end;

    // Return the resource key in the API page's SystemId namespace, including
    // after approval: the updated resource is the task containing the quote no.
    local procedure ReturnTask(var Context: WebServiceActionContext)
    begin
        Context.SetObjectType(ObjectType::Page);
        Context.SetObjectId(Page::"GC Agent Task API");
        Context.AddEntityKey(Rec.FieldNo(SystemId), Rec.SystemId);
        Context.SetResultCode(WebServiceActionResultCode::Updated);
    end;

    var
        ProposalText: Text;
        JustificationsText: Text;
        ProposalProvided: Boolean;
        JustificationsProvided: Boolean;
}

// Company-scoped Customer projection. BC calculates the values the worker
// and portal use; neither consumer maintains a shadow master-data table.
page 50201 "GC Customer Lookup API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'salesAgent';
    APIVersion = 'v1.0';
    // A GUID survives document renaming and avoids composite type/number URLs.
    ODataKeyFields = SystemId;
    EntityName = 'customer';
    EntitySetName = 'customers';
    SourceTable = "Customer";
    DelayedInsert = true;
    Editable = false;
    InsertAllowed = false;
    ModifyAllowed = false;
    DeleteAllowed = false;

    layout
    {
        area(content)
        {
            // Each result is an individual BC record within the chosen company.
            repeater(Details)
            {
                // Use immutable identity even if a document or catalog number changes.
                field(id; Rec.SystemId) { }
                // Customer numbers link natural-language requests to the native account.
                field(no; Rec."No.") { }
                // Show the BC display name when selecting a scenario customer.
                field(name; Rec.Name) { }
                // Current ledger exposure is expressed in local currency.
                field(balanceLcy; Rec."Balance (LCY)") { }
                // A zero limit has BC’s unlimited-credit meaning.
                field(creditLimitLcy; Rec."Credit Limit (LCY)") { }
                // Expose native blocking state so the worker can pause.
                field(blocked; Rec.Blocked) { }
                // Terms remain under customer master-data control.
                field(paymentTermsCode; Rec."Payment Terms Code") { }
            }
        }
    }
}

// Company-scoped Item projection. BC calculates the values the worker
// and portal use; neither consumer maintains a shadow master-data table.
page 50202 "GC Item Catalog API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'salesAgent';
    APIVersion = 'v1.0';
    // A GUID survives document renaming and avoids composite type/number URLs.
    ODataKeyFields = SystemId;
    EntityName = 'item';
    EntitySetName = 'items';
    SourceTable = "Item";
    DelayedInsert = true;
    Editable = false;
    InsertAllowed = false;
    ModifyAllowed = false;
    DeleteAllowed = false;

    layout
    {
        area(content)
        {
            // Each result is an individual BC record within the chosen company.
            repeater(Details)
            {
                // Use immutable identity even if a document or catalog number changes.
                field(id; Rec.SystemId) { }
                // The proposal must identify an actual item number.
                field(no; Rec."No.") { }
                // Human-language search resolves to catalog descriptions.
                field(description; Rec.Description) { }
                // List price gives a preliminary LCY credit estimate.
                field(unitPrice; Rec."Unit Price") { }
                // Base-unit availability informs the deterministic stock gate.
                field(inventory; Rec.Inventory) { }
                // A blocked item must not become an executable suggestion.
                field(blocked; Rec.Blocked) { }
                // Sales-specific blocking also prevents a valid quote.
                field(salesBlocked; Rec."Sales Blocked") { }
            }
        }
    }
}

// Company-scoped Sales Header projection. BC calculates the values the worker
// and portal use; neither consumer maintains a shadow master-data table.
page 50204 "GC Sales Quote API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'salesAgent';
    APIVersion = 'v1.0';
    // A GUID survives document renaming and avoids composite type/number URLs.
    ODataKeyFields = SystemId;
    EntityName = 'salesQuote';
    EntitySetName = 'salesQuotes';
    SourceTable = "Sales Header";
    SourceTableView = where("Document Type" = const(Quote));
    DelayedInsert = true;
    Editable = false;
    InsertAllowed = false;
    ModifyAllowed = false;
    DeleteAllowed = false;

    layout
    {
        area(content)
        {
            // Each result is an individual BC record within the chosen company.
            repeater(Details)
            {
                // Use immutable identity even if a document or catalog number changes.
                field(id; Rec.SystemId) { }
                // Display the official number assigned by BC.
                field(no; Rec."No.") { }
                // Tie the quote back to its native customer key.
                field(sellToCustomerNo; Rec."Sell-to Customer No.") { }
                // Use the name captured on the quote itself.
                field(sellToCustomerName; Rec."Sell-to Customer Name") { }
                // Allow a presenter to identify the current documents.
                field(documentDate; Rec."Document Date") { }
                // Expose the BC document lifecycle independently of agent status.
                field(status; Rec.Status) { }
                // Display the sum of native sales lines including VAT.
                field(amountIncludingVat; Rec."Amount Including VAT") { }
                // A blank code denotes company local currency.
                field(currencyCode; Rec."Currency Code") { }
            }
        }
    }
}
