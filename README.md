# Greencom AI Sales & Quote Assistant

Open [the local presentation portal](http://127.0.0.1:8010/). It reads the same BC280 company as the native **Greencom AI Sales Workbench** (page 50203). The model can suggest a quote. A presenter approves the native sales document.

## Start the demo

For a normal start on this machine, open PowerShell in the project root and run the existing worker. This single process serves the backend API and the frontend at [127.0.0.1:8010](http://127.0.0.1:8010/). Keep the terminal open during the demo. Ctrl+C stops it. BC280 runs separately as a Windows service.

```powershell
# Run from the root of your local checkout.
./worker/.venv/Scripts/python.exe -u -m worker.agent 2>&1 | Tee-Object -FilePath "$env:TEMP\greencom-sales-worker.log" -Append
```

When the worker is already running with this command, follow its HTTP requests and task outcomes from another PowerShell terminal. Browser-side errors appear under **F12 → Console**.

```powershell
Get-Content "$env:TEMP\greencom-sales-worker.log" -Tail 30 -Wait
```

## First-time setup

1. On a fresh clone, run `Copy-Item worker/.env.example worker/.env` before starting the worker. Put the Groq credential in `LLM_API_KEY` in `worker/.env`. The worker reads the provider settings on each inference. The example file also contains local Ollama and vLLM settings for a tool-capable model.
2. Run the worker on the BC280 service host under a Windows account with access to the company. From the project root, use the commands below for a first-time setup. On this machine the virtual environment already exists.

   ```powershell
   py -3.11 -m venv worker/.venv
   ./worker/.venv/Scripts/python.exe -m pip install -r worker/requirements.txt
   ./worker/.venv/Scripts/python.exe -m worker.agent
   ```

3. Check the **BC280 connected** indicator. **CLOUD_HYBRID** and **LOCAL** identify the configured model endpoint. The health check probes the custom BC API. Provider authentication and model access are exercised when a request runs.

## Use the sales request desk

1. Choose **New request**, select the customer, and pick an item and quantity. For multiple items or special instructions, choose **Describe the request in my own words**. After submission, the desk selects the new request.
2. Choose **Needs my attention** to find requests waiting for a person. **Needs your reply** opens a question. Use **Reply to question** to give the assistant a revised quantity, an item number, or other guidance.
3. On a request marked **Ready for review**, check the item table. **Edit proposal** lets you add or remove lines, change quantities, and **Save draft** to BC. **Approve & create sales quote** creates the official document. Read **Assistant review and original checks** for the evidence behind the original recommendation.
4. Open **Sales quotes** to see the official number and VAT-inclusive amount. A linked request takes you back to the review.

For a guided demonstration, expand **Try a sample request**. **Standard quote proposal** selects a priced item with stock. **Stock exception** requests more units than are available. A reply such as “Quote one base unit of the original item” demonstrates the second check.

## Work inside Business Central

Open the [Greencom AI Sales Workbench](http://localhost:8080/BC280/?page=50203). The **Next step** column explains what the selected request needs. **New request** starts intake. **View request** opens the original instructions, assistant checks and proposed items. For a pending draft, select **Edit proposal**, make changes, and choose **OK** to save. **Reply to question** resumes a paused request. **Approve & Create Sales Quote** creates the document, and **Open sales quote** opens it in the native BC client. The portal and the workbench use the same company records.

## BC280 setup on another host

Publish the AL project using the **Local BC280** VS Code launch configuration. Enable the task scheduler, the API service on port 7048 and the developer service on 7049. In **Extension Management**, open **Greencom AI Sales Demo** and select **Allow HttpClient Requests**. The service tier's HTTP address allowlist must permit the loopback worker at `127.0.0.1`. [Business Central HTTP client configuration](https://learn.microsoft.com/en-us/dynamics365/business-central/dev-itpro/developer/methods-auto/httpclient/httpclient-post-method)

SSPI inherits the worker process identity. If that identity can access multiple companies, set `BC_COMPANY_ID` before starting the worker. Stock is measured in item base units. Credit screening uses LCY list prices, and the executor checks the native VAT-inclusive document total at approval. Business Central supplies pricing, discounts, tax and number series.

## Verify

```powershell
./worker/.venv/Scripts/python.exe -m unittest -v worker.test_workflow
Invoke-RestMethod http://127.0.0.1:8010/api/health
```

The regression suite uses isolated fixtures for stock, credit, confidence, tool calls and conditional approval. Live tasks and official quote numbers remain in Business Central.
