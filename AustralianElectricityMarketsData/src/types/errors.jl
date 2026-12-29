"""
    MissingDataError

Exception raised when requested NEMWEB data is not published (HTTP 404) or an expected archive
entry is absent.
"""
struct MissingDataError <: Exception
    msg::String
end

function Base.showerror(io::IO, e::MissingDataError)
    print(io, "MissingDataError: ", e.msg)
    return
end


"""
    TransientDownloadError

Exception raised when a NEMWEB download fails after retrying with backoff on rate limiting
(HTTP 403/429), server errors (5xx), or connection failures.
"""
struct TransientDownloadError <: Exception
    msg::String
end

function Base.showerror(io::IO, e::TransientDownloadError)
    print(io, "TransientDownloadError: ", e.msg)
    return
end


"""
    DownloadError

Exception raised when a NEMWEB download fails with a non-transient HTTP or protocol error
other than HTTP 404 (for example HTTP 400, 401, 407, 410, 501, an unexpected 200 on a range
request, or a malformed range response).
"""
struct DownloadError <: Exception
    msg::String
end

function Base.showerror(io::IO, e::DownloadError)
    print(io, "DownloadError: ", e.msg)
    return
end
