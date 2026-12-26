// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! CLI for the Batch API (Anthropic + Gemini + OpenAI + xAI)
//!
//! Usage:
//!   zig-ai batch-api create  <csv-file> [options]   Submit batch
//!   zig-ai batch-api status  <batch-id>             Check status
//!   zig-ai batch-api results <batch-id> [-o file]   Download results
//!   zig-ai batch-api cancel  <batch-id>             Cancel batch
//!   zig-ai batch-api list                           List batches
//!   zig-ai batch-api submit  <csv-file> [options]   Create + poll + download

const std = @import("std");
const types = @import("types.zig");
const client = @import("client.zig");
const gemini_client = @import("gemini_client.zig");
const openai_client = @import("openai_client.zig");
const xai_client = @import("xai_client.zig");
const model_costs = @import("../model_costs.zig");
const reply = @import("../reply.zig");
const csv = @import("../csv.zig");

extern "c" fn usleep(usec: c_uint) c_int;
extern "c" fn fflush(stream: ?*std.c.FILE) c_int;

// C stdout access - platform-aware (macOS: __stdoutp, Linux: stdout)
const builtin = @import("builtin");
const c_stdout_ptr = if (builtin.os.tag == .macos)
    &struct {
        extern "c" var __stdoutp: *std.c.FILE;
    }.__stdoutp
else
    &struct {
        extern "c" var stdout: *std.c.FILE;
    }.stdout;

fn getStdout() *std.c.FILE {
    return c_stdout_ptr.*;
}

const POLL_INTERVAL_S: u32 = 30;
const MAX_POLL_ATTEMPTS: u32 = 120; // 1 hour

fn getEnvVarOwned(allocator: std.mem.Allocator, key: [:0]const u8) ![]u8 {
    const value = std.c.getenv(key) orelse return error.EnvironmentVariableNotFound;
    return allocator.dupe(u8, std.mem.span(value));
}

/// Auto-detect provider from batch ID format.
/// OpenAI: "batch_...", Gemini: "batches/...", Anthropic: "msgbatch_..." or other
fn detectProvider(batch_id: []const u8) types.BatchProvider {
    if (std.mem.startsWith(u8, batch_id, "batch_")) return .openai;
    if (std.mem.startsWith(u8, batch_id, "batches/")) return .gemini;
    return .anthropic;
}

/// Parse --provider/-p flag from args. Returns provider and whether model was explicitly specified.
const ProviderParseResult = struct {
    provider: types.BatchProvider,
    model_specified: bool,
};

/// Main CLI entry point. args[0] = binary, args[1] = "batch-api", args[2] = subcommand
pub fn run(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 3) {
        printHelp();
        return;
    }

    const subcmd = args[2];
    const sub_args = if (args.len > 3) args[3..] else args[0..0];

    if (std.mem.eql(u8, subcmd, "create")) {
        try runCreate(allocator, sub_args);
    } else if (std.mem.eql(u8, subcmd, "status")) {
        try runStatus(allocator, sub_args);
    } else if (std.mem.eql(u8, subcmd, "results")) {
        try runResults(allocator, sub_args);
    } else if (std.mem.eql(u8, subcmd, "cancel")) {
        try runCancel(allocator, sub_args);
    } else if (std.mem.eql(u8, subcmd, "list")) {
        try runList(allocator, sub_args);
    } else if (std.mem.eql(u8, subcmd, "submit")) {
        try runSubmit(allocator, sub_args);
    } else if (std.mem.eql(u8, subcmd, "--help") or std.mem.eql(u8, subcmd, "-h")) {
        printHelp();
    } else {
        std.debug.print("Error: Unknown subcommand '{s}'\n\n", .{subcmd});
        printHelp();
        return error.UnknownSubcommand;
    }
}

// ---------------------------------------------------------------------------
// Subcommand: create
// ---------------------------------------------------------------------------

