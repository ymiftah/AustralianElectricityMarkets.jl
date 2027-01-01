# ── HTTP fetch: download and cache a NEMWEB archive ZIP ─────────────────────

"""
    _get_archive(table_name::String, year::Int, month::Int; download! = _download_and_cache) -> Vector{String}

Download and cache the NEMWEB archive ZIP file(s) for one month. When the `PUBLIC_DVD_...`
URL returns 404, fetches the numbered `PUBLIC_ARCHIVE#...#FILEnn#...` parts until one returns 404.

# Arguments
- `table_name::String`: Name of the NEMWEB table.
- `year::Int`: Year to download.
- `month::Int`: Month to download.
- `download!`: Function `download!(url, dest)` used to download each archive.

# Returns
- `Vector{String}`: Paths to the downloaded ZIP file(s), in part order (caller is
  responsible for deletion)
"""
function _get_archive(
        table_name::String, year::Int, month::Int;
        download! = _download_and_cache,
    )::Vector{String}
    url = replace(
        NEMWEB_URL,
        "{year}" => year,
        "{month:02d}" => lpad(month, 2, '0'),
        "{table}" => table_name
    )

    # Only a 404 (MissingDataError) falls back to the numbered PUBLIC_ARCHIVE pattern;
    # transient errors propagate immediately rather than adding load on a second URL.
    tmp_zip = tempname(local_tmp_dir()) * ".zip"
    try
        @info "Downloading from primary URL" url
        download!(url, tmp_zip)
        return [tmp_zip]
    catch e
        e isa MissingDataError || rethrow()
    end

    zip_paths = String[]
    for part in Iterators.countfrom(1)
        url_alt = replace(
            NEMWEB_URL_ALT,
            "{year}" => year,
            "{month:02d}" => lpad(month, 2, '0'),
            "{table}" => table_name,
            "{part:02d}" => lpad(part, 2, '0'),
        )
        part_zip = tempname(local_tmp_dir()) * ".zip"
        try
            @info "Downloading from alternative URL" url_alt part
            download!(url_alt, part_zip)
        catch e2
            rm(part_zip; force = true)
            if e2 isa MissingDataError
                part > 1 && break
                throw(
                    MissingDataError(
                        "Requested data for table: $table_name, year: $year, month: $month\n" *
                            "was not found under either known URL pattern, so AEMO does not publish it.\n" *
                            "Check https://visualisations.aemo.com.au/aemo/nemweb/MMSDataModelReport/ to confirm availability."
                    )
                )
            end
            foreach(p -> rm(p; force = true), zip_paths)
            rethrow()
        end
        push!(zip_paths, part_zip)
    end

    return zip_paths
end


"Maximum attempts per URL before giving up with a [`TransientDownloadError`](@ref)."
const _DOWNLOAD_MAX_ATTEMPTS = 5

"Base seconds for the exponential backoff between download attempts."
const _DOWNLOAD_BASE_DELAY_S = 2.0

"""
Seconds without data before a download is abandoned as transient.
"""
const _DOWNLOAD_READ_TIMEOUT_S = 300

"Seconds to wait for the TCP connection itself."
const _DOWNLOAD_CONNECT_TIMEOUT_S = 30

"User-Agent header sent with NEMWEB HTTP requests."
const _DOWNLOAD_USER_AGENT = "AustralianElectricityMarketsData.jl"


"""
    _is_transient_status(status::Integer) -> Bool

Whether an HTTP status is retryable: `403` (NEMWEB rate limiting), `408`, `425`, `429` and
`500`, `502`, `503`, `504`.
"""
function _is_transient_status(status::Integer)
    return status in (403, 408, 425, 429, 500, 502, 503, 504)
end


function _with_user_agent(headers)
    has_ua = any(p -> lowercase(String(first(p))) == "user-agent", headers)
    has_ua && return headers
    return vcat(["User-Agent" => _DOWNLOAD_USER_AGENT], collect(Pair{String, String}, headers))
end


"""
    _fetch_with_retry(url::String; headers = Pair{String, String}[], ok = (200,),
                      dest = nothing, http_get = HTTP.get) -> HTTP.Response

GET `url`, retrying transient failures with exponential backoff.

Throws [`MissingDataError`](@ref) on HTTP 404, [`DownloadError`](@ref) on any other
non-transient status outside `ok`, or [`TransientDownloadError`](@ref) if a transient failure
([`_is_transient_status`](@ref)) persists across [`_DOWNLOAD_MAX_ATTEMPTS`](@ref) attempts.

# Arguments
- `url::String`: URL to fetch.
- `headers`: Request headers; a package-identifying `User-Agent` is added if absent.
- `ok`: Statuses that count as success.
- `dest`: When a path, the body is streamed to it, truncated at the start of every attempt,
  instead of being buffered in the response. Callers are responsible for removing `dest` on failure.
- `http_get`: The request function.

# Returns
- `HTTP.Response`: The successful response; its body is empty when `dest` is set.
"""
function _fetch_with_retry(
        url::String; headers = Pair{String, String}[], ok = (200,),
        dest::Union{Nothing, String} = nothing, http_get = HTTP.get,
    )
    req_headers = _with_user_agent(headers)
    last_reason = "unknown"
    for attempt in 1:_DOWNLOAD_MAX_ATTEMPTS
        response = nothing
        try
            # Return non-2xx responses to classify here and keep retry/backoff in one place.
            options = (
                headers = req_headers, status_exception = false, retry = false,
                readtimeout = _DOWNLOAD_READ_TIMEOUT_S,
                connect_timeout = _DOWNLOAD_CONNECT_TIMEOUT_S,
            )
            response = if isnothing(dest)
                http_get(url; options...)
            else
                open(dest, "w") do io
                    http_get(url; options..., response_stream = io)
                end
            end
        catch e
            # Connection-level failure (DNS, reset, timeout) is transient.
            (e isa HTTP.Exceptions.HTTPError || e isa Base.IOError) || rethrow()
            last_reason = sprint(showerror, e)
        end

        if !isnothing(response)
            if response.status in ok
                return response
            elseif _is_transient_status(response.status)
                last_reason = "HTTP $(response.status)"
            elseif response.status == 404
                throw(MissingDataError("HTTP 404: Unable to download from $url"))
            else
                throw(DownloadError("HTTP $(response.status): Unable to download from $url"))
            end
        end

        if attempt < _DOWNLOAD_MAX_ATTEMPTS
            delay = _DOWNLOAD_BASE_DELAY_S * 2.0^(attempt - 1)
            @warn "Transient download failure; retrying" url reason = last_reason attempt delay_s = delay
            sleep(delay)
        end
    end
    throw(
        TransientDownloadError(
            "$last_reason after $_DOWNLOAD_MAX_ATTEMPTS attempts: $url\n" *
                "NEMWEB is likely rate-limiting. This is NOT a missing month - re-run to gap-fill."
        )
    )
end


"""
    _download_and_cache(url::String, cache_path::String; http_get = HTTP.get) -> Nothing

Stream `url` to `cache_path` through [`_fetch_with_retry`](@ref), without holding the body in
memory. A failed download leaves no file at `cache_path`.

# Arguments
- `url::String`: URL to download.
- `cache_path::String`: Destination file; its directory is created.
- `http_get`: The request function.

# Returns
- `Nothing`.
"""
function _download_and_cache(url::String, cache_path::String; http_get = HTTP.get)
    mkpath(dirname(cache_path))
    try
        _fetch_with_retry(url; dest = cache_path, http_get)
    catch
        rm(cache_path; force = true)
        rethrow()
    end
    return
end
