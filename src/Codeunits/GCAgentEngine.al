// Transaction and dispatch boundaries for portal <-> BC280 <-> Python.
// The only code that turns a proposal into a real document runs inside BC.
// No HTTP call or LLM result can commit a Sales Header on its own.

// Shared by the workbench and API. Holding the task lock through the last
// Modify prevents simultaneous approvals from allocating two quote numbers.
codeunit 50200 "GC Quote Proposal Executor"
{
    // Roll back the header, lines, numbering transaction and task modification
    // together on validation errors. Suppress explicit commits by subscribers.
    [CommitBehavior(CommitBehavior::Error)]
    procedure CreateSalesQuoteFromStaging(var StagingRec: Record "GC Agent Staging")
    var
        SalesHeader: Record "Sales Header";
        Customer: Record Customer;
        Proposal: JsonObject;
        Lines: JsonArray;
        Line: JsonToken;
        SeenItems: Dictionary of [Code[20], Boolean];
        ExternalNo: Text;
        QuoteAmountLcy: Decimal;
        LineNo: Integer;
        ReviewedVersion: BigInteger;
    begin
        ReviewedVersion := StagingRec.SystemRowVersion;
        StagingRec.LockTable();
        StagingRec.Get(StagingRec."Entry No.");
        StagingRec.TestField(Status, StagingRec.Status::PendingReview);
        if StagingRec.SystemRowVersion <> ReviewedVersion then
            Error('The proposal changed. Refresh and review the latest version.');
        if StagingRec."Confidence Score" < 0.80 then
            Error('Review requires confidence of at least 0.80.');

        StagingRec.CalcFields("Proposed Quote JSON");
        Proposal.ReadFrom(StagingRec.ReadBlobText(StagingRec.FieldNo("Proposed Quote JSON")));
        if Proposal.GetText('customerNo') <> StagingRec."Customer No." then
            Error('The proposal must use the original task customer.');
        Lines := Proposal.GetArray('lines');
        if Lines.Count() = 0 then
            Error('Add at least one item before approval.');
        Customer.Get(StagingRec."Customer No.");
        Customer.TestField(Blocked, Customer.Blocked::" ");

        // Insert(true) uses BC's quote number series. Validate then runs native
        // customer defaults, payment terms, currency and VAT business logic.
        SalesHeader.Init();
        SalesHeader.Validate("Document Type", SalesHeader."Document Type"::Quote);
        SalesHeader.Insert(true);
        SalesHeader.Validate("Sell-to Customer No.", Customer."No.");
        ExternalNo := Proposal.GetText('externalDocumentNo');
        if StrLen(ExternalNo) > MaxStrLen(SalesHeader."External Document No.") then
            Error('External document number is too long.');
        SalesHeader.Validate("External Document No.", CopyStr(ExternalNo, 1, MaxStrLen(SalesHeader."External Document No.")));
        SalesHeader.SetWorkDescription(Proposal.GetText('workDescription'));
        SalesHeader.Modify(true);

        foreach Line in Lines do begin
            LineNo += 10000;
            AddItemLine(SalesHeader, Line.AsObject(), LineNo, SeenItems);
        end;

        // Use actual native VAT-inclusive totals, including BC discounts and
        // pricing. Convert document currency back to LCY for the ledger check.
        SalesHeader.CalcFields("Amount Including VAT");
        QuoteAmountLcy := SalesHeader."Amount Including VAT";
        if SalesHeader."Currency Code" <> '' then begin
            SalesHeader.TestField("Currency Factor");
            QuoteAmountLcy := Round(QuoteAmountLcy / SalesHeader."Currency Factor");
        end;
        Customer.CalcFields("Balance (LCY)");
        if (Customer."Credit Limit (LCY)" > 0) and
           (Customer."Balance (LCY)" + QuoteAmountLcy > Customer."Credit Limit (LCY)") then
            Error('The current VAT-inclusive quote exceeds available customer credit.');

        StagingRec."Created Quote No." := SalesHeader."No.";
        StagingRec.Status := StagingRec.Status::Executed;
        StagingRec.Modify(true);
    end;

    // Validate in dependency order: type -> catalog identity -> base unit ->
    // quantity. BC derives description, pricing, discounts, VAT and posting
    // groups. Draft JSON cannot inject a unit price. Quotes do not reserve stock.
    local procedure AddItemLine(var Header: Record "Sales Header"; Line: JsonObject; LineNo: Integer; var SeenItems: Dictionary of [Code[20], Boolean])
    var
        Item: Record Item;
        SalesLine: Record "Sales Line";
        Quantity: Decimal;
        ItemNo: Text;
    begin
        ItemNo := Line.GetText('itemNo');
        if StrLen(ItemNo) > MaxStrLen(Item."No.") then
            Error('Invalid item number.');
        Item.Get(ItemNo);
        Item.TestField(Blocked, false);
        Item.TestField("Sales Blocked", false);
        if SeenItems.ContainsKey(Item."No.") then
            Error('Combine repeated item %1 into one line.', Item."No.");
        SeenItems.Add(Item."No.", true);
        Item.CalcFields(Inventory);
        Quantity := Line.GetDecimal('quantity');
        if (Quantity <= 0) or (Quantity > Item.Inventory) then
            Error('Item %1 has %2 base units available. Review the quantity.', Item."No.", Item.Inventory);

        SalesLine.Init();
        SalesLine."Document Type" := Header."Document Type";
        SalesLine."Document No." := Header."No.";
        SalesLine."Line No." := LineNo;
        SalesLine.Validate(Type, SalesLine.Type::Item);
        SalesLine.Validate("No.", Item."No.");
        SalesLine.Validate("Unit of Measure Code", Item."Base Unit of Measure");
        SalesLine.Validate(Quantity, Quantity);
        SalesLine.Insert(true);
    end;
}