fn runCreate(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var csv_file: ?[]const u8 = null;
    var config = types.BatchCreateConfig{};
    var provider: types.BatchProvider = .anthropic;
    var model_specified = false;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "-m")) {
            i += 1;
            if (i >= args.len) return missingValue("--model");
            config.model = args[i];
            model_specified = true;
        } else if (std.mem.eql(u8, arg, "--max-tokens")) {
            i += 1;
            if (i >= args.len) return missingValue("--max-tokens");
            config.max_tokens = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--temperature") or std.mem.eql(u8, arg, "-t")) {
            i += 1;
            if (i >= args.len) return missingValue("--temperature");
            config.temperature = parseTemperature(args[i]) catch {
                std.debug.print("Error: --temperature is a number from 0 to 2\n", .{});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--system") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return missingValue("--system");
            config.system_prompt = args[i];
        } else if (std.mem.eql(u8, arg, "--provider") or std.mem.eql(u8, arg, "-p")) {
            i += 1;
            if (i >= args.len) return missingValue("--provider");
            provider = types.BatchProvider.fromString(args[i]) orelse {
                std.debug.print("Error: Unknown provider '{s}'. Use 'anthropic', 'gemini', 'openai', or 'xai'\n", .{args[i]});
                return error.UnknownProvider;
            };
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            csv_file = arg;
        } else {
            std.debug.print("Error: Unknown option '{s}'\n", .{arg});
            return error.UnknownOption;
        }
    }

    const file = csv_file orelse {
        std.debug.print("Error: CSV file required\n\n", .{});
        std.debug.print("Usage: zig-ai batch-api create <csv-file> [--provider P] [--model M] [--max-tokens N] [--system S]\n", .{});
        return error.MissingArgument;
    };

    // Use provider default model if not explicitly specified
    if (!model_specified) config.model = provider.getDefaultModel();

    const api_key = getEnvVarOwned(allocator, provider.getEnvVar()) catch {
        std.debug.print("Error: {s} environment variable not set\n", .{provider.getEnvVar()});
        return error.MissingApiKey;
    };
    defer allocator.free(api_key);

    // Parse CSV
    const rows = try parseBatchCsv(allocator, file);
    defer {
        for (rows) |*row| row.deinit();
        allocator.free(rows);
    }

    std.debug.print("Parsed {d} requests from {s}\n", .{ rows.len, file });
    std.debug.print("Provider: {s}, Model: {s}\n", .{ @tagName(provider), config.model });

    // Create batch — dispatch by provider
    std.debug.print("Creating batch...\n", .{});
    switch (provider) {
        .anthropic => {
            const payload = try client.buildBatchPayload(allocator, rows, config);
            defer allocator.free(payload);
            var info = try client.create(allocator, api_key, payload);
            defer info.deinit();
            printBatchInfo(&info);
        },
        .gemini => {
            var info = try gemini_client.create(allocator, api_key, config.model, rows, config);
            defer info.deinit();
            printBatchInfo(&info);
        },
        .openai => {
            std.debug.print("Uploading JSONL file...\n", .{});
            var info = try openai_client.create(allocator, api_key, config.model, rows, config);
            defer info.deinit();
            printBatchInfo(&info);
        },
        .xai => {
            std.debug.print("Creating batch and adding requests...\n", .{});
            var info = try xai_client.create(allocator, api_key, config.model, rows, config);
            defer info.deinit();
            printBatchInfo(&info);
        },
    }
}

// ---------------------------------------------------------------------------
// Subcommand: status
// ---------------------------------------------------------------------------

fn runStatus(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var batch_id: ?[]const u8 = null;
    var provider: ?types.BatchProvider = null;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--provider") or std.mem.eql(u8, arg, "-p")) {
            i += 1;
            if (i >= args.len) return missingValue("--provider");
            provider = types.BatchProvider.fromString(args[i]) orelse {
                std.debug.print("Error: Unknown provider '{s}'. Use 'anthropic', 'gemini', 'openai', or 'xai'\n", .{args[i]});
                return error.UnknownProvider;
            };
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            batch_id = arg;
        } else {
            std.debug.print("Error: Unknown option '{s}'\n", .{arg});
            return error.UnknownOption;
        }
    }

    const bid = batch_id orelse {
        std.debug.print("Error: Batch ID required\n\n", .{});
        std.debug.print("Usage: zig-ai batch-api status <batch-id> [--provider P]\n", .{});
        return error.MissingArgument;
    };

    // Auto-detect provider from batch ID format if not explicit
    const effective_provider = provider orelse detectProvider(bid);

    const api_key = getEnvVarOwned(allocator, effective_provider.getEnvVar()) catch {
        std.debug.print("Error: {s} environment variable not set\n", .{effective_provider.getEnvVar()});
        return error.MissingApiKey;
    };
    defer allocator.free(api_key);

    var info = switch (effective_provider) {
        .anthropic => try client.getStatus(allocator, api_key, bid),
        .gemini => try gemini_client.getStatus(allocator, api_key, bid),
        .openai => try openai_client.getStatus(allocator, api_key, bid),
        .xai => try xai_client.getStatus(allocator, api_key, bid),
    };
    defer info.deinit();

    printBatchInfo(&info);
}

// ---------------------------------------------------------------------------
// Subcommand: results
// ---------------------------------------------------------------------------

