// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! zig-docx: DOCX to MDX converter
//!
//! Parses Microsoft Word DOCX files and converts them to MDX (Markdown with JSX)
//! format suitable for Svelte/Astro blog posts with YAML frontmatter.
//!
//! When images are present, creates an output folder containing:
//!   output-folder/
//!     post.mdx                    — the converted markdown
//!     images/
//!       1-image1.png              — extracted images, numbered top-to-bottom
//!       2-image2.jpeg

const std = @import("std");
const docx = @import("docx");

extern "c" fn fdopen(fd: c_int, mode: [*:0]const u8) ?*FILE;
extern "c" fn fflush(stream: ?*FILE) c_int;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern "c" fn fclose(stream: *FILE) c_int;
extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *FILE) usize;
extern "c" fn fseek(stream: *FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *FILE) c_long;
extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

/// Canonicalize `path` via libc realpath into `buf`. Returns the resolved slice
/// (borrowing `buf`), or null on error (nonexistent path, symlink loop, etc).
fn realpathInto(allocator: std.mem.Allocator, path: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    const pz = allocator.allocSentinel(u8, path.len, 0) catch return null;
    defer allocator.free(pz);
    @memcpy(pz, path);
    const res = realpath(pz.ptr, buf) orelse return null;
    return std.mem.span(res);
}
const FILE = std.c.FILE;

/// Something that was asked for was not done: the program exits 1.
var failed = false;

fn report(comptime format: []const u8, args: anytype) void {
    failed = true;
    std.debug.print(format, args);
}

fn fail() void {
    failed = true;
}

fn outOfMemory() void {
    report("Error: out of memory\n", .{});
}

pub fn main(init: std.process.Init) !void {
    try convert(init);
    if (failed) std.process.exit(1);
}

