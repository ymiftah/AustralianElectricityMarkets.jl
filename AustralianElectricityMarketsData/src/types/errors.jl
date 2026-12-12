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
