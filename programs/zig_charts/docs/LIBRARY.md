# Using zig_charts from Zig

The candlestick example is complete; the others use its `allocator` and `layout`.

## Candlestick Chart

```zig
const std = @import("std");
const charts = @import("lib.zig");

pub fn main() !void {
    const allocator = std.heap.smp_allocator;

    // Sample OHLCV data
    const candles = [_]charts.Candle{
        .{ .timestamp = 1704067200, .open = 100, .high = 105, .low = 98, .close = 103, .volume = 1000000 },
        .{ .timestamp = 1704153600, .open = 103, .high = 108, .low = 101, .close = 106, .volume = 1200000 },
        .{ .timestamp = 1704240000, .open = 106, .high = 110, .low = 104, .close = 108, .volume = 900000 },
    };

    // Create SVG canvas
    var svg = charts.SvgCanvas.init(allocator, 800, 400);
    defer svg.deinit();
    svg.setBackground(charts.Color.white);

    // Define layout with margins
    const layout = charts.Layout{
        .width = 800,
        .height = 400,
        .margin_top = 20,
        .margin_right = 30,
        .margin_bottom = 50,
        .margin_left = 70,
    };

    // Create and render chart
    var chart = charts.CandlestickChart.init(allocator, &candles, layout, .{
        .show_volume = true,
        .bull_color = charts.Color.bull_green,
        .bear_color = charts.Color.bear_red,
    });
    try chart.render(svg.canvas());

    // Get SVG output
    const output = try svg.canvas().finish();
    // Write to file or embed in HTML...
}
```

## Line Chart

```zig
const revenue = [_]charts.DataPoint{
    .{ .x = 1, .y = 100 }, .{ .x = 2, .y = 120 }, .{ .x = 3, .y = 115 },
    .{ .x = 4, .y = 140 }, .{ .x = 5, .y = 160 }, .{ .x = 6, .y = 180 },
};

const expenses = [_]charts.DataPoint{
    .{ .x = 1, .y = 80 }, .{ .x = 2, .y = 85 }, .{ .x = 3, .y = 90 },
    .{ .x = 4, .y = 95 }, .{ .x = 5, .y = 100 }, .{ .x = 6, .y = 110 },
};

const series = [_]charts.LineSeries{
    .{
        .name = "Revenue",
        .data = &revenue,
        .color = charts.Color.bull_green,
        .fill = true,
        .fill_opacity = 0.15,
    },
    .{
        .name = "Expenses",
        .data = &expenses,
        .color = charts.Color.bear_red,
        .dashed = true,
    },
};

var svg = charts.SvgCanvas.init(allocator, 700, 350);
defer svg.deinit();

var chart = charts.LineChart.init(allocator, &series, layout, .{
    .x_label = "Month",
    .y_label = "Value ($K)",
    .show_legend = true,
    .show_grid = true,
});
try chart.render(svg.canvas());
```

## Bar Chart

```zig
const categories = [_][]const u8{ "Q1", "Q2", "Q3", "Q4" };
const series = [_]charts.BarSeries{
    .{ .name = "2024", .values = &[_]f64{ 150, 180, 165, 200 } },
    .{ .name = "2025", .values = &[_]f64{ 170, 195, 185, 220 } },
};

var svg = charts.SvgCanvas.init(allocator, 500, 300);
defer svg.deinit();

var chart = charts.BarChart.init(allocator, &categories, &series, layout, .{
    .show_values = true,
    .bar_padding = 0.1,
});
try chart.render(svg.canvas());
```

## Sparklines

```zig
const data = [_]f64{ 10, 15, 8, 22, 18, 25, 20, 28, 24, 30 };

var svg = charts.SvgCanvas.init(allocator, 200, 50);
defer svg.deinit();

// Line sparkline with markers
try charts.renderSparkline(allocator, svg.canvas(), &data, 10, 5, 180, 40, .{
    .line_color = charts.Color.bull_green,
    .fill = true,
    .show_first = true,
    .show_last = true,
    .show_min = true,
    .show_max = true,
});

// Bar sparkline (positive/negative)
const bar_data = [_]f64{ 5, -3, 8, -2, 6, -5, 9, -1, 4, -4 };
charts.renderSparklineBars(svg.canvas(), &bar_data, 10, 5, 180, 40,
    charts.Color.bull_green, charts.Color.bear_red);

// Win/Loss sparkline
const results = [_]bool{ true, true, false, true, false, false, true, true, true, false };
charts.renderWinLoss(svg.canvas(), &results, 10, 5, 180, 40,
    charts.Color.bull_green, charts.Color.bear_red);
```