fn convert(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;

    // Parse command line args
    var args_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args_list.deinit(allocator);
    var args_iter = std.process.Args.Iterator.init(init.minimal.args);
    while (args_iter.next()) |arg| {
        try args_list.append(allocator, arg);
    }

    // A bad or missing argument exits 1; --help exits 0 from parseArgs.
    const parsed = parseArgs(args_list.items) orelse std.process.exit(1);

    // Claude Code session export (directory of .jsonl files)
    // Check before folder mode so --claude-code on a directory doesn't fall into .docx scan
    if (parsed.claude_code_mode) {
        const out_dir = parsed.output_path orelse "claude_code_sessions";
        std.debug.print("Extracting Claude Code sessions to: {s}/\n", .{out_dir});

        const stats = docx.claude_code.extractAll(
            allocator,
            parsed.file_path,
            out_dir,
            .{ .only_project = parsed.only_project },
            writeToFile,
            writeDir,
        ) catch |err| {
            report("Error extracting Claude Code sessions: {}\n", .{err});
            return;
        };

        std.debug.print("\nDone: {d} projects, {d} sessions, {d} messages, {d} tool calls, {d} subagents, {d} spilled results\n", .{
            stats.projects, stats.sessions, stats.messages, stats.tool_calls, stats.subagents, stats.spilled_results,
        });
        std.debug.print("Input: {d} bytes → Output: {s}/\n", .{ stats.total_bytes, out_dir });
        return;
    }

    // Folder mode: process all .docx files in a directory
    if (parsed.folder_mode) {
        processFolderMode(allocator, parsed);
        return;
    }

    // ── Redline sheet: JSON, or two .docx compared (before generic .json detection) ──
    if (parsed.redline_mode or parsed.compare_path != null) {
        runRedline(allocator, parsed);
        return;
    }

    // ── JSON → FRA DOCX conversion (must come before generic .json detection) ──
    if (parsed.fra_mode) {
        const json_text = readFileContents(allocator, parsed.file_path) orelse return fail();
        defer allocator.free(json_text);

        var fra_data = docx.fra.parseFraJson(allocator, json_text) catch |err| {
            report("Error parsing FRA JSON: {}\n", .{err});
            return;
        };
        _ = &fra_data;

        const docx_bytes = docx.fra.generateFra(allocator, &fra_data) catch |err| {
            report("Error generating FRA DOCX: {}\n", .{err});
            return;
        };
        defer allocator.free(docx_bytes);

        const out_path = parsed.output_path orelse blk: {
            if (std.mem.endsWith(u8, parsed.file_path, ".json")) {
                const stem = parsed.file_path[0 .. parsed.file_path.len - 5];
                break :blk std.fmt.allocPrint(allocator, "{s}.docx", .{stem}) catch return outOfMemory();
            }
            break :blk std.fmt.allocPrint(allocator, "{s}.docx", .{parsed.file_path}) catch return outOfMemory();
        };

        if (!writeFileChecked(allocator, out_path, docx_bytes)) return fail();
        std.debug.print("Generated FRA: {s} ({d} bytes)\n", .{ out_path, docx_bytes.len });
        return;
    }

    // Anthropic conversations.json export
    const is_json = std.mem.endsWith(u8, parsed.file_path, ".json") or
        std.mem.endsWith(u8, parsed.file_path, ".JSON") or
        parsed.anthropic_mode;

    if (is_json) {
        // Read JSON file
        const json_data = blk: {
            const path_z = allocator.allocSentinel(u8, parsed.file_path.len, 0) catch {
                report("Error: out of memory\n", .{});
                return;
            };
            defer allocator.free(path_z);
            @memcpy(path_z, parsed.file_path);

            const fp = fopen(path_z.ptr, "rb") orelse {
                report("Error opening '{s}'\n", .{parsed.file_path});
                return;
            };
            defer _ = fclose(fp);

            _ = fseek(fp, 0, 2); // SEEK_END
            const size = ftell(fp);
            if (size <= 0) {
                report("Error: file is empty\n", .{});
                return;
            }
            _ = fseek(fp, 0, 0); // SEEK_SET

            const buf = allocator.alloc(u8, @intCast(size)) catch {
                report("Error: out of memory ({d} bytes)\n", .{size});
                return;
            };
            const n = fread(buf.ptr, 1, @intCast(size), fp);
            if (n != @as(usize, @intCast(size))) {
                allocator.free(buf);
                report("Error: read failed\n", .{});
                return;
            }
            break :blk buf;
        };
        defer allocator.free(json_data);

        if (parsed.info_only) {
            const index = docx.anthropic.generateIndex(allocator, json_data) catch |err| {
                report("Error parsing JSON: {}\n", .{err});
                return;
            };
            defer allocator.free(index);
            writeToStdout(index);
            return;
        }

        const out_dir = parsed.output_path orelse "claude_conversations";
        std.debug.print("Extracting Anthropic conversations to: {s}/\n", .{out_dir});

        const stats = docx.anthropic.extractExport(
            allocator,
            json_data,
            out_dir,
            writeToFile,
            writeDir,
        ) catch |err| {
            report("Error extracting: {}\n", .{err});
            return;
        };

        std.debug.print("\nDone: {d} conversations, {d} messages, {d} artifacts\n", .{
            stats.conversations, stats.messages, stats.artifacts,
        });
        std.debug.print("Input: {d} bytes → Output: {s}/\n", .{ stats.total_bytes, out_dir });
        return;
    }

    // ── MD → DOCX conversion ──
    // Every failure here exits 1, so a script that runs it can tell.
    if (parsed.to_docx) {
        const md_text = readFileContents(allocator, parsed.file_path) orelse std.process.exit(1);
        defer allocator.free(md_text);

        var result = docx.md_parser.parseMarkdownWith(allocator, md_text, .{ .layout = true }) catch |err| {
            report("Error parsing markdown: {}\n", .{err});
            std.process.exit(1);
        };
        defer result.deinit();

        // Resolve image paths: load files relative to the markdown source
        const base_dir = extractDirectory(parsed.file_path);
        resolveImages(allocator, &result.document, base_dir, parsed.allow_absolute_images);

        // Load letterhead image if specified
        var letterhead: ?docx.docx_writer.LetterheadImage = null;
        var letterhead_data: ?[]u8 = null;
        defer if (letterhead_data) |ld| allocator.free(ld);

        if (result.frontmatter.letterhead) |lh_path| {
            // Resolve relative to markdown file's directory. Sandboxed by
            // default (H1): reject absolute/`..`, realpath-verify under
            // base_dir. --allow-absolute-images restores legacy passthrough.
            const full_lh_path = if (parsed.allow_absolute_images)
                (if (lh_path.len > 0 and lh_path[0] == '/')
                    allocator.dupe(u8, lh_path) catch null
                else if (base_dir) |dir|
                    std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, lh_path }) catch null
                else
                    allocator.dupe(u8, lh_path) catch null)
            else
                resolveSafeImagePath(allocator, base_dir, lh_path);

            if (full_lh_path) |flp| {
                defer allocator.free(flp);
                if (readFileContents(allocator, flp)) |data| {
                    letterhead_data = data;
                    const ext = if (std.mem.lastIndexOfScalar(u8, lh_path, '.')) |dot|
                        lh_path[dot + 1 ..]
                    else
                        "png";
                    letterhead = .{ .data = data, .extension = ext };
                    std.debug.print("Letterhead: {s}\n", .{lh_path});
                } else {
                    std.debug.print("Warning: could not load letterhead '{s}'\n", .{lh_path});
                }
            }
        }

        var options = docx.docx_writer.DocxWriterOptions{
            .title = result.frontmatter.title orelse parsed.title orelse "",
            .author = result.frontmatter.author orelse parsed.author orelse "",
            .description = result.frontmatter.description orelse parsed.description orelse "",
            .date = result.frontmatter.date orelse parsed.date orelse "",
            .letterhead = letterhead,
        };
        // Page settings: a flag beats the same key in the frontmatter.
        if (result.frontmatter.layout.overlay(parsed.layout).applyTo(&options)) |problem| {
            report("Error: {s}\n", .{problem});
            std.process.exit(1);
        }

        const docx_bytes = docx.docx_writer.generateDocx(allocator, &result.document, options) catch |err| {
            report("Error generating DOCX: {}\n", .{err});
            std.process.exit(1);
        };
        defer allocator.free(docx_bytes);

        // Determine output path: explicit -o, or input.md → input.docx
        const out_path = parsed.output_path orelse blk: {
            const stem = if (std.mem.endsWith(u8, parsed.file_path, ".md"))
                parsed.file_path[0 .. parsed.file_path.len - 3]
            else
                parsed.file_path;
            break :blk std.fmt.allocPrint(allocator, "{s}.docx", .{stem}) catch {
                report("Error: out of memory\n", .{});
                std.process.exit(1);
            };
        };

        if (!writeFileChecked(allocator, out_path, docx_bytes)) std.process.exit(1);
        std.debug.print("Generated: {s} ({d} bytes)\n", .{ out_path, docx_bytes.len });
        return;
    }

    // Detect plain text / markdown files — read directly, chunk or pass through
    const is_text = std.mem.endsWith(u8, parsed.file_path, ".md") or
        std.mem.endsWith(u8, parsed.file_path, ".MD") or
        std.mem.endsWith(u8, parsed.file_path, ".markdown") or
        std.mem.endsWith(u8, parsed.file_path, ".txt") or
        std.mem.endsWith(u8, parsed.file_path, ".TXT") or
        std.mem.endsWith(u8, parsed.file_path, ".mdx") or
        std.mem.endsWith(u8, parsed.file_path, ".MDX");

    if (is_text) {
        // Read file content
        const text = blk: {
            const path_z = allocator.allocSentinel(u8, parsed.file_path.len, 0) catch {
                report("Error: out of memory\n", .{});
                return;
            };
            defer allocator.free(path_z);
            @memcpy(path_z, parsed.file_path);

            const fp = fopen(path_z.ptr, "rb") orelse {
                report("Error opening '{s}'\n", .{parsed.file_path});
                return;
            };
            defer _ = fclose(fp);

            _ = fseek(fp, 0, 2);
            const size = ftell(fp);
            if (size <= 0) {
                report("Error: file is empty\n", .{});
                return;
            }
            _ = fseek(fp, 0, 0);

            const buf = allocator.alloc(u8, @intCast(size)) catch {
                report("Error: out of memory\n", .{});
                return;
            };
            const n = fread(buf.ptr, 1, @intCast(size), fp);
            if (n != @as(usize, @intCast(size))) {
                allocator.free(buf);
                report("Error: read failed\n", .{});
                return;
            }
            break :blk buf;
        };
        defer allocator.free(text);

        if (parsed.info_only) {
            // Just show word/byte count
            var word_count: u32 = 0;
            var in_word = false;
            for (text) |c| {
                if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                    if (in_word) word_count += 1;
                    in_word = false;
                } else {
                    in_word = true;
                }
            }
            if (in_word) word_count += 1;
            std.debug.print("Text: {s}\n  Bytes: {d}\n  Words: {d}\n", .{
                parsed.file_path, text.len, word_count,
            });
            return;
        }

        if (parsed.chunk_mode) {
            processChunking(allocator, text, parsed);
        } else if (parsed.output_path) |path| {
            writeToFile(allocator, path, text);
        } else {
            writeToStdout(text);
        }
        return;
    }

    // Detect PDF files — extract text, optionally chunk
    const is_pdf = std.mem.endsWith(u8, parsed.file_path, ".pdf") or
        std.mem.endsWith(u8, parsed.file_path, ".PDF");

    if (is_pdf) {
        var pdf_result = docx.pdf.extractPdf(allocator, parsed.file_path) catch |err| {
            report("Error extracting PDF: {}\n", .{err});
            std.debug.print("  Requires 'pdftotext' (poppler) or 'mutool' (mupdf) on PATH\n", .{});
            return;
        };
        defer pdf_result.deinit();

        if (parsed.info_only) {
            std.debug.print("PDF: {s}\n  Pages: {d}\n  Text: {d} bytes\n  Method: {s}\n", .{
                parsed.file_path, pdf_result.page_count, pdf_result.text.len, pdf_result.method,
            });
            return;
        }

        // Convert to markdown
        const md = docx.pdf.textToMarkdown(allocator, pdf_result.text) catch |err| {
            report("Error converting to markdown: {}\n", .{err});
            return;
        };
        defer allocator.free(md);

        if (parsed.chunk_mode) {
            processChunking(allocator, md, parsed);
        } else if (parsed.output_path) |path| {
            writeToFile(allocator, path, md);
        } else {
            writeToStdout(md);
        }
        return;
    }

    // Open DOCX/XLSX file
    var archive = docx.zip.ZipArchive.open(allocator, parsed.file_path) catch |err| {
        report("Error opening '{s}': {}\n", .{ parsed.file_path, err });
        return;
    };
    defer archive.close();

    // --list: show all files in the DOCX ZIP
    if (parsed.list_only) {
        std.debug.print("Files in '{s}':\n", .{parsed.file_path});
        for (archive.entries) |entry| {
            std.debug.print("  {s}  ({d} bytes, method={d})\n", .{
                entry.filename,
                entry.uncompressed_size,
                entry.compression_method,
            });
        }
        return;
    }

    // Detect XLSX files and route to spreadsheet parser
    const is_xlsx = std.mem.endsWith(u8, parsed.file_path, ".xlsx") or
        std.mem.endsWith(u8, parsed.file_path, ".XLSX");

    if (is_xlsx) {
        var workbook = docx.xlsx.parseXlsx(allocator, &archive) catch |err| {
            report("Error parsing XLSX: {}\n", .{err});
            return;
        };
        defer workbook.deinit();

        if (parsed.info_only) {
            std.debug.print("Workbook: {d} sheet(s)\n", .{workbook.sheets.len});
            for (workbook.sheets, 0..) |sheet, i| {
                std.debug.print("  Sheet {d}: \"{s}\" ({d} cells, {d} cols × {d} rows)\n", .{
                    i + 1, sheet.name, sheet.cells.len, sheet.max_col + 1, sheet.max_row,
                });
            }
            return;
        }

        // Output each sheet
        for (workbook.sheets, 0..) |*sheet, i| {
            if (workbook.sheets.len > 1) {
                const header = std.fmt.allocPrint(allocator, "# {s}\n\n", .{sheet.name}) catch {
                    outOfMemory();
                    continue;
                };
                defer allocator.free(header);
                writeToStdout(header);
            }

            // Default: CSV output. Use --markdown for markdown table format.
            const output = (if (parsed.markdown_mode)
                docx.xlsx.sheetToMarkdown(allocator, sheet)
            else
                docx.xlsx.sheetToCsv(allocator, sheet)) catch |err| {
                report("Error writing sheet {d}: {}\n", .{ i + 1, err });
                continue;
            };
            defer allocator.free(output);

            if (parsed.output_path) |path| {
                if (workbook.sheets.len > 1) {
                    const sheet_path = std.fmt.allocPrint(allocator, "{s}_sheet{d}.csv", .{ path, i + 1 }) catch {
                        outOfMemory();
                        continue;
                    };
                    defer allocator.free(sheet_path);
                    writeToFile(allocator, sheet_path, output);
                } else {
                    writeToFile(allocator, path, output);
                }
            } else {
                writeToStdout(output);
            }
        }
        return;
    }

    // Parse DOCX document
    var doc = docx.parseDocument(allocator, &archive) catch |err| {
        report("Error parsing DOCX: {}\n", .{err});
        return;
    };
    defer doc.deinit();

    // --info: show document structure
    if (parsed.info_only) {
        const info = docx.printDocumentInfo(allocator, &doc) catch |err| {
            report("Error generating info: {}\n", .{err});
            return;
        };
        defer allocator.free(info);
        writeToStdout(info);
        return;
    }

    // Default: convert to MDX
    var result = docx.mdx.generateMdx(allocator, &doc, .{
        .title = parsed.title orelse "",
        .description = parsed.description orelse "",
        .author = parsed.author orelse "",
        .date = parsed.date orelse "",
        .slug = parsed.slug orelse "",
        .marks = parsed.marks,
    }) catch |err| {
        report("Error generating MDX: {}\n", .{err});
        return;
    };
    defer result.deinit();

    const has_images = result.images.len > 0;

    if (parsed.output_path) |path| {
        if (has_images) {
            writeOutputFolder(allocator, path, result.mdx, result.images, &doc);
        } else {
            writeToFile(allocator, path, result.mdx);
        }
    } else {
        if (has_images) {
            std.debug.print("Note: {d} image(s) found. Use -o <path> to extract them.\n", .{result.images.len});
        }
        writeToStdout(result.mdx);
    }
}

