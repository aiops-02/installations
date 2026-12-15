# Tiffin Center — Code Walkthrough

The Tiffin Center code, file by file. After this, every bar in Jaeger maps to a line of code, and you can tell which spans the SDK made by itself and which ones the code makes.

Concepts (OpenTelemetry, spans, automatic vs manual instrumentation): *traces.md*. Setup and drills: *Tiffin Center — Distributed Tracing Lab: Installation and Drills*.

---

## 1. The story

A customer orders 2 dosas. Behind the counter:

| Step | Real life | In the code | Span |
| --- | --- | --- | --- |
| 1 | Ask the store room: is there batter? | `SELECT` from `menu` | `check-stock` |
| 2 | Cashier adds 5% GST | plain JavaScript | `calculate-bill` |
| 3 | Write it in the order book, reduce stock | `INSERT` + `UPDATE` in one transaction | `save-order` |
| 4 | Tell the customer | fake SMS and e-mail calls | `notify` → `send-sms`, `send-email` |

**One order = one trace. One step = one span.**

Read the files in this order: `docker-compose.yml` → `Dockerfile` → `package.json` → `tracing.js` → `server.js`.

## 2. `docker-compose.yml`: where the telemetry goes

| Container | Role | Published port |
| --- | --- | --- |
| `tiffin-mysql` | The store room and the order book | none |
| `tiffin-jaeger` | Receives spans (4318) and shows them (16686) | 16686 only |
| `tiffin-app` | The order API, with the OTel SDK inside | 8080 |

The `app` → `environment` block:

```yaml
OTEL_SDK_DISABLED: "false"
OTEL_SERVICE_NAME: tiffin-api
OTEL_EXPORTER_OTLP_ENDPOINT: http://jaeger:4318
OTEL_EXPORTER_OTLP_PROTOCOL: http/protobuf
OTEL_TRACES_EXPORTER: otlp
OTEL_METRICS_EXPORTER: none
OTEL_LOGS_EXPORTER: none
OTEL_TRACES_SAMPLER: parentbased_always_on
OTEL_RESOURCE_ATTRIBUTES: service.version=1.0.0,deployment.environment=lab
```

- These are **standard** OpenTelemetry variables: the same names work in Java, Python and Go. The SDK reads them; the app code never does.
- `OTEL_SERVICE_NAME` + `OTEL_RESOURCE_ATTRIBUTES` = the **resource**: *who* sent the span.
- `OTEL_EXPORTER_OTLP_ENDPOINT` = *where* spans go. `jaeger` is the container name; Docker's DNS resolves it. 4318 = OTLP over HTTP (4317 would be gRPC).
- `OTEL_TRACES_EXPORTER: otlp` = *how* they are sent. `console` would print them instead.
- `OTEL_TRACES_SAMPLER: parentbased_always_on` = keep every trace (fine for a lab; production keeps a fraction).
- **Changing the backend needs no code change:** point the endpoint at Tempo, a Collector, Alloy or a vendor, and nothing in `app/` changes.

Two switches belong to this app, not to OpenTelemetry: `MANUAL_SPANS` (business spans on/off) and `EXPRESS_SPANS` (Express middleware spans on/off).

## 3. `app/Dockerfile`: where tracing is switched on

```dockerfile
CMD ["node", "--require", "./tracing.js", "server.js"]
```

- `--require ./tracing.js` runs `tracing.js` **before** `server.js`.
- The SDK works by wrapping libraries (`http`, `express`, `mysql2`, `pino`) as they are loaded. If `server.js` loads `mysql2` first, it's too late: no SQL spans.
- Like putting up the CCTV cameras **before** the shop opens, not after the customers are inside.

The rest of the Dockerfile: dependencies installed first (a cached layer), the app runs as user `node`, and a `HEALTHCHECK` calls `/health`.

## 4. `app/package.json`: API, SDK and instrumentations

| Package | What it is | Used in |
| --- | --- | --- |
| `@opentelemetry/api` | The API: `getTracer`, `startActiveSpan`, `setAttribute` … Does nothing on its own | `server.js` |
| `@opentelemetry/sdk-node` | The SDK: records, batches and exports spans over OTLP | `tracing.js` |
| `@opentelemetry/auto-instrumentations-node` | Plugins for well-known libraries: http, express, mysql2, pino … | `tracing.js` |
| `@opentelemetry/core` | Small helpers from the SDK family (two utilities in `server.js`) | `server.js` |
| `express`, `mysql2`, `pino` | Web server, MySQL driver, JSON logger | `server.js` |

## 5. `app/tracing.js`: the SDK setup

