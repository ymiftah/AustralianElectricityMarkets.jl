# ── Open-data grid downloads ─────────────────────────────────────────────────

"NEM states queried from OpenStreetMap, in the order that decides which state keeps a shared feature."
const _NEM_STATES = ("QLD", "NSW", "ACT", "VIC", "SA", "TAS")

const _OVERPASS_ENDPOINT = "https://overpass-api.de/api/interpreter"
const _GA_LAYER_URL = "https://services.ga.gov.au/gis/rest/services/National_Electricity_Infrastructure/MapServer"
const _GA_PAGE_SIZE = 1000
const _FACILITIES_URL = "https://github.com/ymiftah/nemdb/releases/download/data-v2/facilities_nem.parquet"
const _OE_FACILITIES_URL = "https://api.openelectricity.org.au/v4/facilities/?network_id=NEM"
const _GRID_USER_AGENT = "AustralianElectricityMarkets.jl"
const _OVERPASS_RETRY_STATUSES = (429, 502, 503, 504)

"""
    _overpass_query(state::AbstractString)::String

Overpass QL selecting the power lines, cables, substations and plants inside the NEM state
`state` (`QLD`, `NSW`, `ACT`, `VIC`, `SA` or `TAS`), with node ids and geometry.

# Arguments
- `state`: state code, matched against `ISO3166-2 = AU-<state>`.

# Returns
- `String`: the query text.
"""
function _overpass_query(state::AbstractString)::String
    return """
    [out:json][timeout:600];
    area["ISO3166-2"="AU-$(state)"]->.a;
    (
      way(area.a)["power"~"^(line|cable)\$"];
      nwr(area.a)["power"="substation"];
      nwr(area.a)["power"="plant"];
    );
    out body geom;
    """
end

"""
    _overpass_places_query(states = _NEM_STATES)::String

Overpass QL selecting the city, town, suburb, village and hamlet place nodes of the NEM states, with
their coordinates and tags.

# Arguments
- `states`: state codes, matched against `ISO3166-2 = AU-<state>`.

# Returns
- `String`: the query text.
"""
function _overpass_places_query(states = _NEM_STATES)::String
    areas = join(("  area[\"ISO3166-2\"=\"AU-$(s)\"];" for s in states), "\n")
    return """
    [out:json][timeout:600];
    (
    $(areas)
    )->.a;
    node(area.a)["place"~"^(city|town|suburb|village|hamlet)\$"];
    out body;
    """
end

"""
    _download_overpass(state, dest; query = _overpass_query(state), endpoint = _OVERPASS_ENDPOINT,
        post = HTTP.post, max_attempts = 6, sleep_fn = sleep)

POST `query` (by default [`_overpass_query`](@ref) for `state`) to an Overpass endpoint and write
the JSON answer to `dest`, retrying 429, 502, 503 and 504 answers with exponential backoff.

# Arguments
- `state`: state code, or a label of the query in error messages.
- `dest`: output file path; its directory is created.
- `query`: Overpass QL text.
- `endpoint`: Overpass interpreter URL.
- `post`: request function, `post(url, headers, body; kwargs...)`; injectable for tests.
- `max_attempts`: attempts before a `TransientDownloadError`.
- `sleep_fn`: backoff sleep function.

# Returns
- `String`: `dest`.
"""
function _download_overpass(
        state::AbstractString, dest::AbstractString;
        query::AbstractString = _overpass_query(state),
        endpoint::AbstractString = _OVERPASS_ENDPOINT, post = HTTP.post,
        max_attempts::Integer = 6, sleep_fn = sleep,
    )::String
    headers = [
        "User-Agent" => _GRID_USER_AGENT,
        "Content-Type" => "application/x-www-form-urlencoded",
    ]
    body = "data=" * HTTP.URIs.escapeuri(query)
    mkpath(dirname(dest))
    reason = "unknown"
    for attempt in 1:max_attempts
        response = post(
            String(endpoint), headers, body;
            status_exception = false, retry = false, readtimeout = 900,
        )
        if response.status == 200
            write(dest, response.body)
            return String(dest)
        end
        response.status in _OVERPASS_RETRY_STATUSES ||
            throw(MissingDataError("Overpass answered HTTP $(response.status) for $(state)"))
        reason = "HTTP $(response.status)"
        attempt < max_attempts && sleep_fn(min(2.0^attempt * 5, 120.0))
    end
    throw(TransientDownloadError("Overpass kept failing for $(state) ($(reason))"))
end

"""
    _download_places(dest::AbstractString; kwargs...)::String

Download the place nodes of [`_overpass_places_query`](@ref) to `dest` with
[`_download_overpass`](@ref), whose keyword arguments it passes on.

# Arguments
- `dest`: output file path.

# Returns
- `String`: `dest`.
"""
function _download_places(dest::AbstractString; kwargs...)::String
    return _download_overpass("places", dest; query = _overpass_places_query(), kwargs...)