fn writeOutputFolder(
    allocator: std.mem.Allocator,
    output_path: []const u8,
    mdx_data: []const u8,
    images: []const docx.mdx.ImageRef,
    doc: *const docx.Document,
) void {
    // Determine folder path and MDX filename
    // If output_path ends in .mdx, use parent dir as folder, filename as MDX name
    // Otherwise, treat output_path as folder name, use "post.mdx" as default
    var folder_path: []const u8 = undefined;
    var mdx_filename: []const u8 = undefined;

    if (std.mem.endsWith(u8, output_path, ".mdx") or std.mem.endsWith(u8, output_path, ".md")) {
        // e.g. "/tmp/my-post.mdx" -> folder="/tmp/my-post", mdx="my-post.mdx"
        if (std.mem.lastIndexOfScalar(u8, output_path, '/')) |slash| {
            // Get the basename without extension for folder
            const basename = output_path[slash + 1 ..];
            const stem = if (std.mem.lastIndexOfScalar(u8, basename, '.')) |dot|
                basename[0..dot]
            else
                basename;

            // Folder = parent/stem
            const parent = output_path[0..slash];
            folder_path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, stem }) catch {
                report("Error: out of memory\n", .{});
                return;
            };
            mdx_filename = basename;
        } else {
            // No slash — current dir
            const stem = if (std.mem.lastIndexOfScalar(u8, output_path, '.')) |dot|
                output_path[0..dot]
            else
                output_path;
            folder_path = allocator.dupe(u8, stem) catch return outOfMemory();
            mdx_filename = output_path;
        }
    } else {
        // Treat as folder name
        folder_path = allocator.dupe(u8, output_path) catch return outOfMemory();
        mdx_filename = "post.mdx";
    }
    defer allocator.free(folder_path);

    // Create folder
    mkdirZ(allocator, folder_path);

    // Create images/ subfolder
    const images_dir = std.fmt.allocPrint(allocator, "{s}/images", .{folder_path}) catch return outOfMemory();
    defer allocator.free(images_dir);
    mkdirZ(allocator, images_dir);

    // Write MDX file
    const mdx_path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder_path, mdx_filename }) catch return outOfMemory();
    defer allocator.free(mdx_path);
    writeToFile(allocator, mdx_path, mdx_data);

    // Extract and write images
    var written_count: usize = 0;
    for (images) |img_ref| {
        // Find the media data for this image
        const media_data = findMediaData(doc, img_ref.media_name) orelse {
            std.debug.print("  Warning: image '{s}' not found in media files\n", .{img_ref.media_name});
            continue;
        };

        const img_path = std.fmt.allocPrint(allocator, "{s}/images/{s}", .{ folder_path, img_ref.filename }) catch {
            outOfMemory();
            continue;
        };
        defer allocator.free(img_path);

        writeToFile(allocator, img_path, media_data);
        written_count += 1;
    }

    std.debug.print("Output folder: {s}/\n", .{folder_path});
    std.debug.print("  {s} ({d} bytes)\n", .{ mdx_filename, mdx_data.len });
    if (written_count > 0) {
        std.debug.print("  images/ ({d} file(s))\n", .{written_count});
        for (images) |img_ref| {
            std.debug.print("    {s}\n", .{img_ref.filename});
        }
    }
}

