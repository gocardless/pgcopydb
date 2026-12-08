/*
 * src/bin/pgcopydb/index_workers.h
 *   Share a table's CPU budget as parallel workers across its index builds.
 *
 * Licensed under the PostgreSQL License.
 *
 */
#ifndef INDEX_WORKERS_H
#define INDEX_WORKERS_H

#include <stdbool.h>
#include <stdint.h>

void index_workers_allocate(const bool *eligible,
							int count,
							int workersFree,
							int maxPerBuild,
							int *workersOut);

int index_workers_postgres_limit(int64_t blocks, int minScanBlocks);

#endif /* INDEX_WORKERS_H */
