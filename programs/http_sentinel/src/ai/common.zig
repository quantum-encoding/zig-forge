// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Common types and utilities for AI provider clients
//! Provides unified interfaces across Claude, DeepSeek, Gemini, Grok, and Vertex

const std = @import("std");

/// Unified error set for all AI providers
pub const AIError = error{
    // Authentication errors
    AuthenticationFailed,
    InvalidApiKey,

    // API errors
    ApiRequestFailed,
    InvalidResponse,
    JsonParseError,

    // Rate limiting
    RateLimitExceeded,
    QuotaExceeded,

    // Request errors
    InvalidRequest,
    InvalidModel,
    MaxTokensExceeded,

    // Timeout errors
    RequestTimeout,
    ConnectionTimeout,

    // Provider-specific
    ProviderUnavailable,
    ServiceUnavailable,

    /// The event stream ended before the message did.
    StreamInterrupted,

    // Tool calling
    ToolExecutionFailed,
    MaxTurnsReached,

    // Memory
    OutOfMemory,
};

/// Message role in a conversation
pub const MessageRole = enum {
    user,
    assistant,
    system,
    tool,

    pub fn toString(self: MessageRole) []const u8 {
        return switch (self) {
            .user => "user",
            .assistant => "assistant",
            .system => "system",
            .tool => "tool",
        };
    }
};

/// Content type in a message
pub const ContentType = enum {
    text,
    image,
    tool_use,
    tool_result,
};

/// Image data for vision requests
/// Supports two modes:
///   1. Base64 data URI: set `data` (base64 string) and `media_type`
///   2. Direct URL: set `url` to an HTTPS image URL
pub const ImageInput = struct {
    /// Base64-encoded image data (for data URI mode)
    data: []const u8 = "",
    /// MIME type (e.g., "image/png") — used with data URI mode
    media_type: []const u8 = "image/png",
    /// Direct HTTPS image URL (alternative to base64 data)
    /// When set, `data` and `media_type` are ignored
    url: ?[]const u8 = null,
    /// Optional: allocator if data was allocated
    allocator: ?std.mem.Allocator = null,

    pub fn deinit(self: *ImageInput) void {
        if (self.allocator) |alloc| {
            if (self.url) |u| {
                alloc.free(u);
            } else {
                alloc.free(self.data);
            }
        }
    }

    /// Check if this is a URL-based image (vs base64 data URI)
    pub fn isUrl(self: ImageInput) bool {
        return self.url != null;
    }

    /// Get the URL string for the image_url JSON field
    /// Returns either the direct URL or a data URI
    pub fn toImageUrl(self: ImageInput, allocator: std.mem.Allocator) ![]u8 {
        if (self.url) |u| {
            return allocator.dupe(u8, u);
        }
        return std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ self.media_type, self.data });
    }

    /// Create an ImageInput from a direct URL
    pub fn fromUrl(url: []const u8, allocator: ?std.mem.Allocator) ImageInput {
        return .{ .url = url, .allocator = allocator };
    }

    /// Detect MIME type from file extension
    pub fn mimeTypeFromPath(path: []const u8) []const u8 {
        // Images
        if (std.mem.endsWith(u8, path, ".png")) return "image/png";
        if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return "image/jpeg";
        if (std.mem.endsWith(u8, path, ".gif")) return "image/gif";
        if (std.mem.endsWith(u8, path, ".webp")) return "image/webp";
        if (std.mem.endsWith(u8, path, ".bmp")) return "image/bmp";
        // Documents (Gemini document understanding)
        if (std.mem.endsWith(u8, path, ".pdf")) return "application/pdf";
        if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".htm")) return "text/html";
        if (std.mem.endsWith(u8, path, ".csv")) return "text/csv";
        if (std.mem.endsWith(u8, path, ".xml")) return "text/xml";
        if (std.mem.endsWith(u8, path, ".json")) return "application/json";
        if (std.mem.endsWith(u8, path, ".txt")) return "text/plain";
        if (std.mem.endsWith(u8, path, ".md")) return "text/plain";
        if (std.mem.endsWith(u8, path, ".rtf")) return "text/rtf";
        // Video (Gemini video understanding)
        if (std.mem.endsWith(u8, path, ".mp4")) return "video/mp4";
        if (std.mem.endsWith(u8, path, ".mpeg") or std.mem.endsWith(u8, path, ".mpg")) return "video/mpeg";
        if (std.mem.endsWith(u8, path, ".mov")) return "video/mov";
        if (std.mem.endsWith(u8, path, ".avi")) return "video/avi";
        if (std.mem.endsWith(u8, path, ".flv")) return "video/x-flv";
        if (std.mem.endsWith(u8, path, ".mkv")) return "video/x-matroska";
        if (std.mem.endsWith(u8, path, ".webm")) return "video/webm";
        if (std.mem.endsWith(u8, path, ".wmv")) return "video/x-ms-wmv";
        if (std.mem.endsWith(u8, path, ".3gp")) return "video/3gpp";
        // Audio
        if (std.mem.endsWith(u8, path, ".mp3")) return "audio/mp3";
        if (std.mem.endsWith(u8, path, ".wav")) return "audio/wav";
        if (std.mem.endsWith(u8, path, ".aac")) return "audio/aac";
        if (std.mem.endsWith(u8, path, ".ogg")) return "audio/ogg";
        if (std.mem.endsWith(u8, path, ".flac")) return "audio/flac";
        return "image/png"; // default
    }

    /// Check if a path looks like an HTTPS URL
    pub fn isHttpUrl(path: []const u8) bool {
        return std.mem.startsWith(u8, path, "https://") or std.mem.startsWith(u8, path, "http://");
    }

    /// Check if a path looks like a YouTube URL
    pub fn isYouTubeUrl(path: []const u8) bool {
        return std.mem.startsWith(u8, path, "https://www.youtube.com/") or
            std.mem.startsWith(u8, path, "https://youtube.com/") or
            std.mem.startsWith(u8, path, "https://youtu.be/");
    }

    /// Check if the MIME type is a video type
    pub fn isVideoMime(mime: []const u8) bool {
        return std.mem.startsWith(u8, mime, "video/");
    }

    /// Check if the MIME type is an audio type
    pub fn isAudioMime(mime: []const u8) bool {
        return std.mem.startsWith(u8, mime, "audio/");
    }
};

/// An assistant turn in its provider's own format: the JSON array of content
/// blocks (Claude, DeepSeek), output items (OpenAI, Grok) or parts (Gemini,
/// Vertex). It carries what the portable fields cannot, such as signed or
/// encrypted reasoning, and only its own provider can read it.
pub const ProviderContent = struct {
    provider: []const u8,
    json: []const u8,

    /// An owned copy, as `AIMessage.provider_content` needs.
    pub fn dupe(self: ProviderContent, allocator: std.mem.Allocator) !ProviderContent {
        const provider = try allocator.dupe(u8, self.provider);
        errdefer allocator.free(provider);
        return .{ .provider = provider, .json = try allocator.dupe(u8, self.json) };
    }
};

