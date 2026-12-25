// libbpf_dump OBJECT [BTF]: every program of the object as libbpf would give it to the kernel,
// CO-RE relocated to the types in BTF (an ELF file or raw), as tab separated program, number,
// bytes, and the map that the instruction refers to. The file descriptor of a map is printed
// as 0. Needs root and links with -lbpf -lelf -lz.
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static struct bpf_object *obj;

static int dump(struct bpf_program *p, struct bpf_prog_load_opts *opts, long cookie) {
    const struct bpf_insn *insns = bpf_program__insns(p);
    size_t n = bpf_program__insn_cnt(p);
    for (size_t i = 0; i < n; i++) {
        struct bpf_insn x = insns[i];
        const char *name = "-";
        if (x.code == 0x18 && (x.src_reg == 1 || x.src_reg == 2)) {
            struct bpf_map *m;
            bpf_object__for_each_map(m, obj) if (bpf_map__fd(m) == x.imm) name = bpf_map__name(m);
            const char *dot = strrchr(name, '.');
            if (dot) // "demo_bpf.rodata"
                name = dot;
            x.imm = 0;
        }
        printf("%s\t%zu\t", bpf_program__name(p), i);
        for (int k = 0; k < 8; k++)
            printf("%02x", ((unsigned char *)&x)[k]);
        printf("\t%s\n", name);
        if (x.code == 0x18) {
            i++;
            printf("%s\t%zu\t", bpf_program__name(p), i);
            for (int k = 0; k < 8; k++)
                printf("%02x", ((unsigned char *)&insns[i])[k]);
            printf("\t-\n");
        }
    }
    return 0;
}

static int quiet(enum libbpf_print_level level, const char *format, va_list args) {
    return level == LIBBPF_DEBUG ? 0 : vfprintf(stderr, format, args);
}

int main(int argc, char **argv) {
    LIBBPF_OPTS(bpf_object_open_opts, opts, .btf_custom_path = argc > 2 ? argv[2] : NULL);
    LIBBPF_OPTS(libbpf_prog_handler_opts, h, .prog_prepare_load_fn = dump);
    libbpf_set_print(quiet);
    const char *sections[] = {"xdp", "socket"};
    libbpf_register_prog_handler("xdp", BPF_PROG_TYPE_XDP, 0, &h);
    libbpf_register_prog_handler("socket", BPF_PROG_TYPE_SOCKET_FILTER, 0, &h);
    // One at a time: the kernel may refuse any of them, and that ends the loading.
    for (int which = 0;; which++) {
        obj = bpf_object__open_file(argv[1], &opts);
        if (!obj)
            return 1;
        struct bpf_program *p, *mine = NULL;
        int n = 0;
        bpf_object__for_each_program(p, obj) {
            if (n++ == which)
                mine = p;
            bpf_program__set_autoload(p, p == mine);
        }
        if (!mine)
            return 0;
        bpf_object__load(obj);
        bpf_object__close(obj);
    }
}
