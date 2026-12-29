"""
    MissingDataError

Exception raised when requested NEMWEB data is not published or an expected archive entry is absent.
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
