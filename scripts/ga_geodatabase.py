# /// script
# requires-python = ">=3.10"
# dependencies = ["pyogrio", "geopandas"]
# ///
"""Write Geoscience Australia's National Electricity Infrastructure geodatabase as the grid build's GA layers.

The build reads `ga_0.geojson` (substations), `ga_1.geojson` (power stations) and `ga_2.geojson`
(transmission lines) from a snapshot's raw folder. Use this when GA's map service is unreachable:
download the geodatabase archive (https://d28rz98at9flks.cloudfront.net/150022/150022_00_1.zip),
unzip it, then run

    uv run scripts/ga_geodatabase.py <National_Electricity_Infrastructure.gdb> <hive>/GRID/<snapshot>/raw

and rebuild with `build_grid_cache(config, raw_dir; snapshot, force_new = true)`.
"""

import sys

import pyogrio

LAYERS = (
    (0, "Electricity_Transmission_Substations"),
    (1, "Major_Power_Stations"),
    (2, "Electricity_Transmission_Lines"),
)


def main(gdb: str, raw_dir: str) -> None:
    for number, name in LAYERS:
        frame = pyogrio.read_dataframe(gdb, layer=name).to_crs(4326)
        pyogrio.write_dataframe(frame, f"{raw_dir}/ga_{number}.geojson", driver="GeoJSON")
        print(f"ga_{number}.geojson: {name}, {len(frame)} features")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
