// Native editor for the draft that the portal and Python exchange through BC.
// The buffer exists only while this page is open. Saving writes the staging
// BLOB, while creating a real Sales Line remains the approval executor's job.
table 50201 "GC Draft Line Buffer"
{
    TableType = Temporary;
    DataClassification = CustomerContent;
    fields
    {
        // The native list part uses gaps for inserting a line between two others.
        field(1; "Line No."; Integer) { }
        // Use the ordinary item lookup so a reviewer can choose an actual BC SKU.
        field(2; "Item No."; Code[20]) { TableRelation = Item."No."; }
        // The portal and the executor both interpret quantity as base units.
        field(3; Quantity; Decimal) { DecimalPlaces = 0 : 5; MinValue = 0; }
        // Read from the item master each time the SKU is selected.
        field(4; Description; Text[100]) { FieldClass = FlowField; CalcFormula = lookup(Item.Description where("No." = field("Item No."))); Editable = false; }
    }
    keys { key(PK; "Line No.") { Clustered = true; } }
}

// One grid serves read-only inspection and modal editing. The parent controls
// editability by workflow status and owns the optimistic-concurrency check.
page 50206 "GC Proposal Lines"
{
    PageType = ListPart;
    SourceTable = "GC Draft Line Buffer";
    ApplicationArea = All;
    AutoSplitKey = true;
    DelayedInsert = true;
    layout
    {
        area(content)
        {
            // Keep one row per catalog item, matching the sales executor's contract.
            repeater(Lines)
            {
                field(ItemNo; Rec."Item No.") { Caption = 'Item no.'; ToolTip = 'Select an item from the Business Central catalog.'; }
                field(Description; Rec.Description) { Caption = 'Description'; ToolTip = 'Shows the current item description.'; }
                field(Quantity; Rec.Quantity) { Caption = 'Quantity in base units'; ToolTip = 'Enter the number of base units to quote.'; }
            }
        }
    }

    // Rebuild only the session-local grid from the chosen staging snapshot.
    procedure LoadLines(Lines: JsonArray)
    var
        Line: JsonToken;
        LineNo: Integer;
    begin
        Rec.Reset();
        Rec.DeleteAll();
        foreach Line in Lines do begin
            LineNo += 10000;
            Rec.Init();
            Rec."Line No." := LineNo;
            Rec."Item No." := CopyStr(Line.AsObject().GetText('itemNo'), 1, MaxStrLen(Rec."Item No."));
            Rec.Quantity := Line.AsObject().GetDecimal('quantity');
            Rec.Insert();
        end;
        if Rec.FindFirst() then;
        CurrPage.Update(false);
    end;

    // Share the temporary table with a separate cursor so serializing does not
    // move the active row. Reject incomplete and duplicate lines before saving.
    procedure GetLines(): JsonArray
    var
        Buffer: Record "GC Draft Line Buffer";
        Seen: Dictionary of [Code[20], Boolean];
        Line: JsonObject;
        Lines: JsonArray;
    begin
        if Rec."Item No." <> '' then
            CurrPage.SaveRecord();
        Buffer.Copy(Rec, true);
        Buffer.Reset();
        if not Buffer.FindSet() then
            Error('Add at least one item to the proposal.');
        repeat
            Buffer.TestField("Item No.");
            if Buffer.Quantity <= 0 then
                Error('Enter a positive quantity for item %1.', Buffer."Item No.");
            if Seen.ContainsKey(Buffer."Item No.") then
                Error('Combine the quantities for item %1 on one line.', Buffer."Item No.");
            Seen.Add(Buffer."Item No.", true);
            Clear(Line);
            Line.Add('itemNo', Buffer."Item No.");
            Line.Add('quantity', Buffer.Quantity);
            Lines.Add(Line);
        until Buffer.Next() = 0;
        exit(Lines);
    end;
}