end

"""
    _ga_page_url(layer::Integer, offset::Integer)::String

Query URL of one page of a Geoscience Australia National Electricity Infrastructure layer.

# Arguments
- `layer`: layer number (0 substations, 1 power stations, 2 transmission lines).
- `offset`: `resultOffset` of the page.

# Returns
- `String`: the URL.
"""
function _ga_page_url(layer::Integer, offset::Integer)::String
    return "$(_GA_LAYER_URL)/$(layer)/query?where=1%3D1&outFields=*&outSR=4326&f=geojson" *
        "&resultOffset=$(offset)&resultRecordCount=$(_GA_PAGE_SIZE)"
end

"""
    _download_feature_pages(page_url, page_size, dest, label; http_get = HTTP.get, readtimeout = 120)

Page through an ArcGIS GeoJSON query, `page_url(offset)` for each offset, until a page holds fewer
than `page_size` features, and write one merged GeoJSON FeatureCollection.

# Arguments
- `page_url`: function from a record offset to the URL of that page.
- `page_size`: records requested per page.
- `dest`: output file path; its directory is created.
- `label`: name of the layer in error messages.
- `http_get`: request function, `http_get(url; kwargs...)` returning a response with `status`
  and `body`.
- `readtimeout`: read timeout of each request in seconds.

# Returns
- `String`: `dest`.
"""
function _download_feature_pages(
        page_url, page_size::Integer, dest::AbstractString, label::AbstractString;
        http_get = HTTP.get, readtimeout::Integer = 120,
    )::String
    features = String[]
    offset = 0
    while true
        response = http_get(
            page_url(offset);
            headers = ["User-Agent" => _GRID_USER_AGENT], status_exception = false,
            retry = false, readtimeout,
        )
        response.status == 200 ||
            throw(MissingDataError("$(label) answered HTTP $(response.status)"))
        page = JSON3.read(response.body)
        found = get(page, :features, nothing)
        isnothing(found) && throw(MissingDataError("$(label) returned no features field"))
        append!(features, JSON3.write(feature) for feature in found)
        length(found) < page_size && break
        offset += length(found)
    end
    mkpath(dirname(dest))
    write(dest, """{"type":"FeatureCollection","features":[""" * join(features, ",") * "]}")
    return String(dest)
end

"""
    _download_ga_layer(layer, dest; http_get = HTTP.get)

Page through a Geoscience Australia layer and write one merged GeoJSON FeatureCollection.

# Arguments
- `layer`: layer number (0 substations, 1 power stations, 2 transmission lines).
- `dest`: output file path; its directory is created.
- `http_get`: request function passed to [`_download_feature_pages`](@ref).

# Returns
- `String`: `dest`.
"""
function _download_ga_layer(layer::Integer, dest::AbstractString; http_get = HTTP.get)::String
    return _download_feature_pages(
        offset -> _ga_page_url(layer, offset), _GA_PAGE_SIZE, dest, "GA layer $(layer)"; http_get,
    )
end

"""
    _download_facilities(dest; http_get = HTTP.get)

Download the OpenElectricity facility parquet to `dest`.

# Arguments
- `dest`: output file path; its directory is created.
- `http_get`: request function passed to [`_fetch_with_retry`](@ref).

# Returns
- `String`: `dest`.
"""
function _download_facilities(dest::AbstractString; http_get = HTTP.get)::String
    mkpath(dirname(dest))
    _fetch_with_retry(_FACILITIES_URL; dest = String(dest), http_get)
    return String(dest)
end

"""
    _download_oe_facilities(dest, api_key; http_get = HTTP.get)

Download the NEM facilities of the OpenElectricity v4 API, with their units, location point,
OpenStreetMap plant id and boundary polygon, to `dest` as the API's JSON answer.

# Arguments
- `dest`: output file path; its directory is created.
- `api_key`: OpenElectricity API key, sent as a bearer token.
- `http_get`: request function passed to [`_fetch_with_retry`](@ref).

# Returns
- `String`: `dest`.
"""
function _download_oe_facilities(dest::AbstractString, api_key::AbstractString; http_get = HTTP.get)::String
    isempty(strip(api_key)) && throw(ArgumentError("the OpenElectricity API key is empty"))
    mkpath(dirname(dest))
    headers = ["Authorization" => "Bearer $(strip(api_key))", "Accept" => "application/json", "User-Agent" => _GRID_USER_AGENT]
    response = _fetch_with_retry(_OE_FACILITIES_URL; headers, http_get)
    document = JSON3.read(response.body)
    haskey(document, :data) || throw(MissingDataError("OpenElectricity facilities answer has no data field"))
    write(dest, response.body)
    return String(dest)
end