fn runResults(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var batch_id: ?[]const u8 = null;
    var output_file: ?[]const u8 = null;
    var csv_mode = false;
    var provider: ?types.BatchProvider = null;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) return missingValue("--output");
            output_file = args[i];
        } else if (std.mem.eql(u8, arg, "--csv")) {
            csv_mode = true;
        } else if (std.mem.eql(u8, arg, "--provider") or std.mem.eql(u8, arg, "-p")) {
            i += 1;
            if (i >= args.len) return missingValue("--provider");
            provider = types.BatchProvider.fromString(args[i]) orelse {
                std.debug.print("Error: Unknown provider '{s}'. Use 'anthropic', 'gemini', 'openai', or 'xai'\n", .{args[i]});
                return error.UnknownProvider;
            };
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            batch_id = arg;
        } else {
            std.debug.print("Error: Unknown option '{s}'\n", .{arg});
            return error.UnknownOption;
        }
    }

    const bid = batch_id orelse {
        std.debug.print("Error: Batch ID required\n\n", .{});
        std.debug.print("Usage: zig-ai batch-api results <batch-id> [-o file] [--csv] [--provider P]\n", .{});
        return error.MissingArgument;
    };

    const effective_provider = provider orelse detectProvider(bid);

    const api_key = getEnvVarOwned(allocator, effective_provider.getEnvVar()) catch {
        std.debug.print("Error: {s} environment variable not set\n", .{effective_provider.getEnvVar()});
        return error.MissingApiKey;
    };
    defer allocator.free(api_key);

    std.debug.print("Downloading results for {s}...\n", .{bid});
    const results = switch (effective_provider) {
        .anthropic => try client.getResults(allocator, api_key, bid),
        .gemini => try gemini_client.getResults(allocator, api_key, bid),
        .openai => try openai_client.getResults(allocator, api_key, bid),
        .xai => try xai_client.getResults(allocator, api_key, bid),
    };
    defer {
        for (results) |*r| r.deinit();
        allocator.free(results);
    }

    const output = try formatResults(allocator, results, csv_mode);
    defer allocator.free(output);

    if (output_file) |path| {
        try writeToFile(allocator, path, output);
        std.debug.print("Results written to: {s} ({d} items)\n", .{ path, results.len });
    } else {
        const c_stdout = getStdout();
        // The bytes of a file are for one: a person at the terminal gets what is safe to show.
        const shown = if (std.c.isatty(1) != 0) try std.fmt.allocPrint(allocator, "{f}", .{reply.lines(output)}) else output;
        defer if (shown.ptr != output.ptr) allocator.free(shown);
        if (std.c.fwrite(shown.ptr, 1, shown.len, c_stdout) != shown.len or fflush(c_stdout) != 0) return error.WriteFailed;
    }

    // Summary
    var succeeded: u32 = 0;
    var errored: u32 = 0;
    var total_input: u32 = 0;
    var total_output: u32 = 0;
    for (results) |r| {
        switch (r.result_type) {
            .succeeded => succeeded += 1,
            .errored => errored += 1,
            else => {},
        }
        total_input +|= r.input_tokens;
        total_output +|= r.output_tokens;
    }

    const default_model = effective_provider.getDefaultModel();
    const model_name = if (results.len > 0 and results[0].model != null) results[0].model.? else default_model;
    const cost_provider = effective_provider.getCostProvider();
    const cost = batchCost(effective_provider, model_costs.calculateTotal(cost_provider, model_name, total_input, total_output));

    std.debug.print("\nResults summary:\n", .{});
    std.debug.print("  Succeeded: {d}\n", .{succeeded});
    std.debug.print("  Errored:   {d}\n", .{errored});
    std.debug.print("  Tokens:    {d} input / {d} output\n", .{ total_input, total_output });
    printCost(cost);
}

// ---------------------------------------------------------------------------
// Subcommand: cancel
// ---------------------------------------------------------------------------

fn runCancel(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var batch_id: ?[]const u8 = null;
    var provider: ?types.BatchProvider = null;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--provider") or std.mem.eql(u8, arg, "-p")) {
            i += 1;
            if (i >= args.len) return missingValue("--provider");
            provider = types.BatchProvider.fromString(args[i]) orelse {
                std.debug.print("Error: Unknown provider '{s}'. Use 'anthropic', 'gemini', 'openai', or 'xai'\n", .{args[i]});
                return error.UnknownProvider;
            };
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            batch_id = arg;
        } else {
            std.debug.print("Error: Unknown option '{s}'\n", .{arg});
            return error.UnknownOption;
        }
    }

    const bid = batch_id orelse {
        std.debug.print("Error: Batch ID required\n\n", .{});
        std.debug.print("Usage: zig-ai batch-api cancel <batch-id> [--provider P]\n", .{});
        return error.MissingArgument;
    };

    const effective_provider = provider orelse detectProvider(bid);

    const api_key = getEnvVarOwned(allocator, effective_provider.getEnvVar()) catch {
        std.debug.print("Error: {s} environment variable not set\n", .{effective_provider.getEnvVar()});
        return error.MissingApiKey;
    };
    defer allocator.free(api_key);

    std.debug.print("Canceling batch {s}...\n", .{bid});
    var info = switch (effective_provider) {
        .anthropic => try client.cancel(allocator, api_key, bid),
        .gemini => try gemini_client.cancel(allocator, api_key, bid),
        .openai => try openai_client.cancel(allocator, api_key, bid),
        .xai => try xai_client.cancel(allocator, api_key, bid),
    };
    defer info.deinit();

    printBatchInfo(&info);
}

