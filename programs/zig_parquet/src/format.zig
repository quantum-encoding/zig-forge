//! What parquet.thrift describes. Names and numbers are those of the file.

pub const magic = "PAR1";
pub const magic_encrypted = "PARE";

pub const Type = enum(i32) { boolean = 0, int32 = 1, int64 = 2, int96 = 3, float = 4, double = 5, byte_array = 6, fixed_len_byte_array = 7, _ };

pub const ConvertedType = enum(i32) { utf8 = 0, map = 1, map_key_value = 2, list = 3, @"enum" = 4, decimal = 5, date = 6, time_millis = 7, time_micros = 8, timestamp_millis = 9, timestamp_micros = 10, uint_8 = 11, uint_16 = 12, uint_32 = 13, uint_64 = 14, int_8 = 15, int_16 = 16, int_32 = 17, int_64 = 18, json = 19, bson = 20, interval = 21, _ };

pub const Repetition = enum(i32) { required = 0, optional = 1, repeated = 2, _ };

pub const Encoding = enum(i32) { plain = 0, plain_dictionary = 2, rle = 3, bit_packed = 4, delta_binary_packed = 5, delta_length_byte_array = 6, delta_byte_array = 7, rle_dictionary = 8, byte_stream_split = 9, alp = 10, _ };

pub const Codec = enum(i32) { uncompressed = 0, snappy = 1, gzip = 2, lzo = 3, brotli = 4, lz4 = 5, zstd = 6, lz4_raw = 7, _ };

pub const PageType = enum(i32) { data = 0, index = 1, dictionary = 2, data_v2 = 3, _ };

pub const BoundaryOrder = enum(i32) { unordered = 0, ascending = 1, descending = 2, _ };

pub const SizeStatistics = struct {
    unencoded_byte_array_data_bytes: ?i64,
    repetition_level_histogram: ?[]const i64,
    definition_level_histogram: ?[]const i64,
    pub const fields = .{
        .{ 1, "unencoded_byte_array_data_bytes", .optional },
        .{ 2, "repetition_level_histogram", .optional },
        .{ 3, "definition_level_histogram", .optional },
    };
};

pub const BoundingBox = struct {
    xmin: f64,
    xmax: f64,
    ymin: f64,
    ymax: f64,
    zmin: ?f64,
    zmax: ?f64,
    mmin: ?f64,
    mmax: ?f64,
    pub const fields = .{
        .{ 1, "xmin", .required }, .{ 2, "xmax", .required }, .{ 3, "ymin", .required }, .{ 4, "ymax", .required },
        .{ 5, "zmin", .optional }, .{ 6, "zmax", .optional }, .{ 7, "mmin", .optional }, .{ 8, "mmax", .optional },
    };
};

pub const GeospatialStatistics = struct {
    bbox: ?BoundingBox,
    geospatial_types: ?[]const i32,
    pub const fields = .{ .{ 1, "bbox", .optional }, .{ 2, "geospatial_types", .optional } };
};

pub const Statistics = struct {
    /// Of old writers, which compared as signed bytes whatever the type.
    max: ?[]const u8,
    min: ?[]const u8,
    null_count: ?i64,
    distinct_count: ?i64,
    max_value: ?[]const u8,
    min_value: ?[]const u8,
    is_max_value_exact: ?bool,
    is_min_value_exact: ?bool,
    nan_count: ?i64,
    pub const fields = .{
        .{ 1, "max", .optional },
        .{ 2, "min", .optional },
        .{ 3, "null_count", .optional },
        .{ 4, "distinct_count", .optional },
        .{ 5, "max_value", .optional },
        .{ 6, "min_value", .optional },
        .{ 7, "is_max_value_exact", .optional },
        .{ 8, "is_min_value_exact", .optional },
        .{ 9, "nan_count", .optional },
    };
};

pub const TimeUnit = union(enum) {
    millis,
    micros,
    nanos,
    unknown: i16,
    pub const fields = .{ .{ 1, "millis" }, .{ 2, "micros" }, .{ 3, "nanos" } };
};

