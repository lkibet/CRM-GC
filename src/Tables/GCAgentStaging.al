// Persistence boundary for portal -> BC280 -> Python. Both clients read the same
// company-scoped row. The model can suggest a document, but only AL creates it.
enum 50200 "GC Agent Task Status"
{
    Extensible = false;

    // A committed request is eligible for background dispatch.
    value(0; Queued) { Caption = 'Queued'; }
    // The worker can read a committed task and gather live evidence.
    value(1; Processing) { Caption = 'Processing'; }
    // A business constraint or uncertain interpretation needs human guidance.
    value(2; InterventionRequired) { Caption = 'InterventionRequired'; }
    // A draft is available. The presenter still owns the decision to create a quote.
    value(3; PendingReview) { Caption = 'PendingReview'; }
    // The quote and its staging reference committed in one transaction.
    value(4; Executed) { Caption = 'Executed'; }
    // A declined draft is retained for audit.
    value(5; Rejected) { Caption = 'Rejected'; }
    // An infrastructure or provider failure interrupted the run.
    value(6; Failed) { Caption = 'Failed'; }
}

// A staging row survives browser refreshes and individual background sessions.
// SystemId provides a separate immutable integration identity from Entry No.
table 50200 "GC Agent Staging"
{
    Caption = 'Greencom agent task';
    DataClassification = CustomerContent;

    fields
    {
        // BC allocates a presenter-friendly sequence. Gaps after a rollback are normal.
        field(1; "Entry No."; BigInteger)
        {
            Caption = 'Entry No.';
            AutoIncrement = true;
        }
        // Anchor the request to the BC customer chosen by the presenter before inference.
        field(2; "Customer No."; Code[20])
        {
            Caption = 'Customer No.';
            TableRelation = Customer."No.";
        }
        // Keep the original instructions for comparison with the eventual human-approved draft.
        field(3; "User Prompt"; Text[1024])
        {
            Caption = 'User Prompt';
        }
        // Persist the workflow in the company database so the portal and workbench agree.
        field(4; "Status"; Enum "GC Agent Task Status")
        {
            Caption = 'Status';
            InitValue = Queued;
        }
        // Use a fraction from zero to one. Display precision must preserve the 0.80 review threshold.
        field(5; "Confidence Score"; Decimal)
        {
            Caption = 'Confidence Score';
            DecimalPlaces = 2 : 4;
            MinValue = 0;
            MaxValue = 1;
        }
        // Store a concise evidence-based decision summary or a specific question for the presenter.
        field(6; "Agent Reasoning"; Text[2048])
        {
            Caption = 'Agent Reasoning';
        }
        // Carry the latest clarification into the next inference pass alongside the original prompt.
        field(7; "Human Override Note"; Text[1024])
        {
            Caption = 'Human Override Note';
        }
        // Store arbitrarily sized multi-line proposals in UTF-8. Fixed Text fields would truncate a document.
        field(8; "Proposed Quote JSON"; Blob)
        {
            Caption = 'Proposed Quote JSON';
        }
        // Keep explanations alongside the exact proposal that the reviewer sees, including non-ASCII item names.
        field(9; "Field Justifications JSON"; Blob)
        {
            Caption = 'Field Justifications JSON';
        }
        // Only the executor assigns the number returned by the native sales document series.
        field(10; "Created Quote No."; Code[20])
        {
            Caption = 'Created Quote No.';
            Editable = false;
        }
        // Record provider-reported prompt usage for this inference pass.
        field(11; "Input Tokens"; Integer)
        {
            Caption = 'Input Tokens';
        }
        // Record completion tokens across all tool calls in this pass.
        field(12; "Output Tokens"; Integer)
        {
            Caption = 'Output Tokens';
        }
        // Capture elapsed worker time including BC lookups so delays are visible in the workbench.
        field(13; "Inference Latency Ms"; Integer)
        {
            Caption = 'Inference Latency Ms';
        }
        // Keep a bounded diagnostic separate from the business question in Agent Reasoning.
        field(14; "Error Message"; Text[500])
        {
            Caption = 'Error Message';
        }
    }

    keys
    {
        // Sequential clustering supports the workbench's newest-first view.
        key(PK; "Entry No.") { Clustered = true; }
    }

    // Translate machine states into the next operation available to the reviewer.
    procedure NextStep(): Text
    begin
        case Status of
            Status::Queued, Status::Processing:
                exit('Wait for the assistant to check the request.');
            Status::InterventionRequired:
                exit('Reply to the assistant question.');
            Status::PendingReview:
                exit('Review the items, edit if needed, then approve.');
            Status::Executed:
                exit('Open the created sales quote.');
            Status::Failed:
                exit('View the error details before submitting a new request.');
            Status::Rejected:
                exit('This proposal was declined.');
        end;
    end;

    // Modal native editors carry the version of the displayed proposal, just
    // as portal writes carry its ETag. Keep the lock through the caller's save.
    procedure CheckReviewVersion(ExpectedVersion: BigInteger; ExpectedStatus: Enum "GC Agent Task Status")
    begin
        LockTable();
        Get("Entry No.");
        if SystemRowVersion <> ExpectedVersion then
            Error('This request changed. Reopen it to review the current version.');
        TestField(Status, ExpectedStatus);
    end;

    // Native and OData replies both take this transition, which the scheduler
    // subscriber observes after the note and status have been stored together.
    procedure RequeueWithReply()
    begin
        TestField(Status, Status::InterventionRequired);
        TestField("Human Override Note");
        Status := Status::Queued;
        Modify(true);
    end;

    // Serialize either JSON document using an explicit encoding. Clearing first
    // also permits a subsequent intervention to invalidate an obsolete draft.
    procedure WriteBlobText(BlobFieldNo: Integer; Value: Text)
    var
        Output: OutStream;
    begin
        case BlobFieldNo of
            FieldNo("Proposed Quote JSON"):
                begin
                    Clear("Proposed Quote JSON");
                    "Proposed Quote JSON".CreateOutStream(Output, TextEncoding::UTF8);
                end;
            FieldNo("Field Justifications JSON"):
                begin
                    Clear("Field Justifications JSON");
                    "Field Justifications JSON".CreateOutStream(Output, TextEncoding::UTF8);
                end;
            else
                Error('Unknown JSON field.');
        end;
        Output.WriteText(Value);
    end;

    // The caller loads the chosen BLOB with CalcFields. Read to EOS so pretty-
    // printed JSON from a reviewer round-trips even across physical line breaks.
    procedure ReadBlobText(BlobFieldNo: Integer): Text
    var
        Input: InStream;
        Content: TextBuilder;
        Line: Text;
    begin
        case BlobFieldNo of
            FieldNo("Proposed Quote JSON"):
                begin
                    if not "Proposed Quote JSON".HasValue() then
                        exit('');
                    "Proposed Quote JSON".CreateInStream(Input, TextEncoding::UTF8);
                end;
            FieldNo("Field Justifications JSON"):
                begin
                    if not "Field Justifications JSON".HasValue() then
                        exit('');
                    "Field Justifications JSON".CreateInStream(Input, TextEncoding::UTF8);
                end;
            else
                Error('Unknown JSON field.');
        end;
        while not Input.EOS() do begin
            Input.ReadText(Line);
            Content.Append(Line);
            if not Input.EOS() then
                Content.AppendLine();
        end;
        exit(Content.ToText());
    end;
}