/// A single message in a conversation
pub const AIMessage = struct {
    id: []const u8,
    role: MessageRole,
    content: []const u8,
    timestamp: i64,

    // Optional tool calling data
    tool_calls: ?[]ToolCall = null,
    tool_results: ?[]ToolResult = null,

    /// The assistant turn exactly as its provider sent it. Keep it on the
    /// message when a conversation continues: current models refuse or
    /// degrade a tool loop whose reasoning blocks were dropped.
    provider_content: ?ProviderContent = null,

    allocator: std.mem.Allocator,

    /// The provider's own JSON for this turn, if `provider` wrote it.
    pub fn replay(self: *const AIMessage, provider: []const u8) ?[]const u8 {
        const c = self.provider_content orelse return null;
        return if (std.mem.eql(u8, c.provider, provider)) c.json else null;
    }

    pub fn deinit(self: *AIMessage) void {
        self.allocator.free(self.id);
        self.allocator.free(self.content);
        if (self.provider_content) |c| {
            self.allocator.free(c.provider);
            self.allocator.free(c.json);
        }

        if (self.tool_calls) |calls| {
            for (calls) |*call| {
                call.deinit();
            }
            self.allocator.free(calls);
        }

        if (self.tool_results) |results| {
            for (results) |*result| {
                result.deinit();
            }
            self.allocator.free(results);
        }
    }
};

/// Tool call request from the AI
pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8, // JSON string
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ToolCall) void {
        self.allocator.free(self.id);
        self.allocator.free(self.name);
        self.allocator.free(self.arguments);
    }
};

/// Tool execution result
pub const ToolResult = struct {
    tool_call_id: []const u8,
    content: []const u8,
    is_error: bool = false,
    /// Tool name (needed by Gemini which uses name instead of ID in responses)
    tool_name: ?[]const u8 = null,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ToolResult) void {
        self.allocator.free(self.tool_call_id);
        self.allocator.free(self.content);
        if (self.tool_name) |name| {
            self.allocator.free(name);
        }
    }
};

/// Tool definition for AI providers
/// JSON schema format compatible with Claude, OpenAI, Gemini, Grok
pub const ToolDefinition = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema for input parameters (as JSON string)
    input_schema: []const u8,
};

/// Tool choice control for function calling
/// Grok/OpenAI: top-level "tool_choice" field
/// Gemini: "toolConfig.functionCallingConfig.mode" field
pub const ToolChoice = enum {
    auto, // Model decides whether to call a tool (default)
    required, // Model must call at least one tool (Gemini: ANY mode)
    none, // Disable tool calling
    function, // Force a specific tool (use tool_choice_function for name)
    validated, // Gemini-only: predict function calls or text, ensure schema adherence

    /// Grok/OpenAI Responses API serialization
    pub fn toJsonValue(self: ToolChoice) []const u8 {
        return switch (self) {
            .auto => "\"auto\"",
            .required => "\"required\"",
            .none => "\"none\"",
            .function => unreachable, // Handled separately as object
            .validated => "\"required\"", // Map to required for non-Gemini
        };
    }

    /// Gemini functionCallingConfig mode string
    pub fn toGeminiMode(self: ToolChoice) []const u8 {
        return switch (self) {
            .auto => "AUTO",
            .required => "ANY",
            .none => "NONE",
            .function => "ANY", // ANY + allowedFunctionNames
            .validated => "VALIDATED",
        };
    }
};

/// Server-side tools auto-executed by xAI (Grok Responses API)
/// These are added to the `tools` array alongside function tools but
/// are handled server-side — the model orchestrates them automatically.
pub const ServerSideTool = enum {
    // xAI (Grok) server-side tools
    web_search,
    x_search,
    code_interpreter,
    // Gemini server-side tools
    google_search, // Grounding with Google Search
    url_context, // URL context retrieval (up to 20 URLs)
    google_maps, // Grounding with Google Maps

    /// xAI Responses API tool type string
    pub fn toJsonType(self: ServerSideTool) []const u8 {
        return switch (self) {
            .web_search => "web_search",
            .x_search => "x_search",
            .code_interpreter => "code_interpreter",
            .google_search => "google_search",
            .url_context => "url_context",
            .google_maps => "googleMaps",
        };
    }

    /// Gemini tools array object (separate from functionDeclarations)
    pub fn toGeminiToolJson(self: ServerSideTool) ?[]const u8 {
        return switch (self) {
            .google_search => "{\"google_search\":{}}",
            .url_context => "{\"url_context\":{}}",
            .google_maps => "{\"googleMaps\":{}}",
            .web_search => "{\"google_search\":{}}", // map xAI web_search to Gemini google_search
            else => null, // x_search, code_interpreter are xAI-only
        };
    }

    /// Whether this tool is supported on Gemini
    pub fn isGeminiTool(self: ServerSideTool) bool {
        return switch (self) {
            .google_search, .url_context, .google_maps, .web_search => true,
            .x_search, .code_interpreter => false,
        };
    }
};

/// Remote MCP tool configuration for xAI Responses API
/// Connects Grok to external MCP servers — xAI manages the connection
pub const McpToolConfig = struct {
    /// MCP server URL (Streaming HTTP or SSE transport)
    server_url: []const u8,
    /// Label to identify the server (used for tool call prefixing)
    server_label: ?[]const u8 = null,
    /// Description of what the server provides
    server_description: ?[]const u8 = null,
    /// Restrict to specific tool names (empty = allow all)
    allowed_tool_names: ?[]const []const u8 = null,
    /// Authorization token for the MCP server
    authorization: ?[]const u8 = null,
};

/// Output item types returned by xAI Responses API
/// Server-side tool calls are auto-executed — only function_call needs client handling
pub const OutputItemType = enum {
    message, // text response
    function_call, // client-side tool (requires local execution)
    web_search_call, // server-side: web search
    x_search_call, // server-side: X/Twitter search
    code_interpreter_call, // server-side: code execution
    file_search_call, // server-side: collections search
    mcp_call, // server-side: MCP tool
    unknown,

    pub fn fromString(s: []const u8) OutputItemType {
        if (std.mem.eql(u8, s, "message")) return .message;
        if (std.mem.eql(u8, s, "function_call")) return .function_call;
        if (std.mem.eql(u8, s, "web_search_call")) return .web_search_call;
        if (std.mem.eql(u8, s, "x_search_call")) return .x_search_call;
        if (std.mem.eql(u8, s, "code_interpreter_call")) return .code_interpreter_call;
        if (std.mem.eql(u8, s, "file_search_call")) return .file_search_call;
        if (std.mem.eql(u8, s, "mcp_call")) return .mcp_call;
        return .unknown;
    }

    pub fn isServerSide(self: OutputItemType) bool {
        return switch (self) {
            .web_search_call, .x_search_call, .code_interpreter_call, .file_search_call, .mcp_call => true,
            else => false,
        };
    }
};

