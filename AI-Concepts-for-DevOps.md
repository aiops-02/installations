# AI for DevOps Engineers: The Concepts You Need

What an LLM is, how it works at a high level, how to get good results from it, and how it becomes an **agent** that can investigate incidents in our expense app.

---

## 1. What is an LLM?

A **Large Language Model** is a program that predicts the **next piece of text**, again and again, until the answer is complete.

- It does **not** look up facts in a database. It generates the most *likely* text.
- It learned its patterns by reading a huge amount of text during **training**.
- Examples: Claude, GPT, Gemini, Llama.

> One-liner: **an LLM is a very good next-word predictor.**

---

## 2. How text flows through a model

```
Your text
   ↓  Tokenizer          → breaks text into tokens, gives each an ID
   ↓  Embedding table    → looks up a vector (list of numbers) for each ID
   ↓  Layers (many)      → each layer: Attention (mix context) + MLP (process)
   ↓  Output             → scores every possible next token
   ↓  Pick one token     → add it to the text, repeat
Answer
```

| Term | Simple meaning | DevOps analogy |
|---|---|---|
| **Token** | A chunk of text, about ¾ of a word | One unit of billing, like a request |
| **Token ID** | The number for that token | A row number / array index |
| **Embedding table** | A big lookup table: ID → vector | A key–value store |
| **Vector** | A list of numbers that represents a token | The payload |
| **Layer** | One processing stage; models have dozens | One stage in a pipeline |
| **Attention** | Lets each token look at the other tokens to understand context ("river bank" vs "bank account") | Correlating logs from different services |
| **Weights / Parameters** | The numbers learned in training (parameters = weights + biases). "70B model" = 70 billion of them | The compiled binary or baked AMI |
| **Activations** | The numbers calculated for *your* input on each call | Runtime variables |

**Key idea:** weights are **fixed** after training. Your prompt never changes them. The same model gives different answers only because the **input (context)** is different.

---

## 3. The Transformer (in one paragraph)

Almost every modern LLM uses the **Transformer** architecture (Google, 2017, *"Attention Is All You Need"*). It is a **stack of identical blocks**, each doing **attention** (mix context between tokens) and an **MLP** (process each token), with an embedding table at the input and a "next token" scorer at the output. It won because it processes all tokens **in parallel**, which suits GPUs.

---

## 4. Context and the context window

- **Context** = everything the model can see in **one call**: instructions, conversation history, files, tool results, your question, and its own answer.
- **Context window** = the maximum number of tokens per call (roughly 100K–1M tokens today, depending on the model).
- **Stateless:** every call starts fresh. Chat apps resend the whole conversation each turn, so long chats get slower and more expensive.
- **More is not always better:** irrelevant text distracts the model. **Relevant context beats more context.**

> One-liner: **the context is the model's RAM for one call.**

---

## 5. Where the model's knowledge comes from

| Source | What it holds | Can it change? |
|---|---|---|
| **Weights** (training) | General knowledge: languages, tools, common patterns | No: frozen, and it may be outdated |
| **Context** (your prompt) | *Your* logs, *your* repo, *today's* incident | Yes: every call |

- **Training** builds the weights (done once by the vendor, very expensive).
- **Inference** is every call you make.
- To give the model new knowledge, **put it in the context** (prompt, RAG, tools). Retraining (fine-tuning) is rarely needed in DevOps.

---

## 6. Getting good results: Prompt = Spec

A prompt is like a **ticket for a smart new joiner who cannot ask questions**. Whatever you leave out, the model **guesses**.

| Part | Example |
|---|---|
| **Role** | "You are an SRE for a 3-tier app on EKS." |
| **Task** | "Find the likely cause of the 5xx spike at 14:05." |
| **Context** | Log lines, the alert, the recent deploy, the versions |
| **Constraints** | "Read-only suggestions. Use only the logs given." |
| **Output format** | "Return 3 bullets: cause, evidence, next command." |
| **Examples** (optional) | One sample input → output |

**A prompt is like a function, with one big difference:** a normal function says *"invalid input"* when a parameter is missing. An LLM never does; it **fills the gap with an assumption** and still answers. So the validation is our job:
- Tell it: *"If information is missing, say what is missing."*
- Ask for a fixed output format and check it in code.

---

## 7. Temperature

Temperature controls **how adventurous** the model is when it picks the next token.

| Temperature | Behaviour | Use for |
|---|---|---|
| **0** | Always the top choice: same output every time | A **machine reads** the output: JSON, YAML, PromQL, log classification |
| **0.2** | Focused, tiny variation | A **machine runs** the output: scripts, Dockerfiles, pipelines |
| **0.3** | Focused, natural wording | A **human reads** the output: RCA, summaries, docs |
| **0.8+** | Creative, varied | Brainstorming, names, ideas |

