# Turns a checkout into what a registry user resolves: drops sibling/fork [sources], the root [workspace] and all manifests.
# Each package's own `test/Project.toml` keeps `{path = ".."}` so `Pkg.test()` tests the local checkout of that package.
import TOML

function _strip_project!(path::AbstractString, root::AbstractString)
    data = TOML.parsefile(path)
    changed = false
    if haskey(data, "sources")
        is_test_project = basename(dirname(path)) == "test"
        if is_test_project
            kept = Dict(k => v for (k, v) in data["sources"] if v == Dict("path" => ".."))
            if length(kept) != length(data["sources"])
                if isempty(kept)
                    delete!(data, "sources")
                else
                    data["sources"] = kept
                end
                changed = true
            end
        else
            delete!(data, "sources")
            changed = true
        end
    end
    if path == joinpath(root, "Project.toml") && haskey(data, "workspace")
        delete!(data, "workspace")
        changed = true
    end
    if changed
        open(io -> TOML.print(io, data), path, "w")
        println("edited ", relpath(path, root))
    end
    return nothing
end

function _is_manifest(name::AbstractString)
    return name == "Manifest.toml" || (startswith(name, "Manifest-v") && endswith(name, ".toml"))
end

function registered_mode(root::AbstractString)
    for (dir, dirs, files) in walkdir(root)
        filter!(!=(".git"), dirs)
        for file in files
            path = joinpath(dir, file)
            if file in ("Project.toml", "JuliaProject.toml")
                _strip_project!(path, root)
            elseif _is_manifest(file)
                rm(path)
                println("deleted ", relpath(path, root))
            end
        end
    end
    return nothing
end

registered_mode(abspath(isempty(ARGS) ? pwd() : ARGS[1]))
