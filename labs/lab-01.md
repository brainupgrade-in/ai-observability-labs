# Lab 1: Run the AI app on Kubernetes

**Goal:** start a local Kubernetes cluster and run AskDocs, a small AI help assistant. Then send it questions.
**Time:** about 20 minutes. Most of it is the first model download.

## What you will run

```
you --> AskDocs (agent) --> LiteLLM (gateway) --> Ollama (model on your CPU)
            |
            +--> 2 tools: search_docs, get_doc
```

- **AskDocs** answers questions about "Nimbus Cloud", a made-up cloud product. It is built with LangGraph.
- **LiteLLM** is a gateway. Every model call goes through it, so later we can measure and limit token use in one place.
- **Ollama** runs the `llama3.2:3b` model on your CPU. You do not need a GPU or an API key.

## Steps

1. Create the cluster:

   ```bash
   make cluster
   ```

   You should see one node with the status `Ready`.

2. Build the app images and deploy everything:

   ```bash
   make lab-1
   ```

   The first run downloads the model (about 2 GB). Wait for `Ready.` at the end.

3. Check the pods:

   ```bash
   make status
   ```

   `ollama`, `litellm` and `askdocs` should show `1/1 Running`. `loadgen` is off for now.

4. Ask a question:

   ```bash
   make ask Q='How much does the Team plan cost?'
   ```

   You should get an answer like this (your numbers will differ):

   ```json
   {
       "answer": "The Team plan costs $20 per user per month.",
       "user": "you",
       "model_calls": 2,
       "tool_calls": ["search_docs"],
       "tokens_in": 572,
       "tokens_out": 31,
       "seconds": 13.0
   }
   ```

   - `model_calls` is how many times the agent called the model. The first call chose a tool. The second call wrote the answer.
   - `tokens_in` is the number of tokens the model **read**. `tokens_out` is the number it **wrote**.

5. Ask 3 more questions, including one the docs cannot answer:

   ```bash
   make ask Q='Which regions do you support?'
   make ask Q='Can I get a refund?'
   make ask Q='What is the capital of France?'
   ```

6. Start the simulated users:

   ```bash
   make load-on
   kubectl -n askdocs logs -f deploy/loadgen
   ```

   Five users ask questions every 2 minutes or so, and one `status-bot` runs every minute.
   Watch for 5 minutes, then press `Ctrl+C`. Leave the load running for the next labs.

## Check your understanding

- Which number is bigger in every answer: `tokens_in` or `tokens_out`? Why do you think that is?
- Look at the `tokens_in` values for `status-bot` over time. Write down what you notice. We come back to it in Section 9.
  It may look flat at first: the first runs often show `in=281` and `tools=[]`. Check again after 15 minutes:
  ```bash
  kubectl -n askdocs logs deploy/loadgen | grep status-bot | tail -5
  ```
- Right now, how would you find out which user made the most model calls today? (You can't yet. That is what the rest of the course builds.)

## Try it: find one question in the logs

Ask one more question as a different user, then find it in the AskDocs logs (Lecture 1.3 shows this):

```bash
ASK_USER=ravi make ask Q='Can I get a refund?'
kubectl -n askdocs logs deploy/askdocs | grep '"user": "ravi"' | grep '"event": "request"'
```

How many model calls did it make, and how many tokens did it read? They match the reply from `make ask`.

## If something goes wrong

| Problem | Fix |
|---|---|
| `ollama` stays `0/1` for more than 10 minutes | The model download is slow or failed. Run `kubectl -n askdocs logs deploy/ollama`. |
| `make ask` returns nothing | Check that port 8080 is free, then run `make status`. |
| Answers take more than 2 minutes | Your CPU is busy. Run `make load-off` and try again. With the load on, 30 to 80 s per answer is normal on a laptop. |
| Pods are `OOMKilled` | Give Docker at least 11 GB of memory (Lab 7 needs about 10 GB). Docker Desktop > Settings > Resources; on Windows WSL 2, set it in `.wslconfig`. |