- It is set in the **API call** (`"temperature": 0.2`), not in the chat window.
- Ranges differ by provider (Claude: 0–1, OpenAI: 0–2).
- Low temperature = **consistent**, not **correct**. Accuracy comes from good context.

---

## 8. Hallucination

The model can be **confidently wrong**: a flag that doesn't exist, a Terraform argument that was never real, an old API version. It happens because it optimises for *sounding right*, not *being right*.

**Reduce it:** give real context, pin versions, allow "I don't know", let it read docs or code through tools.

**Catch it: verify by running.**

| Output | Verify with |
|---|---|
| Terraform | `terraform validate`, `terraform plan` |
| Kubernetes YAML | `kubectl apply --dry-run=server` |
| Helm | `helm lint`, `helm template` |
| PromQL / rules | Prometheus UI, `promtool check rules` |
| Bash | `shellcheck`, test VM |
| Packages | Check that the package really exists before installing it (fake package names are a security risk) |

> Treat LLM output like a **PR from a confident new joiner**: often good, never merged without review and CI.

---

## 9. Cost and speed

You pay per **token** (input + output).

- **Batch the ask:** one clear prompt instead of ten back-and-forths.
- **Trim the context:** send the 50 relevant log lines, not 50,000.
- **Right-size the model:** a small model for simple jobs, a bigger model for reasoning.
- **Prompt caching:** if the **start** of every prompt is identical (instructions, runbooks, tool list), the provider reuses that work: about 90% cheaper on repeat calls, and faster.
  - Stable content **first**, changing content **last**.
  - *Analogy:* a **Docker layer cache**. Change an early layer and everything after it rebuilds.

---

## 10. From chatbot to agent: tools

| Concept | Meaning |
|---|---|
| **Tool calling** | We describe functions (`query_prometheus`, `get_pod_logs`). The model asks to call one, **our code runs it**, and the result goes back to the model |
| **Agent** | A loop: **think → call tool → read result → repeat** until done |
| **MCP** | A standard way to plug tools into any model (GitHub, Prometheus, Kubernetes) |
| **Guardrails** | Read-only tools by default, a human approves changes, least-privilege access |

The model never touches the cluster directly. **Our code** does, with the permissions we give it.

---

## 11. GitHub as knowledge

Most incidents are caused by **a change**, and the repos are where changes live.

- **Summary in the prompt:** a short repo map (services, config files, env vars).
- **Tools on demand:** recent commits, the diff of a commit, read a file, search code.
- **RAG** (for large docs or runbooks): split the text into chunks → convert them to **embeddings** (vectors) → store them in a vector DB → fetch only the relevant chunks per question.
- **Security:** repo content can contain hidden instructions (**prompt injection**), so treat it as data. Never put secrets into prompts.

---

## 12. Evals: how we know the agent is good

**Evals (evaluations) are for us, not for the agent.** They check whether the agent gives correct answers.

```
Run a drill  →  alerts fire  →  agent does RCA  →  compare with the answer key
(the exam question)                                 (the marking scheme)
```

- The agent **never sees** the drills or the answer keys. It treats every drill like a real incident.
- Our drills (metrics, logs, traces, DB, Git changes) are the **test suite**.
- Keep some drills **hidden** (a test set) so the prompts aren't tuned only to pass known drills (overfitting).
- Every mistake the agent makes becomes a **new drill**.

---

## 13. How we build and run our RCA agent

```
LAPTOP (build)                          EKS CLUSTER (run)
VS Code + Claude Code                   Alertmanager ──push (webhook)──► RCA agent
  (subscription)                                                           │
  spec → code ──git──► terraform apply                                     ▼
                                                                   Amazon Bedrock (Claude)
                                        Prometheus / Loki / Tempo / K8s / GitHub ◄── tools (read-only)
                                                                           ▼
                                                                   RCA in a Slack thread
```

- **Build:** Claude Code writes the agent from our **spec**.
- **Run:** the agent calls the model on **Amazon Bedrock**, using **Pod Identity** (no API keys).
- **Trigger:** Alertmanager **pushes** alerts to the agent (webhook). The agent does not poll.

---

## Cheat sheet

| # | Remember |
|---|---|
| 1 | An LLM predicts the next token; it doesn't look facts up |
| 2 | Tokens are what you send; parameters are what the model *is* |
| 3 | Weights are frozen; new knowledge goes in the **context** |
| 4 | The context window is the model's RAM for one call |
| 5 | Prompt = spec: role, task, context, constraints, format |
| 6 | The model never says "invalid input"; it guesses |
| 7 | Temperature: 0 machine reads, 0.2 machine runs, 0.3 human reads |
| 8 | Hallucination: verify everything with real tools |
| 9 | Trim context, batch asks, cache stable prefixes |
| 10 | Agent = model + tools + loop + guardrails |
| 11 | Most incidents are changes: give the agent Git access |
| 12 | Evals are our exam for the agent, built from drills |