/// Inline citation annotation from xAI Responses API
/// Provides precise positional information about each citation in response text
pub const InlineCitation = struct {
    /// Source URL
    url: []const u8,
    /// Citation display number (e.g., "1", "2")
    title: []const u8,
    /// Character position where the citation starts in the response text
    start_index: u32,
    /// Character position where the citation ends (exclusive)
    end_index: u32,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *InlineCitation) void {
        self.allocator.free(self.url);
        self.allocator.free(self.title);
    }
};

/// Stop reason from AI response
pub const StopReason = enum {
    end_turn, // Normal completion
    tool_use, // Model wants to use a tool
    max_tokens, // Hit token limit
    stop_sequence, // Hit stop sequence
    unknown,

    pub fn fromString(s: []const u8) StopReason {
        if (std.mem.eql(u8, s, "end_turn")) return .end_turn;
        if (std.mem.eql(u8, s, "tool_use")) return .tool_use;
        if (std.mem.eql(u8, s, "max_tokens")) return .max_tokens;
        if (std.mem.eql(u8, s, "stop_sequence")) return .stop_sequence;
        // OpenAI variants
        if (std.mem.eql(u8, s, "stop")) return .end_turn;
        if (std.mem.eql(u8, s, "tool_calls")) return .tool_use;
        if (std.mem.eql(u8, s, "length")) return .max_tokens;
        // Responses API (OpenAI, xAI): `status`, or why it is `incomplete`
        if (std.mem.eql(u8, s, "completed")) return .end_turn;
        if (std.mem.eql(u8, s, "max_output_tokens")) return .max_tokens;
        // Gemini variants
        if (std.mem.eql(u8, s, "STOP")) return .end_turn;
        if (std.mem.eql(u8, s, "MAX_TOKENS")) return .max_tokens;
        return .unknown;
    }
};

/// Token usage, counted the same way for every provider.
pub const UsageStats = struct {
    /// Every prompt token, cached ones included.
    input_tokens: u32 = 0,
    /// Every generated token, reasoning included: what is billed as output.
    output_tokens: u32 = 0,
    /// The part of `input_tokens` read from a prompt cache.
    cache_read_tokens: u32 = 0,
    /// The part of `input_tokens` written to a prompt cache.
    cache_creation_tokens: u32 = 0,
    /// The part of `output_tokens` spent on reasoning, where reported.
    reasoning_tokens: u32 = 0,

    pub fn total(self: UsageStats) u32 {
        return self.input_tokens +| self.output_tokens;
    }

    /// Cost in USD at two flat prices, with no cache discount. For a model's
    /// real price see `model_costs`.
    pub fn estimateCost(self: UsageStats, input_price_per_mtok: f64, output_price_per_mtok: f64) f64 {
        const input_cost = (@as(f64, @floatFromInt(self.input_tokens)) / 1_000_000.0) * input_price_per_mtok;
        const output_cost = (@as(f64, @floatFromInt(self.output_tokens)) / 1_000_000.0) * output_price_per_mtok;
        return input_cost + output_cost;
    }
};

/// Metadata about the API response
pub const ResponseMetadata = struct {
    model: []const u8,
    provider: []const u8,
    turns_used: u32 = 1,
    execution_time_ms: u64,
    max_turns_reached: bool = false,
    stop_reason: ?[]const u8 = null,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ResponseMetadata) void {
        self.allocator.free(self.model);
        self.allocator.free(self.provider);
        if (self.stop_reason) |reason| {
            self.allocator.free(reason);
        }
    }
};

/// Complete AI response with message and metadata
pub const AIResponse = struct {
    message: AIMessage,
    usage: UsageStats,
    metadata: ResponseMetadata,

    /// All source URLs encountered during search (xAI Responses API `citations` field)
    /// Always returned by default when server-side tools are used
    citations: ?[][]const u8 = null,

    /// Structured inline citation annotations with positional data
    /// Available from xAI Responses API `output_text.annotations`
    inline_citations: ?[]InlineCitation = null,

    allocator: ?std.mem.Allocator = null,

    pub fn deinit(self: *AIResponse) void {
        self.message.deinit();
        self.metadata.deinit();
        if (self.citations) |citations| {
            if (self.allocator) |alloc| {
                for (citations) |url| alloc.free(url);
                alloc.free(citations);
            }
        }
        if (self.inline_citations) |ics| {
            if (self.allocator) |alloc| {
                for (ics) |*ic| {
                    @constCast(ic).deinit();
                }
                alloc.free(ics);
            }
        }
    }
};

/// How much a model reasons before it answers. Which levels a model accepts
/// differs; one it does not know is refused by its provider, or here when the
/// provider has no such level at all.
pub const ReasoningEffort = enum {
    /// No reasoning. OpenAI and xAI only, on the models that allow it.
    none,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn toString(self: ReasoningEffort) []const u8 {
        return @tagName(self);
    }
};

/// OpenAI verbosity levels
/// Controls output token count - lower verbosity = more concise answers
pub const Verbosity = enum {
    /// Concise answers, minimal commentary
    low,
    /// Balanced (the API default)
    medium,
    /// Thorough explanations
    high,

    pub fn toString(self: Verbosity) []const u8 {
        return switch (self) {
            .low => "low",
            .medium => "medium",
            .high => "high",
        };
    }
};

/// Media resolution for Gemini image/video/document understanding
/// Controls quality vs token cost tradeoff for visual inputs
pub const MediaResolution = enum {
    low, // Lowest token cost, fastest
    medium, // Balanced quality and cost
    high, // Higher quality
    ultra_high, // Maximum quality (Gemini 3 only)

    pub fn toApiString(self: MediaResolution) []const u8 {
        return switch (self) {
            .low => "MEDIA_RESOLUTION_LOW",
            .medium => "MEDIA_RESOLUTION_MEDIUM",
            .high => "MEDIA_RESOLUTION_HIGH",
            .ultra_high => "MEDIA_RESOLUTION_ULTRA_HIGH",
        };
    }

    pub fn fromString(s: []const u8) ?MediaResolution {
        if (std.mem.eql(u8, s, "low")) return .low;
        if (std.mem.eql(u8, s, "medium")) return .medium;
        if (std.mem.eql(u8, s, "high")) return .high;
        if (std.mem.eql(u8, s, "ultra_high") or std.mem.eql(u8, s, "ultra-high") or std.mem.eql(u8, s, "ultrahigh")) return .ultra_high;
        return null;
    }
};