// ---------------------------------------------------------------------------
// Subcommand: list
// ---------------------------------------------------------------------------

fn runList(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var limit: u32 = 20;
    var provider: types.BatchProvider = .anthropic;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--limit")) {
            i += 1;
            if (i >= args.len) return missingValue("--limit");
            limit = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--provider") or std.mem.eql(u8, args[i], "-p")) {
            i += 1;
            if (i >= args.len) return missingValue("--provider");
            provider = types.BatchProvider.fromString(args[i]) orelse {
                std.debug.print("Error: Unknown provider '{s}'. Use 'anthropic', 'gemini', 'openai', or 'xai'\n", .{args[i]});
                return error.UnknownProvider;
            };
        } else {
            std.debug.print("Error: Unknown option '{s}'\n", .{args[i]});
            return error.UnknownOption;
        }
    }

    const api_key = getEnvVarOwned(allocator, provider.getEnvVar()) catch {
        std.debug.print("Error: {s} environment variable not set\n", .{provider.getEnvVar()});
        return error.MissingApiKey;
    };
    defer allocator.free(api_key);

    const batches = switch (provider) {
        .anthropic => try client.listBatches(allocator, api_key, limit),
        .gemini => try gemini_client.listBatches(allocator, api_key, limit),
        .openai => try openai_client.listBatches(allocator, api_key, limit),
        .xai => try xai_client.listBatches(allocator, api_key, limit),
    };
    defer {
        for (batches) |*b| b.deinit();
        allocator.free(batches);
    }

    if (batches.len == 0) {
        std.debug.print("No batches found.\n", .{});
        return;
    }

    // Print table header
    std.debug.print("{s:<40} {s:<14} {s:<8} {s:<8} {s:<8} {s:<8} {s}\n", .{
        "BATCH ID", "STATUS", "OK", "ERR", "CANCEL", "EXPIRE", "CREATED",
    });
    std.debug.print("{s}\n", .{&@as([100]u8, @splat('-'))});

    for (batches) |b| {
        const status = if (b.raw_status) |rs| rs else b.processing_status.toString();
        const date = csv.start(b.created_at, 10);
        std.debug.print("{f} {f} {d:<8} {d:<8} {d:<8} {d:<8} {f}\n", .{
            reply.padded(b.id, 40),
            reply.padded(status, 14),
            b.request_counts.succeeded,
            b.request_counts.errored,
            b.request_counts.canceled,
            b.request_counts.expired,
            reply.line(date),
        });
    }
}

// ---------------------------------------------------------------------------
// Subcommand: submit (all-in-one)
// ---------------------------------------------------------------------------

