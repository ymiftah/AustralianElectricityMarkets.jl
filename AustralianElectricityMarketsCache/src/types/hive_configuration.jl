"""
    HiveConfiguration(; hive_location = joinpath(homedir(), ".nemdb_cache"), filesystem = "file")

Where the Hive-partitioned cache lives. A remote `hive_location` may carry its scheme
(`"s3://bucket/prefix"`) or not (`"bucket/prefix"` with `filesystem = "s3"`); the scheme is stored in
`filesystem` and removed from `hive_location`, so both forms give the same configuration.

# Fields
- `hive_location::String`: the cache directory, or the bucket and prefix of a remote cache, without a scheme.
- `filesystem::String`: `"file"` for a local cache; `"s3"` or `"gs"` select remote storage.

Throws `ArgumentError` when the scheme of `hive_location` contradicts a remote `filesystem`.

# Example
```julia
HiveConfiguration(; hive_location = "s3://my-bucket/nemdb_cache")  # filesystem = "s3"
HiveConfiguration(; hive_location = "my-bucket/nemdb_cache", filesystem = "s3")  # the same
```
"""
@kwdef struct HiveConfiguration
    hive_location::String = joinpath(homedir(), ".nemdb_cache")
    filesystem::String = "file"

    function HiveConfiguration(hive_location::AbstractString, filesystem::AbstractString)
        parts = split(hive_location, "://"; limit = 2)
        length(parts) == 2 || return new(hive_location, filesystem)
        scheme, rest = parts
        filesystem in ("file", scheme) || throw(
            ArgumentError("hive_location \"$hive_location\" has scheme \"$scheme\" but filesystem is \"$filesystem\""),
        )
        return new(rest, scheme)
    end
end