fn findMediaData(doc: *const docx.Document, media_name: []const u8) ?[]const u8 {
    for (doc.media) |media| {
        if (docx.mediaNameMatches(media.name, media_name)) return media.data;
    }
    return null;
}

fn mkdirZ(allocator: std.mem.Allocator, path: []const u8) void {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch return outOfMemory();
    defer allocator.free(path_z);
    @memcpy(path_z, path);
    _ = mkdir(path_z.ptr, 0o755);
}

fn processChunking(allocator: std.mem.Allocator, markdown: []const u8, parsed: Args) void {
    const source = std.fs.path.basename(parsed.file_path);

    // Build chunker config, overriding defaults with any CLI flags
    var config = docx.chunker.ChunkConfig{};
    if (parsed.chunk_target_words) |tw| config.target_words = tw;
    if (parsed.chunk_min_words) |mw| config.min_words = mw;
    if (parsed.chunk_max_words) |mw| config.max_words = mw;

    var result = docx.chunker.chunkDocument(allocator, markdown, source, config) catch |err| {
        report("Error chunking: {}\n", .{err});
        return;
    };
    defer result.deinit();

    std.debug.print("Chunked '{s}': {d} chunks, {d} total words\n", .{
        source, result.chunks.len, result.total_words,
    });

    if (parsed.output_path) |out_dir| {
        // Create output directory with chunk files
        // Create output directory
        {
            const dir_z = allocator.allocSentinel(u8, out_dir.len, 0) catch return outOfMemory();
            defer allocator.free(dir_z);
            @memcpy(dir_z, out_dir);
            _ = mkdir(dir_z.ptr, 0o755);
        }

        // Write index.md
        const index = result.generateIndex(allocator) catch return outOfMemory();
        defer allocator.free(index);
        const index_path = std.fmt.allocPrint(allocator, "{s}/index.md", .{out_dir}) catch return outOfMemory();
        defer allocator.free(index_path);
        writeToFile(allocator, index_path, index);

        // Write each chunk
        for (result.chunks, 0..) |chunk, i| {
            const chunk_md = result.generateChunkMd(allocator, i) catch {
                outOfMemory();
                continue;
            };
            defer allocator.free(chunk_md);
            const fname = docx.chunker.chunkFilename(allocator, chunk.index, chunk.title) catch {
                outOfMemory();
                continue;
            };
            defer allocator.free(fname);
            const chunk_path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ out_dir, fname }) catch {
                outOfMemory();
                continue;
            };
            defer allocator.free(chunk_path);
            writeToFile(allocator, chunk_path, chunk_md);
        }

        std.debug.print("  Written to: {s}/\n", .{out_dir});
    } else {
        // Stdout: write index then all chunks
        const index = result.generateIndex(allocator) catch return outOfMemory();
        defer allocator.free(index);
        writeToStdout(index);

        for (result.chunks, 0..) |_, i| {
            const chunk_md = result.generateChunkMd(allocator, i) catch {
                outOfMemory();
                continue;
            };
            defer allocator.free(chunk_md);
            writeToStdout(chunk_md);
        }
    }
}

fn writeDir(allocator: std.mem.Allocator, path: []const u8) void {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch return outOfMemory();
    defer allocator.free(path_z);
    @memcpy(path_z, path);
    _ = mkdir(path_z.ptr, 0o755);
}

fn writeToFile(allocator: std.mem.Allocator, path: []const u8, data: []const u8) void {
    if (!writeFileChecked(allocator, path, data)) fail();
}

/// Writes `data` to `path`; false, with the reason printed, when the file
/// could not be opened or every byte did not reach it.
fn writeFileChecked(allocator: std.mem.Allocator, path: []const u8, data: []const u8) bool {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch {
        report("Error: out of memory\n", .{});
        return false;
    };
    defer allocator.free(path_z);
    @memcpy(path_z, path);

    const f = std.c.fopen(path_z.ptr, "wb") orelse {
        report("Error: cannot open '{s}' for writing\n", .{path});
        return false;
    };
    const written = std.c.fwrite(data.ptr, 1, data.len, f);
    const closed = std.c.fclose(f);
    if (written != data.len or closed != 0) {
        report("Error: could not write all of '{s}'\n", .{path});
        return false;
    }
    return true;
}