fn runSubmit(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var csv_file: ?[]const u8 = null;
    var output_file: ?[]const u8 = null;
    var csv_mode = false;
    var config = types.BatchCreateConfig{};
    var provider: types.BatchProvider = .anthropic;
    var model_specified = false;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "-m")) {
            i += 1;
            if (i >= args.len) return missingValue("--model");
            config.model = args[i];
            model_specified = true;
        } else if (std.mem.eql(u8, arg, "--max-tokens")) {
            i += 1;
            if (i >= args.len) return missingValue("--max-tokens");
            config.max_tokens = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--temperature") or std.mem.eql(u8, arg, "-t")) {
            i += 1;
            if (i >= args.len) return missingValue("--temperature");
            config.temperature = parseTemperature(args[i]) catch {
                std.debug.print("Error: --temperature is a number from 0 to 2\n", .{});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, arg, "--system") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) return missingValue("--system");
            config.system_prompt = args[i];
        } else if (std.mem.eql(u8, arg, "--provider") or std.mem.eql(u8, arg, "-p")) {
            i += 1;
            if (i >= args.len) return missingValue("--provider");
            provider = types.BatchProvider.fromString(args[i]) orelse {
                std.debug.print("Error: Unknown provider '{s}'. Use 'anthropic', 'gemini', 'openai', or 'xai'\n", .{args[i]});
                return error.UnknownProvider;
            };
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) return missingValue("--output");
            output_file = args[i];
        } else if (std.mem.eql(u8, arg, "--csv")) {
            csv_mode = true;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            csv_file = arg;
        } else {
            std.debug.print("Error: Unknown option '{s}'\n", .{arg});
            return error.UnknownOption;
        }
    }

    const file = csv_file orelse {
        std.debug.print("Error: CSV file required\n\n", .{});
        std.debug.print("Usage: zig-ai batch-api submit <csv-file> [--provider P] [options]\n", .{});
        return error.MissingArgument;
    };

    // Use provider default model if not explicitly specified
    if (!model_specified) config.model = provider.getDefaultModel();

    const api_key = getEnvVarOwned(allocator, provider.getEnvVar()) catch {
        std.debug.print("Error: {s} environment variable not set\n", .{provider.getEnvVar()});
        return error.MissingApiKey;
    };
    defer allocator.free(api_key);

    // Step 1: Parse CSV
    const rows = try parseBatchCsv(allocator, file);
    defer {
        for (rows) |*row| row.deinit();
        allocator.free(rows);
    }

    std.debug.print("Parsed {d} requests from {s}\n", .{ rows.len, file });
    std.debug.print("Provider: {s}, Model: {s}\n", .{ @tagName(provider), config.model });

    // Step 2: Create batch — dispatch by provider
    std.debug.print("Creating batch...\n", .{});
    const batch_id = switch (provider) {
        .anthropic => blk: {
            const payload = try client.buildBatchPayload(allocator, rows, config);
            defer allocator.free(payload);
            var info = try client.create(allocator, api_key, payload);
            const bid = try allocator.dupe(u8, info.id);
            info.deinit();
            break :blk bid;
        },
        .gemini => blk: {
            var info = try gemini_client.create(allocator, api_key, config.model, rows, config);
            const bid = try allocator.dupe(u8, info.id);
            info.deinit();
            break :blk bid;
        },
        .openai => blk: {
            std.debug.print("Uploading JSONL file...\n", .{});
            var info = try openai_client.create(allocator, api_key, config.model, rows, config);
            const bid = try allocator.dupe(u8, info.id);
            info.deinit();
            break :blk bid;
        },
        .xai => blk: {
            std.debug.print("Creating batch and adding requests...\n", .{});
            var info = try xai_client.create(allocator, api_key, config.model, rows, config);
            const bid = try allocator.dupe(u8, info.id);
            info.deinit();
            break :blk bid;
        },
    };
    defer allocator.free(batch_id);

    std.debug.print("Batch created: {f}\n", .{reply.line(batch_id)});
    std.debug.print("Polling for completion (interval: {d}s, timeout: {d}min)...\n\n", .{
        POLL_INTERVAL_S, POLL_INTERVAL_S * MAX_POLL_ATTEMPTS / 60,
    });

    // Step 3: Poll for completion
    var attempt: u32 = 0;
    while (attempt < MAX_POLL_ATTEMPTS) : (attempt += 1) {
        if (attempt > 0) {
            _ = usleep(POLL_INTERVAL_S * 1_000_000);
        }

        var status = switch (provider) {
            .anthropic => try client.getStatus(allocator, api_key, batch_id),
            .gemini => try gemini_client.getStatus(allocator, api_key, batch_id),
            .openai => try openai_client.getStatus(allocator, api_key, batch_id),
            .xai => try xai_client.getStatus(allocator, api_key, batch_id),
        };
        defer status.deinit();

        const elapsed_s = attempt * POLL_INTERVAL_S;
        const mins = elapsed_s / 60;
        const secs = elapsed_s % 60;

        const status_display = if (status.raw_status) |rs| rs else status.processing_status.toString();
        std.debug.print("\rBatch {f}: {f} [{d}/{d} done", .{
            reply.line(batch_id),         reply.line(status_display),
            status.request_counts.done(), status.request_counts.total(),
        });
        if (mins > 0) {
            std.debug.print(", {d}m{d}s]  ", .{ mins, secs });
        } else {
            std.debug.print(", {d}s]  ", .{secs});
        }

        if (status.processing_status == .ended) {
            std.debug.print("\n\nBatch complete!\n", .{});
            printBatchInfo(&status);

            // Step 4: Download results
            std.debug.print("\nDownloading results...\n", .{});
            const results = switch (provider) {
                .anthropic => try client.getResults(allocator, api_key, batch_id),
                .gemini => try gemini_client.getResults(allocator, api_key, batch_id),
                .openai => try openai_client.getResults(allocator, api_key, batch_id),
                .xai => try xai_client.getResults(allocator, api_key, batch_id),
            };
            defer {
                for (results) |*r| r.deinit();
                allocator.free(results);
            }

            const output = try formatResults(allocator, results, csv_mode);
            defer allocator.free(output);

            // Write
            const out_path = output_file orelse blk: {
                var ts: std.c.timespec = undefined;
                _ = std.c.clock_gettime(.REALTIME, &ts);
                break :blk try std.fmt.allocPrint(allocator, "batch_results_{d}.{s}", .{ ts.sec, if (csv_mode) "csv" else "jsonl" });
            };
            const free_path = output_file == null;
            defer if (free_path) allocator.free(out_path);

            try writeToFile(allocator, out_path, output);
            std.debug.print("Results written to: {s} ({d} items)\n", .{ out_path, results.len });

            // Summary
            var total_input: u32 = 0;
            var total_output: u32 = 0;
            for (results) |r| {
                total_input +|= r.input_tokens;
                total_output +|= r.output_tokens;
            }
            const cost_provider = provider.getCostProvider();
            const cost = batchCost(provider, model_costs.calculateTotal(cost_provider, config.model, total_input, total_output));
            std.debug.print("  Tokens: {d} input / {d} output\n", .{ total_input, total_output });
            printCost(cost);

            for (results) |r| if (r.result_type != .succeeded) return error.RequestsFailed;
            return;
        }
    }

    std.debug.print("\n\nTimeout: batch did not complete within {d} minutes.\n", .{POLL_INTERVAL_S * MAX_POLL_ATTEMPTS / 60});
    std.debug.print("Check status later: zig-ai batch-api status {f}\n", .{reply.line(batch_id)});
    return error.Timeout;
}

