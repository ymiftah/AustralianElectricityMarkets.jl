# 0120 Registration tables are read from the archive of the date range

## Status

Accepted.

## What

- Every monthly archive of `DUDETAILSUMMARY`, `DUDETAIL`, `GENUNITS`, `DUALLOC`, `STATION`,
  `STATIONOPERATINGSTATUS`, `INTERCONNECTOR` and `INTERCONNECTORCONSTRAINT` holds the whole table.
- The readers took the newest cached archive and resolved the version in force with `START_DATE`,
  `END_DATE` or `EFFECTIVEDATE`. A build of a past period therefore depended on which later archives
  were on disk. `read_constraint_terms` and `read_uigf` read `DUDETAILSUMMARY` from every archive.
- A build of a period must be reproducible from the archives of that period alone.

## How

- `_read_hive_snapshot(db, table, from, through)` returns the newest cached archive between the month
  of `from` and the month of `through`, and throws an `ArgumentError` naming the `populate` call when
  none is cached. `read_units`, `read_loss_factors`, `_registered_duids`, `read_demand`, `read_uigf`,
  `read_constraint_terms`, `read_interconnectors` and `read_interconnector_loss_parameters` read the
  tables above through it.
- `read_constraint_terms` maps connection points to units with the registration predicate of
  `read_units` (`START_DATE < last interval`, `END_DATE >= first interval`).
- Tables holding one version per archive (`GENCONDATA`, the `SPD*CONSTRAINT` tables, `LOSSMODEL`,
  `LOSSFACTORMODEL`, `MNSP_INTERCONNECTOR`) are still read across archives and bounded by
  `EFFECTIVEDATE`.

## Evidence

NEMDE builds of 2025-07-10, 2025-12-10, 2026-03-10 and 2026-06-10 from a local cache, before and after:

- the units built, their loss factors and the interconnectors are identical on the four days;
- `REGISTERED_UNTIL` differs on most units and stays beyond the range on all of them;
- `N_WDR_NO_SCADA` loses one unit term on 2026-03-10 and 2026-06-10: its connection point `NWDENC18`
  held `DRXNAD01` until 2026-01-20, and an older archive still had that row open;
- 24 to 27 wholesale demand response units become unavailable loads on the three earlier days, because
  the cached archives of those months were populated before `DISPATCHSUBTYPE` was read. AEMO's archives
  of 2025-07 and 2025-12 carry the column (328 and 357 `WDR` rows).

## Consequences

- Each simulated month needs its own archive of the registration tables cached.
- A cache populated before a column was added to `TABLE_SPECS` must be repopulated with
  `force_new = true` for the months simulated; the newest archive no longer supplies the column.