fn writeToStdout(data: []const u8) void {
    const stdout = fdopen(1, "wb") orelse {
        report("Error: cannot open stdout\n", .{});
        return;
    };
    const written = std.c.fwrite(data.ptr, 1, data.len, stdout);
    if (written != data.len or fflush(stdout) != 0) report("Error: could not write all of the output\n", .{});
}

/// Read an entire file into memory using libc (same pattern as existing code).
fn readFileContents(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch return null;
    defer allocator.free(path_z);
    @memcpy(path_z, path);

    const fp = fopen(path_z.ptr, "rb") orelse {
        std.debug.print("Error opening '{s}'\n", .{path});
        return null;
    };
    defer _ = fclose(fp);

    _ = fseek(fp, 0, 2); // SEEK_END
    const size = ftell(fp);
    if (size <= 0) {
        report("Error: file is empty or unreadable\n", .{});
        return null;
    }
    _ = fseek(fp, 0, 0); // SEEK_SET

    const buf = allocator.alloc(u8, @intCast(size)) catch return null;
    const n = fread(buf.ptr, 1, @intCast(size), fp);
    if (n != @as(usize, @intCast(size))) {
        allocator.free(buf);
        return null;
    }
    return buf;
}

/// Extract the directory portion of a file path (everything before the last /).
fn extractDirectory(path: []const u8) ?[]const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |pos| {
        return path[0 .. pos + 1];
    }
    return null;
}

/// Safely resolve a user-supplied image/letterhead path (from markdown source
/// or frontmatter) to an on-disk file confined under `base_dir`.
///
/// Security (H1 — local file inclusion via CLI): the markdown may come from an
/// untrusted uploader when a service wraps `zig-docx …--to-docx`. Without this
/// guard `![x](/etc/passwd)` or `![x](../../secret)` would embed arbitrary
/// server files into the output .docx. We therefore:
///   - reject NUL bytes (C-string truncation),
///   - reject absolute paths,
///   - reject any `..` path segment,
///   - realpath-canonicalize the result and require it to remain under the
///     canonical `base_dir` (this also defeats symlink escapes).
/// Returns an owned, canonical absolute path on success, or null on rejection.
/// The FFI surface never calls this — CLI-only.
fn resolveSafeImagePath(
    allocator: std.mem.Allocator,
    base_dir: ?[]const u8,
    rel_path: []const u8,
) ?[]u8 {
    // Reject NUL bytes anywhere in the path.
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return null;
    // Reject absolute paths.
    if (rel_path.len == 0) return null;
    if (rel_path[0] == '/') return null;
    // Reject any `..` path segment (defends against lexical traversal).
    var seg_it = std.mem.splitScalar(u8, rel_path, '/');
    while (seg_it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return null;
    }

    // Canonicalize the base directory (cwd when the source has no dir part).
    const base = if (base_dir) |d| (if (d.len == 0) "." else d) else ".";
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const canon_base = realpathInto(allocator, base, &base_buf) orelse return null;

    // Build the candidate path and canonicalize it (requires it to exist —
    // which it must to be readable anyway).
    const full = std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, rel_path }) catch return null;
    defer allocator.free(full);
    var full_buf: [std.fs.max_path_bytes]u8 = undefined;
    const canon_full = realpathInto(allocator, full, &full_buf) orelse return null;

    // Require the resolved file to live strictly under the canonical base dir.
    if (!std.mem.startsWith(u8, canon_full, canon_base)) return null;
    const is_root = std.mem.eql(u8, canon_base, "/");
    if (!is_root) {
        // Must be a proper descendant: base + "/" + something.
        if (canon_full.len <= canon_base.len) return null;
        if (canon_full[canon_base.len] != '/') return null;
    }

    return allocator.dupe(u8, canon_full) catch null;
}

/// Walk the document elements and resolve image paths to actual image data.
/// Runs with image_rel_id set to a file path get their images loaded and
/// registered in the document's media array + relationship ID updated.
fn resolveImages(allocator: std.mem.Allocator, doc: *docx.Document, base_dir: ?[]const u8, allow_absolute: bool) void {
    var media_list: std.ArrayListUnmanaged(docx.MediaFile) = .empty;
    // The media name of each path that was read.
    var loaded: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var paths = loaded.keyIterator();
        while (paths.next()) |path| allocator.free(path.*);
        loaded.deinit(allocator);
    }

    for (doc.elements) |*elem| {
        switch (elem.*) {
            .paragraph => |*p| resolveImageRuns(allocator, p.runs, base_dir, &media_list, &loaded, allow_absolute),
            .table => |*t| {
                for (t.rows) |row| {
                    for (row.cells) |cell| {
                        for (cell.paragraphs) |*cp| {
                            resolveImageRuns(allocator, cp.runs, base_dir, &media_list, &loaded, allow_absolute);
                        }
                    }
                }
            },
        }
    }

    if (media_list.items.len > 0) {
        doc.media = media_list.toOwnedSlice(allocator) catch &[_]docx.MediaFile{};
    }
}

fn resolveImageRuns(
    allocator: std.mem.Allocator,
    runs: []docx.Run,
    base_dir: ?[]const u8,
    media_list: *std.ArrayListUnmanaged(docx.MediaFile),
    loaded: *std.StringHashMapUnmanaged([]const u8),
    allow_absolute: bool,
) void {
    for (runs) |*run| {
        const img_path = run.image_rel_id orelse continue;
        if (loaded.get(img_path)) |media_name| {
            run.image_rel_id = allocator.dupe(u8, media_name) catch return outOfMemory();
            allocator.free(img_path);
            continue;
        }

        // Resolve the on-disk path. By default (secure), confine it under
        // base_dir via resolveSafeImagePath; only the explicit
        // --allow-absolute-images opt-out restores the legacy passthrough.
        const full_path = if (allow_absolute)
            (if (img_path.len > 0 and img_path[0] == '/')
                allocator.dupe(u8, img_path) catch continue
            else if (base_dir) |dir|
                std.fmt.allocPrint(allocator, "{s}{s}", .{ dir, img_path }) catch continue
            else
                allocator.dupe(u8, img_path) catch continue)
        else
            resolveSafeImagePath(allocator, base_dir, img_path) orelse {
                std.debug.print("Warning: rejected unsafe image path '{s}' (use --allow-absolute-images for trusted local files)\n", .{img_path});
                allocator.free(img_path);
                run.image_rel_id = null;
                continue;
            };
        defer allocator.free(full_path);

        // Load image data
        const data = readFileContents(allocator, full_path) orelse {
            std.debug.print("Warning: could not load image '{s}'\n", .{img_path});
            // Clear the image_rel_id so writer skips it
            allocator.free(img_path);
            run.image_rel_id = null;
            continue;
        };

        // Determine extension
        const ext = if (std.mem.lastIndexOfScalar(u8, img_path, '.')) |dot|
            img_path[dot + 1 ..]
        else
            "png";

        const media_name = std.fmt.allocPrint(allocator, "image{d}.{s}", .{ media_list.items.len + 1, ext }) catch return outOfMemory();
        const rel_id = allocator.dupe(u8, media_name) catch return outOfMemory();
        media_list.append(allocator, .{ .name = media_name, .data = data }) catch return outOfMemory();
        // The docx_writer.ImageCollector assigns the actual rIds.
        run.image_rel_id = rel_id;
        loaded.put(allocator, img_path, media_name) catch return outOfMemory();
    }
}

