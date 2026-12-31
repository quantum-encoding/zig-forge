# zig_charts

Draws charts as SVG, from a JSON description or from Zig: pie, bar, line, area, scatter, heatmap, gauge, progress,
candlestick and sparkline. No dependencies.

```sh
zig build
./zig-out/bin/chart-demo render chart-tests/01-pie.json -o pie.svg
./zig-out/bin/chart-demo render - < chart.json > chart.svg
```

```json
{
  "type": "pie",
  "title": "Orders",
  "width": 600,
  "height": 500,
  "data": { "segments": [ {"label": "Shop", "value": 142}, {"label": "Web", "value": 98} ] }
}
```

[CHART_EXAMPLES.md](CHART_EXAMPLES.md) has the JSON of every type; `chart-tests/` has files to try. If the JSON is
wrong, `chart-demo` prints the reason but still ends with exit code 0.

`chart-demo demo` draws one of each type into `/tmp`.

## In a program

- **Zig:** the library is `src/lib.zig`; [docs/LIBRARY.md](docs/LIBRARY.md) has examples.
- **Browser:** `zig build wasm` makes the WebAssembly module, and `zigcharts.js` loads it.

The SVG does not move or react to the mouse. `zig build test` runs the tests.

## License

MIT License. Copyright 2025 QUANTUM ENCODING LTD, https://quantumencoding.io
