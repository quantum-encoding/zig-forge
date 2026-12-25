// sections NAME...: the program type and attach type that libbpf gives to a section, tab
// separated. Links with -lbpf.
#include <bpf/libbpf.h>
#include <stdio.h>

int main(int argc, char **argv) {
    libbpf_set_print(NULL);
    for (int i = 1; i < argc; i++) {
        enum bpf_prog_type type;
        enum bpf_attach_type attach = 0;
        if (libbpf_prog_type_by_name(argv[i], &type, &attach) == 0)
            printf("%s\t%d\t%d\n", argv[i], type, attach);
    }
}