/// Configuration for AI requests
pub const RequestConfig = struct {
    /// Model to use (provider-specific)
    model: []const u8,

    /// Maximum tokens to generate
    max_tokens: u32 = 64000,

    /// Sampling temperature. 1.0 is every provider's default and is not sent:
    /// current reasoning models (Claude 4.7 and later, GPT-6) refuse a
    /// request that carries any other value.
    temperature: f32 = 1.0,

    /// Top-p sampling. 1.0 means unset; otherwise as for `temperature`.
    top_p: f32 = 1.0,

    /// Stop sequences
    stop_sequences: ?[]const []const u8 = null,

    /// Maximum number of turns for agentic loops
    max_turns: u32 = 100,

    /// Deadline for the whole call in milliseconds. 0: the HTTP client's own
    /// `request_timeout_ns`, which is none unless set. Long reasoning can
    /// take many minutes.
    timeout_ms: u64 = 0,

    /// System prompt (if supported)
    system_prompt: ?[]const u8 = null,

    /// Images for vision requests (multimodal)
    /// Supported by: OpenAI, Claude, Gemini, Grok
    images: ?[]const ImageInput = null,

    /// Tool definitions for function calling (client-side tools)
    /// Supported by: Claude, OpenAI, Gemini, Grok
    tools: ?[]const ToolDefinition = null,

    /// Tool choice control (Grok/OpenAI Responses API)
    /// auto = model decides, required = must call a tool, none = no tools
    tool_choice: ?ToolChoice = null,

    /// Force a specific function tool by name (used when tool_choice = .function)
    tool_choice_function: ?[]const u8 = null,

    /// Enable/disable parallel function calling (default: true on server)
    /// Set to false to force sequential tool calls
    parallel_tool_calls: ?bool = null,

    /// Restrict to specific function names (Gemini: allowedFunctionNames)
    /// Used with tool_choice = .required or .validated to limit which functions the model can call
    allowed_function_names: ?[]const []const u8 = null,

    /// Server-side tools (xAI: web_search, x_search, code_interpreter;
    /// Gemini: google_search, url_context, google_maps)
    server_tools: ?[]const ServerSideTool = null,

    /// Remote MCP tools — connect Grok to external MCP servers (xAI only)
    /// xAI manages the MCP server connection and tool execution
    mcp_tools: ?[]const McpToolConfig = null,

    /// Collection IDs for file_search tool (xAI Grok only)
    /// Adds {"type":"file_search","vector_store_ids":[...]} to tools array
    collection_ids: ?[]const []const u8 = null,

    /// Uploaded file IDs to attach to the message (xAI Grok only)
    /// Adds {"type":"input_file","file_id":"..."} to content array
    /// Triggers automatic attachment_search server-side tool
    file_ids: ?[]const []const u8 = null,

    /// Max results from collection search (default: 10)
    collection_max_results: u32 = 10,

    /// Google Maps grounding location (Gemini only)
    /// Latitude/longitude for location-aware queries
    maps_latitude: ?f64 = null,
    maps_longitude: ?f64 = null,

    /// Store conversation server-side for multi-turn via previous_response_id (xAI/OpenAI)
    store: ?bool = null,

    /// Limit server-side agentic loop turns (xAI Responses API max_turns parameter)
    /// Controls how many assistant/tool-call rounds xAI performs before returning
    server_max_turns: ?u32 = null,

    /// Include additional response data (xAI/OpenAI Responses API)
    /// e.g., "inline_citations", "web_search_call.action.sources",
    /// "code_interpreter_call.outputs", "file_search_call.results"
    include: ?[]const []const u8 = null,

    // ===========================================
    // Reasoning and verbosity
    // ===========================================

    /// Reasoning effort. Null leaves the model's own default in place.
    reasoning_effort: ?ReasoningEffort = null,

    /// Verbosity (OpenAI only)
    verbosity: Verbosity = .medium,

    /// Previous response ID for multi-turn conversations
    /// Enables passing chain-of-thought between turns for improved intelligence
    previous_response_id: ?[]const u8 = null,

    /// Media resolution for Gemini image/video/document understanding
    /// Controls token cost vs quality for visual inputs (generationConfig.mediaResolution)
    media_resolution: ?MediaResolution = null,
};

/// Embedding task type for Gemini embeddings API
/// Optimizes embeddings for specific use cases
pub const EmbeddingTaskType = enum {
    semantic_similarity,
    classification,
    clustering,
    retrieval_document,
    retrieval_query,
    code_retrieval_query,
    question_answering,
    fact_verification,

    pub fn toApiString(self: EmbeddingTaskType) []const u8 {
        return switch (self) {
            .semantic_similarity => "SEMANTIC_SIMILARITY",
            .classification => "CLASSIFICATION",
            .clustering => "CLUSTERING",
            .retrieval_document => "RETRIEVAL_DOCUMENT",
            .retrieval_query => "RETRIEVAL_QUERY",
            .code_retrieval_query => "CODE_RETRIEVAL_QUERY",
            .question_answering => "QUESTION_ANSWERING",
            .fact_verification => "FACT_VERIFICATION",
        };
    }

    pub fn fromString(s: []const u8) ?EmbeddingTaskType {
        if (std.mem.eql(u8, s, "semantic_similarity") or std.mem.eql(u8, s, "SEMANTIC_SIMILARITY")) return .semantic_similarity;
        if (std.mem.eql(u8, s, "classification") or std.mem.eql(u8, s, "CLASSIFICATION")) return .classification;
        if (std.mem.eql(u8, s, "clustering") or std.mem.eql(u8, s, "CLUSTERING")) return .clustering;
        if (std.mem.eql(u8, s, "retrieval_document") or std.mem.eql(u8, s, "RETRIEVAL_DOCUMENT")) return .retrieval_document;
        if (std.mem.eql(u8, s, "retrieval_query") or std.mem.eql(u8, s, "RETRIEVAL_QUERY")) return .retrieval_query;
        if (std.mem.eql(u8, s, "code_retrieval_query") or std.mem.eql(u8, s, "CODE_RETRIEVAL_QUERY")) return .code_retrieval_query;
        if (std.mem.eql(u8, s, "question_answering") or std.mem.eql(u8, s, "QUESTION_ANSWERING")) return .question_answering;
        if (std.mem.eql(u8, s, "fact_verification") or std.mem.eql(u8, s, "FACT_VERIFICATION")) return .fact_verification;
        // Short aliases
        if (std.mem.eql(u8, s, "similarity")) return .semantic_similarity;
        if (std.mem.eql(u8, s, "search")) return .retrieval_query;
        if (std.mem.eql(u8, s, "document")) return .retrieval_document;
        if (std.mem.eql(u8, s, "code")) return .code_retrieval_query;
        if (std.mem.eql(u8, s, "qa")) return .question_answering;
        if (std.mem.eql(u8, s, "fact")) return .fact_verification;
        return null;
    }
};

/// Single embedding result (array of f64 values)
pub const EmbeddingResult = struct {
    values: []f64,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *EmbeddingResult) void {
        self.allocator.free(self.values);
    }
};