/// The batch price: half the standard one, except 20% off at xAI
/// (https://docs.grok.com/developers/pricing).
fn batchCost(provider: types.BatchProvider, standard: ?f64) ?f64 {
    const usd = standard orelse return null;
    return switch (provider) {
        .anthropic, .gemini, .openai => usd * 0.5,
        .xai => usd * 0.8,
    };
}

fn printCost(cost: ?f64) void {
    var buffer: [32]u8 = undefined;
    std.debug.print("  Est. cost: {s} (batch price)\n", .{model_costs.format(&buffer, cost)});
}

test "batch prices: half, and 20% off at xAI" {
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), batchCost(.openai, 2.0).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.6), batchCost(.xai, 2.0).?, 1e-9);
    try std.testing.expectEqual(null, batchCost(.gemini, null));
}

// ---------------------------------------------------------------------------
// CSV parser (batch-api format: prompt is required, others optional)
// ---------------------------------------------------------------------------

fn parseBatchCsv(allocator: std.mem.Allocator, file_path: []const u8) ![]types.BatchInputRow {
    const io = std.Io.Threaded.global_single_threaded.io();
    const max_size = 256 * 1024 * 1024; // 256MB max (batch can be large)
    const content = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, std.Io.Limit.limited(max_size));
    defer allocator.free(content);
    return parseBatchRows(allocator, content);
}

fn parseBatchRows(allocator: std.mem.Allocator, content: []const u8) ![]types.BatchInputRow {
    var rows: std.ArrayListUnmanaged(types.BatchInputRow) = .empty;
    errdefer {
        for (rows.items) |*row| row.deinit();
        rows.deinit(allocator);
    }
    var reader: csv.Reader = .init(content);
    const names = try reader.next(allocator) orelse {
        std.debug.print("Error: Empty CSV file\n", .{});
        return error.InvalidHeader;
    };
    defer csv.free(allocator, names);
    if (get(names, names, "prompt") == null) {
        std.debug.print("Error: CSV must have a 'prompt' column\n", .{});
        return error.InvalidHeader;
    }

    var number: u32 = 0;
    while (try reader.next(allocator)) |fields| {
        defer csv.free(allocator, fields);
        number += 1;
        var row = readRow(allocator, names, fields) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                std.debug.print("Warning: Skipping row {d}: {t}\n", .{ number, err });
                continue;
            },
        };
        errdefer row.deinit();
        try rows.append(allocator, row);
    }
    if (rows.items.len == 0) {
        std.debug.print("Error: No valid requests found in CSV\n", .{});
        return error.NoValidRequests;
    }
    return rows.toOwnedSlice(allocator);
}

fn get(names: []const []const u8, fields: []const []const u8, name: []const u8) ?[]const u8 {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return if (i < fields.len and fields[i].len > 0) fields[i] else null;
    return null;
}