pub const LogicalType = union(enum) {
    string,
    map,
    list,
    @"enum",
    decimal: Decimal,
    date,
    time: Time,
    timestamp: Time,
    integer: Integer,
    null,
    json,
    bson,
    uuid,
    float16,
    variant: Variant,
    geometry: Geometry,
    geography: Geography,
    file,
    finite_vector: FiniteVector,
    unknown: i16,
    pub const fields = .{
        .{ 1, "string" },    .{ 2, "map" },        .{ 3, "list" },      .{ 4, "enum" },           .{ 5, "decimal" },
        .{ 6, "date" },      .{ 7, "time" },       .{ 8, "timestamp" }, .{ 10, "integer" },       .{ 11, "null" },
        .{ 12, "json" },     .{ 13, "bson" },      .{ 14, "uuid" },     .{ 15, "float16" },       .{ 16, "variant" },
        .{ 17, "geometry" }, .{ 18, "geography" }, .{ 19, "file" },     .{ 20, "finite_vector" },
    };

    pub const Decimal = struct {
        scale: i32,
        precision: i32,
        pub const fields = .{ .{ 1, "scale", .required }, .{ 2, "precision", .required } };
    };
    pub const Time = struct {
        utc: bool,
        unit: TimeUnit,
        pub const fields = .{ .{ 1, "utc", .required }, .{ 2, "unit", .required } };
    };
    pub const Integer = struct {
        bits: i8,
        signed: bool,
        pub const fields = .{ .{ 1, "bits", .required }, .{ 2, "signed", .required } };
    };
    pub const Variant = struct {
        version: ?i8,
        pub const fields = .{.{ 1, "version", .optional }};
    };
    pub const Geometry = struct {
        crs: ?[]const u8,
        pub const fields = .{.{ 1, "crs", .optional }};
    };
    pub const Geography = struct {
        crs: ?[]const u8,
        algorithm: ?EdgeInterpolation,
        pub const fields = .{ .{ 1, "crs", .optional }, .{ 2, "algorithm", .optional } };
    };
    pub const FiniteVector = struct {
        num_elements: i32,
        pub const fields = .{.{ 1, "num_elements", .required }};
    };
};

pub const EdgeInterpolation = enum(i32) { spherical = 0, vincenty = 1, thomas = 2, andoyer = 3, karney = 4, _ };

pub const SchemaElement = struct {
    type: ?Type = null,
    type_length: ?i32 = null,
    repetition: ?Repetition = null,
    name: []const u8,
    num_children: ?i32 = null,
    converted_type: ?ConvertedType = null,
    scale: ?i32 = null,
    precision: ?i32 = null,
    field_id: ?i32 = null,
    logical_type: ?LogicalType = null,
    pub const fields = .{
        .{ 1, "type", .optional },
        .{ 2, "type_length", .optional },
        .{ 3, "repetition", .optional },
        .{ 4, "name", .required },
        .{ 5, "num_children", .optional },
        .{ 6, "converted_type", .optional },
        .{ 7, "scale", .optional },
        .{ 8, "precision", .optional },
        .{ 9, "field_id", .optional },
        .{ 10, "logical_type", .optional },
    };
};

pub const DataPageHeader = struct {
    num_values: i32,
    encoding: Encoding,
    definition_level_encoding: Encoding,
    repetition_level_encoding: Encoding,
    statistics: ?Statistics,
    pub const fields = .{
        .{ 1, "num_values", .required },
        .{ 2, "encoding", .required },
        .{ 3, "definition_level_encoding", .required },
        .{ 4, "repetition_level_encoding", .required },
        .{ 5, "statistics", .optional },
    };
};

pub const DictionaryPageHeader = struct {
    num_values: i32,
    encoding: Encoding,
    is_sorted: ?bool,
    pub const fields = .{ .{ 1, "num_values", .required }, .{ 2, "encoding", .required }, .{ 3, "is_sorted", .optional } };
};

pub const DataPageHeaderV2 = struct {
    num_values: i32,
    num_nulls: i32,
    num_rows: i32,
    encoding: Encoding,
    definition_levels_byte_length: i32,
    repetition_levels_byte_length: i32,
    is_compressed: ?bool,
    statistics: ?Statistics,
    pub const fields = .{
        .{ 1, "num_values", .required },
        .{ 2, "num_nulls", .required },
        .{ 3, "num_rows", .required },
        .{ 4, "encoding", .required },
        .{ 5, "definition_levels_byte_length", .required },
        .{ 6, "repetition_levels_byte_length", .required },
        .{ 7, "is_compressed", .optional },
        .{ 8, "statistics", .optional },
    };
};