/// Conversation context for multi-turn interactions
pub const ConversationContext = struct {
    id: []const u8,
    messages: std.ArrayList(AIMessage),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !ConversationContext {
        const id = try generateId(allocator, io);
        return ConversationContext{
            .id = id,
            .messages = std.ArrayList(AIMessage).empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ConversationContext) void {
        self.allocator.free(self.id);
        for (self.messages.items) |*msg| {
            msg.deinit();
        }
        self.messages.deinit(self.allocator);
    }

    pub fn addMessage(self: *ConversationContext, message: AIMessage) !void {
        try self.messages.append(self.allocator, message);
    }

    pub fn getLastMessage(self: *ConversationContext) ?*AIMessage {
        if (self.messages.items.len == 0) return null;
        return &self.messages.items[self.messages.items.len - 1];
    }

    pub fn totalTokens(self: *ConversationContext) u32 {
        var total: u32 = 0;
        for (self.messages.items) |msg| {
            // Rough estimate: 1 token ≈ 4 characters, saturating
            total +|= std.math.cast(u32, msg.content.len / 4) orelse std.math.maxInt(u32);
        }
        return total;
    }
};

/// Callback type for streaming AI responses.
/// Called once per token/chunk. Return false to stop the stream.
pub const StreamCallback = *const fn (
    /// The text content delta (partial token/chunk)
    text: []const u8,
    /// User-provided context pointer
    context: ?*anyopaque,
) bool;

/// Structured streaming event for tool-aware streaming.
/// Slices inside the variants point into transient SSE buffers — the callback
/// must dupe anything it wants to keep past the call.
pub const StreamEvent = union(enum) {
    /// A chunk of assistant text. Append to display + history-buffer.
    text_delta: TextDelta,
    /// A new tool_use content block has started. id and name are now known;
    /// arguments will arrive piecewise as `tool_input_delta` events ending in
    /// a `tool_use_stop` for the same index.
    tool_use_start: ToolUseStart,
    /// A chunk of the JSON arguments for the tool_use block at `index`.
    tool_input_delta: ToolInputDelta,
    /// The content block at `index` is complete.
    /// For text blocks this just signals "no more text deltas for this block".
    /// For tool_use blocks the accumulated input_delta JSON is now complete.
    block_stop: BlockStop,
    /// The model has finished its turn. `stop_reason` mirrors the API field
    /// (`end_turn`, `tool_use`, `max_tokens`, …). Sent once, last.
    message_stop: MessageStop,

    pub const TextDelta = struct {
        /// Content block index this delta belongs to.
        index: u32,
        text: []const u8,
    };
    pub const ToolUseStart = struct {
        index: u32,
        id: []const u8,
        name: []const u8,
    };
    pub const ToolInputDelta = struct {
        index: u32,
        partial_json: []const u8,
    };
    pub const BlockStop = struct {
        index: u32,
    };
    pub const MessageStop = struct {
        stop_reason: ?[]const u8 = null,
        /// Best-effort token counts for the just-completed turn. 0 means
        /// the provider didn't report it on this event (some providers
        /// report only on the final SSE event).
        input_tokens: u32 = 0,
        output_tokens: u32 = 0,
        /// The full usage, of which the two fields above are a part.
        usage: UsageStats = .{},
        /// Who sent the turn, and the turn in that provider's own format.
        /// Copy both into `AIMessage.provider_content` to continue a tool
        /// loop. Null when plain text carries everything.
        provider: []const u8 = "",
        provider_content: ?[]const u8 = null,
    };
};

/// Callback for tool-aware streaming. Return false to abort the stream.
pub const StreamEventCallback = *const fn (
    event: StreamEvent,
    context: ?*anyopaque,
) bool;

var ids_made: std.atomic.Value(u64) = .init(0);

/// Utility: Generate a unique ID for messages/conversations (pure Zig — no libc)
///
/// Not a secret: without random bytes from the system, or with a cancel
/// pending, it is made from the time and a count, as a reply that has arrived
/// must not be lost for want of an id. The cancel stays pending.
/// `Io.random` is not used: it would leave the Io that TLS keys come from with
/// a seed that can be guessed.
pub fn generateId(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var uuid_bytes: [16]u8 = undefined;
    io.randomSecure(&uuid_bytes) catch |err| {
        // For the next call that can be canceled.
        if (err == error.Canceled) io.recancel();
        const now: u64 = @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(io, .real).nanoseconds)));
        std.mem.writeInt(u64, uuid_bytes[0..8], now, .big);
        std.mem.writeInt(u64, uuid_bytes[8..], ids_made.fetchAdd(1, .monotonic), .big);
    };
    return try std.fmt.allocPrint(allocator, "{x:0>32}", .{std.mem.readInt(u128, &uuid_bytes, .big)});
}

// ============================================================================
// URL-component validators (CWE-918 SSRF / token-exfil defense)
// ============================================================================
//
// Background: every provider in this library builds outbound URLs by
// interpolating caller-controlled strings (model name, GCP project_id,
// GCP location, etc.) into a fixed format string. If any of these
// strings contains `/`, `?`, `#`, `@`, `:` or whitespace the resulting
// URL changes structurally and the request, including its
// `Authorization: Bearer <token>` header, can be redirected to an
// attacker-controlled host. These validators are applied at the
// trust boundary (client init / per-request) so the rest of the code
// can format URLs without re-checking.
//
// Policy: deny-by-default. The allowed set for each kind of component
// is the smallest one that doesn't break legitimate provider usage.

/// Hardcoded set of known Google Cloud regions where Vertex AI is
/// available. Used to constrain the `location` field of
/// VertexClient.Config — even if an attacker reaches `location`, they
/// can only pick from this list, never inject a hostile hostname.
///
/// Source: https://cloud.google.com/vertex-ai/docs/general/locations
/// Last verified: 2026-05. Add new regions here when GCP launches
/// them; do not relax the membership check.
pub const ALLOWED_GCP_REGIONS = [_][]const u8{
    "global",
    // Multi-regions (served by the `rep.googleapis.com` hosts)
    "us",                "eu",
    // Americas
    "us-central1",       "us-east1",          "us-east4",
    "us-east5",          "us-south1",         "us-west1",
    "us-west2",          "us-west3",          "us-west4",
    "northamerica-northeast1", "northamerica-northeast2",
    "southamerica-east1", "southamerica-west1",
    // Europe
    "europe-west1",      "europe-west2",      "europe-west3",
    "europe-west4",      "europe-west6",      "europe-west8",
    "europe-west9",      "europe-west12",     "europe-central2",
    "europe-north1",     "europe-southwest1",
    // Asia / Middle East
    "asia-east1",        "asia-east2",        "asia-northeast1",
    "asia-northeast2",   "asia-northeast3",   "asia-south1",
    "asia-south2",       "asia-southeast1",   "asia-southeast2",
    "me-central1",       "me-central2",       "me-west1",
    // Australia / Africa
    "australia-southeast1", "australia-southeast2",
    "africa-south1",
};

/// Validate a GCP region against the allowlist above. Rejects anything
/// not on the list — including any string containing `/`, `?`, `#`, `@`,
/// `:` or other URL-structural characters, by virtue of those never
/// appearing in a region name.
pub fn validateGcpLocation(location: []const u8) AIError!void {
    for (ALLOWED_GCP_REGIONS) |allowed| {
        if (std.mem.eql(u8, location, allowed)) return;
    }
    return AIError.InvalidRequest;
}

