//! See README.md for where these are from.
pub const rfc9669 = @embedFile("rfc9669.tsv");
pub const conformance = @embedFile("conformance.tsv");
pub const llvm = @embedFile("llvm.tsv");
pub const attr = @embedFile("attr.tsv");
pub const demo_object = @embedFile("objects/demo.bpf.o");
pub const core_object = @embedFile("objects/core.bpf.o");
pub const target_object = @embedFile("objects/target.o");
pub const demo_libbpf = @embedFile("objects/demo.libbpf.tsv");
pub const core_libbpf = @embedFile("objects/core.libbpf.tsv");
pub const sections = @embedFile("sections.tsv");
