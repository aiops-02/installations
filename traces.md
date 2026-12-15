# Observability, OpenTelemetry and Traces

The concepts behind the Tiffin Center lab. Companion documents: *Tiffin Center — Code Walkthrough* and *Tiffin Center — Distributed Tracing Lab: Installation and Drills*.

---

## 1. Observability

**Monitoring** answers questions you knew to ask in advance: "Is CPU above 80%?", "Is the service up?".
**Observability** lets you answer questions you didn't plan for: "Why are dosa orders slow only since 3 pm, only for large quantities?" — from the data the system already sends out.

That data comes in three signals, often called **MLT**:

| Signal | What it is | Answers | Example |
| --- | --- | --- | --- |
| **Metrics** | Numbers over time | *Is* something wrong? How much? | Orders per second, error rate, p95 latency |
| **Logs** | Text records of events | *What* happened? | `order failed: table menu_archive doesn't exist` |
| **Traces** | The path of one request through the system, with timings | *Where* did it happen? *Where* did the time go? | `POST /order` 2.2 s, of which `SELECT` 2 s |

A metric tells you orders got slow, a trace shows which step was slow, and the log for that trace tells you why.

### The observability pipeline

The path telemetry takes from where it's created to where it's stored and viewed:

```text
Collect ──► Process ──► Route ──► Store ──► Visualize / Alert
(SDK,       (batch,      (which     (Prometheus, (Grafana,
 exporters,  filter,      data to    Loki, Tempo, Jaeger,
 agents)     enrich,      which      vendor)      Alertmanager)
             sample)      backend)
```

| Stage | What happens | Example |
| --- | --- | --- |
| Collect | Telemetry is produced and picked up | OTel SDK in the app, node_exporter, Alloy reading container logs |
| Process | Cleaned up before storing | Batch spans, drop health-check noise, add labels, mask passwords, sample traces |
| Route | Each piece goes to the right backend | Traces → Tempo, logs → Loki, metrics → Prometheus, or a copy to a vendor |
| Store | Kept, with retention | Prometheus (15 days), Loki/Mimir/Tempo on S3 |
| Visualize / Alert | Used | Grafana dashboards, Jaeger, Alertmanager → Slack |

Why a pipeline instead of sending straight to storage: **cost** (filter and sample before storing), **freedom** (apps send to one place; the pipeline decides where data goes), **safety** (sensitive data removed in one place), **reliability** (buffering and retries when a backend is down). The box in the middle is usually a **collector**: OpenTelemetry Collector, Grafana Alloy, Fluent Bit, Vector.

**Who runs the pipeline:**

```text
Tiffin:  App (SDK) ───────────────────────► Jaeger (receive + store + UI)
EKS:     App (SDK) ──► Alloy (collector) ──► Tempo (store) ──► Grafana (UI)
```

| Stage | Tiffin Center | EKS expense app (v1.4.0) |
| --- | --- | --- |
| Create | App code + OTel SDK | nginx (`ngx_otel_module`) starts the trace; backend SDK adds its spans and the mysql2 spans |
| Process | The SDK, inside the app: sampling, resource attributes, batching | **Alloy**: batching, labels |
| Route | The SDK: one fixed endpoint, `http://jaeger:4318` | **Alloy**: traces → Tempo, logs → Loki |
| Store | Jaeger, in memory | Tempo and Loki, on S3 |
| Show | Jaeger UI (16686) | Grafana |

- Alloy does **not** create traces: the app creates them, Alloy moves and cleans them, Tempo stores them, Grafana shows them. Metrics take another path: Prometheus scrapes the exporters and `/metrics` itself, and Tempo turns traces into span metrics and remote-writes them to Prometheus.
- Jaeger v2 is itself built on the OpenTelemetry Collector: inside the Jaeger container there is an OTLP receiver and a batch processor in front of the storage.
- Without a separate collector (Tiffin): one fixed destination per app, no central filtering or tail sampling, and no buffer if Jaeger is down. Fine for one app; with many services, put a collector in the middle.