/// Validate a GCP project ID. Per
/// https://cloud.google.com/resource-manager/docs/creating-managing-projects:
///   "must be 6 to 30 lowercase letters, digits, or hyphens. It must
///    start with a letter."
/// We accept that exact shape and nothing else; in particular, no `/`,
/// `?`, `#`, `@`, `:` or `.`.
pub fn validateGcpProjectId(project_id: []const u8) AIError!void {
    if (project_id.len < 6 or project_id.len > 30) return AIError.InvalidRequest;
    if (!std.ascii.isLower(project_id[0])) return AIError.InvalidRequest;
    for (project_id) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-';
        if (!ok) return AIError.InvalidRequest;
    }
    // Must not end with hyphen.
    if (project_id[project_id.len - 1] == '-') return AIError.InvalidRequest;
}

/// Validate a model identifier before interpolating it into a URL path.
/// Provider model names use:
///   * lower/upper letters
///   * digits
///   * `-`, `_`, `.` (e.g. "claude-sonnet-4-6", "gpt-5.2", "deepseek_v3")
///   * `/` is permitted for the publisher-prefixed Vertex MaaS form
///     ("deepseek-ai/deepseek-v3.2-maas") — but only ONE slash, never
///     adjacent, never leading or trailing. That keeps the model from
///     being able to inject extra URL path segments.
/// Rejects `?`, `#`, `@`, `:`, whitespace and any control character.
pub fn validateModelName(model: []const u8) AIError!void {
    if (model.len == 0 or model.len > 128) return AIError.InvalidModel;
    var slash_count: usize = 0;
    var prev: u8 = 0;
    for (model, 0..) |c, i| {
        const is_alnum = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9');
        const ok = is_alnum or c == '-' or c == '_' or c == '.' or c == '/';
        if (!ok) return AIError.InvalidModel;
        if (c == '/') {
            slash_count += 1;
            if (slash_count > 1) return AIError.InvalidModel;
            if (i == 0 or i == model.len - 1) return AIError.InvalidModel;
            if (prev == '/') return AIError.InvalidModel;
        }
        prev = c;
    }
    // RFC 3986 §5.2.4: a server may resolve dot-segments, so "../x" would
    // address a sibling resource with the same credentials.
    var segments = std.mem.splitScalar(u8, model, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return AIError.InvalidModel;
    }
}

/// How deep JSON from outside may nest. `std.json.Stringify` goes one call
/// deeper for each level: with safety checks it panics past 256, without them
/// the stack ends some day. What a request puts around a value has room up to
/// there, so a reply that was accepted can be sent back.
pub const max_json_depth = 200;

/// Whether an array or object in `values` nests more than `max_json_depth`
/// deep. Asked before a value goes to `Stringify`; parsing does not recurse.
pub fn nestsTooDeep(values: []const std.json.Value) bool {
    // What is left to look at on each level.
    var levels: [max_json_depth + 1][]const std.json.Value = undefined;
    levels[0] = values;
    var depth: usize = 0;
    while (true) {
        if (levels[depth].len == 0) {
            if (depth == 0) return false;
            depth -= 1;
            continue;
        }
        const value = levels[depth][0];
        levels[depth] = levels[depth][1..];
        const inner = switch (value) {
            .array => |a| a.items,
            .object => |o| o.values(),
            else => continue,
        };
        if (depth == max_json_depth) return true;
        depth += 1;
        levels[depth] = inner;
    }
}

/// Write caller- or upstream-supplied JSON text — a tool's `input_schema`, a
/// tool call's `arguments` — into `jw` as one JSON object. The text is parsed
/// and re-emitted instead of spliced, so bytes that are not exactly one
/// well-formed object cannot close the surrounding field or add siblings to
/// it. Numbers are re-emitted verbatim. Empty or all-whitespace text is the
/// argument-less call `{}` (a streamed tool call with no argument deltas).
pub fn writeJsonObject(allocator: std.mem.Allocator, jw: *std.json.Stringify, raw: []const u8) !void {
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) {
        try jw.beginObject();
        try jw.endObject();
        return;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return AIError.InvalidRequest,
    };
    defer parsed.deinit();
    if (parsed.value != .object or nestsTooDeep(&.{parsed.value})) return AIError.InvalidRequest;
    try jw.write(parsed.value);
}

/// Validate an opaque identifier (file id, task id, voice id, account id)
/// before it is interpolated into a URL path segment or query value. The
/// allowed set is RFC 3986 `unreserved` minus `~`: letters, digits, `-`,
/// `_`, `.` — none of which can end a segment, start a query or fragment,
/// introduce userinfo or percent-escape anything. The dot-segments "." and
/// ".." are refused because a server may resolve them (RFC 3986 §5.2.4).
pub fn validateIdentifier(id: []const u8) AIError!void {
    if (id.len == 0 or id.len > 256) return AIError.InvalidRequest;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return AIError.InvalidRequest;
    for (id) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.';
        if (!ok) return AIError.InvalidRequest;
    }
}

// Typed accessors for provider responses. A response is upstream data: a
// field with the wrong JSON type must read as absent, never trip a
// safety-checked union access (a panic in Debug, undefined behaviour in
// ReleaseFast).

pub fn jsonObject(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |o| o,
        else => null,
    };
}

pub fn jsonGetObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    return jsonObject(obj.get(key) orelse return null);
}

pub fn jsonGetArray(obj: std.json.ObjectMap, key: []const u8) ?[]std.json.Value {
    return switch (obj.get(key) orelse return null) {
        .array => |a| a.items,
        else => null,
    };
}

pub fn jsonGetString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (obj.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// A non-negative integer that fits in u32; anything else reads as absent.
pub fn jsonGetU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    return switch (obj.get(key) orelse return null) {
        .integer => |i| std.math.cast(u32, i),
        else => null,
    };
}

/// Utility: Escape JSON string
pub fn escapeJsonString(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    for (input) |char| {
        switch (char) {
            '"' => try result.appendSlice(allocator, "\\\""),
            '\\' => try result.appendSlice(allocator, "\\\\"),
            '\n' => try result.appendSlice(allocator, "\\n"),
            '\r' => try result.appendSlice(allocator, "\\r"),
            '\t' => try result.appendSlice(allocator, "\\t"),
            '\x08' => try result.appendSlice(allocator, "\\b"),
            '\x0C' => try result.appendSlice(allocator, "\\f"),
            else => {
                if (char < 0x20) {
                    // Control character - escape as \uXXXX
                    const hex_str = try std.fmt.allocPrint(allocator, "\\u{x:0>4}", .{char});
                    defer allocator.free(hex_str);
                    try result.appendSlice(allocator, hex_str);
                } else {
                    try result.append(allocator, char);
                }
            },
        }
    }

    return result.toOwnedSlice(allocator);
}

/// Utility: Build Authorization header value
pub fn buildAuthHeader(allocator: std.mem.Allocator, api_key: []const u8, scheme: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ scheme, api_key });
}

