# Build the open-data grid cache, reading the OpenElectricity API key from `.env`.
#   julia --project=AustralianElectricityMarkets/test scripts/populate_grid.jl [--hive FOLDER] [--env FILE] [--force-new] [--refresh-facilities]
using AustralianElectricityMarketsData
using AustralianElectricityMarkets: HiveConfiguration
using Dates

const AEMData = AustralianElectricityMarketsData
const Cache = AEMData.AustralianElectricityMarketsCache

"""
    read_dotenv(path) -> Dict{String, String}

`KEY=VALUE` pairs of a `.env` file; blank lines and `#` comments are skipped and surrounding
quotes are removed. An absent file gives an empty dictionary.
"""
function read_dotenv(path::AbstractString)::Dict{String, String}
    values = Dict{String, String}()
    isfile(path) || return values
    for line in eachline(path)
        text = strip(line)
        (isempty(text) || startswith(text, "#") || !occursin('=', text)) && continue
        key, value = strip.(split(text, '='; limit = 2))
        key = strip(replace(key, r"^export\s+" => ""))
        if length(value) >= 2 && first(value) == last(value) && first(value) in ('"', '\'')
            value = value[2:(end - 1)]
        end
        values[String(key)] = String(value)
    end
    return values
end

function main(args = ARGS)
    hive = joinpath(homedir(), ".nemdb_cache")
    force_new = "--force-new" in args
    refresh = "--refresh-facilities" in args
    i = findfirst(==("--hive"), args)
    isnothing(i) || (hive = args[i + 1])
    config = HiveConfiguration(; hive_location = hive)

    j = findfirst(==("--env"), args)
    env_file = isnothing(j) ? joinpath(@__DIR__, "..", ".env") : args[j + 1]
    key = get(read_dotenv(env_file), "OPENELECTRICITY_API_KEY", "")
    if isempty(key)
        @warn "No OPENELECTRICITY_API_KEY in $(normpath(env_file)); using the published facility snapshot without plant boundaries"
    end
    oe_api_key = isempty(key) ? nothing : key

    if refresh
        isnothing(oe_api_key) && error("--refresh-facilities needs OPENELECTRICITY_API_KEY in $(normpath(env_file))")
        snapshot = last(Cache.grid_snapshots(config))
        raw = joinpath(dirname(Cache.grid_cache_path(config; snapshot)), "raw")
        AEMData._download_oe_facilities(joinpath(raw, "oe_facilities.json"), oe_api_key)
        path = build_grid_cache(config, raw; snapshot, force_new = true)
    else
        path = populate_grid(config; force_new, oe_api_key)
    end
    println("grid cache: ", path)
    return
end

abspath(PROGRAM_FILE) == (@__FILE__) && main()