const Args = struct {
    file_path: []const u8 = "",
    output_path: ?[]const u8 = null,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    author: ?[]const u8 = null,
    date: ?[]const u8 = null,
    slug: ?[]const u8 = null,
    list_only: bool = false,
    info_only: bool = false,
    folder_mode: bool = false,
    markdown_mode: bool = false,
    chunk_mode: bool = false,
    anthropic_mode: bool = false,
    claude_code_mode: bool = false,
    to_docx: bool = false, // MD → DOCX conversion
    fra_mode: bool = false, // JSON → FRA DOCX conversion
    redline_mode: bool = false, // --redline: sheet JSON → DOCX
    compare_path: ?[]const u8 = null, // --compare <after.docx>: the input is the before
    options_path: ?[]const u8 = null, // --options <sheet.json> for --compare
    tracked: bool = false, // --tracked: Word tracked changes instead of colours
    marks: bool = false, // --marks: DOCX → Markdown keeps colours as spans and CriticMarkup
    // Security: by default, image/letterhead paths are sandboxed to the
    // markdown file's directory (absolute paths and `..` traversal rejected,
    // symlink escapes caught via realpath). Opt out only for trusted local use.
    allow_absolute_images: bool = false,
    // --to-docx page settings: --style, --paper, --landscape/--portrait,
    // --margin, --header, --footer, --page-numbers, --lang. Checked when
    // applied, over the same keys from the frontmatter.
    layout: docx.docx_writer.LayoutSettings = .{},
    only_project: ?[]const u8 = null,
    // Chunker config (only used when --chunk is set)
    chunk_target_words: ?u32 = null,
    chunk_min_words: ?u32 = null,
    chunk_max_words: ?u32 = null,
};

fn parseArgs(args: []const []const u8) ?Args {
    var result = Args{};
    var got_file = false;

    var i: usize = 1; // skip program name
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--list") or std.mem.eql(u8, arg, "-l")) {
            result.list_only = true;
        } else if (std.mem.eql(u8, arg, "--info") or std.mem.eql(u8, arg, "-i")) {
            result.info_only = true;
        } else if (std.mem.eql(u8, arg, "--markdown") or std.mem.eql(u8, arg, "--md") or std.mem.eql(u8, arg, "-m")) {
            result.markdown_mode = true;
        } else if (std.mem.eql(u8, arg, "--chunk") or std.mem.eql(u8, arg, "-c")) {
            result.chunk_mode = true;
        } else if (std.mem.eql(u8, arg, "--chunk-target-words")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --chunk-target-words requires a value\n", .{});
                return null;
            }
            result.chunk_target_words = std.fmt.parseInt(u32, args[i], 10) catch {
                report("Error: --chunk-target-words must be a positive integer\n", .{});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--chunk-min-words")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --chunk-min-words requires a value\n", .{});
                return null;
            }
            result.chunk_min_words = std.fmt.parseInt(u32, args[i], 10) catch {
                report("Error: --chunk-min-words must be a positive integer\n", .{});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--chunk-max-words")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --chunk-max-words requires a value\n", .{});
                return null;
            }
            result.chunk_max_words = std.fmt.parseInt(u32, args[i], 10) catch {
                report("Error: --chunk-max-words must be a positive integer\n", .{});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--anthropic") or std.mem.eql(u8, arg, "--claude")) {
            result.anthropic_mode = true;
        } else if (std.mem.eql(u8, arg, "--claude-code")) {
            result.claude_code_mode = true;
        } else if (std.mem.eql(u8, arg, "--to-docx")) {
            result.to_docx = true;
        } else if (std.mem.eql(u8, arg, "--fra")) {
            result.fra_mode = true;
        } else if (std.mem.eql(u8, arg, "--redline")) {
            result.redline_mode = true;
        } else if (std.mem.eql(u8, arg, "--tracked")) {
            result.tracked = true;
        } else if (std.mem.eql(u8, arg, "--marks")) {
            result.marks = true;
        } else if (std.mem.eql(u8, arg, "--compare") or std.mem.eql(u8, arg, "--options")) {
            i += 1;
            if (i >= args.len) {
                report("Error: {s} requires a file path\n", .{arg});
                return null;
            }
            if (std.mem.eql(u8, arg, "--compare")) result.compare_path = args[i] else result.options_path = args[i];
        } else if (std.mem.eql(u8, arg, "--allow-absolute-images")) {
            result.allow_absolute_images = true;
        } else if (std.mem.eql(u8, arg, "--style")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --style requires a value (default, minutes, sheet, letter)\n", .{});
                return null;
            }
            if (docx.docx_writer.DocumentStyle.fromName(args[i]) == null) {
                report("Error: unknown style '{s}'. Use: default, minutes, sheet, letter\n", .{args[i]});
                return null;
            }
            result.layout.style = args[i];
        } else if (std.mem.eql(u8, arg, "--landscape")) {
            result.layout.orientation = "landscape";
        } else if (std.mem.eql(u8, arg, "--portrait")) {
            result.layout.orientation = "portrait";
        } else if (std.mem.eql(u8, arg, "--page-numbers")) {
            result.layout.page_numbers = "true";
        } else if (layoutValueFlag(&result.layout, arg)) |slot| {
            i += 1;
            if (i >= args.len) {
                report("Error: {s} requires a value\n", .{arg});
                return null;
            }
            slot.* = args[i];
        } else if (std.mem.eql(u8, arg, "--only-project")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --only-project requires a value\n", .{});
                return null;
            }
            result.only_project = args[i];
        } else if (std.mem.eql(u8, arg, "--title")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --title requires a value\n", .{});
                return null;
            }
            result.title = args[i];
        } else if (std.mem.eql(u8, arg, "--description")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --description requires a value\n", .{});
                return null;
            }
            result.description = args[i];
        } else if (std.mem.eql(u8, arg, "--author")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --author requires a value\n", .{});
                return null;
            }
            result.author = args[i];
        } else if (std.mem.eql(u8, arg, "--date")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --date requires a value\n", .{});
                return null;
            }
            result.date = args[i];
        } else if (std.mem.eql(u8, arg, "--slug")) {
            i += 1;
            if (i >= args.len) {
                report("Error: --slug requires a value\n", .{});
                return null;
            }
            result.slug = args[i];
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) {
                report("Error: -o requires a file path\n", .{});
                return null;
            }
            result.output_path = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            result.file_path = arg;
            got_file = true;
        } else {
            std.debug.print("Unknown option: {s}\n", .{arg});
            return null;
        }
    }

    if (!got_file) {
        report("Error: No input file specified\n\n", .{});
        printHelp();
        return null;
    }

    // Detect folder mode: path ends with / or doesn't end with .docx
    if (std.mem.endsWith(u8, result.file_path, "/") or
        (!std.mem.endsWith(u8, result.file_path, ".docx") and
            !std.mem.endsWith(u8, result.file_path, ".DOCX") and
            isDirectory(result.file_path)))
    {
        result.folder_mode = true;
    }

    return result;
}

