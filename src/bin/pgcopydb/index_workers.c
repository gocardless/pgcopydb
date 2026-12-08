/*
 * src/bin/pgcopydb/index_workers.c
 *   Share a table's CPU budget as parallel workers across its index builds.
 *
 * Licensed under the PostgreSQL License.
 *
 */
#include <limits.h>
#include <string.h>

#include "index_workers.h"


/*
 * index_workers_allocate shares workersFree parallel workers equally across
 * the eligible index builds, at most maxPerBuild each, and writes each build's
 * share to workersOut (0 for builds not eligible). Workers left after an even
 * split go one each to the eligible builds in array order.
 *
 * Index size plays no part: on a source with bloated indexes it says little
 * about the cost of building them again on the target.
 */
void
index_workers_allocate(const bool *eligible,
					   int count,
					   int workersFree,
					   int maxPerBuild,
					   int *workersOut)
{
	memset(workersOut, 0, count * sizeof(int));

	if (count == 0 || workersFree <= 0 || maxPerBuild <= 0)
	{
		return;
	}

	int builds = 0;

	for (int i = 0; i < count; i++)
	{
		if (eligible[i])
		{
			++builds;
		}
	}

	if (builds == 0)
	{
		return;
	}

	int share = workersFree / builds;
	int left = workersFree % builds;

	if (share >= maxPerBuild)
	{
		share = maxPerBuild;
		left = 0;
	}

	for (int i = 0; i < count; i++)
	{
		if (eligible[i])
		{
			workersOut[i] = share + (left > 0 ? 1 : 0);

			if (left > 0)
			{
				--left;
			}
		}
	}
}


/*
 * index_workers_postgres_limit returns how many parallel workers Postgres
 * gives a CREATE INDEX on a table of the given size in blocks, when
 * min_parallel_table_scan_size is minScanBlocks and the table has no
 * parallel_workers storage parameter. It follows compute_parallel_worker():
 * none below the threshold, then one more each time the table triples past
 * it. Postgres starts no more than this whatever
 * max_parallel_maintenance_workers is set to.
 */
int
index_workers_postgres_limit(int64_t blocks, int minScanBlocks)
{
	if (blocks < minScanBlocks)
	{
		return 0;
	}

	int workers = 1;
	int64_t threshold = minScanBlocks > 1 ? minScanBlocks : 1;

	while (blocks >= threshold * 3)
	{
		++workers;
		threshold *= 3;

		if (threshold > INT_MAX / 3)
		{
			break;
		}
	}

	return workers;
}
