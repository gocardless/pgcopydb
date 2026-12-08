/*
 * src/bin/pgcopydb/index_workers.c
 *   Share a table's CPU budget as parallel workers across its index builds.
 *
 * Licensed under the PostgreSQL License.
 *
 */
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
