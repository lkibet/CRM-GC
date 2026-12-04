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