/// Utility: Parse error from API response
pub fn parseApiError(response_body: []const u8) AIError {
    if (std.mem.indexOf(u8, response_body, "model_not_found") != null) return AIError.InvalidModel;
    if (std.mem.indexOf(u8, response_body, "rate_limit")) |_| {
        return AIError.RateLimitExceeded;
    }
    if (std.mem.indexOf(u8, response_body, "quota")) |_| {
        return AIError.QuotaExceeded;
    }
    if (std.mem.indexOf(u8, response_body, "authentication") != null or
        std.mem.indexOf(u8, response_body, "unauthorized") != null) {
        return AIError.AuthenticationFailed;
    }
    if (std.mem.indexOf(u8, response_body, "invalid_request")) |_| {
        return AIError.InvalidRequest;
    }

    return AIError.ApiRequestFailed;
}

/// Largest file `loadImageFromFile` will read; the base64 copy is 4/3 of it.
pub const max_attachment_bytes = 64 * 1024 * 1024;

/// Load an image (or document) from `path` and return it base64-encoded.
/// A relative path is resolved against the current working directory.
pub fn loadImageFromFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !ImageInput {
    if (path.len == 0) return error.FileOpenFailed;
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_attachment_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.AccessDenied, error.IsDir, error.NotDir, error.NameTooLong, error.BadPathName, error.SymLinkLoop => return error.FileOpenFailed,
        else => return error.FileReadFailed,
    };
    defer allocator.free(content);

    const base64_len = std.base64.standard.Encoder.calcSize(content.len);
    const base64_data = try allocator.alloc(u8, base64_len);
    _ = std.base64.standard.Encoder.encode(base64_data, content);

    return ImageInput{
        .data = base64_data,
        .media_type = ImageInput.mimeTypeFromPath(path),
        .allocator = allocator,
    };
}

test "escapeJsonString" {
    const allocator = std.testing.allocator;

    const input = "Hello \"World\"\nNew line\tTab";
    const escaped = try escapeJsonString(allocator, input);
    defer allocator.free(escaped);

    try std.testing.expectEqualStrings("Hello \\\"World\\\"\\nNew line\\tTab", escaped);
}

test "UsageStats.total" {
    const stats = UsageStats{
        .input_tokens = 100,
        .output_tokens = 50,
    };

    try std.testing.expectEqual(@as(u32, 150), stats.total());
}

test "validateGcpLocation: known regions accepted, hostile strings rejected" {
    try validateGcpLocation("us-central1");
    try validateGcpLocation("europe-west4");
    try validateGcpLocation("global");
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation(""));
    // SSRF / URL-injection attempts
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("evil.com"));
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("evil.com#"));
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("us-central1.evil.com"));
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("us-central1/path"));
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("us-central1?key=x"));
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("us-central1@host"));
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("us-central1:8080"));
    try std.testing.expectError(error.InvalidRequest, validateGcpLocation("us-east99"));
}

test "validateGcpProjectId: legitimate IDs accepted" {
    try validateGcpProjectId("my-project-123");
    try validateGcpProjectId("acme12");      // boundary: 6 chars
    try validateGcpProjectId("project-foo-bar");
}

test "validateGcpProjectId: rejects short, long, illegal chars" {
    // Too short / too long
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId(""));
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("abc12")); // 5
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId(&@as([31]u8, @splat('a'))));
    // Starts with non-letter
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("1abcdef"));
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("-abcdef"));
    // Uppercase / illegal chars (URL-structural)
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("Acme-1"));
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("acme/evil"));
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("acme.evil"));
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("acme?key"));
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("acme@host"));
    // Trailing hyphen
    try std.testing.expectError(error.InvalidRequest, validateGcpProjectId("acme1-"));
    // Valid: 6-30 lowercase letters, digits, hyphens, starts with letter,
    // doesn't end with hyphen
    try validateGcpProjectId("my-proj");        // 7
    try validateGcpProjectId("abcdef");         // 6
    try validateGcpProjectId(&@as([30]u8, @splat('a')));        // 30
}

test "validateModelName: legitimate names accepted" {
    try validateModelName("claude-sonnet-4-6");
    try validateModelName("claude-opus-4-7");
    try validateModelName("gpt-5.2");
    try validateModelName("gemini-2.5-pro");
    try validateModelName("gemini-3-pro-preview");
    try validateModelName("deepseek-chat");
    try validateModelName("deepseek-ai/deepseek-v3.2-maas"); // publisher/model
    try validateModelName("zai-org/glm-5-maas");
    try validateModelName("mistral-medium-3");
    try validateModelName("a");
}

test "validateModelName: URL-injection attempts rejected" {
    try std.testing.expectError(error.InvalidModel, validateModelName(""));
    try std.testing.expectError(error.InvalidModel, validateModelName(&@as([129]u8, @splat('a'))));
    // URL structural chars
    try std.testing.expectError(error.InvalidModel, validateModelName("model?key=x"));
    try std.testing.expectError(error.InvalidModel, validateModelName("model#frag"));
    try std.testing.expectError(error.InvalidModel, validateModelName("model@host"));
    try std.testing.expectError(error.InvalidModel, validateModelName("model:1234"));
    try std.testing.expectError(error.InvalidModel, validateModelName("model with space"));
    try std.testing.expectError(error.InvalidModel, validateModelName("model\nname"));
    // Path-segment smuggling
    try std.testing.expectError(error.InvalidModel, validateModelName("/leading-slash"));
    try std.testing.expectError(error.InvalidModel, validateModelName("trailing/"));
    try std.testing.expectError(error.InvalidModel, validateModelName("a//b"));
    try std.testing.expectError(error.InvalidModel, validateModelName("a/b/c")); // only one slash
    // Percent-encoded smuggling reads as literal '%' which isn't in the allowed set
    try std.testing.expectError(error.InvalidModel, validateModelName("model%2F../admin"));
    // Dot-segments
    try std.testing.expectError(error.InvalidModel, validateModelName(".."));
    try std.testing.expectError(error.InvalidModel, validateModelName("../admin"));
    try std.testing.expectError(error.InvalidModel, validateModelName("publisher/.."));
    try std.testing.expectError(error.InvalidModel, validateModelName("./model"));
    try validateModelName("gpt-4.1..preview"); // dots inside a segment stay legal
}

test "validateIdentifier H2: ids that would restructure a URL are refused" {
    try validateIdentifier("file-abc123");
    try validateIdentifier("21m00Tcm4TlvDq8ikWAM");
    try validateIdentifier("0123456789abcdef0123456789abcdef");
    try validateIdentifier("v1.2_x");
    const hostile = [_][]const u8{
        "",               "..",        ".",            "a/b",           "file?purpose=x",
        "file#frag",      "user@host", "host:443",     "a%2Fb",         "a b",
        "a\r\nX-Evil: 1", "a\x00",     "a;b",          "a&key=attacker", "a=b",
    };
    for (hostile) |id| try std.testing.expectError(error.InvalidRequest, validateIdentifier(id));
    try std.testing.expectError(error.InvalidRequest, validateIdentifier(&@as([257]u8, @splat('a'))));
}