/// The setting a value-taking page flag (`--paper a4`) writes, or null when
/// `arg` is not one.
fn layoutValueFlag(layout: *docx.docx_writer.LayoutSettings, arg: []const u8) ?*?[]const u8 {
    if (std.mem.eql(u8, arg, "--paper")) return &layout.paper;
    if (std.mem.eql(u8, arg, "--orientation")) return &layout.orientation;
    if (std.mem.eql(u8, arg, "--margin")) return &layout.margin;
    if (std.mem.eql(u8, arg, "--header")) return &layout.header;
    if (std.mem.eql(u8, arg, "--footer")) return &layout.footer;
    if (std.mem.eql(u8, arg, "--lang")) return &layout.lang;
    return null;
}

/// --redline / --compare: write a redline sheet .docx.
fn runRedline(allocator: std.mem.Allocator, parsed: Args) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const redline = docx.redline;

    var sheet: redline.Sheet = .{};
    if (parsed.compare_path) |after_path| {
        const before = readFileContents(arena, parsed.file_path) orelse return fail();
        const after = readFileContents(arena, after_path) orelse return fail();
        var options: redline.Sheet = .{};
        if (parsed.options_path) |op| {
            const json = readFileContents(arena, op) orelse return fail();
            options = redline.parseOptionsJson(arena, json) catch |err| {
                report("Error in {s}: {s}\n", .{ op, @errorName(err) });
                return;
            };
        }
        sheet = redline.compareDocx(arena, before, after, options) catch |err| {
            report("Error comparing {s} with {s}: {s}\n", .{ parsed.file_path, after_path, @errorName(err) });
            return;
        };
    } else {
        const json = readFileContents(arena, parsed.file_path) orelse return fail();
        sheet = redline.parseJson(arena, json) catch |err| {
            report("Error in {s}: {s}\n", .{ parsed.file_path, @errorName(err) });
            return;
        };
    }
    if (parsed.tracked) sheet.mode = .tracked;
    if (parsed.title) |t| sheet.title = t;
    if (parsed.author) |a| sheet.author = a;
    if (parsed.date) |d| sheet.date = redline.normalizeDate(arena, d) catch {
        report("Error: --date must be YYYY-MM-DD or an ISO 8601 timestamp\n", .{});
        return;
    };

    const bytes = redline.generate(arena, &sheet) catch |err| {
        report("Error generating the redline: {s}\n", .{@errorName(err)});
        return;
    };

    const out_path = parsed.output_path orelse blk: {
        const path = parsed.file_path;
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse path.len;
        const suffix = if (parsed.compare_path != null) "-redline.docx" else ".docx";
        break :blk std.fmt.allocPrint(arena, "{s}{s}", .{ path[0..dot], suffix }) catch return outOfMemory();
    };
    var items: usize = 0;
    for (sheet.groups) |g| items += g.items.len;
    if (!writeFileChecked(allocator, out_path, bytes)) return fail();
    std.debug.print("Generated redline: {s} ({d} items, {d} bytes)\n", .{ out_path, items, bytes.len });
}

fn isDirectory(path: []const u8) bool {
    // Zig 0.16: use std.Io.Dir.cwd().statFile via a thread-local Io handle
    var io_t = std.Io.Threaded.init_single_threaded;
    const io = io_t.io();
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// Process all .docx files in a folder, outputting .mdx files alongside them.
fn processFolderMode(allocator: std.mem.Allocator, parsed: Args) void {
    const dir_path = if (std.mem.endsWith(u8, parsed.file_path, "/"))
        parsed.file_path[0 .. parsed.file_path.len - 1]
    else
        parsed.file_path;

    // Zig 0.16: std.Io.Dir replaces std.fs for directory operations
    var io_t = std.Io.Threaded.init_single_threaded;
    const io = io_t.io();

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch {
        report("Error: cannot open directory '{s}'\n", .{dir_path});
        return;
    };
    defer dir.close(io);

    var count: u32 = 0;
    var success: u32 = 0;

    var iter = dir.iterate();
    while (iter.next(io) catch |err| {
        report("Error reading directory '{s}': {}\n", .{ dir_path, err });
        return;
    }) |entry| {
        const name = entry.name;
        if (!std.mem.endsWith(u8, name, ".docx") and !std.mem.endsWith(u8, name, ".DOCX")) continue;

        count += 1;

        // Build full path: dir/file.docx
        const full_path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, name }) catch return outOfMemory();
        defer allocator.free(full_path);

        // Output path: dir/file.mdx (replace .docx with .mdx)
        const stem = name[0 .. name.len - 5]; // strip .docx
        const out_path = std.fmt.allocPrint(allocator, "{s}/{s}.mdx", .{ dir_path, stem }) catch return outOfMemory();
        defer allocator.free(out_path);

        std.debug.print("[{d}] {s} → {s}.mdx ... ", .{ count, name, stem });

        if (processSingleFile(allocator, full_path, out_path, parsed)) {
            success += 1;
            std.debug.print("OK\n", .{});
        } else {
            report("FAILED\n", .{});
        }
    }

    if (count == 0) {
        std.debug.print("No .docx files found in '{s}'\n", .{dir_path});
    } else {
        std.debug.print("\n{d}/{d} files converted\n", .{ success, count });
    }
}