**Tempo has no UI of its own; Grafana is its UI**: Explore → Tempo data source (same waterfall view), Drilldown → Traces, with traces next to metrics and logs on one screen. Jaeger has its own UI. Tempo could be replaced by Jaeger without touching the app (only Alloy's exporter and the Grafana data source change), but the EKS setup keeps Tempo for S3 storage, span metrics, service graphs, exemplars, log ↔ trace links and TraceQL.

---

## 2. What OpenTelemetry is

OpenTelemetry (OTel) is an open-source, vendor-neutral **standard** for producing and shipping telemetry: traces, metrics and logs. It is a CNCF project, formed in 2019 by merging OpenTracing and OpenCensus.

It gives you three things:

1. **API + SDK** for each language (Node.js, Java, Python, Go …): the code that creates spans, metrics and logs.
2. **OTLP**: one common protocol to send that data (port 4317 gRPC, 4318 HTTP).
3. **The Collector**: an agent that receives, processes and forwards the data.

What it is **not**: a storage or a UI. OpenTelemetry doesn't replace Prometheus, Tempo, Jaeger, Loki or Grafana. It feeds them.

**Analogy: the USB standard.** Before USB, every device had its own cable. Now one plug fits every laptop. Your app is the device, OTLP is the cable, and Jaeger, Tempo or Datadog is the laptop.

> OpenTelemetry standardizes **how** telemetry is produced and shipped, so you are free to choose **where** it is stored and viewed.

## 3. Why we need it

1. **No vendor lock-in.** Before OTel, every tool (Datadog, New Relic, Jaeger, Zipkin) had its own agent and format; changing tools meant re-instrumenting the code. With OTel you instrument once; changing the backend is a configuration change.
2. **One standard for all signals.** Traces, metrics and logs share the same libraries, protocol and resource attributes (`service.name`), so they can be correlated.
3. **Distributed tracing needs a shared language.** A request crosses nginx → backend → database. Every hop must pass the same `trace_id` (W3C `traceparent` header), and that only works if all of them follow one standard.
4. **Auto-instrumentation.** Spans for HTTP, Express, MySQL and more, with almost no code.
5. **Same names everywhere.** Semantic conventions mean `http.response.status_code` or `db.system` have the same name in every service and every language, so dashboards and queries work across all of them.
6. **Industry backing.** The second most active CNCF project after Kubernetes; all major vendors accept OTLP.

## 4. The pieces

```text
┌──────────── Your application (Node, Java, Python, Go) ─────────────────┐
│   OTel API (creates telemetry)  ──►  OTel SDK (samples, batches, exports)│
└───────────────────────────────┬────────────────────────────────────────┘
                                │ OTLP (4317 gRPC / 4318 HTTP)
┌──────────────────── OTel Collector (or Grafana Alloy) ─────────────────┐
│ Receivers (take in OTLP) ──► Processors (batch, filter) ──► Exporters  │
└──────────┬───────────────────────┬────────────────────┬────────────────┘
           ▼                       ▼                    ▼
    Tempo / Jaeger           Prometheus               Loki
       (traces)               (metrics)               (logs)
```

- API, SDK, OTLP and the Collector are OpenTelemetry. The backends at the bottom are **not**: they are your choice, and you can swap them (even for Datadog or New Relic) without touching the application code.
- In the Tiffin lab the app sends straight to Jaeger, with no Collector.
- In the EKS expense setup (v1.4.0), **Grafana Alloy** plays the Collector role.

**Is Alloy part of OpenTelemetry?** No. Alloy comes from Grafana Labs. It is Grafana's *distribution* of the OpenTelemetry Collector: it bundles OTel Collector components, adds Prometheus scraping and Loki log collection, and has its own config language (`config.alloy`). It replaced Grafana Agent. The OpenTelemetry project's own collector is the **OpenTelemetry Collector** (`otelcol` / `otelcol-contrib`). Because the app speaks OTLP, the two are interchangeable from the app's point of view. In v1.4.0 Alloy was already running as a DaemonSet for logs: one agent for logs and traces.

## 5. API vs SDK

| | API | SDK |
| --- | --- | --- |
| In one line | **What** to record | **How** to process and send it |
| Contents | Functions your code calls: `tracer.startSpan()`, `span.setAttribute()`, `meter.createCounter()` | The engine: creates the spans for real, samples, batches, exports over OTLP |
| On its own | Does **nothing**: without an SDK every call is a no-op (no data, no cost) | Needs the API calls to have something to record |
| Where | Imported in your business code | Imported once, at start-up |
| Configured by | — | Code at start-up or `OTEL_*` env vars: service name, sampler, exporter, endpoint |

**Analogy:** the API is the steering wheel and pedals; the SDK is the engine. The driver (your code) only touches the wheel. You can change the engine — petrol to electric — without teaching the driver anything new.

"API" here means the **programming interface** (the functions you call), not a REST API. In practice it is a library you import. Both packages come from the OpenTelemetry project:

| Language | API package | SDK package |
| --- | --- | --- |
| Node.js | `@opentelemetry/api` | `@opentelemetry/sdk-node` |
| Java | `opentelemetry-api` | `opentelemetry-sdk` |
| Python | `opentelemetry-api` | `opentelemetry-sdk` |
| Go | `go.opentelemetry.io/otel` | `go.opentelemetry.io/otel/sdk` |

```js
// server.js — business code imports only the API
const { trace } = require('@opentelemetry/api');
const tracer = trace.getTracer('tiffin-api');
const span = tracer.startSpan('check-stock');
// ... do work ...
span.end();
```

```js
// tracing.js — the SDK, imported once at start-up
const { NodeSDK } = require('@opentelemetry/sdk-node');
const sdk = new NodeSDK({ /* exporter, sampler, service name */ });
sdk.start();
```

`server.js` never imports the SDK. At runtime the API finds the SDK that `tracing.js` registered; if none is registered, the API calls do nothing. Because API and SDK are separate, vendors can ship their own SDK or distribution, and your code — which only imports the OTel API — doesn't change.

## 6. Life without OpenTelemetry

### 6.1 What you implement per vendor

Each vendor brings its own library, agent, header format and backend:

| Phase | Datadog | Dynatrace | New Relic |
| --- | --- | --- | --- |
| 1. Instrument the app | `dd-trace` library; custom metrics via DogStatsD | OneAgent injects itself into the process; OneAgent SDK for custom spans | `newrelic` agent as the first `require` + `newrelic.js` with license key |
| 2. Agent on each node | Datadog Agent DaemonSet + API key | Dynatrace Operator + `DynaKube` → OneAgent on every node | Infrastructure agent DaemonSet + license key |
| 3. Propagation header | `x-datadog-*` | `x-dynatrace` | `newrelic` |
| 4. Log ↔ trace link | `DD_LOGS_INJECTION=true` | Automatic | "Logs in context" setting |
| 5. Naming / tags | `DD_ENV`, `DD_SERVICE`, `DD_VERSION` | Auto-detected | `app_name` in config |
| 6. Store and view | Datadog SaaS | Dynatrace SaaS | New Relic One |

| Vendor | Node agent (every server) | In-app agent (your code) | Total |
| --- | --- | --- | --- |
| Datadog | Datadog Agent | `dd-trace` per language | 2 |
| Dynatrace | OneAgent (does all three signals) | none | 1 |
| New Relic | Infrastructure agent | APM agent per language | 2 |

Phases 1–5 are vendor-specific: moving from Datadog to New Relic means changing the library, the agent, the environment variables, the headers and the dashboards, in every service. With OpenTelemetry, phases 1–5 stay the same (OTel SDK, Collector, W3C `traceparent`, semantic conventions); only the exporter in the Collector changes. All three vendors now also accept OTLP and W3C headers, because customers didn't want to be locked in.

### 6.2 How many pieces for MLT

Every signal needs: **produce → collect → store → view**.

Without OpenTelemetry, open-source stack — **9 pieces**:

| Signal | Produce | Collect | Store |
| --- | --- | --- | --- |
| Metrics | Prometheus client library / exporters | Prometheus (scrape) | Prometheus |
| Logs | App writes logs | Fluent Bit / Promtail | Loki |
| Traces | Jaeger / Zipkin client library | Jaeger agent | Jaeger |
| View | Grafana, one UI for all three | | |

With OpenTelemetry — **6 pieces**: OTel SDK (all three signals) → OTel Collector / Alloy (all three) → Prometheus + Loki + Tempo → Grafana.

> OpenTelemetry doesn't remove the storage. It replaces the many libraries and agents with **one SDK + one Collector**.

## 7. OpenTelemetry and Prometheus

**Does Prometheus follow the OpenTelemetry standard?** No. Prometheus has its own standard:

| | Prometheus | OpenTelemetry |
| --- | --- | --- |
| Model | Pull: Prometheus scrapes `/metrics` | Push: the SDK sends over OTLP |
| Format | Prometheus text / OpenMetrics | OTLP |
| Naming | `http_requests_total` | `http.server.request.duration` |
| Agents | Exporters (node_exporter, mysqld_exporter) | SDK + Collector |

They are connected both ways: the Collector's `prometheus` receiver can scrape existing exporters; the Collector can remote-write into Prometheus; and Prometheus 3.x has a built-in OTLP receiver, so an OTel SDK can send metrics straight to it. It isn't either/or.

**Why the expense app uses OpenTelemetry only for traces:**

- **Metrics → Prometheus.** Kubernetes and its ecosystem speak Prometheus (node_exporter, mysqld_exporter, kube-state-metrics, kubelet). The backend already exposes `/metrics` with `prom-client`.
- **Logs → stdout + Alloy → Loki.** No code change needed. Writing to stdout and letting the agent read the files is also what OpenTelemetry recommends for most apps. Log ↔ trace correlation still works through the `trace_id` in each log line.
- **Traces → OpenTelemetry.** A trace needs context (`traceparent`) passed from service to service. No outside agent can do that; it has to be an SDK inside the app. That's where OTel adds the most value.

The best-established tool for each signal — a hybrid, like most real companies run. Because Alloy is an OTel Collector distribution, metrics and logs can move to OTLP later without changing the backends.

## 8. Anatomy of a trace

### 8.1 Trace and span

- **Trace** = one request from start to end: "a customer orders 2 dosas".
- **Span** = one timed step inside it: "check stock".
- Every span of one trace carries the same `trace_id`.

### 8.2 What one span holds

| Field | Meaning | Example |
| --- | --- | --- |
| Name | What the step is | `check-stock` |
| `trace_id` | Which request (32 hex characters) | `42fb7f40…` |
| `span_id` | This span's own ID (16 hex characters) | `a1b2c3d4…` |
| `parent_span_id` | Who started this span (empty for the root) | ID of `POST /order` |
| Start / end time | Gives the duration | 30 ms |
| Kind | The span's role | SERVER, CLIENT … |
| Status | Did it work? | Unset / Ok / Error |
| Attributes | Key-value details | `db.system=mysql`, `order.qty=2` |
| Events | Moments inside the span | `exception`, `order rejected` |

### 8.3 Parent and child: reading the waterfall

The root span has no parent and covers the whole request. Every other span points to its parent; that is how Jaeger draws the tree. Each bar starts at the moment the span begins (1 block = 10 ms).

**Sequential** — each step starts when the previous one ends:

```text
Span                  0         100       200  250 ms
POST /order           █████████████████████████  250 ms
├─ check-stock        ███                         30 ms
│  └─ SELECT menu      ██                         20 ms
├─ calculate-bill        █                        10 ms
├─ save-order             ████                    40 ms
│  ├─ INSERT orders       ██                      20 ms
│  └─ UPDATE menu           ██                    20 ms
└─ send-sms                   ████████████████   160 ms
```

**Parallel** — SMS and e-mail sent together:

```text
notify                ████████████████  160 ms
├─ send-sms           ████████████████  160 ms
└─ send-email         ██████             60 ms
```

Rules:

1. **Sequential:** the next sibling starts where the previous one ends → a staircase.
2. **Parallel:** siblings start together → stacked and left-aligned. The parent lasts as long as its slowest child.
3. **A child sits inside its parent:** it starts at or after the parent and ends at or before it.
4. **Gaps belong to the parent:** time inside a parent that no child covers is the parent's own work.

In the parallel case, making `send-email` faster doesn't make `notify` faster; only fixing `send-sms` does.

### 8.4 Span kind

| Kind | Meaning | Example |
| --- | --- | --- |
| SERVER | Received a request | `POST /order` |
| CLIENT | Made a call out | `SELECT` to MySQL, the call to the SMS gateway |
| INTERNAL | Work inside the process | `calculate-bill` |
| PRODUCER / CONSUMER | Asynchronous messages | Sending to / reading from Kafka or SQS |

A CLIENT span on one side matches a SERVER span on the other. In the expense app, nginx's CLIENT call matches the backend's SERVER span.

### 8.5 Status: what should turn red

- **Unset** is the default and means nothing went wrong. **Error** shows red in Jaeger.
- A database error or a 5xx response → **Error**.
- Out of stock, or a 4xx on the server side → **not** an error: the system worked correctly; the customer got a "no".

> Red means **our system failed**, not "the customer got a no".

### 8.6 Attributes, events, resource

- **Attribute:** describes the whole span (`http.route=/order`, `db.query.text`).
- **Event:** something that happened at one moment inside the span (an exception with its stack trace, `order rejected`).
- **Resource:** who sent the span — `service.name`, `service.version`, host, process. Attached once per process, not per span. In Jaeger it's the **Resource** section; it also fills the Service drop-down.

### 8.7 Where kind and status appear in Jaeger

Recent Jaeger versions list **Attributes** and **Resource** in the span details. Kind and status are fields of the span itself, not attributes, so they are not in those lists:

- **Kind, indirectly:** CLIENT spans show who they called next to their name (`mysql`, `sms-gateway`, `email-gateway`); INTERNAL spans show nothing extra.
- **Status:** an error span has a red error icon and an `exception` event.
- **Exactly:** Jaeger's API returns both as `span.kind` and `otel.status_code` (command in *Installation and Drills*, 7.3).
- With `OTEL_TRACES_EXPORTER: console` the raw span prints `kind: 0–4` (0 internal, 1 server, 2 client, 3 producer, 4 consumer) and `status: { code: 0–2 }` (0 unset, 1 ok, 2 error). Jaeger only turns these numbers into tags and colours.

## 9. Instrumentation: automatic vs manual

### 9.1 Automatic

Write this once, in `tracing.js`:

```js
const sdk = new NodeSDK({
  instrumentations: [getNodeAutoInstrumentations()],
});
sdk.start();
```

and load it before the app (in the Dockerfile):

```dockerfile
CMD ["node", "--require", "./tracing.js", "server.js"]
```

The business code stays completely normal, with no OpenTelemetry in it:

```js
app.post('/order', async (req, res) => {
  const [rows] = await pool.query('SELECT ... FROM menu WHERE name = ?', [item]);
  await conn.query('INSERT INTO orders ...');
  await conn.query('UPDATE menu SET stock = ...');
  res.json({ ok: true });
});
```

Result:

```text
POST /order          ← http plugin
├─ SELECT            ← mysql2 plugin
├─ INSERT            ← mysql2 plugin
└─ UPDATE            ← mysql2 plugin
```

When `server.js` loads `express` and `mysql2`, the SDK has already wrapped them. Every `pool.query()` now starts a span, runs the query and ends the span, by itself.

### 9.2 Manual

Import the **API** and create spans where the business steps happen:

```js
const { trace } = require('@opentelemetry/api');
const tracer = trace.getTracer('tiffin-api');

app.post('/order', async (req, res) => {

  await tracer.startActiveSpan('check-stock', async (span) => {     // start
    span.setAttribute('order.item', item);                           // detail
    const [rows] = await pool.query('SELECT ... FROM menu ...');
    span.end();                                                      // stop
  });

  await tracer.startActiveSpan('save-order', async (span) => {
    await conn.query('INSERT INTO orders ...');
    await conn.query('UPDATE menu SET stock = ...');
    span.end();
  });

  res.json({ ok: true });
});
```

Result (automatic + manual together):

```text
POST /order          ← automatic (http)
├─ check-stock       ← manual
│  └─ SELECT         ← automatic (mysql2), becomes a child by itself
└─ save-order        ← manual
   ├─ INSERT         ← automatic
   └─ UPDATE         ← automatic
```

The SQL spans now sit under the right business step: `startActiveSpan` makes our span the *current* one, and automatic spans attach to whatever is current.

### 9.3 Side by side

| | Automatic | Manual |
| --- | --- | --- |
| Code you write | `tracing.js` + `--require`, once | `startActiveSpan` / `span.end()` in the business code |
| Package | SDK + `auto-instrumentations-node` | API (`@opentelemetry/api`) |
| Sees | Libraries: HTTP, DB, Redis, Kafka … | Your own steps |
| Span names | Technical: `POST /order`, `SELECT` | Business: `check-stock`, `save-order` |
| Attributes | Technical: `http.route`, `db.query.text` | Business: `order.item`, `bill.total` |
| Answers | **Which query** was slow | **Which business step** was slow |
| Effort | Almost zero | Code in each place you want a span |
| Risk | Noise if everything is switched on | Forgetting `span.end()`: the span is never sent |

### 9.4 Common automatic instrumentations (Node.js)

All in `@opentelemetry/auto-instrumentations-node`. ✅ = active in Tiffin Center.

| Area | Instrumentations |
| --- | --- |
| Incoming / outgoing calls | `http` / `https` ✅, `undici` (`fetch()`), `grpc` |
| Web frameworks | `express` (off here), `fastify`, `koa`, `hapi`, `nestjs-core`, `restify` |
| Databases | `mysql2` ✅, `mysql`, `pg`, `mongodb`, `mongoose`, `tedious` (SQL Server), `oracledb`, `cassandra-driver` |
| Caches | `redis`, `ioredis`, `memcached` |
| Messaging | `kafkajs`, `amqplib` (RabbitMQ), `aws-sdk` (SQS, SNS, every AWS call) |
| Logs | `pino` ✅, `winston`, `bunyan` |
| Low-level (noisy, usually off) | `fs`, `dns`, `net` |

Other languages have the same idea: Java has the OpenTelemetry Java agent (`-javaagent:opentelemetry-javaagent.jar`, no code change); Python has `opentelemetry-instrument python app.py`; .NET and Go have their own libraries.

If your app talks to something through a well-known library, there is probably a plugin for it.

### 9.5 Do you instrument every function? No.

- **Automatic covers the edges:** incoming HTTP/gRPC (the root SERVER span), database calls, outgoing HTTP, messaging, log trace IDs. In Tiffin Center, `POST /order` and every SQL span come from `tracing.js` + `--require` only.
- `send-sms` and `send-email` are manual only because they are fake (`setTimeout`). A real call with `fetch` or `axios` would be an automatic CLIENT span.
- **Manual spans only for:** business steps (`check-stock` — the plugin sees "a SELECT", not "checking stock"); heavy code with no I/O (`calculate-bill`); calls no plugin covers (in-house SDKs).
- **Why not every function:** noise (try `EXPRESS_SPANS=true`), cost (CPU, memory, storage), and a 0.01 ms helper tells you nothing.
- **Rule of thumb:** start with automatic only. Where a trace has a gap you can't explain (root 800 ms, children add up to 50 ms), add a manual span there.