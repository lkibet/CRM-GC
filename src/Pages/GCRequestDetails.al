// BC's native request card presents the same staging snapshot as the portal.
// Editable controls use page-local values and temporary lines. Cancel discards
// those changes and Save checks the SQL row version before replacing the draft.
page 50205 "GC Request Details"
{
    PageType = Card;
    SourceTable = "GC Agent Staging";
    ApplicationArea = All;
    Caption = 'Sales request';
    InsertAllowed = false;
    DeleteAllowed = false;
    DataCaptionFields = "Entry No.", "Customer No.";

    layout
    {
        area(content)
        {
            // Identify the customer and original request even after a clarification.
            group(Request)
            {
                field(Customer; CustomerLabel) { Caption = 'Customer'; Editable = false; ToolTip = 'Shows the customer name and account number.'; }
                field(RequestText; Rec."User Prompt") { Caption = 'Original request'; MultiLine = true; Editable = false; ToolTip = 'Shows the sales request as submitted.'; }
                field(NextStep; NextStepText) { Caption = 'Next step'; Editable = false; ToolTip = 'Explains what you can do at this stage.'; }
                field(Reason; Rec."Agent Reasoning") { Caption = 'Assistant review'; MultiLine = true; Editable = false; ToolTip = 'Shows the reason for the proposal or the question that needs an answer.'; }
                field(Note; Rec."Human Override Note") { Caption = 'Last reply'; MultiLine = true; Editable = false; ToolTip = 'Shows guidance from the most recent review.'; }
                field(Failure; Rec."Error Message") { Caption = 'Problem'; Editable = false; Visible = HasError; ToolTip = 'Shows the error recorded for this request.'; }
            }
            // Header values are editable only in the explicit Edit proposal dialog.
            group(Proposal)
            {
                Visible = HasDraft;
                field(Reference; ExternalNo) { Caption = 'External reference'; Editable = EditingDraft; ToolTip = 'Enter the customer reference to copy to the sales quote.'; }
                field(Description; WorkText) { Caption = 'Work description'; MultiLine = true; Editable = EditingDraft; ToolTip = 'Describe what the quote covers.'; }
            }
            part(DraftLines; "GC Proposal Lines")
            {
                Caption = 'Proposed items';
                Editable = EditingDraft;
                Visible = HasDraft;
                ApplicationArea = All;
            }
            // These explanations reflect the inference pass, including after a
            // human has revised quantities. Native approval rechecks today's data.
            group(Checks)
            {
                Caption = 'Original assistant checks';
                Visible = HasChecks;
                field(Evidence; EvidenceText) { Caption = 'Evidence'; MultiLine = true; Editable = false; ToolTip = 'Shows the assistant checks recorded before any manual edits.'; }
            }
        }
    }

    // Enable draft editing only for a modal review. Opening via CardPageId is
    // always an inspection, including for completed and failed requests.
    procedure EnableDraftEditing()
    begin
        EditingDraft := true;
        CurrPage.LookupMode(true);
    end;

    // Load once per record to avoid replacing unsaved page variables when the
    // client validates a field. On navigation the next record gets fresh data.
    trigger OnAfterGetCurrRecord()
    var
        CustomerRec: Record Customer;
        Value: JsonToken;
        ChecksJson: JsonObject;
        KeyName: Text;
        EvidenceBuilder: TextBuilder;
        Lines: JsonArray;
        Stored: Text;
    begin
        if (Rec."Entry No." = 0) or (LoadedEntry = Rec."Entry No.") then
            exit;
        LoadedEntry := Rec."Entry No.";
        ReviewedVersion := Rec.SystemRowVersion;
        if EditingDraft then
            Rec.TestField(Status, Rec.Status::PendingReview);
        CustomerLabel := Rec."Customer No.";
        if CustomerRec.Get(Rec."Customer No.") then
            CustomerLabel := CustomerRec.Name + ' (' + Rec."Customer No." + ')';
        NextStepText := Rec.NextStep();
        HasError := Rec."Error Message" <> '';
        Rec.CalcFields("Proposed Quote JSON", "Field Justifications JSON");
        Stored := Rec.ReadBlobText(Rec.FieldNo("Proposed Quote JSON"));
        Clear(Draft);
        Clear(ExternalNo);
        Clear(WorkText);
        HasDraft := false;
        if Stored <> '' then
            HasDraft := Draft.ReadFrom(Stored);
        if HasDraft then begin
            ExternalNo := CopyStr(Draft.GetText('externalDocumentNo', true), 1, MaxStrLen(ExternalNo));
            WorkText := Draft.GetText('workDescription', true);
            if Draft.Get('lines', Value) and Value.IsArray() then
                Lines := Value.AsArray();
        end;
        if HasDraft then
            CurrPage.DraftLines.Page.LoadLines(Lines);
        Stored := Rec.ReadBlobText(Rec.FieldNo("Field Justifications JSON"));
        if ChecksJson.ReadFrom(Stored) then
            foreach KeyName in ChecksJson.Keys() do
                EvidenceBuilder.AppendLine(ChecksJson.GetText(KeyName, true));
        EvidenceText := EvidenceBuilder.ToText();
        HasChecks := EvidenceText <> '';
    end;

    // Only OK in the edit dialog saves a draft. This preserves native Cancel
    // semantics and prevents a stale editor overwriting a portal decision.
    trigger OnQueryClosePage(CloseAction: Action): Boolean
    var
        Updated: Text;
    begin
        if not EditingDraft or not (CloseAction in [Action::OK, Action::LookupOK]) then
            exit(true);
        Draft.Replace('lines', CurrPage.DraftLines.Page.GetLines());
        Draft.Replace('workDescription', WorkText);
        Draft.Replace('externalDocumentNo', ExternalNo);
        Draft.WriteTo(Updated);
        Rec.CheckReviewVersion(ReviewedVersion, Rec.Status::PendingReview);
        Rec.WriteBlobText(Rec.FieldNo("Proposed Quote JSON"), Updated);
        Rec.Modify(true);
        exit(true);
    end;

    var
        Draft: JsonObject;
        ExternalNo: Text[35];
        WorkText: Text;
        EvidenceText: Text;
        CustomerLabel: Text;
        NextStepText: Text;
        LoadedEntry: BigInteger;
        ReviewedVersion: BigInteger;
        EditingDraft: Boolean;
        HasDraft: Boolean;
        HasChecks: Boolean;
        HasError: Boolean;
}