// Create a scheduled task inside the originating transaction. A rollback also
// rolls back the schedule. The scheduler can see the row after the insert commits.
codeunit 50201 "GC Agent Event Subscribers"
{
    // Portal POST and native inserts share one delivery path.
    [EventSubscriber(ObjectType::Table, Database::"GC Agent Staging", 'OnAfterInsertEvent', '', false, false)]
    local procedure AfterInsert(var Rec: Record "GC Agent Staging"; RunTrigger: Boolean)
    begin
        if not Rec.IsTemporary() and (Rec.Status = Rec.Status::Queued) then
            Schedule(Rec);
    end;

    // Modify(true) invoked from AL can supply an xRec buffer already carrying
    // the new status. Refresh its pre-image while the old row is still persisted
    // so the after-event sees the real InterventionRequired -> Queued transition.
    [EventSubscriber(ObjectType::Table, Database::"GC Agent Staging", 'OnBeforeModifyEvent', '', false, false)]
    local procedure CaptureRequeue(var Rec: Record "GC Agent Staging"; var xRec: Record "GC Agent Staging"; RunTrigger: Boolean)
    begin
        if not Rec.IsTemporary() and (Rec.Status = Rec.Status::Queued) then
            xRec.Get(Rec."Entry No.");
    end;

    // Ordinary telemetry writes must never start another round of inference.
    [EventSubscriber(ObjectType::Table, Database::"GC Agent Staging", 'OnAfterModifyEvent', '', false, false)]
    local procedure AfterModify(var Rec: Record "GC Agent Staging"; var xRec: Record "GC Agent Staging"; RunTrigger: Boolean)
    begin
        if not Rec.IsTemporary() and (xRec.Status = xRec.Status::InterventionRequired) and (Rec.Status = Rec.Status::Queued) then
            Schedule(Rec);
    end;

    // RecordId and CompanyName ensure the background session reopens the right
    // table row even when multiple companies have identical entry numbers.
    local procedure Schedule(var Task: Record "GC Agent Staging")
    begin
        TaskScheduler.CreateTask(Codeunit::"GC Webhook Dispatcher", Codeunit::"GC Webhook Error Handler",
            true, CompanyName(), CurrentDateTime(), Task.RecordId());
    end;
}

// The BC service tier and loopback worker run on the same machine. Network I/O
// occurs only in this scheduled session, outside the original page transaction.
codeunit 50202 "GC Webhook Dispatcher"
{
    TableNo = "GC Agent Staging";

    // Commit releases SQL locks and makes Processing visible to the worker
    // before its OData GET. Posting before commit risks a 404 or a blocked PATCH.
    trigger OnRun()
    var
        Client: HttpClient;
        Content: HttpContent;
        Headers: HttpHeaders;
        Response: HttpResponseMessage;
        Payload: JsonObject;
        Body: Text;
    begin
        Rec.LockTable();
        Rec.Get(Rec."Entry No.");
        if not (Rec.Status in [Rec.Status::Queued, Rec.Status::Processing]) then
            exit;
        if Rec.Status = Rec.Status::Queued then begin
            Rec.Status := Rec.Status::Processing;
            Rec.Modify(true);
        end;
        Commit();

        Payload.Add('taskSystemId', Format(Rec.SystemId, 0, 4).ToLower());
        Payload.Add('entryNo', Rec."Entry No.");
        Payload.Add('customerNo', Rec."Customer No.");
        Payload.Add('userPrompt', Rec."User Prompt");
        Payload.Add('humanOverrideNote', Rec."Human Override Note");
        Payload.WriteTo(Body);
        Content.WriteFrom(Body);
        Content.GetHeaders(Headers);
        Headers.Remove('Content-Type');
        Headers.Add('Content-Type', 'application/json');
        if not Client.Post('http://127.0.0.1:8010/webhook/gc-task', Content, Response) then
            Error('Worker unavailable. Check the loopback listener and extension HTTP permission.');
        if Response.HttpStatusCode() <> 202 then
            Error('Worker returned HTTP %1: %2.', Response.HttpStatusCode(), Response.ReasonPhrase());
    end;
}

// A failure session may run after Python has already acknowledged the task.
// Preserve a newer review or terminal result instead of overwriting it.
codeunit 50203 "GC Webhook Error Handler"
{
    TableNo = "GC Agent Staging";

    // Capture the original error before further AL calls can replace it. Only
    // dispatch failures belong here; Python records provider errors via ETag.
    trigger OnRun()
    var
        Failure: Text;
    begin
        Failure := GetLastErrorText();
        Rec.LockTable();
        Rec.Get(Rec."Entry No.");
        if not (Rec.Status in [Rec.Status::Queued, Rec.Status::Processing]) then
            exit;
        Rec.Status := Rec.Status::Failed;
        Rec."Error Message" := CopyStr(Failure, 1, MaxStrLen(Rec."Error Message"));
        Rec.Modify(true);
    end;
}
