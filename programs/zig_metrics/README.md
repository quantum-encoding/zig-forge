# zig_metrics

A Zig library that counts and measures what a program does and writes it in Prometheus' text format.

The module is called `metrics`:

```zig
const metrics = @import("metrics");

var requests = metrics.Counter.init("http_requests_total", "HTTP requests received");
requests.inc();

var registry = metrics.Registry.init(allocator);
defer registry.deinit();
try registry.registerCounter(&requests);
try registry.write(writer);
```

| Type | For |
|---|---|
| `Counter`, `CounterF64` | Values that only grow |
| `Gauge`, `GaugeInt` | Values that go up and down |
| `Histogram` | How values spread over buckets: default, linear or exponential |

Label values and help texts are escaped. The library does not serve the metrics: write them into the answer of
your own HTTP server. The registry keeps pointers, so a metric must live as long as the registry.

```sh
zig build run      # a demo
zig build test
zig build bench
```
