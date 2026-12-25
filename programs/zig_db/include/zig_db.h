/*
 * zig_db: an embedded, single-writer, copy-on-write B+tree database (pure Zig).
 * C ABI over the Zig module; link libzig_db.a. Format and guarantees: SPEC.md.
 *
 * Return codes: ZDB_OK (0), ZDB_NOTFOUND (1), or a negative ZDB_E* error.
 * zdb_strerror() names any code.
 *
 * Ownership:
 *   - zdb_db, zdb_txn and zdb_cursor handles are allocated by the library and freed by
 *     zdb_close, zdb_commit / zdb_abort, and zdb_cursor_close respectively. zdb_commit
 *     frees the transaction even when it fails.
 *   - Keys and values returned through out-parameters point into library memory. They stay
 *     valid until the next call on the same transaction (zdb_get) or cursor
 *     (zdb_cursor_get), and never past the end of the transaction. Copy what you keep.
 *   - Hit arrays and every input buffer belong to the caller; the library only reads
 *     inputs during the call and writes at most `cap` hits.
 *   - Close every cursor before its transaction ends and end every transaction before
 *     zdb_close.
 *
 * Threads: one write transaction at a time per database; read transactions may run on
 * any thread concurrently with the writer. A transaction or cursor is used by one
 * thread at a time.
 *
 * Processes: by default any number of processes may open one file; one writes at a time
 * and the others read snapshots. A lock file, `<path>-lock`, appears beside it; leave it
 * alone while the database is open. Network and FUSE filesystems are refused
 * (ZDB_ENOLOCKS). After fork() the child must open its own handle; it may still end
 * transactions and close the inherited one. SPEC.md section 12 has the rules.
 *
 * Limits: keys 1..511 bytes, values up to 1 GiB, index names 1..64 bytes.
 */
#ifndef ZIG_DB_H
#define ZIG_DB_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct zdb_db zdb_db;
typedef struct zdb_txn zdb_txn;
typedef struct zdb_cursor zdb_cursor;

enum {
    ZDB_OK = 0,
    ZDB_NOTFOUND = 1,
    ZDB_EINVAL = -1,     /* bad argument (null pointer, unknown op or kind) */
    ZDB_ECORRUPT = -2,   /* a page failed its checksum or structure check */
    ZDB_ENOTDB = -3,     /* the file is not a zig_db database; it was not changed */
    ZDB_EIO = -4,
    ZDB_ENOSPACE = -5,
    ZDB_ENOMEM = -6,
    ZDB_EKEYSIZE = -7,   /* key empty or longer than 511 bytes */
    ZDB_EVALSIZE = -8,   /* value larger than 1 GiB */
    ZDB_EREADONLY = -9,  /* write on a read transaction or read-only database */
    ZDB_EBUSY = -10,     /* another write transaction is open, here or in another process */
    ZDB_EREADERS = -11,  /* too many concurrent read transactions */
    ZDB_EPOISONED = -12, /* an earlier commit failed; close and reopen */
    ZDB_ETXN = -13,      /* transaction finished, or failed and must be aborted */
    ZDB_ENOINDEX = -14,  /* no vector index of that name, or no approximate index on it */
    ZDB_EMISMATCH = -15, /* index dimension or kind differs from the call */
    ZDB_EACCESS = -16,   /* file not found or permission denied */
    ZDB_ELOCKED = -17,   /* open exclusively elsewhere, or open when exclusive was asked for */
    ZDB_ENOLOCKS = -18,  /* filesystem or kernel cannot keep processes apart (see below) */
    ZDB_ESESSION = -19,  /* the lock file or database file was replaced, or opened by another link */
    ZDB_EFORKED = -20    /* handle inherited through fork: open the database again */
};

/* zdb_open flags; any other bit is ZDB_EINVAL */
#define ZDB_READ_ONLY 1u
/* Darwin: commit with fsync instead of F_FULLFSYNC (survives an OS crash, not power loss). */
#define ZDB_SYNC_FSYNC 2u
/* No other process, and no other handle, may open the file: ZDB_ELOCKED if one has it. */
#define ZDB_EXCLUSIVE 4u
/* Take no locks. The caller guarantees that one handle at a time uses the file. */
#define ZDB_UNLOCKED 8u

/* zdb_cursor_get ops */
#define ZDB_FIRST 0
#define ZDB_LAST 1
#define ZDB_NEXT 2
#define ZDB_PREV 3
#define ZDB_SEEK 4 /* first key >= seek_key */

