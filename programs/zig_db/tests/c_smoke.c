/* Consumer test of include/zig_db.h + libzig_db.a: what a Swift or C host does. */
#include "zig_db.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr)                                                                    \
    do {                                                                               \
        int rc_ = (expr);                                                              \
        if (rc_ != ZDB_OK) {                                                           \
            fprintf(stderr, "%s:%d: %s -> %d (%s)\n", __FILE__, __LINE__, #expr, rc_, \
                    zdb_strerror(rc_));                                                \
            return 1;                                                                  \
        }                                                                              \
    } while (0)

int main(void) {
    const char *tmp = getenv("TMPDIR");
    char path[1024];
    snprintf(path, sizeof path, "%s/zig-db-c-smoke-%d.db", tmp ? tmp : "/tmp", (int)getpid());

    zdb_db *db;
    /* A small file that is not ours is refused and keeps its bytes. */
    static const char note[] = "call the bank\n";
    char back[64];
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(note, 1, sizeof note, f) != sizeof note || fclose(f) != 0) return 30;
    const int modes[] = {ZDB_SYNC_FSYNC, ZDB_READ_ONLY, ZDB_EXCLUSIVE, ZDB_UNLOCKED};
    for (size_t i = 0; i < sizeof modes / sizeof *modes; i++)
        if (zdb_open(path, modes[i], &db) != ZDB_ENOTDB || db != NULL) return 31;
    f = fopen(path, "rb");
    if (!f || fread(back, 1, sizeof back, f) != sizeof note || memcmp(back, note, sizeof note) != 0) return 32;
    fclose(f);
    unlink(path);

    if (zdb_open(path, 16u, &db) != ZDB_EINVAL || db != NULL) return 33;
    if (zdb_open(path, ZDB_READ_ONLY, &db) != ZDB_EACCESS || db != NULL) return 20;
    CHECK(zdb_open(path, ZDB_SYNC_FSYNC, &db));
    zdb_txn *w;
    CHECK(zdb_begin(db, 1, &w));
    CHECK(zdb_put(w, "b", 1, "two", 3));
    CHECK(zdb_put(w, "a", 1, "one", 3));
    CHECK(zdb_put(w, "c", 1, "three", 5));
    zdb_txn *busy;
    if (zdb_begin(db, 1, &busy) != ZDB_EBUSY || busy != NULL) return 2;
    if (zdb_begin_write_wait(db, 1, &busy) != ZDB_EBUSY || busy != NULL) return 21;
    zdb_db *second;
    if (zdb_open(path, ZDB_EXCLUSIVE, &second) != ZDB_ELOCKED || second != NULL) return 22;
    CHECK(zdb_open(path, ZDB_SYNC_FSYNC, &second));
    if (zdb_begin(second, 1, &busy) != ZDB_EBUSY) return 23;
    zdb_close(second);
    CHECK(zdb_vec_create(w, "emb", 3, ZDB_VEC_F32));
    const float v1[3] = {1, 0, 0}, v2[3] = {0, 1, 0};
    CHECK(zdb_vec_add(w, "emb", 10, v1, 3));
    CHECK(zdb_vec_add(w, "emb", 20, v2, 3));
    if (zdb_vec_add(w, "emb", 30, v1, 2) != ZDB_EMISMATCH) return 3;
    const char *doc = "Swift apps embed zig_db through the C ABI";
    CHECK(zdb_text_add(w, "notes", 7, doc, strlen(doc)));
    zdb_hit near[2];
    size_t got;
    if (zdb_vec_search_ann(w, "emb", v2, 3, 10, near, 2, &got) != ZDB_ENOINDEX) return 24;
    CHECK(zdb_vec_ann_enable(w, "emb", 0, 0));
    if (zdb_vec_ann_enable(w, "emb", 99, 0) != ZDB_EINVAL) return 25;
    CHECK(zdb_vec_search_ann(w, "emb", v2, 3, 10, near, 2, &got));
    if (got != 2 || near[0].id != 20) return 26;
    CHECK(zdb_commit(w));

    zdb_txn *r;
    CHECK(zdb_begin(db, 0, &r));
    const void *val;
    size_t vlen;
    CHECK(zdb_get(r, "b", 1, &val, &vlen));
    if (vlen != 3 || memcmp(val, "two", 3) != 0) return 4;
    if (zdb_get(r, "zz", 2, &val, &vlen) != ZDB_NOTFOUND) return 5;
    if (zdb_put(r, "x", 1, "y", 1) != ZDB_EREADONLY) return 6;

    zdb_cursor *cur;
    CHECK(zdb_cursor_open(r, &cur));
    const void *k;
    size_t klen;
    char order[4] = {0};
    int n = 0;
    for (int rc = zdb_cursor_get(cur, ZDB_FIRST, NULL, 0, &k, &klen, NULL, NULL); rc == ZDB_OK;
         rc = zdb_cursor_get(cur, ZDB_NEXT, NULL, 0, &k, &klen, NULL, NULL)) {
        if (n < 3) order[n] = *(const char *)k;
        n++;
    }
    if (n != 3 || memcmp(order, "abc", 3) != 0) return 7;
    zdb_cursor_close(cur);

    zdb_hit hits[4];
    size_t found;
    CHECK(zdb_vec_search(r, "emb", v2, 3, ZDB_COSINE, hits, 4, &found));
    if (found != 2 || hits[0].id != 20) return 8;
    CHECK(zdb_text_search(r, "notes", "embed ABI", 9, hits, 4, &found));
    if (found != 1 || hits[0].id != 7 || !(hits[0].score > 0)) return 9;
    if (zdb_vec_search(r, "nope", v1, 3, ZDB_COSINE, hits, 4, &found) != ZDB_ENOINDEX) return 10;
    zdb_abort(r);
    uint64_t before = 0, after = 0;
    CHECK(zdb_compact(db, 0, &before, &after));
    if (before == 0 || after == 0 || after > before) return 12;
    zdb_close(db);

    /* Reopen read-only: the commit is on disk. */
    CHECK(zdb_open(path, ZDB_READ_ONLY, &db));
    CHECK(zdb_begin(db, 0, &r));
    CHECK(zdb_get(r, "c", 1, &val, &vlen));
    if (vlen != 5) return 11;
    zdb_abort(r);
    zdb_close(db);
    CHECK(zdb_open(path, ZDB_EXCLUSIVE, &db));
    zdb_close(db);
    CHECK(zdb_open(path, ZDB_UNLOCKED, &db));
    zdb_close(db);
    unlink(path);
    strncat(path, "-lock", sizeof path - strlen(path) - 1);
    unlink(path);
    printf("c_smoke: ok (%s)\n", zdb_version());
    return 0;
}