/// Process a single .docx file to .mdx. Returns true on success.
fn processSingleFile(allocator: std.mem.Allocator, input_path: []const u8, output_path: []const u8, parsed: Args) bool {
    var archive = docx.zip.ZipArchive.open(allocator, input_path) catch return false;
    defer archive.close();

    var doc = docx.parseDocument(allocator, &archive) catch return false;
    defer doc.deinit();

    var result = docx.mdx.generateMdx(allocator, &doc, .{
        .title = parsed.title orelse "",
        .description = parsed.description orelse "",
        .author = parsed.author orelse "",
        .date = parsed.date orelse "",
        .slug = parsed.slug orelse "",
        .marks = parsed.marks,
    }) catch return false;
    defer result.deinit();

    if (result.images.len > 0) {
        writeOutputFolder(allocator, output_path, result.mdx, result.images, &doc);
    } else {
        writeToFile(allocator, output_path, result.mdx);
    }

    return true;
}

fn printHelp() void {
    const help =
        \\zig-docx - Universal document converter, generator, and chunker
        \\
        \\Conversions:
        \\  DOCX            →  MDX (Markdown + YAML frontmatter, images extracted)
        \\  Markdown        →  DOCX (letterhead, page settings, four style presets)
        \\  PDF             →  Markdown (via pdftotext/mutool)
        \\  XLSX            →  CSV or Markdown table
        \\  Anthropic JSON  →  Per-conversation markdown + extracted artifacts
        \\  Claude Code JSONL → Per-session markdown
        \\  FRA JSON        →  DOCX (Fire Risk Assessment generator)
        \\  MD / TXT / MDX  →  Chunked markdown (RAG-ready, hash-linked)
        \\
        \\Usage:
        \\  zig-docx <file> [options]
        \\  zig-docx <folder/>              Batch mode (DOCX only)
        \\
        \\Mode flags:
        \\  (default)             Convert to appropriate output format for the input
        \\  --info, -i            Show document structure / stats only
        \\  --list, -l            List files in ZIP archive (DOCX/XLSX)
        \\  --chunk, -c           Chunk markdown output with hash-linked navigation
        \\  --markdown, --md      XLSX: output markdown table instead of CSV
        \\  --anthropic, --claude JSON: extract Anthropic Claude conversations export
        \\  --claude-code         JSON: extract Claude Code transcript JSONL
        \\  --to-docx             Markdown → DOCX (uses frontmatter for metadata)
        \\  --fra                 JSON → DOCX (Fire Risk Assessment generator)
        \\  --redline             Redline sheet JSON → DOCX (fixes shown before → after)
        \\  --compare <after.docx>  The input .docx against <after.docx> → redline DOCX
        \\
        \\Redline options:
        \\  --tracked                    Word tracked changes (accept/reject) instead of colours
        \\  --options <sheet.json>       Title, key, labels, colours for --compare
        \\  --title / --author / --date  Override the sheet's title, change author, change date
        \\
        \\Output options:
        \\  -o, --output <path>          Write output to file or folder
        \\  --style <name>               --to-docx style preset:
        \\                                 default  Arial 11pt, bold headings, left-aligned
        \\                                 minutes  Arial, justified, bold+underline headings
        \\                                 sheet    Calibri 10pt, no space between paragraphs
        \\                                 letter   Times New Roman 12pt, justified, 1.15 lines,
        \\                                          bold centred headings, A4
        \\  --title "..."                MDX/DOCX frontmatter title
        \\  --description "..."          MDX/DOCX frontmatter description
        \\  --author "..."               MDX/DOCX frontmatter author
        \\  --date "..."                 MDX/DOCX frontmatter date
        \\  --slug "..."                 MDX frontmatter slug
        \\  --marks                      DOCX → MD: keep colours as [text]{color= bg=} and
        \\                               redline runs as {--…--}/{++…++} (Markdown, not MDX)
        \\  --only-project <path>        Claude Code mode: filter to one project dir
        \\
        \\Page settings for --to-docx (each also a frontmatter key of the same name,
        \\e.g. `paper: a4`; a flag beats the frontmatter):
        \\  --paper <a4|letter>          Paper size (US Letter unless the style is letter)
        \\  --landscape, --portrait      Orientation (or --orientation <o>; key: orientation:)
        \\  --margin <length>            All four margins: 25mm, 2.5cm, 1in, 72pt (bare = mm)
        \\  --header "..."               A line at the top right of every page
        \\  --footer "..."               Footer: "Page N of M" left, this text right
        \\  --page-numbers               "Page N of M" footer without text (key: page-numbers: true)
        \\  --lang <en|es>               Language of "Page N of M" ("Página N de M");
        \\                               the letter style also spell-checks in it
        \\
        \\Markdown layout syntax for --to-docx:
        \\  |:---|:---:|---:|             Column alignment; widths follow the separator cells
        \\  {widths=30,70 borders=none}  Line straight after a table: widths and/or no lines
        \\  Text {align=center}          End of a paragraph, heading, list item or quote:
        \\                               left, center, right, justify
        \\
        \\Chunker tuning:
        \\  --chunk-target-words <N>     Target words per chunk          (default 6000)
        \\  --chunk-min-words <N>        Sections under this merge       (default 500)
        \\  --chunk-max-words <N>        Sections over this split        (default 8000)
        \\
        \\  -h, --help                   Show this help
        \\
        \\Examples:
        \\  # DOCX → MDX (auto-extracts title, dumps images to ./images/)
        \\  zig-docx post.docx -o post.mdx --author "Jane Doe"
        \\
        \\  # Markdown → DOCX
        \\  zig-docx quote.md --to-docx -o quote.docx
        \\  zig-docx minutes.md --to-docx --style minutes -o minutes.docx
        \\  zig-docx escrito.md --to-docx --style letter --lang es --page-numbers -o escrito.docx
        \\
        \\  # PDF → chunked RAG-ready markdown
        \\  zig-docx manual.pdf --chunk -o chunks/
        \\
        \\  # XLSX → markdown table (good for piping to AI)
        \\  zig-docx spreadsheet.xlsx --markdown
        \\
        \\  # Anthropic Claude export → per-conversation markdown
        \\  zig-docx conversations.json --anthropic -o chats/
        \\
        \\  # Fire Risk Assessment JSON → DOCX
        \\  zig-docx fra.json --fra -o fire-risk-assessment.docx
        \\
        \\  # Proofreading sheet: removed words red and struck, added words green
        \\  zig-docx fixes.json --redline -o proofread.docx
        \\  zig-docx old.docx --compare new.docx --tracked -o changes.docx
        \\
        \\Library: same conversions are exported as a C/WASM FFI in src/ffi.zig.
        \\         Build: zig build (CLI + .a)  |  zig build dylib  |  zig build wasm
        \\
    ;
    std.debug.print("{s}", .{help});
}
