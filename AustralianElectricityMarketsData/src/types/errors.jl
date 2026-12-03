"""
    MissingDataError

Exception raised when NEMWEB does not publish the requested data (HTTP 404 under every
known URL pattern).
"""
struct MissingDataError <: Exception
    msg::String
end


"""
    TransientDownloadError

Exception raised when a NEMWEB download fails after retrying with backoff on rate limiting
(HTTP 403/429), server errors (5xx), or connection failures.
"""
struct TransientDownloadError <: Exception
    msg::String
end


"""
    ISPReleaseError

Exception raised when the ISP archives on disk or at AEMO cannot be reconciled with the built-in
release record: a file's SHA-256 does not match, or an archive cannot be obtained at all.
"""
struct ISPReleaseError <: Exception
    msg::String
end

Base.showerror(io::IO, e::ISPReleaseError) = return print(io, e.msg)
