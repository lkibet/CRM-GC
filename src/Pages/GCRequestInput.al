// Native intake and clarification dialog. Values remain in page variables
// until OK. Both paths use the same BC staging events as the web portal.
page 50207 "GC Request Input"
{
    PageType = StandardDialog;
    Caption = 'New sales request';
    ApplicationArea = All;
    layout
    {
        area(content)
        {
            group(CustomerRequest)
            {
                ShowCaption = false;
                Visible = IsNew;
                // Lookup avoids requiring first-time users to memorize account codes.
                field(Customer; CustomerNo) { Caption = 'Customer'; TableRelation = Customer."No."; ShowMandatory = true; ToolTip = 'Choose the customer who needs the quote.'; }
                field(RequestText; InputText) { Caption = 'What should we quote?'; MultiLine = true; ShowMandatory = true; ToolTip = 'Describe the item and quantity, for example one bicycle.'; }
            }
            group(Clarification)
            {
                ShowCaption = false;
                Visible = IsReply;
                // Display the question next to the input to keep the reply in context.
                field(Question; QuestionText) { Caption = 'Question from the assistant'; Editable = false; MultiLine = true; ToolTip = 'Shows why this request needs your input.'; }
                field(Reply; InputText) { Caption = 'Your reply'; MultiLine = true; ShowMandatory = true; ToolTip = 'Give a revised quantity or item. OK sends the reply for another check.'; }
            }
        }
    }

    // The new request enters the normal queue only after both inputs validate.
    procedure CreateRequest()
    var
        Task: Record "GC Agent Staging";
    begin
        IsNew := true;
        if RunModal() <> Action::OK then
            exit;
        Task.Init();
        Task.Validate("Customer No.", CustomerNo);
        Task.TestField("Customer No.");
        Task."User Prompt" := InputText.Trim();
        Task.TestField("User Prompt");
        Task.Insert(true);
        Message('Request %1 was submitted. Refresh the workbench to see its progress.', Task."Entry No.");
    end;

    // Keep the displayed row version across the modal interaction. A reply to
    // a superseded question must never requeue a newer version of the task.
    procedure ReplyTo(var Task: Record "GC Agent Staging")
    var
        Version: BigInteger;
    begin
        Task.TestField(Status, Task.Status::InterventionRequired);
        Version := Task.SystemRowVersion;
        IsReply := true;
        QuestionText := Task."Agent Reasoning";
        Caption('Reply to request');
        if RunModal() <> Action::OK then
            exit;
        Task.CheckReviewVersion(Version, Task.Status::InterventionRequired);
        Task."Human Override Note" := InputText.Trim();
        Task.RequeueWithReply();
    end;

    var
        CustomerNo: Code[20];
        InputText: Text[1024];
        QuestionText: Text;
        IsNew: Boolean;
        IsReply: Boolean;
}
