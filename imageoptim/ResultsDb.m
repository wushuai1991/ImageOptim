
#import "ResultsDb.h"
#import "log.h"
#include <sqlite3.h>
#include <arpa/inet.h>

// 缓存的保留上限。这张表以前只增不删，长期使用会无限膨胀；
// 修剪只会让缓存没命中（多做一次优化），不影响正确性。
static const int kMaxCachedResults = 20000;

// 哈希槽位数：SHA-256 = 32 字节 = 8 × uint32_t
enum { kHashWords = 8 };

// 把哈希转成 32 字节大端数据，与旧版 x'%08x...' 字面量的字节序列一致，
// 老缓存行（主键是同一个 BLOB）继续命中。
static NSData *hashData(const uint32_t *hash) {
    uint32_t be[kHashWords];
    for (int i = 0; i < kHashWords; i++) {
        be[i] = htonl(hash[i]);
    }
    return [NSData dataWithBytes:be length:sizeof(be)];
}

// 注意：这里必须写成内联表达式而不是 helper 函数——
// Release 下 NDEBUG 会把 assert 整个编译掉，helper 会变成未使用函数触发 -Wunused-function。
#define IOAssertHashNonZero(hash) assert((hash)[0] | (hash)[1] | (hash)[2] | (hash)[3] | (hash)[4] | (hash)[5] | (hash)[6] | (hash)[7])

@implementation ResultsDb {
    sqlite3 *db;
    dispatch_queue_t sqlitequeue;
    sqlite3_stmt *selectStmt;
    sqlite3_stmt *insertStmt;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSURL *cachesPath = [[NSFileManager defaultManager] URLForDirectory:NSCachesDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:nil];
        NSURL *cachesWithBundlePath = [cachesPath URLByAppendingPathComponent:[[NSBundle mainBundle] bundleIdentifier] isDirectory:YES];
        [[NSFileManager defaultManager] createDirectoryAtURL:cachesWithBundlePath withIntermediateDirectories:YES attributes:nil error:nil];
        if ([[NSFileManager defaultManager] fileExistsAtPath:[cachesPath URLByAppendingPathComponent:@"ImageOptimResults.db"].path]) {
            [[NSFileManager defaultManager] moveItemAtURL:[cachesPath URLByAppendingPathComponent:@"ImageOptimResults.db"] toURL:[cachesWithBundlePath URLByAppendingPathComponent:@"Results.db"] error:nil];
        }
        cachesPath = [cachesWithBundlePath URLByAppendingPathComponent:@"Results.db"];
        IODebug(@"Results cache is in %@", cachesPath.path);
        if (SQLITE_OK != sqlite3_open([cachesPath.path fileSystemRepresentation], &db)) {
            IOWarn(@"Failed to open db: %s", sqlite3_errmsg(db));
            sqlite3_close(db);
            db = NULL;
            return nil;
        }
        sqlitequeue = dispatch_queue_create("imageoptim sqlite", DISPATCH_QUEUE_SERIAL);
        dispatch_async(sqlitequeue, ^() {
            char *err = NULL;

            // pragma 单独一条 exec：万一文件系统不支持 WAL，也不能连带把下面的建表语句一起废掉
            if (SQLITE_OK != sqlite3_exec(self->db, "PRAGMA journal_mode=WAL;PRAGMA synchronous=NORMAL;", NULL, NULL, &err)) {
                IOWarn(@"Failed to set pragmas: %s", err);
                sqlite3_free(err);
                err = NULL;
            }

            if (SQLITE_OK != sqlite3_exec(self->db, "CREATE TABLE IF NOT EXISTS results(inputs_hashsh BLOB(32) NOT NULL PRIMARY KEY, size INT NOT NULL, status INT NOT NULL DEFAULT 0);",
                                          NULL, NULL, &err)) {
                IOWarn(@"Failed to create tables: %s", err);
                sqlite3_free(err);
                err = NULL;
            }

            NSString *prune = [NSString stringWithFormat:
                               @"DELETE FROM results WHERE rowid NOT IN (SELECT rowid FROM results ORDER BY rowid DESC LIMIT %d)", kMaxCachedResults];
            if (SQLITE_OK != sqlite3_exec(self->db, prune.UTF8String, NULL, NULL, &err)) {
                IOWarn(@"Failed to prune results: %s", err);
                sqlite3_free(err);
                err = NULL;
            }

            // 预编译语句只在 sqlitequeue 上访问（队列串行），init 块先于后续查询入队，顺序安全。
            if (SQLITE_OK != sqlite3_prepare_v2(self->db, "SELECT 1 FROM results WHERE inputs_hashsh = ? LIMIT 1", -1, &self->selectStmt, NULL)) {
                IOWarn(@"Failed to prepare select: %s", sqlite3_errmsg(self->db));
                self->selectStmt = NULL;
            }
            if (SQLITE_OK != sqlite3_prepare_v2(self->db, "INSERT OR REPLACE INTO results(inputs_hashsh, size, status) VALUES(?, ?, 1)", -1, &self->insertStmt, NULL)) {
                IOWarn(@"Failed to prepare insert: %s", sqlite3_errmsg(self->db));
                self->insertStmt = NULL;
            }
        });
    }
    return self;
}