/* Vector kinds and metrics */
#define ZDB_VEC_F32 0
#define ZDB_VEC_I8 1
#define ZDB_COSINE 0
#define ZDB_DOT 1

typedef struct zdb_hit {
    uint64_t id;
    float score;
} zdb_hit;

/* Open the database file at `path`, creating it unless ZDB_READ_ONLY is given. */
int zdb_open(const char *path, uint32_t flags, zdb_db **out);
void zdb_close(zdb_db *db);

/* write != 0: the write transaction (ZDB_EBUSY if one is open); else a read snapshot. */
int zdb_begin(zdb_db *db, int write, zdb_txn **out);
/* As zdb_begin(db, 1, out), but waits up to timeout_ms for another write transaction. */
int zdb_begin_write_wait(zdb_db *db, uint32_t timeout_ms, zdb_txn **out);
/* Durable when it returns ZDB_OK. Frees `txn` in every case. Read transactions just end. */
int zdb_commit(zdb_txn *txn);
/* Discards a write transaction or ends a read one. Frees `txn`. */
void zdb_abort(zdb_txn *txn);

/* Shorten the file: move pages into free space and cut off the end, in several write
 * transactions, each waiting up to wait_ms for another writer. Sizes are in 4096-byte pages;
 * either pointer may be NULL. Open read transactions keep the pages they need: run it again
 * after they end. */
int zdb_compact(zdb_db *db, uint32_t wait_ms, uint64_t *pages_before, uint64_t *pages_after);

int zdb_get(zdb_txn *txn, const void *key, size_t klen, const void **val, size_t *vlen);
int zdb_put(zdb_txn *txn, const void *key, size_t klen, const void *val, size_t vlen);
/* ZDB_NOTFOUND if the key was absent. */
int zdb_del(zdb_txn *txn, const void *key, size_t klen);

/* Ordered iteration; in a write transaction a cursor follows later puts and deletes. */
int zdb_cursor_open(zdb_txn *txn, zdb_cursor **out);
void zdb_cursor_close(zdb_cursor *cur);
/* Any of key/klen/val/vlen may be NULL. ZDB_NOTFOUND past either end. */
int zdb_cursor_get(zdb_cursor *cur, int op, const void *seek_key, size_t seek_len,
                   const void **key, size_t *klen, const void **val, size_t *vlen);

/* Exact-scan vector index; `name` is NUL-terminated. Creating an existing index with the
 * same dim and kind is a no-op. */
int zdb_vec_create(zdb_txn *txn, const char *name, uint32_t dim, int kind);
int zdb_vec_add(zdb_txn *txn, const char *name, uint64_t id, const float *vec, uint32_t dim);
int zdb_vec_remove(zdb_txn *txn, const char *name, uint64_t id);
/* Best `cap` hits, best first; `*found` = how many were written. */
int zdb_vec_search(zdb_txn *txn, const char *name, const float *query, uint32_t dim, int metric,
                   zdb_hit *hits, size_t cap, size_t *found);

/* Approximate search beside the exact one, for cosine similarity. Enable builds a graph over
 * the vectors present and keeps it current from then on, inside the transaction like any
 * other change; m and ef_construction 0 mean the defaults (16, 128). Search looks at part of
 * the index and may miss some of the best hits: a larger ef finds more and takes longer. The
 * scores it returns are exact. ZDB_ENOINDEX without zdb_vec_ann_enable. */
int zdb_vec_ann_enable(zdb_txn *txn, const char *name, uint32_t m, uint32_t ef_construction);
int zdb_vec_ann_disable(zdb_txn *txn, const char *name);
int zdb_vec_search_ann(zdb_txn *txn, const char *name, const float *query, uint32_t dim,
                       uint32_t ef, zdb_hit *hits, size_t cap, size_t *found);

/* Full-text index with BM25 ranking; adding a doc id again replaces it. */
int zdb_text_add(zdb_txn *txn, const char *name, uint64_t doc, const char *text, size_t len);
int zdb_text_remove(zdb_txn *txn, const char *name, uint64_t doc);
int zdb_text_search(zdb_txn *txn, const char *name, const char *query, size_t len,
                    zdb_hit *hits, size_t cap, size_t *found);

/* Static strings; never free them. */
const char *zdb_strerror(int code);
const char *zdb_version(void);

#ifdef __cplusplus
}
#endif

#endif /* ZIG_DB_H */