pub const PageHeader = struct {
    type: PageType,
    uncompressed_page_size: i32,
    compressed_page_size: i32,
    crc: ?i32,
    data: ?DataPageHeader,
    dictionary: ?DictionaryPageHeader,
    data_v2: ?DataPageHeaderV2,
    pub const fields = .{
        .{ 1, "type", .required },
        .{ 2, "uncompressed_page_size", .required },
        .{ 3, "compressed_page_size", .required },
        .{ 4, "crc", .optional },
        .{ 5, "data", .optional },
        .{ 7, "dictionary", .optional },
        .{ 8, "data_v2", .optional },
    };
};

pub const BloomFilterHeader = struct {
    num_bytes: i32,
    algorithm: Algorithm,
    hash: Hash,
    compression: Compression,
    pub const fields = .{ .{ 1, "num_bytes", .required }, .{ 2, "algorithm", .required }, .{ 3, "hash", .required }, .{ 4, "compression", .required } };
    pub const Algorithm = union(enum) {
        block,
        unknown: i16,
        pub const fields = .{.{ 1, "block" }};
    };
    pub const Hash = union(enum) {
        xxhash,
        unknown: i16,
        pub const fields = .{.{ 1, "xxhash" }};
    };
    pub const Compression = union(enum) {
        uncompressed,
        unknown: i16,
        pub const fields = .{.{ 1, "uncompressed" }};
    };
};

pub const KeyValue = struct {
    key: []const u8,
    value: ?[]const u8,
    pub const fields = .{ .{ 1, "key", .required }, .{ 2, "value", .optional } };
};

pub const SortingColumn = struct {
    column_idx: i32,
    descending: bool,
    nulls_first: bool,
    pub const fields = .{ .{ 1, "column_idx", .required }, .{ 2, "descending", .required }, .{ 3, "nulls_first", .required } };
};

pub const PageEncodingStats = struct {
    page_type: PageType,
    encoding: Encoding,
    count: i32,
    pub const fields = .{ .{ 1, "page_type", .required }, .{ 2, "encoding", .required }, .{ 3, "count", .required } };
};

pub const ColumnMetaData = struct {
    type: Type,
    encodings: []const Encoding,
    path_in_schema: []const []const u8,
    codec: Codec,
    num_values: i64,
    total_uncompressed_size: i64,
    total_compressed_size: i64,
    key_value_metadata: ?[]const KeyValue,
    data_page_offset: i64,
    index_page_offset: ?i64,
    dictionary_page_offset: ?i64,
    statistics: ?Statistics,
    encoding_stats: ?[]const PageEncodingStats,
    bloom_filter_offset: ?i64,
    bloom_filter_length: ?i32,
    size_statistics: ?SizeStatistics,
    geospatial_statistics: ?GeospatialStatistics,
    pub const fields = .{
        .{ 1, "type", .required },
        .{ 2, "encodings", .required },
        .{ 3, "path_in_schema", .required },
        .{ 4, "codec", .required },
        .{ 5, "num_values", .required },
        .{ 6, "total_uncompressed_size", .required },
        .{ 7, "total_compressed_size", .required },
        .{ 8, "key_value_metadata", .optional },
        .{ 9, "data_page_offset", .required },
        .{ 10, "index_page_offset", .optional },
        .{ 11, "dictionary_page_offset", .optional },
        .{ 12, "statistics", .optional },
        .{ 13, "encoding_stats", .optional },
        .{ 14, "bloom_filter_offset", .optional },
        .{ 15, "bloom_filter_length", .optional },
        .{ 16, "size_statistics", .optional },
        .{ 17, "geospatial_statistics", .optional },
    };
};

pub const EncryptionWithColumnKey = struct {
    path_in_schema: []const []const u8,
    key_metadata: ?[]const u8,
    pub const fields = .{ .{ 1, "path_in_schema", .required }, .{ 2, "key_metadata", .optional } };
};

pub const ColumnCryptoMetaData = union(enum) {
    footer_key,
    column_key: EncryptionWithColumnKey,
    unknown: i16,
    pub const fields = .{ .{ 1, "footer_key" }, .{ 2, "column_key" } };
};