- (void)dealloc {
    // 不让 block 捕获 self：dealloc 期间对 self 做 retain 会有风险，和原来一样先把指针取成本地变量。
    sqlite3 *dbtmp = db;
    sqlite3_stmt *selectTmp = selectStmt;
    sqlite3_stmt *insertTmp = insertStmt;
    selectStmt = NULL;
    insertStmt = NULL;
    if (dbtmp) {
        dispatch_sync(sqlitequeue, ^() {
            if (selectTmp) {
                sqlite3_finalize(selectTmp);
            }
            if (insertTmp) {
                sqlite3_finalize(insertTmp);
            }
            sqlite3_close(dbtmp);
        });
    }
    sqlitequeue = nil;
}

- (void)setUnoptimizableFileHash:(uint32_t[static 8])hash size:(NSUInteger)byteSizeOnDisk {
    IOAssertHashNonZero(hash);
    NSData *blob = hashData(hash);

    dispatch_sync(sqlitequeue, ^() {
        if (!self->insertStmt) {
            IOWarn(@"Results cache insert statement unavailable");
            return;
        }
        sqlite3_bind_blob(self->insertStmt, 1, blob.bytes, (int)blob.length, SQLITE_TRANSIENT);
        sqlite3_bind_int64(self->insertStmt, 2, (sqlite3_int64)byteSizeOnDisk);
        if (SQLITE_DONE != sqlite3_step(self->insertStmt)) {
            IOWarn(@"Results cache insert failed: %s", sqlite3_errmsg(self->db));
        }
        sqlite3_reset(self->insertStmt);
        sqlite3_clear_bindings(self->insertStmt);
    });
}

- (BOOL)getResultWithHash:(uint32_t[static 8])hash {
    IOAssertHashNonZero(hash);
    NSData *blob = hashData(hash);

    BOOL __block found = NO;
    dispatch_sync(sqlitequeue, ^() {
        if (!self->selectStmt) {
            IOWarn(@"Results cache select statement unavailable");
            return;
        }
        sqlite3_bind_blob(self->selectStmt, 1, blob.bytes, (int)blob.length, SQLITE_TRANSIENT);
        int rc = sqlite3_step(self->selectStmt);
        if (rc == SQLITE_ROW) {
            found = YES;
        } else if (rc != SQLITE_DONE) {
            IOWarn(@"Results cache select failed: %s", sqlite3_errmsg(self->db));
        }
        sqlite3_reset(self->selectStmt);
        sqlite3_clear_bindings(self->selectStmt);
    });
    return found;
}

@end