```js
const { NodeSDK } = require('@opentelemetry/sdk-node');
const { getNodeAutoInstrumentations } = require('@opentelemetry/auto-instrumentations-node');

const IGNORED_PATHS = new Set(['/health', '/', '/index.html', '/favicon.ico']);

const sdk = new NodeSDK({
  instrumentations: [
    getNodeAutoInstrumentations({
      '@opentelemetry/instrumentation-http': {
        ignoreIncomingRequestHook: (req) => IGNORED_PATHS.has((req.url || '').split('?')[0]),
      },
      '@opentelemetry/instrumentation-express': { enabled: process.env.EXPRESS_SPANS === 'true' },
      '@opentelemetry/instrumentation-router': { enabled: false },
      '@opentelemetry/instrumentation-fs': { enabled: false },
      '@opentelemetry/instrumentation-dns': { enabled: false },
      '@opentelemetry/instrumentation-net': { enabled: false },
    }),
  ],
});

sdk.start();
```

| Line | Meaning |
| --- | --- |
| `new NodeSDK({...})` | Create the engine. No exporter, endpoint or service name here: they come from the `OTEL_*` variables |
| `getNodeAutoInstrumentations(...)` | Switch on the plugins for all known libraries, then tune a few |
| `instrumentation-http` | One **SERVER span per incoming request**: the root of every trace. `ignoreIncomingRequestHook` = no spans for health checks and the static page |
| `instrumentation-express` | One span per middleware: noisy, off unless `EXPRESS_SPANS=true` |
| `instrumentation-router` | Express 5's second router layer would make the same middleware spans again: off |
| `fs`, `dns`, `net` | File reads, DNS lookups, raw sockets: low-level noise, off |
| (not listed) `mysql2` | On by default: one **CLIENT span per SQL query** |
| (not listed) `pino` | On by default: adds `trace_id` and `span_id` to every log line |
| `sdk.start()` | Start recording. With `OTEL_SDK_DISABLED=true` it does nothing and the app still runs |

The rest of the file:

- A `console.log` prints `{"msg":"otel sdk","enabled":true,...}` — the first log line, proof the SDK started before the app.
- `process.on('SIGTERM', ...)` → `sdk.shutdown()`: spans are sent in batches every few seconds; on `docker compose stop` the SDK flushes what is still in memory, so the last orders aren't lost.

> Choosing what **not** to trace is part of instrumentation. More spans ≠ more insight.

## 6. `app/server.js`: the app and its manual spans

### 6.1 Getting a tracer

```js
const { trace, context, SpanKind, SpanStatusCode, INVALID_SPAN_CONTEXT } = require('@opentelemetry/api');
const tracer = trace.getTracer('tiffin-api', '1.0.0');
```

- Only the **API** is imported here, never the SDK.
- `getTracer` = "give me a pen to write spans with". The name and version identify which code made the span (`otel.scope.name` in Jaeger).
- `NOOP_SPAN` is a dummy span that ignores everything. It's used when manual spans or the SDK are switched off, so the rest of the code never has to check.

### 6.2 Logs

```js
const log = pino({ base: null, timestamp: pino.stdTimeFunctions.isoTime, ... });
```

Plain JSON logs to stdout. The code never writes `trace_id` itself: the pino instrumentation adds `trace_id` and `span_id` to each line written while a span is active. That is the log ↔ trace link.

### 6.3 `step()`: the helper that makes every manual span

```js
async function step(name, fn, { kind = SpanKind.INTERNAL, attributes } = {}) {
  if (!MANUAL_SPANS) return fn(NOOP_SPAN);
  return tracer.startActiveSpan(name, { kind, attributes }, async (span) => {
    try {
      return await fn(span);
    } catch (err) {
      span.recordException(err);
      span.setStatus({ code: SpanStatusCode.ERROR, message: err.message });
      throw err;
    } finally {
      span.end();
    }
  });
}
```

| Code | What happens | In Jaeger |
| --- | --- | --- |
| `tracer.startActiveSpan(name, …)` | **Start** a span: start time recorded, new `span_id`, same `trace_id` | A new bar begins |
| "Active" | This span becomes the *current* span while `fn` runs. Anything started inside — another `step()` or a mysql2 query — becomes its **child** | Indentation |
| `kind` | INTERNAL by default; CLIENT for outside calls | Span kind |
| `attributes` | Key-value details | Attributes |
| `await fn(span)` | Run the business step | Bar length |
| `recordException(err)` | Store the error as an event with message and stack | Events |
| `setStatus(ERROR)` | Mark the span failed | Red |
| `throw err` | Pass the error up: the caller decides what it means | |
| `span.end()` in `finally` | **Stop** the clock, always — even on error. The SDK then queues the span for export | Bar ends |

**A span that is never ended is never sent.** That's why `end()` sits in `finally`.