pub const ColumnChunk = struct {
    file_path: ?[]const u8,
    file_offset: ?i64,
    meta_data: ?ColumnMetaData,
    offset_index_offset: ?i64,
    offset_index_length: ?i32,
    column_index_offset: ?i64,
    column_index_length: ?i32,
    crypto_metadata: ?ColumnCryptoMetaData,
    encrypted_column_metadata: ?[]const u8,
    pub const fields = .{
        .{ 1, "file_path", .optional },
        .{ 2, "file_offset", .optional },
        .{ 3, "meta_data", .optional },
        .{ 4, "offset_index_offset", .optional },
        .{ 5, "offset_index_length", .optional },
        .{ 6, "column_index_offset", .optional },
        .{ 7, "column_index_length", .optional },
        .{ 8, "crypto_metadata", .optional },
        .{ 9, "encrypted_column_metadata", .optional },
    };
};

pub const RowGroup = struct {
    columns: []const ColumnChunk,
    total_byte_size: i64,
    num_rows: i64,
    sorting_columns: ?[]const SortingColumn,
    file_offset: ?i64,
    total_compressed_size: ?i64,
    ordinal: ?i16,
    pub const fields = .{
        .{ 1, "columns", .required },
        .{ 2, "total_byte_size", .required },
        .{ 3, "num_rows", .required },
        .{ 4, "sorting_columns", .optional },
        .{ 5, "file_offset", .optional },
        .{ 6, "total_compressed_size", .optional },
        .{ 7, "ordinal", .optional },
    };
};

pub const ColumnOrder = union(enum) {
    type_defined,
    ieee754_total,
    int96_timestamp,
    unknown: i16,
    pub const fields = .{ .{ 1, "type_defined" }, .{ 2, "ieee754_total" }, .{ 3, "int96_timestamp" } };
};

pub const PageLocation = struct {
    offset: i64,
    compressed_page_size: i32,
    first_row_index: i64,
    pub const fields = .{ .{ 1, "offset", .required }, .{ 2, "compressed_page_size", .required }, .{ 3, "first_row_index", .required } };
};

pub const OffsetIndex = struct {
    page_locations: []const PageLocation,
    unencoded_byte_array_data_bytes: ?[]const i64,
    pub const fields = .{ .{ 1, "page_locations", .required }, .{ 2, "unencoded_byte_array_data_bytes", .optional } };
};

pub const ColumnIndex = struct {
    null_pages: []const bool,
    min_values: []const []const u8,
    max_values: []const []const u8,
    boundary_order: BoundaryOrder,
    null_counts: ?[]const i64,
    repetition_level_histograms: ?[]const i64,
    definition_level_histograms: ?[]const i64,
    nan_counts: ?[]const i64,
    pub const fields = .{
        .{ 1, "null_pages", .required },
        .{ 2, "min_values", .required },
        .{ 3, "max_values", .required },
        .{ 4, "boundary_order", .required },
        .{ 5, "null_counts", .optional },
        .{ 6, "repetition_level_histograms", .optional },
        .{ 7, "definition_level_histograms", .optional },
        .{ 8, "nan_counts", .optional },
    };
};

pub const EncryptionAlgorithm = union(enum) {
    aes_gcm_v1,
    aes_gcm_ctr_v1,
    unknown: i16,
    pub const fields = .{ .{ 1, "aes_gcm_v1" }, .{ 2, "aes_gcm_ctr_v1" } };
};

pub const FileMetaData = struct {
    version: i32,
    schema: []const SchemaElement,
    num_rows: i64,
    row_groups: []const RowGroup,
    key_value_metadata: ?[]const KeyValue,
    created_by: ?[]const u8,
    column_orders: ?[]const ColumnOrder,
    encryption_algorithm: ?EncryptionAlgorithm,
    footer_signing_key_metadata: ?[]const u8,
    pub const fields = .{
        .{ 1, "version", .required },
        .{ 2, "schema", .required },
        .{ 3, "num_rows", .required },
        .{ 4, "row_groups", .required },
        .{ 5, "key_value_metadata", .optional },
        .{ 6, "created_by", .optional },
        .{ 7, "column_orders", .optional },
        .{ 8, "encryption_algorithm", .optional },
        .{ 9, "footer_signing_key_metadata", .optional },
    };
};
