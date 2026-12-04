// Native presenter view of the same staging records used by the portal and
// Python worker. A presenter can inspect the evidence in BC280 and approve
// through the same atomic executor as the OData action.
page 50203 "Greencom AI Sales Workbench"
{
    PageType = List;
    ApplicationArea = All;
    UsageCategory = Lists;
    SourceTable = "GC Agent Staging";
    SourceTableView = sorting("Entry No.") order(descending);
    Editable = false;
    InsertAllowed = false;
    DeleteAllowed = false;
    CardPageId = "GC Request Details";
    Caption = 'Greencom AI Sales Workbench';

    layout
    {
        area(content)
        {
            // A read-only list keeps audit data intact during the presentation.
            repeater(Tasks)
            {
                // BC allocates a presenter-friendly sequence. Gaps after a rollback are normal.
                field(entryNo; Rec."Entry No.")
                {
                    Caption = 'Entry No.';
                    ToolTip = 'BC allocates a presenter-friendly sequence. Gaps after a rollback are normal.';
                }
                // Next step spells out the action for this row in sales language.
                field(WhatNext; Rec.NextStep()) { Caption = 'Next step'; ToolTip = 'Shows how to move this request forward.'; }
                field(CustomerName; CustomerLabel) { Caption = 'Customer'; ToolTip = 'Shows the name on the BC customer account.'; }
                // Anchor the request to the BC customer chosen by the presenter before inference.
                field(customerNo; Rec."Customer No.")
                {
                    Caption = 'Customer No.';
                    Visible = false;
                    ToolTip = 'Anchor the request to the BC customer chosen by the presenter before inference.';
                }
                // Keep the original instructions for comparison with the eventual human-approved draft.
                field(userPrompt; Rec."User Prompt")
                {
                    Caption = 'Original request';
                    ToolTip = 'Keep the original instructions for comparison with the eventual human-approved draft.';
                }
                // Persist the workflow in the company database so the portal and workbench agree.
                field(status; Rec."Status")
                {
                    Caption = 'Status';
                    ToolTip = 'Persist the workflow in the company database so the portal and workbench agree.';
                }
                // Use a fraction from zero to one. Display precision must preserve the 0.80 review threshold.
                field(confidenceScore; Rec."Confidence Score")
                {
                    Caption = 'Confidence Score';
                    Visible = false;
                    ToolTip = 'Use a fraction from zero to one. Display precision must preserve the 0.80 review threshold.';
                }
                // Store a concise evidence-based decision summary or a specific question for the presenter.
                field(agentReasoning; Rec."Agent Reasoning")
                {
                    Caption = 'Agent Reasoning';
                    Visible = false;
                    ToolTip = 'Store a concise evidence-based decision summary or a specific question for the presenter.';
                }
                // Carry the latest clarification into the next inference pass alongside the original prompt.
                field(humanOverrideNote; Rec."Human Override Note")
                {
                    Caption = 'Human Override Note';
                    Visible = false;
                    ToolTip = 'Carry the latest clarification into the next inference pass alongside the original prompt.';
                }
                // Store arbitrarily sized multi-line proposals in UTF-8. Fixed Text fields would truncate a document.
                field(proposedQuoteJson; Proposal)
                {
                    Caption = 'Proposed Quote JSON';
                    Visible = false;
                    ToolTip = 'Store arbitrarily sized multi-line proposals in UTF-8. Fixed Text fields would truncate a document.';
                }
                // Keep explanations alongside the exact proposal that the reviewer sees, including non-ASCII item names.
                field(fieldJustificationsJson; Justifications)
                {
                    Caption = 'Field Justifications JSON';
                    Visible = false;
                    ToolTip = 'Keep explanations alongside the exact proposal that the reviewer sees, including non-ASCII item names.';
                }
                // Only the executor assigns the number returned by the native sales document series.
                field(createdQuoteNo; Rec."Created Quote No.")
                {
                    Caption = 'Created Quote No.';
                    ToolTip = 'Only the executor assigns the number returned by the native sales document series.';
                }
                // Record provider-reported prompt usage for this inference pass.
                field(inputTokens; Rec."Input Tokens")
                {
                    Caption = 'Input Tokens';
                    Visible = false;
                    ToolTip = 'Record provider-reported prompt usage for this inference pass.';
                }
                // Record completion tokens across all tool calls in this pass.
                field(outputTokens; Rec."Output Tokens")
                {
                    Caption = 'Output Tokens';
                    Visible = false;
                    ToolTip = 'Record completion tokens across all tool calls in this pass.';
                }
                // Capture elapsed worker time including BC lookups so delays are visible in the workbench.
                field(inferenceLatencyMs; Rec."Inference Latency Ms")
                {
                    Caption = 'Inference Latency Ms';
                    Visible = false;
                    ToolTip = 'Capture elapsed worker time including BC lookups so delays are visible in the workbench.';
                }
                // Keep a bounded diagnostic separate from the business question in Agent Reasoning.
                field(errorMessage; Rec."Error Message")
                {
                    Caption = 'Error Message';
                    Visible = false;
                    ToolTip = 'Keep a bounded diagnostic separate from the business question in Agent Reasoning.';
                }
            }
        }
    }

    actions
    {
        area(Processing)
        {
            // Intake is available even when no request is selected.
            action(NewRequest)
            {
                Caption = 'New request';
                ToolTip = 'Choose a customer and describe the quote you need.';
                Image = New;
                trigger OnAction()
                var
                    Input: Page "GC Request Input";
                begin
                    Input.CreateRequest();
                    CurrPage.Update(false);
                end;
            }
            // Inspection is available at every stage, including after approval.
            action(ViewRequest)
            {
                Caption = 'View request';
                ToolTip = 'Read the full request, item lines, decision and original checks.';
                Image = View;
                Enabled = Rec."Entry No." <> 0;
                trigger OnAction()
                begin
                    OpenDetails(false);
                end;
            }
            // The dialog saves only on OK and guards the original row version.
            action(EditDraft)
            {
                Caption = 'Edit proposal';
                ToolTip = 'Change draft items, quantities, description or customer reference.';
                Image = Edit;
                Enabled = Rec.Status = Rec.Status::PendingReview;
                trigger OnAction()
                begin
                    OpenDetails(true);
                end;
            }
            // Replying resumes the exact staging task through the native scheduler.
            action(Reply)
            {
                Caption = 'Reply to question';
                ToolTip = 'Read the question and send guidance to the assistant.';
                Image = SendTo;
                Enabled = Rec.Status = Rec.Status::InterventionRequired;
                trigger OnAction()
                var
                    Input: Page "GC Request Input";
                begin
                    Input.ReplyTo(Rec);
                    CurrPage.Update(false);
                end;
            }
            // Open the official document by its native composite sales header key.
            action(OpenQuote)
            {
                Caption = 'Open sales quote';
                ToolTip = 'Open the Business Central document created from this request.';
                Image = Document;
                Enabled = Rec."Created Quote No." <> '';
                trigger OnAction()
                var
                    Header: Record "Sales Header";
                begin
                    Header.Get(Header."Document Type"::Quote, Rec."Created Quote No.");
                    Page.Run(Page::"Sales Quote", Header);
                end;
            }
            // Only a reviewed row can become a native quote. The executor
            // repeats the status check under lock if another reviewer acts first.
            action(Approve)
            {
                Caption = 'Approve & Create Sales Quote';
                ToolTip = 'Create the selected proposal as a Business Central sales quote.';
                Image = Approve;
                Enabled = Rec.Status = Rec.Status::PendingReview;

                // Refresh after a successful transaction so the presenter can
                // read the official BC number without navigating away.
                trigger OnAction()
                var
                    Executor: Codeunit "GC Quote Proposal Executor";
                begin
                    Executor.CreateSalesQuoteFromStaging(Rec);
                    CurrPage.Update(false);
                end;
            }
        }
        area(Promoted)
        {
            // Put the same action on the presentation ribbon.
            actionref(NewRequestPromoted; NewRequest) { }
            actionref(ViewRequestPromoted; ViewRequest) { }
            actionref(EditDraftPromoted; EditDraft) { }
            actionref(ReplyPromoted; Reply) { }
            actionref(OpenQuotePromoted; OpenQuote) { }
            actionref(ApprovePromoted; Approve) { }
        }
    }

    // Filter the dialog to the selected task so editing cannot change records.
    local procedure OpenDetails(EditDraft: Boolean)
    var
        Task: Record "GC Agent Staging";
        Details: Page "GC Request Details";
    begin
        Task.Get(Rec."Entry No.");
        Task.SetRecFilter();
        Details.SetTableView(Task);
        Details.SetRecord(Task);
        if EditDraft then
            Details.EnableDraftEditing();
        Details.RunModal();
        CurrPage.Update(false);
    end;

    // BLOBs are lazy fields in AL. Decode both with the same UTF-8 helper
    // used by the OData bridge so the presenter sees the exact payload.
    trigger OnAfterGetRecord()
    var
        Customer: Record Customer;
    begin
        CustomerLabel := Rec."Customer No.";
        if Customer.Get(Rec."Customer No.") then
            CustomerLabel := Customer.Name;
        Rec.CalcFields("Proposed Quote JSON", "Field Justifications JSON");
        Proposal := Rec.ReadBlobText(Rec.FieldNo("Proposed Quote JSON"));
        Justifications := Rec.ReadBlobText(Rec.FieldNo("Field Justifications JSON"));
    end;

    var
        CustomerLabel: Text;
        Proposal: Text;
        Justifications: Text;
}