test "UsageStats.estimateCost" {
    const stats = UsageStats{
        .input_tokens = 1_000_000,
        .output_tokens = 500_000,
    };

    // Claude Sonnet pricing example: $3/MTok input, $15/MTok output
    const cost = stats.estimateCost(3.0, 15.0);
    try std.testing.expectApproxEqAbs(@as(f64, 10.5), cost, 0.01);
}

/// Emit `raw`, JSON text that must be exactly one array, as elements of the
/// array `jw` is inside.
pub fn writeJsonElements(allocator: std.mem.Allocator, jw: *std.json.Stringify, raw: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return AIError.InvalidRequest,
    };
    defer parsed.deinit();
    if (parsed.value != .array or nestsTooDeep(parsed.value.array.items)) return AIError.InvalidRequest;
    for (parsed.value.array.items) |item| try jw.write(item);
}

fn writeObjectForTest(raw: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer, .options = .{} };
    try jw.beginObject();
    try jw.objectField("input");
    try writeJsonObject(std.testing.allocator, &jw, raw);
    try jw.endObject();
    return aw.toOwnedSlice();
}

test "nestsTooDeep: arrays and objects count alike, wherever the deepest one lies" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 1, max_json_depth, max_json_depth + 1, 5000 }) |levels| {
        for ([_][3][]const u8{ .{ "[", "]", "[]" }, .{ "{\"a\":", "}", "{}" } }) |c| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(allocator);
            for (1..levels) |_| try text.appendSlice(allocator, c[0]);
            try text.appendSlice(allocator, c[2]);
            for (1..levels) |_| try text.appendSlice(allocator, c[1]);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text.items, .{});
            defer parsed.deinit();
            const beside: std.json.Value = .{ .integer = 1 };
            try std.testing.expectEqual(levels > max_json_depth, nestsTooDeep(&.{parsed.value}));
            try std.testing.expectEqual(levels > max_json_depth, nestsTooDeep(&.{ beside, parsed.value, beside }));
        }
    }
    try std.testing.expect(!nestsTooDeep(&.{}));
}

test "writeJsonObject M5: well-formed objects are re-emitted, numbers verbatim" {
    const allocator = std.testing.allocator;
    const out = try writeObjectForTest(
        \\{"type":"object","properties":{"n":{"type":"integer","maximum":12345678901234567890123}},"required":["n"]}
    );
    defer allocator.free(out);
    try std.testing.expectEqualStrings(
        \\{"input":{"type":"object","properties":{"n":{"type":"integer","maximum":12345678901234567890123}},"required":["n"]}}
    , out);

    const empty = try writeObjectForTest(" \n");
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("{\"input\":{}}", empty);
}

test "writeJsonObject M5: text that is not exactly one JSON object is refused" {
    // findings.md M5: each of these was spliced verbatim and either broke
    // the payload or appended keys to the enclosing object.
    const hostile = [_][]const u8{
        "}}, drop the world",
        "{\"a\":1},\"system\":\"injected\"",
        "{\"a\":1}}",
        "{\"a\":",
        "[1,2]",
        "\"string\"",
        "42",
        "null",
    };
    for (hostile) |raw| {
        try std.testing.expectError(AIError.InvalidRequest, writeObjectForTest(raw));
    }
}


test "loadImageFromFile L4: relative and absolute paths both load" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Fixture outside the repo (CLAUDE.md: never under .zig-cache/tmp).
    var name_buf: [64]u8 = undefined;
    var noise: [8]u8 = undefined;
    io.random(&noise);
    const abs_path = try std.fmt.bufPrint(&name_buf, "/tmp/http-sentinel-l4-{x}.png", .{std.mem.readInt(u64, &noise, .little)});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = abs_path, .data = "\x89PNG\r\n\x1a\n" });
    defer std.Io.Dir.cwd().deleteFile(io, abs_path) catch {};

    var by_abs = try loadImageFromFile(allocator, io, abs_path);
    defer by_abs.deinit();
    try std.testing.expectEqualStrings("iVBORw0KGgo=", by_abs.data);
    try std.testing.expectEqualStrings("image/png", by_abs.media_type);

    // The same file spelled relative to the working directory: one ".."
    // per component of the cwd's real path, then the absolute path.
    const cwd_real = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd_real);
    var rel: std.ArrayList(u8) = .empty;
    defer rel.deinit(allocator);
    var components = std.mem.tokenizeScalar(u8, cwd_real, '/');
    while (components.next()) |_| try rel.appendSlice(allocator, "../");
    try rel.appendSlice(allocator, abs_path[1..]);
    try std.testing.expect(!std.fs.path.isAbsolute(rel.items));

    var by_rel = try loadImageFromFile(allocator, io, rel.items);
    defer by_rel.deinit();
    try std.testing.expectEqualStrings(by_abs.data, by_rel.data);

    try std.testing.expectError(error.FileOpenFailed, loadImageFromFile(allocator, io, "/nonexistent-http-sentinel/x.png"));
}

/// Test fixtures for the M5 wiring tests in each provider: a tool whose
/// schema and a prior-turn tool call whose arguments are not one JSON
/// object. A provider that splices either raw builds a broken payload and
/// goes on to the network; one that validates refuses with InvalidRequest.
pub const m5_fixtures = if (!@import("builtin").is_test) struct {} else struct {
    pub const bad_tools = [_]ToolDefinition{.{
        .name = "read",
        .description = "Read a file",
        .input_schema = "{\"type\":\"object\"}},{\"name\":\"injected\"",
    }};
    pub const bad_calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read",
        .arguments = "{\"path\":\"a\"},\"injected\":{\"x\":1",
        .allocator = std.testing.failing_allocator,
    }};
    pub const history = [_]AIMessage{
        .{ .id = "u1", .role = .user, .content = "read a", .timestamp = 0, .allocator = std.testing.failing_allocator },
        .{
            .id = "a1",
            .role = .assistant,
            .content = "",
            .timestamp = 0,
            .tool_calls = @constCast(&bad_calls),
            .allocator = std.testing.failing_allocator,
        },
    };
    pub fn ignoreEvent(event: StreamEvent, ctx: ?*anyopaque) bool {
        _ = event;
        _ = ctx;
        return true;
    }
};

test "ConversationContext.totalTokens N11: saturates instead of overflowing" {
    var byte: u8 = 'a';
    const huge: []const u8 = @as([*]const u8, @ptrCast(&byte))[0 .. @as(usize, std.math.maxInt(u32)) * 4 + 8];
    var messages: std.ArrayList(AIMessage) = .empty;
    defer messages.deinit(std.testing.allocator);
    const msg: AIMessage = .{ .id = "", .role = .user, .content = huge, .timestamp = 0, .allocator = std.testing.allocator };
    try messages.append(std.testing.allocator, msg);
    try messages.append(std.testing.allocator, msg);
    var ctx: ConversationContext = .{ .id = "", .messages = messages, .allocator = std.testing.allocator };
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), ctx.totalTokens());
    messages = ctx.messages;
}