/// A row may leave out the columns at its end.
fn readRow(allocator: std.mem.Allocator, names: []const []const u8, fields: []const []const u8) !types.BatchInputRow {
    const prompt = get(names, fields, "prompt") orelse return error.MissingPrompt;
    const max_tokens: ?u32 = if (get(names, fields, "max_tokens")) |v| std.fmt.parseInt(u32, v, 10) catch return error.InvalidMaxTokens else null;
    const n: ?u8 = if (get(names, fields, "n")) |v| std.fmt.parseInt(u8, v, 10) catch return error.InvalidNumber else null;
    var row: types.BatchInputRow = .{
        .prompt = try allocator.dupe(u8, prompt),
        .max_tokens = max_tokens,
        .n = n,
        .allocator = allocator,
    };
    errdefer row.deinit();
    if (get(names, fields, "temperature")) |v| row.temperature = try parseTemperature(v);
    if (get(names, fields, "model")) |v| row.model = try allocator.dupe(u8, v);
    if (get(names, fields, "system_prompt") orelse get(names, fields, "system")) |v| row.system_prompt = try allocator.dupe(u8, v);
    if (get(names, fields, "custom_id")) |v| row.custom_id = try allocator.dupe(u8, v);
    if (get(names, fields, "size")) |v| row.size = try allocator.dupe(u8, v);
    if (get(names, fields, "quality")) |v| row.quality = try allocator.dupe(u8, v);
    return row;
}

pub fn parseTemperature(text: []const u8) !f32 {
    const t = std.fmt.parseFloat(f32, text) catch return error.InvalidTemperature;
    return if (t >= 0 and t <= 2) t else error.InvalidTemperature;
}

test "rows of a batch" {
    const a = std.testing.allocator;
    const rows = try parseBatchRows(a,
        \\prompt,temperature,max_tokens,system
        \\one,nan
        \\two,0.5,-1
        \\,1
        \\"three
        \\lines",0.5,7,s
        \\four
    );
    defer {
        for (rows) |*r| r.deinit();
        a.free(rows);
    }
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqualStrings("three\nlines", rows[0].prompt);
    try std.testing.expectEqual(7, rows[0].max_tokens.?);
    try std.testing.expectEqualStrings("s", rows[0].system_prompt.?);
    try std.testing.expectEqualStrings("four", rows[1].prompt);
    try std.testing.expectError(error.InvalidHeader, parseBatchRows(a, "x\n1\n"));
}

// ---------------------------------------------------------------------------
// Output formatters
// ---------------------------------------------------------------------------

fn formatResults(allocator: std.mem.Allocator, results: []const types.BatchResultItem, as_csv: bool) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    if (as_csv) try out.appendSlice(allocator, "custom_id,status,content,model,input_tokens,output_tokens,error\n");
    for (results) |*r| if (as_csv) try formatResultCsv(allocator, &out, r) else try formatResultJsonl(allocator, &out, r);
    return out.toOwnedSlice(allocator);
}

fn formatResultJsonl(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), r: *const types.BatchResultItem) !void {
    const counted = r.input_tokens > 0 or r.output_tokens > 0;
    const line = try std.json.Stringify.valueAlloc(allocator, .{
        .custom_id = r.custom_id,
        .status = @tagName(r.result_type),
        .content = r.content,
        .model = r.model,
        .input_tokens = if (counted) r.input_tokens else null,
        .output_tokens = if (counted) r.output_tokens else null,
        .error_type = r.error_type,
        .error_message = r.error_message,
    }, .{ .emit_null_optional_fields = false });
    defer allocator.free(line);
    try out.appendSlice(allocator, line);
    try out.append(allocator, '\n');
}

fn formatResultCsv(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), r: *const types.BatchResultItem) !void {
    try csv.append(allocator, out, r.custom_id);
    try out.print(allocator, ",{t},", .{r.result_type});
    try csv.append(allocator, out, r.content orelse "");
    try out.append(allocator, ',');
    try csv.append(allocator, out, r.model orelse "");
    try out.print(allocator, ",{d},{d},", .{ r.input_tokens, r.output_tokens });
    try csv.append(allocator, out, r.error_message orelse "");
    try out.append(allocator, '\n');
}

// ---------------------------------------------------------------------------
// File I/O
// ---------------------------------------------------------------------------