How does a child know its parent? The SDK keeps the *current span* in a context that follows the request through every `await` (Node's AsyncLocalStorage). No parent ID is passed by hand.

### 6.4 `rootSpan()`: the span the SDK made

```js
function rootSpan(route) {
  const meta = getRPCMetadata(context.active());
  if (meta?.type !== RPCType.HTTP) return NOOP_SPAN;
  meta.route = route;
  return meta.span;
}
```

- The http instrumentation already opened a SERVER span when the request arrived. The code didn't create it.
- Without Express spans the SDK doesn't know the route, so the name would be just `POST`. Setting the route renames it to **`POST /order`** (and sets `http.route`).
- The span is handed back so the code can add attributes and events to it.

### 6.5 `reply()` and `traceIdOf()`

- `traceIdOf(root)` reads the `trace_id` from the root span. It goes into the JSON response (so the page can link to Jaeger) and is `null` when tracing is off.
- `reply()` sends the response and writes **one** log line per request; pino adds the `trace_id`.

### 6.6 `untraced()`: what is deliberately not traced

```js
const untraced = (fn) => context.with(suppressTracing(context.active()), fn);
```

The health check runs `SELECT 1` every 10 seconds, and the start-up loop checks MySQL every 3 seconds. The mysql2 plugin would turn each into its own tiny trace. `suppressTracing` tells the SDK "nothing inside this". Same idea as `IGNORED_PATHS`: keep Jaeger for real orders.

### 6.7 `POST /order`: one order, four steps

**Before the steps — details on the root span:**

```js
const root = rootSpan('/order');
root.setAttributes({ 'order.item': item, 'order.qty': qty });
if (value) root.addEvent('drill', { 'drill.name': `${name}=${value}` });
```

Attributes = facts about the whole request, searchable in Jaeger (`order.item=dosa`). Event = "something happened at this moment": which drill this request is.

**Step 1 — `check-stock`** (manual span, automatic `SELECT` inside)

```js
const stock = await step('check-stock', async (span) => {                  // manual: span "check-stock"
  span.setAttributes({ 'order.item': item, 'order.qty': qty });            // manual: attributes

  if (slow === 'db') await pool.query('SELECT SLEEP(2)');                  // automatic: "SELECT" span
  const table = fail === 'db' ? 'menu_archive' : 'menu';
  const [rows] = await pool.query(
    `SELECT name, price, stock FROM ${table} WHERE name = ?`, [item]);     // automatic: "SELECT" span

  if (rows.length === 0) {
    span.addEvent('unknown item', { 'order.item': item });                 // manual: event, not an error
    return { reject: 404, error: `unknown item: ${item}` };
  }
  const row = rows[0];
  if (fail === 'stock' || qty > row.stock) {
    span.addEvent('order rejected', { 'order.qty': qty, 'menu.stock': row.stock });  // manual: event
    span.setAttribute('order.rejected', true);                                       // manual: attribute
    return { reject: 409, error: `out of stock: ${row.stock} ${item} left` };
  }
  return { price: row.price };
});
```

| Code | Type | In Jaeger |
| --- | --- | --- |
| `step('check-stock', …)` → `startActiveSpan` | Manual | The `check-stock` bar |
| `span.setAttributes({...})` | Manual | `order.item`, `order.qty` under Attributes |
| `pool.query('SELECT …')` | Automatic | The `SELECT` bar, a child of `check-stock` |
| `span.addEvent('order rejected')` | Manual | Event on the span |
| `span.end()` (inside `step()`) | Manual | The end of the bar |

`pool.query()` contains no OpenTelemetry code: it's a normal MySQL call that the mysql2 plugin turns into a span. Out of stock and unknown item **return** instead of throwing: an event and an attribute, **no red**.

**Step 2 — `calculate-bill`**

```js
const bill = await step('calculate-bill', async (span) => {
  busy(slow === 'bill' ? 800 : 10);
  ...
  span.setAttributes({ 'bill.subtotal': subtotal, 'bill.gst': gst, 'bill.total': result.total });
});
```

No database, no outside call: a span with **no children**. Its whole length is time in our own code.

**Step 3 — `save-order`**

```js
const orderId = await step('save-order', async (span) => {
  const conn = await pool.getConnection();
  await conn.query('START TRANSACTION');
  await conn.query('INSERT INTO orders ...');
  await conn.query('UPDATE menu SET stock = stock - ? ...');
  await conn.query('COMMIT');
  span.setAttribute('order.id', ins.insertId);
});
```

Four queries → four automatic CLIENT spans under `save-order`, one after another. `COMMIT` is usually the slowest: that's when MySQL writes to disk. If the `UPDATE` finds no stock left (another order took it), `ROLLBACK` + an event — again not red.

**Step 4 — `notify`: sequential vs parallel**

```js
const sms = await step('notify', async (span) => {
  span.setAttribute('notify.mode', notifyMode);
  const sendSms = () => step('send-sms', async () => { ... },
    { kind: SpanKind.CLIENT, attributes: { 'peer.service': 'sms-gateway', ... } })
    .then(() => 'sent', () => 'failed');
  const sendEmail = () => step('send-email', () => wait(between(40, 70)),
    { kind: SpanKind.CLIENT, attributes: { 'peer.service': 'email-gateway' } });

  if (notifyMode === 'parallel') {
    const [smsResult] = await Promise.all([sendSms(), sendEmail()]);
    return smsResult;
  }
  const smsResult = await sendSms();
  await sendEmail();
  return smsResult;
});
```

| Point | Code | In Jaeger |
| --- | --- | --- |
| CLIENT kind | `kind: SpanKind.CLIENT` | A call to someone else; the gateway name shows next to the span |
| `peer.service` | attribute | Which outside service was called |
| Sequential | `await sendSms(); await sendEmail();` | `send-email` starts when `send-sms` ends: staircase |
| Parallel | `Promise.all([...])` | Both start together: stacked; `notify` lasts as long as the slower one |
| Child error, parent fine | `.then(() => 'sent', () => 'failed')` | `send-sms` red; `notify` and root not red; response `"sms":"failed"` |

The shape of the code — `await` one by one vs `Promise.all` — is exactly the shape of the waterfall.

**The final `catch` — unexpected errors**

```js
} catch (err) {
  root.recordException(err);
  root.setStatus({ code: SpanStatusCode.ERROR, message: err.message });
  return done(500, ...);
}
```

With `fail=db`, the `SELECT` on a missing table fails → the mysql2 span goes red → `step()` marks `check-stock` red and rethrows → this `catch` marks the root red. Red from the bottom to the top: follow it down to find where it started.

## 7. Drills mapped to the code

| Drill | Code that causes it | What the trace tells you |
| --- | --- | --- |
| (none) | — | Full tree; staircase under `notify` |
| `slow=db` | `SELECT SLEEP(2)` in `check-stock` | The **database** is slow |
| `slow=sms` | `wait(1500)` in `send-sms` | An **outside service** is slow |
| `slow=bill` | `busy(800)` in `calculate-bill` | **Our own code** is slow (no children) |
| `fail=stock` | `return { reject: 409 }` + event | Not red: a business "no" |
| `item=pizza` | `return { reject: 404 }` + event | Not red |
| `fail=db` | query on `menu_archive` (missing table) | Red from `SELECT` up to the root |
| `fail=sms` | `throw` in `send-sms`, caught in `notify` | Only `send-sms` red; the request succeeded |
| `notify=parallel` | `Promise.all` | `send-sms` and `send-email` start together |

The same symptom — "the order is slow" — has three different causes. Only the trace tells them apart. Full drill steps: *Installation and Drills*, Part 7.

## 8. How a span reaches Jaeger

```text
server.js                 tracing.js (SDK)                         Jaeger
step() ─ span.end() ──►  batch span processor ── every ~5 s ──►  OTLP/HTTP :4318 ──► memory ──► UI :16686
(API calls)              (queue in memory)       (or when full)
```

- `span.end()` doesn't send anything; it puts the span in a queue.
- The SDK sends spans in **batches** every few seconds. That's why a new trace can take a moment to appear.
- On shutdown, `sdk.shutdown()` flushes the queue.
- This Jaeger keeps traces **in memory**: restart it and they are gone. Production uses a real store (Tempo on S3 in the EKS setup).

## 9. Summary: who made which span

| Span | Made by | Kind | Code written for it |
| --- | --- | --- | --- |
| `POST /order` | http instrumentation | SERVER | Only renamed (`rootSpan`) and attributes added |
| `SELECT`, `INSERT`, `UPDATE`, `START TRANSACTION`, `COMMIT` | mysql2 instrumentation | CLIENT | None |
| `check-stock`, `calculate-bill`, `save-order`, `notify` | `step()` | INTERNAL | `step('name', …)` |
| `send-sms`, `send-email` | `step()` | CLIENT | `step('name', …, { kind: CLIENT })` |
| `trace_id` in log lines | pino instrumentation | — | None |

**Automatic instrumentation** gives the technical skeleton for free. **Manual instrumentation** adds the business meaning no plugin can guess.

## 10. Check yourself

1. Which file would you change to send spans to Tempo instead of Jaeger?
2. Why is `--require ./tracing.js` needed? What breaks without it?
3. Why does the `SELECT` appear under `check-stock` and not directly under the root?
4. Is `check-stock` an automatic or a manual span? And the `SELECT` inside it?
5. An out-of-stock order isn't red. A database error is. Why?
6. `send-sms` is red but the root isn't. Did the customer get the order?
7. In parallel mode, if `send-email` gets faster, does `notify` get faster?
8. Where does the `trace_id` in the log line come from?
9. With `OTEL_SDK_DISABLED=true`, what happens to the API calls in `server.js`?
10. Name two things that need no manual span because a plugin already covers them.