fn writeToFile(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    var io_impl = std.Io.Threaded.init(allocator, .{
        .environ = .{ .block = .{ .slice = @ptrCast(std.mem.span(std.c.environ)) } },
    });
    defer io_impl.deinit();
    const io = io_impl.io();

    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    var buffer: [8192]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

// ---------------------------------------------------------------------------
// Display helpers
// ---------------------------------------------------------------------------

fn printBatchInfo(info: *const types.BatchInfo) void {
    std.debug.print("\n  Batch ID:    {f}\n", .{reply.line(info.id)});
    const status_display = if (info.raw_status) |rs| rs else info.processing_status.toString();
    std.debug.print("  Status:      {f}\n", .{reply.line(status_display)});
    std.debug.print("  Provider:    {s}\n", .{@tagName(info.provider)});
    std.debug.print("  Created:     {f}\n", .{reply.line(info.created_at)});
    if (info.ended_at) |ea| {
        std.debug.print("  Ended:       {f}\n", .{reply.line(ea)});
    }
    std.debug.print("  Expires:     {f}\n", .{reply.line(info.expires_at)});
    std.debug.print("  Requests:    processing={d} succeeded={d} errored={d} canceled={d} expired={d}\n", .{
        info.request_counts.processing,
        info.request_counts.succeeded,
        info.request_counts.errored,
        info.request_counts.canceled,
        info.request_counts.expired,
    });
    if (info.results_url) |ru| {
        std.debug.print("  Results URL: {f}\n", .{reply.line(ru)});
    }
    std.debug.print("\n", .{});
}

fn missingValue(opt: []const u8) error{MissingArgument} {
    std.debug.print("Error: {s} requires a value\n", .{opt});
    return error.MissingArgument;
}

pub fn printHelp() void {
    std.debug.print(
        \\Batch API — async processing at 50%% off (xAI: 20%%)
        \\
        \\Usage: zig-ai batch-api <command> [options]
        \\
        \\Commands:
        \\  create  <csv-file>  Create a new batch from CSV file
        \\  status  <batch-id>  Check batch processing status
        \\  results <batch-id>  Download batch results
        \\  cancel  <batch-id>  Cancel an in-progress batch
        \\  list                List recent batches
        \\  submit  <csv-file>  Create, poll, and download results (all-in-one)
        \\
        \\Provider selection:
        \\  --provider, -p <name>   Provider: anthropic (default), gemini, openai, xai
        \\                          Auto-detected from batch ID for status/results/cancel:
        \\                            batch_...    → openai (use --provider xai for xAI)
        \\                            batches/...  → gemini
        \\                            msgbatch_... → anthropic
        \\
        \\Options for create/submit:
        \\  --model, -m <model>     Model (default: provider-specific)
        \\  --max-tokens <n>        Max output tokens per request (default: 4096)
        \\  --temperature, -t <f>   Temperature
        \\  --system, -s <prompt>   Shared system prompt for all requests
        \\
        \\Options for results/submit:
        \\  -o, --output <file>     Output file path
        \\  --csv                   Output as CSV instead of JSONL
        \\
        \\Options for list:
        \\  --limit <n>             Number of batches to show (default: 20)
        \\
        \\CSV Format (text):
        \\  Required column: prompt
        \\  Optional columns: model, max_tokens, temperature, system_prompt, custom_id
        \\
        \\  Example (minimal):
        \\    prompt
        \\    "What is quantum computing?"
        \\    "Explain the Zig programming language"
        \\
        \\CSV Format (OpenAI images — use --model gpt-image-2.6-flare):
        \\  Required column: prompt
        \\  Optional columns: size, quality, n, custom_id
        \\
        \\  Example:
        \\    prompt,size,quality
        \\    "A sunset over mountains",1024x1024,hd
        \\    "Abstract geometric patterns",1024x1536,standard
        \\
        \\Environment:
        \\  ANTHROPIC_API_KEY    Required for --provider anthropic (default)
        \\  GEMINI_API_KEY       Required for --provider gemini
        \\  OPENAI_API_KEY       Required for --provider openai
        \\  XAI_API_KEY          Required for --provider xai
        \\
        \\Batch prices, USD per million tokens in / out:
        \\  Anthropic (50%% off):  Haiku 5.5 0.05/0.25, Sonnet 5.6 1.00/5.00, Opus 5.6 2.00/10.00
        \\  Gemini (50%% off):     3.5 Flash-Lite 0.15/1.25, Helium 0.75/3.75, Neon 1.50/7.50
        \\  OpenAI (50%% off):     GPT-6 Luna 0.05/0.25, GPT-6.2 Sol 1.00/5.00
        \\  xAI (20%% off):        Grok 4.7 1.60/4.80, Grok 4.3 1.00/2.00
        \\
    , .{});
}

test "a result line keeps the strings of the result file" {
    const a = std.testing.allocator;
    const odd = "a\"b\\c\nd";
    var text = odd.*;
    const r: types.BatchResultItem = .{
        .custom_id = &text,
        .result_type = .succeeded,
        .model = &text,
        .content = &text,
        .error_type = &text,
        .error_message = &text,
        .allocator = a,
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(a);
    try formatResultJsonl(a, &out, &r);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
    defer parsed.deinit();
    for ([_][]const u8{ "custom_id", "model", "content", "error_type", "error_message" }) |k| {
        try std.testing.expectEqualStrings(odd, parsed.value.object.get(k).?.string);
    }
}
